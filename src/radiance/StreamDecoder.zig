//! Reads one Radiance picture from input that arrives in pieces. Call reset before the first step.
//! After each step, discard only the consumed bytes and handle the event before continuing. Keep
//! going until complete, even after the last row. Call the methods one at a time. If you move a
//! decoder, stop using the original.

const std = @import("std");
const byte_ranges = @import("../common/byte_ranges.zig");
const HeaderParser = @import("HeaderParser.zig");
const RowBuffer = @import("RowBuffer.zig");
const RowReader = @import("RowReader.zig");
const ScanlineDecoder = @import("ScanlineDecoder.zig");
const Source = @import("Source.zig");

const StreamDecoder = @This();
const testing = std.testing;

/// Copied policy for the current picture. Change it through reset.
options: Options,
/// Current phase and borrowed buffers. Use the decoder methods to change state.
state: State,
/// Geometry and metadata copied from the input. Read them through header.
source_header: ?Source.Header = null,
/// Bytes still to accept before physical EOF, or null before a final fragment is declared.
final_bytes_left: ?usize = null,

/// Settings copied by reset for one picture.
pub const Options = struct {
    /// Header, legacy-format and resource policy.
    source: Source.Options = .{},
    /// Requested region and color interpretation.
    rows: RowReader.Options = .{},
};

/// One offered fragment. The decoder retains no pointer to these bytes.
pub const Input = struct {
    /// Bytes starting at the next unconsumed position.
    bytes: []const u8 = &.{},
    /// True when the picture must end exactly after these bytes. An empty final input signals that
    /// the previous bytes were the last. The decoder remembers this boundary across calls.
    final: bool = false,
};

/// How much input step accepted and what the caller should do next.
pub const Progress = struct {
    /// Accepted bytes from this call. Resubmit the unused suffix before supplying new bytes.
    consumed: usize,
    /// The next resource request, one borrowed row, or a terminal outcome.
    event: Event,
};

/// At most one event is returned per step.
pub const Event = union(enum) {
    /// All offered bytes were accepted. Supply more input or declare EOF.
    need_input,
    /// The header is ready. Reuse the header buffer if desired and supply both row buffers through
    /// setStorage. The payload gives their minimum lengths in elements.
    need_storage: RowReader.Requirements,
    /// One complete logical row. Copy it before the next mutating decoder call.
    row: RowReader.Row,
    /// Exact physical EOF is verified and all selected rows have been delivered.
    complete,
    /// The caller ended this decode before completion.
    canceled,
};

/// Header scratch overlaps the decoder or exceeds the scratch budget.
pub const ResetError = error{ OverlappingStorage, ScratchBudgetExceeded };

/// Insufficient or overlapping backing, or no pending row backing request.
pub const StorageError = RowReader.StorageError || error{StorageNotRequested};

/// Header, packet, color or resource failure. InvalidFinalInput means a fragment exceeded an
/// already declared final suffix or moved its EOF. A failed step reports no progress and repeats
/// the same error until reset.
pub const Error = HeaderParser.Error || RowReader.PlanError || RowReader.Error || error{
    OverlappingStorage,
    InvalidFinalInput,
};

const State = union(enum) {
    header: struct { parser: HeaderParser, storage: []u8 },
    storage: RowBuffer.Plan,
    packets: Packets,
    rows: RowBuffer,
    complete,
    canceled,
    failed: Error,
};

const Packets = struct {
    output: RowBuffer,
    decoder: ScanlineDecoder,
    index: u32 = 0,
    bytes_left: usize,
    limit_error: error{ EncodedBudgetExceeded, WorkBudgetExceeded },
};

/// Starts a fresh picture. Size header scratch for the longest split line including its LF.
/// Complete lines parse directly in the fragment. Header scratch must be disjoint from the decoder
/// and offered input and can be reused after the row backing request. A refusal preserves the old
/// state and its reservations.
pub fn reset(self: *StreamDecoder, header_storage: []u8, options: Options) ResetError!void {
    if (header_storage.len > options.source.limits.maximum_scratch_bytes)
        return error.ScratchBudgetExceeded;
    if (byte_ranges.overlaps(
        header_storage,
        std.mem.asBytes(self),
    )) return error.OverlappingStorage;
    self.* = .{
        .options = options,
        .state = .{
            .header = .{ .parser = .{ .options = options.source }, .storage = header_storage },
        },
    };
}

