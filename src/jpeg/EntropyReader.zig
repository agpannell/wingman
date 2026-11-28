//! Reads Huffman scan bits from a borrowed JPEG span. Only unstuffed data enters the reservoir.
//! Marker bytes remain at `offset` until the scan owner accepts the interval that precedes them.

const std = @import("std");
const MarkerReader = @import("MarkerReader.zig");
const EntropyReader = @This();
const testing = std.testing;

bytes: []const u8,
offset: usize,
// Unread bits are at the high end. Consuming them clears the space for the next refill.
bits: u64 = 0,
bit_count: u6 = 0,

pub const Error = MarkerReader.MarkerCodeError;

/// A pattern of up to 32 bits, aligned at the high end of the reservoir.
pub const Prefix = struct {
    bits: u64,
    mask: u64,
    length: u6,

    pub const maximum_length = @bitSizeOf(u32);

    pub fn init(bits: u64, length: u6) Prefix {
        std.debug.assert(length > 0 and length <= maximum_length);
        const shift: u6 = @intCast(@as(u7, 64) - length);
        return .{ .bits = bits, .mask = @as(u64, std.math.maxInt(u64)) << shift, .length = length };
    }
};

/// Consumes a prefix if it matches in the reservoir or with one word of ordinary bytes. A miss
/// leaves the cursor and reservoir intact for the checked reader.
pub inline fn consumePlainPrefix(self: *EntropyReader, prefix: Prefix) bool {
    var bits = self.bits;
    var count = self.bit_count;
    if (count < prefix.length) {
        if (self.bytes.len - self.offset < 4) return false;
        const word = std.mem.readInt(u32, self.bytes[self.offset..][0..4], .big);
        bits |= (@as(u64, word) << 32) >> count;
        if (bits & prefix.mask != prefix.bits) return false;
        // Even bytes beyond the match must be ordinary because they stay in the reservoir.
        if (((word & 0x7f7f_7f7f) + 0x0101_0101) & word & 0x8080_8080 != 0) return false;
        count += 32;
        self.offset += 4;
    } else if (bits & prefix.mask != prefix.bits) return false;
    self.bits = bits << prefix.length;
    self.bit_count = count - prefix.length;
    return true;
}

/// Consumes a match for an already checked span of up to 63 bits. The span's checkpoints use the
/// same input as this reader. Any newly inspected bytes must contain ordinary entropy data. A miss
/// leaves this reader unchanged.
pub inline fn consumeMatchingPlainSpan(
    self: *EntropyReader,
    start: EntropyReader,
    end: EntropyReader,
) bool {
    std.debug.assert(start.offset <= end.offset);
    const appended = end.offset - start.offset;
    if (appended > 8) return false;
    const length = @as(usize, start.bit_count) + 8 * appended - end.bit_count;
    if (length == 0 or length >= 64) return false;

    // A stuffed zero also advances the byte offset, so check the entire appended word.
    const expected = if (appended == 0) start.bits else start.peekPlainWord() orelse return false;
    const buffered = self.bit_count >= length;
    const candidate = if (buffered) self.bits else self.peekPlainWord() orelse return false;
    const shift: u6 = @intCast(64 - length);
    if (expected >> shift != candidate >> shift) return false;

    if (buffered) {
        self.bits <<= @as(u6, @intCast(length));
        self.bit_count -= @intCast(length);
    } else {
        // Retain the unused bits in the last byte that the match consumed.
        const consumed_bytes = (length - self.bit_count + 7) / 8;
        const remaining = @as(usize, self.bit_count) + 8 * consumed_bytes - length;
        const last: u64 = self.bytes[self.offset + consumed_bytes - 1];
        self.bits = (last << 56) << @as(u6, @intCast(8 - remaining));
        self.bit_count = @intCast(remaining);
        self.offset += consumed_bytes;
    }
    return true;
}

inline fn peekPlainWord(self: EntropyReader) ?u64 {
    if (self.bytes.len - self.offset < 8) return null;
    const word = std.mem.readInt(u64, self.bytes[self.offset..][0..8], .big);
    // A byte can carry into its high bit in this sum only when its low seven bits are all ones.
    const high_bits = 0x8080_8080_8080_8080;
    if (((word & ~@as(
        u64,
        high_bits,
    )) + 0x0101_0101_0101_0101) & word & high_bits != 0) return null;
    return self.bits | (word >> self.bit_count);
}

/// Prefetches enough bits for a short-code lookup. False means a nearby marker prevented the full
/// lookahead. The remaining bits are still available to a shorter code.
pub inline fn ensure(self: *EntropyReader, count: u5) Error!bool {
    return self.bufferOrdinaryBytes(count) or try self.refillBytewise(count);
}

