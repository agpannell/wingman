//! Stages coefficients from a sequential scan so the decoder can validate the whole picture before
//! touching caller pixels. A DC-only block usually fits in one 16-bit word. Longer records carry
//! the exclusive zigzag bound, the DC value and natural indices with signed ten-bit AC amplitudes.
//! A separate word holds a wider amplitude. A span record stores one DC value per component for
//! consecutive 4:2:0 minimum coded units.

const std = @import("std");
const dct = @import("dct.zig");
const FrameLayout = @import("FrameLayout.zig");
const SequentialBlocks = @This();

first: ?*Segment = null,
last: ?*Segment = null,
remaining_bytes: ?usize = null,
has_dc_spans: bool = false,

const long_header_words = 2;
const long_header_bit: u16 = 1;
const dc_span_words = 4;
const maximum_block_words = long_header_words + 2 * 63;
const segment_words = 16 * 1024;
const Segment = struct {
    next: ?*Segment = null,
    used: usize = 0,
    words: [segment_words]u16 = undefined,
};

/// Uses a byte ceiling for optional staging. Null selects required staging.
pub fn init(byte_limit: ?usize) SequentialBlocks {
    return .{ .remaining_bytes = byte_limit };
}

/// Space left within an optional staging budget.
pub fn remainingBytes(self: *const SequentialBlocks) usize {
    return self.remaining_bytes orelse 0;
}

/// The occupied bytes and allocation limit for a run with optional staging.
pub const RecordBudget = struct {
    /// Bytes occupied by coefficient and span records.
    stored_bytes: usize,
    /// Original byte limit for segment allocations.
    allocation_limit: usize,
};

/// Describes optional staging after accounting for the segments already allocated.
pub fn recordBudget(self: *const SequentialBlocks) ?RecordBudget {
    var byte_limit = self.remaining_bytes orelse return null;
    var words: usize = 0;
    var current = self.first;
    while (current) |segment| : (current = segment.next) {
        byte_limit += @sizeOf(Segment);
        words += segment.used;
    }
    return .{ .stored_bytes = words * @sizeOf(u16), .allocation_limit = byte_limit };
}

pub fn fitsSegment(bytes: usize) bool {
    return segmentCapacity(bytes) != 0;
}

/// Counts the whole coefficient segments an allowance can hold.
pub fn segmentCapacity(bytes: usize) usize {
    return bytes / @sizeOf(Segment);
}

/// Bounds simultaneously live segment allocations using only the admitted frame and wire length.
/// Callers use this before starting a scan, so a valid dense scan cannot exhaust the chosen route.
pub fn scratchBound(layout: FrameLayout, encoded_bytes: usize) ?usize {
    const block_count = if (layout.count == 1) single: {
        const plane = layout.components[0];
        break :single std.math.mul(
            usize,
            plane.blockColumns(),
            plane.blockRows(),
        ) catch return null;
    } else interleaved: {
        var padded = layout;
        padded.planBlocks() catch return null;
        break :interleaved padded.coefficient_blocks;
    };
    // A short AC record consumes at least one Huffman bit and one amplitude bit. A two-word record
    // consumes at least ten amplitude bits. Each word therefore accounts for at least two wire
    // bits, excluding the block headers. Assume each block uses the longer header. Stuffing,
    // markers and padding only increase the bound.
    const ac_words = std.math.mul(usize, encoded_bytes, 4) catch return null;
    const headers = std.math.mul(usize, block_count, long_header_words) catch return null;
    const words = std.math.add(usize, headers, ac_words) catch return null;
    // A block never straddles segments. Every segment except the last uses at least this many
    // words.
    const minimum_used = segment_words - maximum_block_words + 1;
    const segments = std.math.divCeil(usize, words, minimum_used) catch unreachable;
    return std.math.mul(usize, segments, @sizeOf(Segment)) catch null;
}

pub fn deinit(self: *SequentialBlocks, allocator: std.mem.Allocator) void {
    var segment = self.first;
    while (segment) |current| {
        segment = current.next;
        allocator.destroy(current);
    }
    self.* = .{};
}