/// Returns null until the resolution line has been parsed. The copied header remains available
/// through completion, cancellation or a later failure until the next successful reset.
pub fn header(self: *const StreamDecoder) ?Source.Header {
    return self.source_header;
}

/// Supplies both buffers requested by need_storage. Keep their full slices separate from each
/// other, the decoder and future input until decoding ends. If a buffer is too small or overlaps,
/// correct it and retry without resending the header.
pub fn setStorage(self: *StreamDecoder, storage: RowReader.Storage) StorageError!void {
    if (self.state != .storage) return error.StorageNotRequested;
    const plan = self.state.storage;
    const output: RowBuffer = try .init(plan, storage);
    if (output.overlaps(std.mem.asBytes(self))) return error.OverlappingStorage;

    const limits = self.options.source.limits;
    const header_size = self.source_header.?.pixel_data_offset;
    const encoded_budget = limits.maximum_encoded_bytes - header_size;
    self.state = .{
        .packets = .{
            .output = output,
            .decoder = .init(output.scanline()),
            .bytes_left = @min(encoded_budget, plan.packet_budget),
            .limit_error = if (encoded_budget <= plan.packet_budget)
                error.EncodedBudgetExceeded
            else
                error.WorkBudgetExceeded,
        },
    };
}

/// Accepts input through one event. Pass the unused bytes again after supplying storage or
/// processing a row. If the last row used all the final input, call step with empty input to reach
/// complete. Rows delivered before the file ends are provisional until then. Files stored by
/// columns can deliver several rows without consuming more input.
///
/// Each call invalidates the previous row. An error can leave both buffers changed. After
/// completion or cancellation, further calls repeat the event and consume zero bytes.
pub fn step(self: *StreamDecoder, input: Input) Error!Progress {
    switch (self.state) {
        .complete => return .{ .consumed = 0, .event = .complete },
        .canceled => return .{ .consumed = 0, .event = .canceled },
        .failed => |err| return err,
        else => {},
    }
    const progress = self.advance(input) catch |err| {
        self.state = .{ .failed = err };
        return err;
    };
    if (self.final_bytes_left) |left| self.final_bytes_left = left - progress.consumed;
    return progress;
}

/// Stops an active decode and releases the borrowed buffers. The next step reports canceled.
/// Calling cancel after completion or failure leaves that result unchanged.
pub fn cancel(self: *StreamDecoder) void {
    switch (self.state) {
        .complete, .canceled, .failed => {},
        else => self.state = .canceled,
    }
}

fn advance(self: *StreamDecoder, input: Input) Error!Progress {
    if (byte_ranges.overlaps(input.bytes, std.mem.asBytes(self))) return error.OverlappingStorage;
    if (self.final_bytes_left) |left| {
        if (input.bytes.len > left or (input.final and input.bytes.len != left))
            return error.InvalidFinalInput;
    } else if (input.final) {
        self.final_bytes_left = input.bytes.len;
    }
    const final = if (self.final_bytes_left) |left| input.bytes.len == left else false;

    switch (self.state) {
        .header => |*state| {
            if (byte_ranges.overlaps(input.bytes, state.storage)) return error.OverlappingStorage;
            const progress = try state.parser.push(input.bytes, state.storage, final);
            const admitted = progress.header orelse return .{
                .consumed = progress.consumed,
                .event = .need_input,
            };
            self.source_header = admitted;
            self.state = .{
                .storage = try .init(admitted, self.options.source.limits, self.options.rows),
            };
            return .{
                .consumed = progress.consumed,
                .event = .{ .need_storage = self.state.storage.sizes },
            };
        },
        .storage => |plan| return .{ .consumed = 0, .event = .{ .need_storage = plan.sizes } },
        .packets => return self.readPackets(input.bytes, final),
        .rows => return self.deliverRow(0),
        .complete, .canceled, .failed => unreachable,
    }
}

fn readPackets(self: *StreamDecoder, input: []const u8, final: bool) Error!Progress {
    const packets = &self.state.packets;
    if (packets.output.overlaps(input)) return error.OverlappingStorage;
    const count = packets.output.plan.selection.layout.scanlineCount();
    var consumed: usize = 0;
    while (packets.index < count) {
        const remaining = input[consumed..];
        const accepted = try packets.decoder.push(remaining[0..@min(
            remaining.len,
            packets.bytes_left,
        )]);
        consumed += accepted;
        packets.bytes_left -= accepted;
        if (!packets.decoder.complete()) {
            if (accepted < remaining.len) return packets.limit_error;
            if (final) return error.TruncatedPixels;
            return .{ .consumed = consumed, .event = .need_input };
        }

        const row = try packets.output.accept(packets.index);
        packets.index += 1;
        if (packets.index < count) packets.decoder = .init(packets.output.scanline());
        if (row) |result| return .{ .consumed = consumed, .event = .{ .row = result } };
    }
    if (consumed != input.len) return error.TrailingData;
    if (!final) return .{ .consumed = consumed, .event = .need_input };

    self.state = .{ .rows = packets.output };
    return self.deliverRow(consumed);
}