/// Buffers whole bytes up to the first stuffed byte or marker. On a miss, the caller can continue
/// with the bytewise refill from the updated position.
pub inline fn bufferOrdinaryBytes(self: *EntropyReader, count: u5) bool {
    if (self.bit_count >= count) return true;
    // Append up to six ordinary bytes when there is room. The byte refill handles stuffing, markers
    // and the final short span.
    if (self.bytes.len - self.offset >= 8 and self.bit_count <= 15) {
        const input = std.mem.readInt(u64, self.bytes[self.offset..][0..8], .little);
        const word = @byteSwap(input);
        const byte_ones = 0x0101_0101_0101_0101;
        const high_bits = 0x0000_8080_8080_8080;
        // The first input byte occupies the low end of the word. A carry from FF can flag later
        // bytes, so only the first match identifies an escape.
        const escaped = ~(input +% byte_ones) & input & high_bits;
        if (escaped == 0) {
            self.bits |= (word & 0xffff_ffff_ffff_0000) >> self.bit_count;
            self.bit_count += 48;
            self.offset += 6;
            return true;
        }
        // Keep the ordinary prefix before the first stuffed byte or marker.
        const prefix_bytes = @ctz(escaped) / 8;
        if (prefix_bytes != 0) {
            const prefix_bits = prefix_bytes * 8;
            const mask = @as(u64, std.math.maxInt(u64)) << @as(u6, @intCast(64 - prefix_bits));
            self.bits |= (word & mask) >> self.bit_count;
            self.bit_count += @intCast(prefix_bits);
            self.offset += prefix_bytes;
            if (self.bit_count >= count) return true;
        }
    }
    return false;
}

// Handle stuffed bytes and short input spans with the reservoir local to the caller.
inline fn refillBytewise(self: *EntropyReader, count: u5) Error!bool {
    while (self.bit_count < count) {
        const remaining = self.bytes[self.offset..];
        if (remaining.len == 0) return error.TruncatedJpeg;
        const byte = remaining[0];
        if (byte == 0xff) {
            if (remaining.len < 2) return error.TruncatedJpeg;
            if (remaining[1] != 0) return false;
            self.offset += 1;
        }
        self.bits |= @as(u64, byte) << @intCast(56 - self.bit_count);
        self.bit_count += 8;
        self.offset += 1;
    }
    return true;
}

pub inline fn consume(self: *EntropyReader, count: u5) void {
    self.bits <<= count;
    self.bit_count -= count;
}

pub inline fn read(self: *EntropyReader, count: u5) Error!u32 {
    if (count == 0) return 0;
    if (!try self.ensure(count)) return error.InvalidJpeg;
    const value: u32 = @intCast(self.bits >> @intCast(@as(u7, 64) - count));
    self.consume(count);
    return value;
}

pub inline fn magnitude(self: *EntropyReader, count: u5) Error!i32 {
    if (count == 0) return 0;
    return signedMagnitude(try self.read(count), count);
}

/// JPEG represents a negative amplitude by complementing the bits of its positive magnitude.
pub fn signedMagnitude(value: u32, count: u5) i32 {
    const threshold = @as(u32, 1) << (count - 1);
    const bias = (threshold << 1) - 1;
    return @as(i32, @intCast(value)) - if (value < threshold) @as(i32, @intCast(bias)) else 0;
}

/// Checks the final entropy byte and reports the next marker without consuming it.
pub fn boundary(self: *EntropyReader) Error!MarkerReader.MarkerCode {
    if (!self.paddingValid()) return error.InvalidJpeg;
    const prefix = try MarkerReader.readMarkerCode(self.bytes, self.offset);
    if (prefix.marker == 0) return error.InvalidJpeg;
    return prefix;
}

/// Returns the end of a scan after checking fill bits and excluding in-scan markers.
pub fn scanEnd(self: *EntropyReader) Error!usize {
    const marker: MarkerReader.Marker = @fromBackingInt((try self.boundary()).marker);
    if (marker.isRestart() or marker == .temporary) return error.InvalidJpeg;
    return self.offset;
}

/// Tests the at-most-seven one-fill bits at a marker boundary.
pub fn paddingValid(self: EntropyReader) bool {
    return self.bit_count <= 7 and @clz(~self.bits) >= self.bit_count;
}

/// Checks both padding and the exact RST number, then begins an empty interval.
pub fn restart(self: *EntropyReader, index: u3) Error!void {
    const prefix = try self.boundary();
    if (prefix.marker != 0xd0 + @as(u8, index)) return error.InvalidJpeg;
    self.offset = prefix.end;
    self.bits = 0;
    self.bit_count = 0;
}

