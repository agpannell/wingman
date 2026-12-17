//! Reads one JPEG from successive byte slices. Start with `.{}`, call `reset`, then call `step`
//! until `.complete`. Keep the same allocator through `deinit`.
//!
//! The end-of-image marker tells the decoder it can convert the stored component planes to RGBA
//! rows. Only the caller knows when the input ends. A later byte can still invalidate the picture,
//! so copy each row you need and wait for `.complete` before accepting the copies.

const std = @import("std");
const byte_ranges = @import("../common/byte_ranges.zig");
const CodingTables = @import("CodingTables.zig");
const RgbaRenderer = @import("RgbaRenderer.zig");
const decode = @import("decode.zig");
const FrameLayout = @import("FrameLayout.zig");
const PictureDecoder = @import("PictureDecoder.zig");
const RgbaRowConverter = @import("RgbaRowConverter.zig");
const Source = @import("Source.zig");
const StreamDecoder = @This();

/// Settings for the current picture. Configure them with `reset`.
options: Options = .{},
/// Current decode phase. Drive it with `step`, `cancel`, or `reset`.
phase: Phase = .idle,
/// Picture reconstruction and unpublished coding tables.
decoder: PictureDecoder = .{},
/// Owned raster conversion and row backing.
rows: ?RgbaRowConverter = null,
/// Error returned by the last failed step. Reset before using the decoder again.
failure: ?StepError = null,
/// Whether the physical end of input has been received.
saw_eof: bool = false,

/// Resource and output choices for a fragmented picture.
pub const Options = struct {
    /// Encoded byte, marker, metadata and dimension ceilings.
    source: Source.Limits = .{},
    /// Crop, color interpretation, scratch limits and reusable abbreviated tables. Keep a supplied
    /// table set exclusive while the decoder is active. `.complete` publishes the final tables.
    rgba: decode.RgbaOptions = .{},
    /// Normalized channel representation of each output row.
    format: Format = .rgba8,
    /// Minimum height to reserve for deferred or revised dimensions. Supply a positive value when
    /// neither the frame nor hierarchy declares a height, or a value large enough for a later
    /// Define Number of Lines (DNL) increase. Dimension and storage limits also apply.
    height_capacity: u16 = 0,
};

pub const Format = RgbaRowConverter.Format;
pub const Row = RgbaRowConverter.Row;

/// One offered input fragment.
pub const Input = struct {
    /// Bytes valid throughout this call. Resubmit any suffix the decoder has not consumed.
    bytes: []const u8 = &.{},
    /// Set when no more bytes will follow, even if this fragment is empty. Once the decoder
    /// consumes the entire final fragment, it remembers the end of input while lending rows.
    final: bool = false,
};

/// Input consumption and one event. Consumed bytes may be retired immediately.
pub const Progress = struct {
    /// Complete byte prefix consumed from this call's input.
    consumed: usize,
    /// A request for input, a borrowed row or a terminal outcome.
    event: Event,
};

/// Output and continuation events.
pub const Event = union(enum) {
    /// Provide another fragment or set `final` on an empty one at the end of input. This request
    /// can also follow the last row if the decoder still needs that confirmation.
    need_input,
    /// Use or copy the pixels before the next step, successful reset, cancellation or deinit. Call
    /// `step` with empty input to get the next row or learn how the picture ended.
    row: Row,
    /// All rows have been delivered and physical EOF has been verified. The supplied reusable table
    /// set, if any, now contains the final definitions.
    complete,
    /// The caller stopped decoding. Steps consume zero bytes until reset.
    canceled,
};

/// Current lifetime of a fragmented decode.
pub const Phase = enum {
    /// Reset is required to start.
    idle,
    /// Reading marker records.
    records,
    /// Reconstructing coded scan data.
    scanning,
    /// Lending rows and waiting for EOF.
    rows,
    /// Complete picture and EOF.
    complete,
    /// A step failed. Reset to decode another picture.
    failed,
    /// The caller canceled the current picture.
    canceled,
};

/// Invalid inherited table definitions, or a reusable table set overlapping decoder storage.
pub const ResetError = CodingTables.DefinitionError || error{OverlappingStorage};

/// Framing, reconstruction, ownership, resource, EOF or lifecycle failure.
pub const StepError = decode.AllocError || error{InvalidState};