fn deliverRow(self: *StreamDecoder, consumed: usize) Progress {
    if (self.state.rows.drain()) |row| return .{ .consumed = consumed, .event = .{ .row = row } };
    self.state = .complete;
    return .{ .consumed = consumed, .event = .complete };
}

test step {
    const header_text = "FORMAT=32-bit_rle_xyze\n\n-Y 1 +X 1\n";
    const picture = header_text ++ [_]u8{ 128, 64, 32, 129 };
    var header_scratch: [32]u8 = undefined;
    var decoder: StreamDecoder = undefined;
    try decoder.reset(&header_scratch, .{});

    const request = try decoder.step(.{ .bytes = picture, .final = true });
    const sizes = request.event.need_storage;
    try testing.expectEqual(1, sizes.scanline_pixels);
    try testing.expectEqual(1, sizes.row_storage_pixels);
    var scanline: [1][4]u8 = undefined;
    var pixels: [1][3]f32 = undefined;
    try decoder.setStorage(.{ .scanline = &scanline, .pixels = &pixels });

    const progress = try decoder.step(.{ .bytes = picture[request.consumed..] });
    const row = progress.event.row;
    try testing.expectEqual([3]f32{ 128.5 / 128.0, 64.5 / 128.0, 32.5 / 128.0 }, row.pixels[0]);
    try testing.expect(row.provisional);
    try testing.expect((try decoder.step(.{})).event == .complete);
}