test "entropy lookahead preserves stuffed bytes and restart boundaries" {
    const bytes = [_]u8{ 0x12, 0x34, 0x56, 0x78, 0xbc, 0xde, 0xff, 0, 0xaf, 0xff, 0xff, 0xd1 };
    var reader: EntropyReader = .{ .bytes = &bytes, .offset = 0 };
    try testing.expectEqual(0x1234, try reader.read(16));
    try testing.expectEqual(0x5678, try reader.read(16));
    try testing.expectEqual(0xbcde, try reader.read(16));
    try testing.expectEqual(0xffa, try reader.read(12));
    try testing.expect(!try reader.ensure(10));
    try testing.expectError(error.InvalidJpeg, reader.restart(0));
    try reader.restart(1);
    try testing.expectEqual(bytes.len, reader.offset);

    const invalid = [_]u8{ 0xa0, 0xff, 0xd9 };
    reader = .{ .bytes = &invalid, .offset = 0 };
    _ = try reader.read(4);
    try testing.expectError(error.InvalidJpeg, reader.boundary());
}

test "lookahead retains ordinary bytes before a stuffed byte" {
    var reader: EntropyReader = .{
        .bytes = &.{ 0x12, 0x34, 0x56, 0xff, 0, 0x78, 0xab, 0xff, 0xd9 },
        .offset = 0,
    };
    try testing.expect(try reader.ensure(12));
    try testing.expectEqual(3, reader.offset);
    try testing.expectEqual(0x123456, try reader.read(24));
    try testing.expectEqual(0xff78ab, try reader.read(24));
    try testing.expectEqual(7, try reader.scanEnd());
}

test "bytewise refill continues after a partial ordinary prefix" {
    const bytes = [_]u8{ 0xfe, 0xff, 0x00, 0x12, 0x34, 0x56, 0xff, 0xd0 };
    var reader: EntropyReader = .{ .bytes = &bytes, .offset = 0 };
    try testing.expect(!reader.bufferOrdinaryBytes(16));
    try testing.expectEqual(1, reader.offset);
    try testing.expectEqual(8, reader.bit_count);
    try testing.expect(try reader.refillBytewise(16));
    try testing.expectEqual(0xfeff, try reader.read(16));
    try testing.expectEqual(0x123456, try reader.read(24));
    try testing.expect(!try reader.ensure(6));
    try reader.restart(0);
    try testing.expectEqual(bytes.len, reader.offset);
}

test "prefix lookahead commits only a complete ordinary match" {
    const prefix: Prefix = .init(0x1234_5678_0000_0000, 32);
    var reader: EntropyReader = .{
        .bytes = &.{},
        .offset = 0,
        .bits = prefix.bits,
        .bit_count = 32,
    };
    try testing.expect(reader.consumePlainPrefix(prefix));
    try testing.expectEqual(0, reader.bit_count);

    reader = .{
        .bytes = &.{ 0x34, 0x56, 0x78, 0x9f, 0xff, 0xd0 },
        .offset = 0,
        .bits = 0x1200_0000_0000_0000,
        .bit_count = 8,
    };
    try testing.expect(reader.consumePlainPrefix(prefix));
    try testing.expectEqual(4, reader.offset);
    try testing.expectEqual(9, try reader.read(4));
    try reader.restart(0);

    const misses: []const []const u8 = &.{
        &.{ 0x34, 0x56, 0x78 },
        &.{ 0x34, 0x56, 0x79, 0x9f },
        &.{ 0x34, 0x56, 0x78, 0xff, 0x00 },
        &.{ 0x34, 0x56, 0x78, 0xff, 0xd0 },
    };
    for (misses) |bytes| {
        reader = .{ .bytes = bytes, .offset = 0, .bits = 0x1200_0000_0000_0000, .bit_count = 8 };
        const before = reader;
        try testing.expect(!reader.consumePlainPrefix(prefix));
        try testing.expectEqualDeep(before, reader);
    }
}

test "matching an accepted span preserves the following bits and rejects stuffed bytes" {
    const wire = [_]u8{
        0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0x10,
        0x12, 0x34, 0x53, 0x84, 0x22, 0x44, 0x66, 0x88,
        0xff, 0x00, 0x56, 0x84, 0x22, 0x44, 0x66, 0x88,
    };
    const start: EntropyReader = .{ .bytes = &wire, .offset = 0 };
    var end = start;
    _ = try end.read(21);
    var candidate: EntropyReader = .{ .bytes = &wire, .offset = 8 };
    try testing.expect(candidate.consumeMatchingPlainSpan(start, end));
    try testing.expectEqual(0x384, try candidate.read(11));

    const stuffed: EntropyReader = .{ .bytes = &wire, .offset = 16 };
    candidate = stuffed;
    try testing.expect(!candidate.consumeMatchingPlainSpan(start, end));
    try testing.expectEqualDeep(stuffed, candidate);
    end = stuffed;
    _ = try end.read(12);
    try testing.expect(!candidate.consumeMatchingPlainSpan(stuffed, end));
    try testing.expectEqualDeep(stuffed, candidate);
}