pub const BlockWriter = struct {
    words: *[maximum_block_words]u16,
    used: usize = long_header_words,
    dc: i16 = undefined,

    pub inline fn setDc(self: *BlockWriter, value: i16) void {
        self.dc = value;
    }

    pub inline fn addShortAc(self: *BlockWriter, position: usize, value: i16) void {
        const amplitude: i10 = @intCast(value);
        self.words[self.used] = acIndex(position) | @as(u10, @bitCast(amplitude));
        self.used += 1;
    }

    /// Appends the one or two amplitudes decoded by a short AC lookup.
    pub inline fn addAcPrefix(
        self: *BlockWriter,
        first: usize,
        first_amplitude: u10,
        last: usize,
        second_amplitude: i8,
    ) void {
        // Even one remaining AC reserves two words for a possible wide amplitude. A prefix with one
        // value can use the second word temporarily.
        self.words[self.used..][0..2].* = .{
            acIndex(first) | first_amplitude,
            acIndex(last) | @as(u10, @bitCast(@as(i10, second_amplitude))),
        };
        self.used += 1 + @as(usize, @intFromBool(second_amplitude != 0));
    }

    pub inline fn addAc(self: *BlockWriter, position: usize, value: i16) void {
        if (value >= -512 and value <= 511) {
            self.addShortAc(position, value);
        } else {
            self.words[self.used] = acIndex(position);
            self.words[self.used + 1] = @bitCast(value);
            self.used += 2;
        }
    }

    inline fn acIndex(position: usize) u16 {
        return @as(u16, dct.zigzag[position]) << 10;
    }
};

pub const WriteError = std.mem.Allocator.Error || error{StagingFull};

pub fn hasSegmentBudget(self: *const SequentialBlocks) bool {
    return if (self.remaining_bytes) |bytes| fitsSegment(bytes) else true;
}

/// Checks whether a run of DC-only blocks fits without rolling over to another segment.
pub inline fn canAppendDcBlocks(self: *const SequentialBlocks, count: usize) bool {
    std.debug.assert(count > 0);
    const segment = self.last orelse return false;
    // Reserve each DC at its widest and leave the final block its ordinary writer capacity.
    const required = maximum_block_words + (count - 1) * long_header_words;
    return segment.words.len - segment.used >= required;
}

/// Appends a DC-only block after checking the run fits in the current segment.
pub inline fn appendDcBlock(self: *SequentialBlocks, dc: i16) void {
    const segment = self.last.?;
    self.finishBlock(
        .{ .words = segment.words[segment.used..][0..maximum_block_words], .dc = dc },
        1,
    );
}

/// Complete 4:2:0 MCUs with one DC predictor for each component throughout the span.
pub const DcSpan = struct {
    /// Number of consecutive MCUs in the band.
    columns: u8,
    /// DC predictors in scan order, with the four-block component first.
    values: [3]i16,
};

/// Coalesces adjacent repeated DC MCUs within one staged band.
pub const DcSpanWriter = struct {
    header: ?*u16 = null,
    next_column: usize = 0,

    /// Appends a matched zero-difference, empty-AC MCU after checking segment space.
    pub inline fn append(
        self: *DcSpanWriter,
        blocks: *SequentialBlocks,
        column: usize,
        values: [3]i16,
    ) void {
        if (self.header) |header| {
            if (column == self.next_column) {
                header.* += 2;
                const full_header = (@as(u16, std.math.maxInt(u8)) << 1) | long_header_bit;
                if (header.* == full_header) self.header = null;
                self.next_column = column + 1;
                return;
            }
        }
        self.header = blocks.beginDcSpan(values);
        self.next_column = column + 1;
    }
};

inline fn beginDcSpan(self: *SequentialBlocks, values: [3]i16) *u16 {
    const segment = self.last.?;
    // A long header with a zero zigzag bound carries the MCU count in the word-count field.
    const header = (1 << 1) | long_header_bit;
    segment.words[segment.used..][0..dc_span_words].* = .{
        header,
        @bitCast(values[0]),
        @bitCast(values[1]),
        @bitCast(values[2]),
    };
    const position = &segment.words[segment.used];
    segment.used += dc_span_words;
    self.has_dc_spans = true;
    return position;
}