test "every fragment split matches authored crops in all eight file orders" {
    const Case = struct { resolution: []const u8, encoded_order: [12]u8 };
    const cases = [_]Case{
        .{
            .resolution = "-Y 3 +X 4\r\n",
            .encoded_order = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 },
        },
        .{
            .resolution = "-Y 3 -X 4\r\n",
            .encoded_order = .{ 3, 2, 1, 0, 7, 6, 5, 4, 11, 10, 9, 8 },
        },
        .{
            .resolution = "+Y 3 +X 4\r\n",
            .encoded_order = .{ 8, 9, 10, 11, 4, 5, 6, 7, 0, 1, 2, 3 },
        },
        .{
            .resolution = "+Y 3 -X 4\r\n",
            .encoded_order = .{ 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0 },
        },
        .{
            .resolution = "+X 4 -Y 3\r\n",
            .encoded_order = .{ 0, 4, 8, 1, 5, 9, 2, 6, 10, 3, 7, 11 },
        },
        .{
            .resolution = "-X 4 -Y 3\r\n",
            .encoded_order = .{ 3, 7, 11, 2, 6, 10, 1, 5, 9, 0, 4, 8 },
        },
        .{
            .resolution = "+X 4 +Y 3\r\n",
            .encoded_order = .{ 8, 4, 0, 9, 5, 1, 10, 6, 2, 11, 7, 3 },
        },
        .{
            .resolution = "-X 4 +Y 3\r\n",
            .encoded_order = .{ 11, 7, 3, 10, 6, 2, 9, 5, 1, 8, 4, 0 },
        },
    };
    const options: Options = .{
        .rows = .{
            .region = .{ .x = 1, .y = 1, .width = 2, .height = 2 },
            .interpretation = .{ .corrections = .original },
        },
    };
    for (cases, 0..) |case, order| {
        const y_major = order < 4;
        const scanline_length: usize = if (y_major) 4 else 3;
        var wire: [192]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&wire);
        try writer.writeAll("#?RADIANCE\r\nFORMAT=32-bit_rle_xyze\r\nEXPOSURE=2\r\n");
        try writer.writeAll("COLORCORR=1 2 4\r\nVIEW= -vtv\r\n\r\n");
        try writer.writeAll(case.resolution);
        var words: [12][4]u8 = undefined;
        for (&words, case.encoded_order) |*word, id| word.* = .{ 100 + id, 40 + id, 16 + id, 129 };

        // One component scanline, then a legacy zero repeat and literal words.
        const first = words[0..scanline_length];
        const length: u8 = @intCast(scanline_length);
        try writer.writeAll(&.{ 2, 2, 0, length });
        for (0..4) |channel| {
            try writer.writeAll(&.{ 0, length });
            for (first) |word|
                try writer.writeByte(word[channel]);
        }
        try writer.writeAll(&words[scanline_length]);
        try writer.writeAll(&.{ 1, 1, 1, 0 });
        try writer.writeAll(std.mem.sliceAsBytes(words[scanline_length + 1 ..]));

        const bytes = writer.buffered();
        const source = try Source.open(bytes, .{});
        const sizes = try RowReader.requirements(source, options.rows);
        for (0..bytes.len + 1) |split| {
            var header_scratch: [32]u8 = undefined;
            var raw: [5][4]u8 = @splat(.{ 9, 9, 9, 9 });
            var pixels: [5][3]f32 = @splat(.{ -1, -1, -1 });
            var decoder: StreamDecoder = undefined;
            try decoder.reset(&header_scratch, options);
            // Reuse the same fragment array and overwrite each retired prefix immediately.
            var fragment: [192]u8 = undefined;
            var delivered: usize = 0;
            for ([_][]const u8{ bytes[0..split], bytes[split..] }, 0..) |part, part_index| {
                @memcpy(fragment[0..part.len], part);
                var consumed: usize = 0;
                var final = part_index == 1;
                while (true) {
                    const progress = try decoder.step(.{
                        .bytes = fragment[consumed..part.len],
                        .final = final,
                    });
                    final = false;
                    @memset(fragment[consumed..][0..progress.consumed], 0xee);
                    consumed += progress.consumed;
                    switch (progress.event) {
                        .need_input => {
                            try testing.expectEqual(0, part_index);
                            break;
                        },
                        .need_storage => |requested| {
                            try testing.expectEqual(sizes, requested);
                            try testing.expectEqual(source.header, decoder.header().?);
                            try decoder.setStorage(.{ .scanline = &raw, .pixels = &pixels });
                            @memset(&header_scratch, 0xef);
                        },
                        .row => |row| {
                            try testing.expect(delivered < 2);
                            const y = if (order == 2 or order == 3) 2 - delivered else 1 +
                                delivered;
                            try testing.expectEqual(1, row.x);
                            try testing.expectEqual(y, row.y);
                            try testing.expectEqual(y_major, row.provisional);
                            try testing.expectEqual(.xyz, row.color.basis);
                            try testing.expectEqual(.photometric, row.color.units);
                            try testing.expectEqual(2, row.pixels.len);
                            for (row.pixels, 1..) |pixel, x| {
                                const id: f32 = @floatFromInt(y * 4 + x);
                                try testing.expectEqual(
                                    [3]f32{
                                        (100.5 + id) / 256.0,
                                        (40.5 + id) / 512.0,
                                        (16.5 + id) / 1024.0,
                                    },
                                    pixel,
                                );
                            }
                            delivered += 1;
                        },
                        .complete => {
                            try testing.expectEqual(1, part_index);
                            break;
                        },
                        .canceled => return error.UnexpectedCancel,
                    }
                }
                try testing.expectEqual(part.len, consumed);
            }
            try testing.expectEqual(2, delivered);
            try testing.expectEqual([4]u8{ 9, 9, 9, 9 }, raw[sizes.scanline_pixels]);
            try testing.expectEqual([3]f32{ -1, -1, -1 }, pixels[sizes.row_storage_pixels]);
        }
    }
}