/// Starts a new picture and releases any prior backing. Start with `.{}` and use the same allocator
/// for every step and release. Failure preserves the active decode and its backing. Move a live
/// decoder only as an exclusive ownership transfer, outside any step or row borrow.
pub fn reset(self: *StreamDecoder, allocator: std.mem.Allocator, options: Options) ResetError!void {
    if (options.rgba.decode.tables) |saved| {
        const bytes = std.mem.asBytes(saved);
        if (byte_ranges.overlaps(
            std.mem.asBytes(self),
            bytes,
        ) or self.overlapsBacking(bytes)) return error.OverlappingStorage;
    }
    const definitions = if (options.rgba.decode.tables) |saved| saved.* else decode.Tables{};
    try CodingTables.validateDefinitions(&definitions);

    self.deinit(allocator);
    self.decoder.tables.initValidated(definitions);
    self.options = options;
    self.decoder.options = .{
        .source = options.source,
        .limits = options.rgba.decode.limits,
        .height_capacity = options.height_capacity,
        .inspect_color = options.rgba.color == .automatic,
    };
    self.decoder.remaining_units = options.rgba.decode.limits.maximum_unit_visits;
    self.phase = .records;
}

/// Returns the copied picture header after the end-of-image marker, including the resolved height.
/// The header can outlive the decoder and the input bytes.
pub fn header(self: *const StreamDecoder) ?Source.Header {
    return self.decoder.header;
}

/// Releases working storage and drops pending table updates. Steps report `.canceled` until reset.
pub fn cancel(self: *StreamDecoder, allocator: std.mem.Allocator) void {
    self.deinit(allocator);
    self.phase = .canceled;
}

/// Releases all current backing and retires any row view. Use the step allocator.
pub fn deinit(self: *StreamDecoder, allocator: std.mem.Allocator) void {
    self.release(allocator);
    self.* = .{};
}

fn release(self: *StreamDecoder, allocator: std.mem.Allocator) void {
    if (self.rows) |rows| rows.deinit(allocator);
    self.rows = null;
    self.decoder.release(allocator);
    self.options.rgba.decode.tables = null;
}

/// Returns one event and the number of bytes consumed from this fragment. Supply bytes separate
/// from the decoder, its buffers and any shared tables. Extra bytes after the picture cause
/// `TrailingData` during decoding. Ending the input too early causes `TruncatedJpeg`. An active
/// decode repeats its first error until reset, cancellation or deinitialization.
pub fn step(self: *StreamDecoder, allocator: std.mem.Allocator, input: Input) StepError!Progress {
    switch (self.phase) {
        .idle => return error.InvalidState,
        .canceled => return .{ .consumed = 0, .event = .canceled },
        .failed => return self.failure.?,
        .complete => {
            if (input.bytes.len != 0) return error.InvalidState;
            return .{ .consumed = 0, .event = .complete };
        },
        else => {},
    }
    return self.advance(allocator, input) catch |err| {
        self.failure = err;
        self.phase = .failed;
        return err;
    };
}

fn advance(self: *StreamDecoder, allocator: std.mem.Allocator, input: Input) StepError!Progress {
    if (byte_ranges.overlaps(
        input.bytes,
        std.mem.asBytes(self),
    ) or self.overlapsBacking(input.bytes)) return error.OverlappingStorage;
    if (self.options.rgba.decode.tables) |saved| {
        if (byte_ranges.overlaps(
            input.bytes,
            std.mem.asBytes(saved),
        )) return error.OverlappingStorage;
    }
    var consumed: usize = 0;
    if (self.phase != .rows) {
        consumed = try self.decoder.consume(allocator, input.bytes);
        switch (self.decoder.phase) {
            .complete => {
                if (consumed != input.bytes.len) return error.TrailingData;
                try self.prepareRows(allocator);
                self.phase = .rows;
            },
            .records, .scanning => |phase| {
                if (input.final) return error.TruncatedJpeg;
                self.phase = if (phase == .records) .records else .scanning;
                return .{ .consumed = consumed, .event = .need_input };
            },
        }
    }
    if (consumed != input.bytes.len) return error.TrailingData;
    // The last input byte can arrive with the first output row. Remember it across the empty calls
    // that drain the remaining rows before we can commit the shared tables.
    self.saw_eof = self.saw_eof or input.final;
    if (self.rows.?.next(
        self.decoder.raster().samples,
    )) |row| return .{ .consumed = consumed, .event = .{ .row = row } };
    if (!self.saw_eof) return .{ .consumed = consumed, .event = .need_input };
    if (self.options.rgba.decode.tables) |saved| saved.* = self.decoder.tables.definitions;
    self.release(allocator);
    self.phase = .complete;
    return .{ .consumed = consumed, .event = .complete };
}