pub inline fn beginBlock(
    self: *SequentialBlocks,
    allocator: std.mem.Allocator,
) WriteError!BlockWriter {
    const segment = self.last orelse try self.addSegment(allocator);
    const available = segment.words[segment.used..];
    if (available.len >= maximum_block_words) return .{
        .words = available[0..maximum_block_words],
    };
    const next = try self.addSegment(allocator);
    return .{ .words = next.words[0..maximum_block_words] };
}

noinline fn addSegment(self: *SequentialBlocks, allocator: std.mem.Allocator) WriteError!*Segment {
    if (!self.hasSegmentBudget()) return error.StagingFull;
    const segment = allocator.create(Segment) catch |err| {
        // Optional staging can continue through replay when the allocator runs out first.
        if (self.remaining_bytes != null) return error.StagingFull;
        return err;
    };
    if (self.remaining_bytes) |*bytes| bytes.* -= @sizeOf(Segment);
    segment.next = null;
    segment.used = 0;
    if (self.last) |last| last.next = segment else self.first = segment;
    self.last = segment;
    return segment;
}

pub inline fn finishBlock(self: *SequentialBlocks, writer: BlockWriter, zigzag_end: u7) void {
    const dc: u16 = @bitCast(writer.dc);
    const compact = zigzag_end == 1 and writer.dc >= std.math.minInt(
        i15,
    ) and writer.dc <= std.math.maxInt(i15);
    const word_count: u8 = @intCast(writer.used);
    const header = (@as(u16, zigzag_end) << 9) | (@as(u16, word_count) << 1) | long_header_bit;
    // A compact record consumes only the first word. The next record can reuse the second.
    writer.words[0..long_header_words].* = .{ if (compact) dc << 1 else header, dc };
    self.last.?.used += if (compact) 1 else writer.used;
}

pub const Reader = struct {
    segment: ?*const Segment,
    cursor: usize = 0,

    /// Consumes a span at an MCU boundary. An ordinary block leaves the cursor unchanged.
    pub inline fn takeDcSpan(self: *Reader) ?DcSpan {
        const segment = self.segment.?;
        const start = self.cursor;
        const header = segment.words[start];
        if (header & long_header_bit == 0 or header >> 9 != 0) return null;
        const values = segment.words[start + 1 ..][0..3].*;
        self.advance(segment, dc_span_words);
        return .{ .columns = @truncate(header >> 1), .values = @bitCast(values) };
    }

    pub inline fn readBlock(self: *Reader, coefficients: *dct.Block) u7 {
        const segment = self.segment.?;
        const start = self.cursor;
        const header = segment.words[start];
        if (header & long_header_bit == 0) {
            coefficients[0] = @as(i16, @bitCast(header)) >> 1;
            self.advance(segment, 1);
            return 1;
        }
        const word_count: u8 = @truncate(header >> 1);
        const zigzag_end: u7 = @intCast(header >> 9);
        std.debug.assert(zigzag_end != 0);
        self.advance(segment, word_count);
        coefficients[0] = @bitCast(segment.words[start + 1]);
        if (zigzag_end == 1) return 1;
        @memset(coefficients[1..], 0);
        var next = start + long_header_words;
        while (next < start + word_count) {
            const word = segment.words[next];
            next += 1;
            const short_value: i10 = @bitCast(@as(u10, @truncate(word)));
            const value: i16 = if (short_value != 0) short_value else wide: {
                defer next += 1;
                break :wide @bitCast(segment.words[next]);
            };
            coefficients[word >> 10] = value;
        }
        return zigzag_end;
    }

    inline fn advance(self: *Reader, segment: *const Segment, length: usize) void {
        self.cursor += length;
        if (self.cursor == segment.used) {
            self.segment = segment.next;
            self.cursor = 0;
        }
    }
};

pub fn reader(self: *const SequentialBlocks) Reader {
    return .{ .segment = self.first };
}