test "a final fragment survives backing retries, exclusive transfer and partial resubmission" {
    const header_text = "#?RGBE\n\n-Y 2 +X 1\n";
    const body = [_]u8{ 140, 71, 11, 129, 35, 80, 15, 129 };
    const wire = header_text ++ body;
    var scratch: [32]u8 = undefined;
    var pixels: [2][3]f32 = @splat(.{ -1, -1, -1 });
    var decoder: StreamDecoder = undefined;
    try decoder.reset(&scratch, .{ .source = .{ .assume_legacy_rgbe = true } });
    const admission = try decoder.step(.{ .bytes = wire, .final = true });
    try testing.expectEqual(header_text.len, admission.consumed);
    try testing.expectEqual(@as(usize, 1), admission.event.need_storage.row_storage_pixels);
    try testing.expectEqual(.rgbe, decoder.header().?.format);

    const raw = std.mem.bytesAsSlice([4]u8, scratch[0..8]);
    try testing.expectError(
        error.ScratchTooSmall,
        decoder.setStorage(.{ .scanline = &.{}, .pixels = &pixels }),
    );
    try testing.expectError(
        error.PixelStorageTooSmall,
        decoder.setStorage(.{ .scanline = raw, .pixels = &.{} }),
    );
    const pending = try decoder.step(.{});
    try testing.expectEqual(0, pending.consumed);
    try testing.expectEqual(admission.event.need_storage, pending.event.need_storage);
    // The retired header reservation can now back packet reconstruction.
    try decoder.setStorage(.{ .scanline = raw, .pixels = &pixels });
    const partial = try decoder.step(.{ .bytes = body[0..2] });
    try testing.expect(partial.event == .need_input);
    try testing.expectEqual(2, partial.consumed);

    var moved = decoder;
    decoder = undefined;
    var offset: usize = partial.consumed;
    for (0..2) |y| {
        const progress = try moved.step(.{ .bytes = body[offset..] });
        offset += progress.consumed;
        const row = progress.event.row;
        try testing.expect(row.provisional);
        try testing.expectEqual(y, row.y);
        const red: f32 = @floatFromInt(body[y * 4]);
        try testing.expectEqual((red + 0.5) / 128.0, row.pixels[0][0]);
    }
    try testing.expectEqual(body.len, offset);
    try testing.expect((try moved.step(.{})).event == .complete);
    moved.cancel();
    const terminal = try moved.step(.{ .bytes = wire });
    try testing.expectEqual(0, terminal.consumed);
    try testing.expect(terminal.event == .complete);
    try testing.expectEqual([3]f32{ -1, -1, -1 }, pixels[1]);
}

test "truncation, trailing bytes and invalid final input persist until reset" {
    const header_text = "FORMAT=32-bit_rle_rgbe\n\n-Y 2 +X 1\n";
    const body = [_]u8{ 144, 85, 19, 132, 136, 16, 12, 131 };
    const wire = header_text ++ body;
    var raw: [1][4]u8 = undefined;
    var pixels: [1][3]f32 = undefined;
    const storage: RowReader.Storage = .{ .scanline = &raw, .pixels = &pixels };
    var decoder: StreamDecoder = undefined;
    for (0..wire.len) |end| {
        try decoder.reset(&.{}, .{});
        if (end < header_text.len) {
            try testing.expectError(
                error.TruncatedHeader,
                decoder.step(.{ .bytes = wire[0..end], .final = true }),
            );
            try testing.expectError(error.TruncatedHeader, decoder.step(.{}));
        } else {
            _ = try decoder.step(.{ .bytes = wire[0..end], .final = true });
            try decoder.setStorage(storage);
            var remaining = wire[header_text.len..end];
            if (remaining.len >= 4) {
                const provisional = try decoder.step(.{ .bytes = remaining });
                try testing.expect(provisional.event.row.provisional);
                remaining = remaining[provisional.consumed..];
            }
            try testing.expectError(error.TruncatedPixels, decoder.step(.{ .bytes = remaining }));
            decoder.cancel();
            try testing.expectError(error.TruncatedPixels, decoder.step(.{}));
        }
    }

    const trailing = body ++ [_]u8{0xff};
    try decoder.reset(&.{}, .{});
    _ = try decoder.step(.{ .bytes = header_text });
    try decoder.setStorage(storage);
    try testing.expect((try decoder.step(.{ .bytes = &body })).event.row.provisional);
    const last = try decoder.step(.{ .bytes = trailing[4..], .final = true });
    try testing.expect(last.event.row.provisional);
    try testing.expectEqual(4, last.consumed);
    try testing.expectError(error.TrailingData, decoder.step(.{ .bytes = trailing[8..] }));
    try testing.expectError(error.TrailingData, decoder.step(.{}));

    try decoder.reset(&.{}, .{});
    _ = try decoder.step(.{ .bytes = wire, .final = true });
    try decoder.setStorage(storage);
    try testing.expectError(error.InvalidFinalInput, decoder.step(.{ .final = true }));
    try testing.expectError(error.InvalidFinalInput, decoder.step(.{ .bytes = &body }));
}