fn prepareRows(self: *StreamDecoder, allocator: std.mem.Allocator) StepError!void {
    const options = self.options.rgba;
    const layout = self.decoder.raster().layout;
    const color = if (options.color == .automatic) try self.decoder.inferredColor() else options
        .color;
    const converter = try RgbaRenderer.prepareColor(layout, color, options.upsampling);
    const region = try FrameLayout.selectImageRegion(
        @intCast(layout.width),
        @intCast(layout.height),
        options.region,
    );
    const row_bytes = RgbaRowConverter.rowBytes(self.options.format, region.width);
    if (row_bytes > options.decode.limits.maximum_row_bytes) return error.OutputBudgetExceeded;
    try self.decoder.checkScratch(RgbaRowConverter.scratchBytes(
        &converter,
        region,
        self.options.format,
    ));
    self.rows = try RgbaRowConverter.init(allocator, converter, region, self.options.format);
}

fn overlapsBacking(self: *const StreamDecoder, bytes: []const u8) bool {
    if (self.decoder.overlaps(bytes)) return true;
    const rows = self.rows orelse return false;
    if (byte_ranges.overlaps(bytes, std.mem.sliceAsBytes(rows.taps))) return true;
    return switch (rows.storage) {
        inline else => |row| byte_ranges.overlaps(bytes, std.mem.sliceAsBytes(row)),
    };
}

test "scan reconstruction resumes after a refused reset before the terminating marker" {
    const allocator = std.testing.allocator;
    var stream: StreamDecoder = .{};
    defer stream.deinit(allocator);

    const width = 128;
    const height = 264;
    const block_count = (width / 8) * (height / 8);
    const quantizer = [_]u8{ 0xff, 0xdb, 0, 67, 0 } ++ @as([64]u8, @splat(1));
    // Give zero DC difference and AC end-of-block one 16-bit code each. The resulting scan carries
    // four zero bytes per block and exceeds the entropy window before EOI arrives.
    const one_symbol = @as([15]u8, @splat(0)) ++ [_]u8{ 1, 0 };
    const huffman = [_]u8{ 0xff, 0xc4, 0, 38, 0 } ++ one_symbol ++ [_]u8{0x10} ++ one_symbol;
    const frame = [_]u8{ 0xff, 0xc0, 0, 11, 8, height >> 8, height & 255, 0, width, 1, 1, 0x11, 0 };
    const scan_header = [_]u8{ 0xff, 0xda, 0, 8, 1, 1, 0, 0, 63, 0 };
    const records = [_]u8{ 0xff, 0xd8 } ++ quantizer ++ huffman ++ frame ++ scan_header;
    try stream.reset(
        allocator,
        .{
            .rgba = .{
                .region = .{ .x = width - 1, .y = height - 1, .width = 1, .height = 1 },
                .decode = .{
                    .limits = .{
                        .maximum_unit_visits = block_count,
                        .maximum_output_bytes = 0,
                        .maximum_row_bytes = 4,
                    },
                },
            },
        },
    );
    const admitted = try stream.step(allocator, .{ .bytes = &records });
    try std.testing.expectEqual(records.len, admitted.consumed);

    var entropy: [4 * block_count]u8 = @splat(0);
    const decoded = try stream.step(allocator, .{ .bytes = &entropy });
    @memset(&entropy, 0xa5);
    try std.testing.expectEqual(entropy.len, decoded.consumed);
    try std.testing.expectEqual(.need_input, std.meta.activeTag(decoded.event));
    const remaining_units = stream.decoder.remaining_units;
    try std.testing.expect(remaining_units < block_count);

    var invalid: decode.Tables = .{};
    invalid.quantizers[0] = .{ .values = @splat(0), .wide = false };
    try std.testing.expectError(
        error.InvalidJpeg,
        stream.reset(allocator, .{ .rgba = .{ .decode = .{ .tables = &invalid } } }),
    );
    try std.testing.expectEqual(remaining_units, stream.decoder.remaining_units);

    const final = try stream.step(allocator, .{ .bytes = &.{ 0xff, 0xd9 }, .final = true });
    try std.testing.expectEqual(@as(usize, 0), stream.decoder.remaining_units);
    try std.testing.expectEqualSlices(
        [4]u8,
        &.{.{ 128, 128, 128, 255 }},
        final.event.row.pixels.rgba8,
    );
    try std.testing.expectEqual(
        .complete,
        std.meta.activeTag((try stream.step(allocator, .{})).event),
    );
}