test "DC-only records preserve the full signed range" {
    const allocator = std.testing.allocator;
    const values = [_]i16{ -32768, -16385, -16384, -1, 0, 16383, 16384, 32767 };
    var blocks: SequentialBlocks = .{};
    defer blocks.deinit(allocator);
    try std.testing.expect(!blocks.canAppendDcBlocks(values.len));
    var first = try blocks.beginBlock(allocator);
    first.setDc(values[0]);
    blocks.finishBlock(first, 1);
    try std.testing.expect(blocks.canAppendDcBlocks(values.len - 1));
    for (values[1..]) |value|
        blocks.appendDcBlock(value);
    try std.testing.expectEqual(12, blocks.last.?.used);

    var input = blocks.reader();
    for (values) |value| {
        var decoded: dct.Block = undefined;
        try std.testing.expectEqual(1, input.readBlock(&decoded));
        try std.testing.expectEqual(value, decoded[0]);
    }
    try std.testing.expectEqual(null, input.segment);

    blocks.last.?.used = segment_words - maximum_block_words - long_header_words;
    try std.testing.expect(!blocks.canAppendDcBlocks(3));
    try std.testing.expect(blocks.canAppendDcBlocks(2));
    blocks.appendDcBlock(32767);
    try std.testing.expect(blocks.canAppendDcBlocks(1));
    blocks.appendDcBlock(-32768);
    try std.testing.expect(!blocks.canAppendDcBlocks(1));
}

test "staged blocks preserve wide amplitudes and cross segment boundaries" {
    const allocator = std.testing.allocator;
    var blocks: SequentialBlocks = .{};
    defer blocks.deinit(allocator);
    const block_count = segment_words / 4 + 1;
    for (0..block_count) |i| {
        var block = try blocks.beginBlock(allocator);
        block.setDc(@intCast(i));
        block.addShortAc(2, -511);
        block.addAc(5, 1023);
        blocks.finishBlock(block, 17);
    }

    var input = blocks.reader();
    for (0..block_count) |i| {
        var decoded: dct.Block = undefined;
        try std.testing.expectEqual(17, input.readBlock(&decoded));
        var expected: dct.Block = @splat(0);
        expected[0] = @intCast(i);
        expected[dct.zigzag[2]] = -511;
        expected[dct.zigzag[5]] = 1023;
        try std.testing.expectEqual(expected, decoded);
    }
    try std.testing.expectEqual(null, input.segment);
}

test "DC spans preserve signed predictors, gaps, and the maximum span length" {
    const allocator = std.testing.allocator;
    var blocks: SequentialBlocks = .{};
    defer blocks.deinit(allocator);

    var block = try blocks.beginBlock(allocator);
    block.setDc(-39);
    blocks.finishBlock(block, 1);

    const first = [3]i16{ -32768, 172, 32767 };
    const second = [3]i16{ 18, -203, -1 };
    var spans: DcSpanWriter = .{};
    for (0..256) |column| {
        try std.testing.expect(blocks.canAppendDcBlocks(6));
        spans.append(&blocks, column, first);
    }
    for (0..6) |_|
        blocks.appendDcBlock(41);
    spans.append(&blocks, 257, second);
    spans.append(&blocks, 258, second);

    var input = blocks.reader();
    try std.testing.expectEqual(null, input.takeDcSpan());
    var coefficients: dct.Block = undefined;
    try std.testing.expectEqual(1, input.readBlock(&coefficients));
    try std.testing.expectEqual(-39, coefficients[0]);
    try std.testing.expectEqual(DcSpan{ .columns = 255, .values = first }, input.takeDcSpan().?);
    try std.testing.expectEqual(DcSpan{ .columns = 1, .values = first }, input.takeDcSpan().?);
    try std.testing.expectEqual(null, input.takeDcSpan());
    for (0..6) |_| {
        try std.testing.expectEqual(1, input.readBlock(&coefficients));
        try std.testing.expectEqual(41, coefficients[0]);
    }
    try std.testing.expectEqual(DcSpan{ .columns = 2, .values = second }, input.takeDcSpan().?);
    try std.testing.expectEqual(null, input.segment);
}