test "cancellation, overlap and scratch refusal preserve their stated lifetimes" {
    var scratch: [8]u8 = @splat(0);
    var decoder: StreamDecoder = undefined;
    try decoder.reset(&scratch, .{});
    try testing.expectError(
        error.StorageNotRequested,
        decoder.setStorage(.{ .scanline = &.{}, .pixels = &.{} }),
    );
    try testing.expectError(error.OverlappingStorage, decoder.step(.{ .bytes = scratch[7..] }));
    try testing.expectError(error.OverlappingStorage, decoder.step(.{}));

    try decoder.reset(&scratch, .{});
    try testing.expectEqual(4, (try decoder.step(.{ .bytes = "FORM" })).consumed);
    decoder.cancel();
    const paused = try decoder.step(.{ .bytes = "AT=32-bit_rle_rgbe\n" });
    try testing.expectEqual(0, paused.consumed);
    try testing.expect(paused.event == .canceled);
    try testing.expectError(
        error.OverlappingStorage,
        decoder.reset(std.mem.asBytes(&decoder)[0..1], .{}),
    );
    const limits: Options = .{ .source = .{ .limits = .{ .maximum_scratch_bytes = 7 } } };
    try testing.expectError(error.ScratchBudgetExceeded, decoder.reset(&scratch, limits));
    try testing.expect((try decoder.step(.{})).event == .canceled);

    try decoder.reset(&scratch, .{});
    try testing.expectError(error.HeaderStorageTooSmall, decoder.step(.{ .bytes = "FORMAT=32" }));
    try testing.expectError(error.HeaderStorageTooSmall, decoder.step(.{}));
}

test "exact stream budgets and X-major rows require physical EOF" {
    const header_text = "FORMAT=32-bit_rle_rgbe\n\n-X 2 +Y 2\n";
    const body = [_]u8{ 44, 0, 0, 129, 24, 0, 0, 129, 43, 0, 0, 129, 23, 0, 0, 129 };
    var options: Options = .{
        .source = .{
            .limits = .{
                .maximum_encoded_bytes = header_text.len + body.len,
                .maximum_work_units = header_text.len + body.len + 4 + 4,
            },
        },
    };
    var raw: [3][4]u8 = undefined;
    var pixels: [4][3]f32 = undefined;
    const storage: RowReader.Storage = .{ .scanline = &raw, .pixels = &pixels };
    var decoder: StreamDecoder = undefined;
    try decoder.reset(&.{}, options);
    _ = try decoder.step(.{ .bytes = header_text });
    try decoder.setStorage(storage);
    const buffered = try decoder.step(.{ .bytes = &body });
    try testing.expect(buffered.event == .need_input);
    try testing.expectEqual(body.len, buffered.consumed);
    const top = try decoder.step(.{ .final = true });
    try testing.expect(!top.event.row.provisional);
    try testing.expectEqual(0, top.consumed);
    try testing.expectEqual(0, top.event.row.y);
    try testing.expectEqual(23.5 / 128.0, top.event.row.pixels[0][0]);
    const bottom = try decoder.step(.{});
    try testing.expectEqual(1, bottom.event.row.y);
    try testing.expectEqual(43.5 / 128.0, bottom.event.row.pixels[0][0]);
    try testing.expect((try decoder.step(.{})).event == .complete);

    options.source.limits.maximum_work_units -= 1;
    try decoder.reset(&.{}, options);
    _ = try decoder.step(.{ .bytes = header_text });
    try decoder.setStorage(storage);
    try testing.expectError(error.WorkBudgetExceeded, decoder.step(.{ .bytes = &body }));
    options.source.limits.maximum_work_units += 1;
    options.source.limits.maximum_encoded_bytes -= 1;
    try decoder.reset(&.{}, options);
    _ = try decoder.step(.{ .bytes = header_text });
    try decoder.setStorage(storage);
    try testing.expectError(error.EncodedBudgetExceeded, decoder.step(.{ .bytes = &body }));

    try decoder.reset(&.{}, .{});
    _ = try decoder.step(.{ .bytes = header_text });
    try testing.expectError(
        error.OverlappingStorage,
        decoder.setStorage(.{
            .scanline = std.mem.bytesAsSlice([4]u8, std.mem.sliceAsBytes(&pixels)),
            .pixels = &pixels,
        }),
    );
    try decoder.setStorage(storage);
    try testing.expectError(error.OverlappingStorage, decoder.step(.{ .bytes = &raw[2] }));

    const bad = body[0..8].* ++ [_]u8{ 1, 1, 1, 1 };
    try decoder.reset(
        &.{},
        .{ .rows = .{ .region = .{ .x = 1, .y = 0, .width = 1, .height = 2 } } },
    );
    _ = try decoder.step(.{ .bytes = header_text });
    try decoder.setStorage(storage);
    try testing.expectError(error.InvalidPacket, decoder.step(.{ .bytes = &bad, .final = true }));
}
