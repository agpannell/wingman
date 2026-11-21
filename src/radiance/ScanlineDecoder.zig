//! Reconstructs a single Radiance scanline into interleaved four-byte samples. The first word
//! distinguishes component packets from flat words and legacy repeats. Packet state retains copied
//! fields across input fragments and stops at the exact scanline boundary.

const std = @import("std");
const scanline_format = @import("scanline_format.zig");
const ScanlineDecoder = @This();
const testing = std.testing;

pixels: [][4]u8,
phase: enum { first_word, legacy_word, control, repeat_value, literals, complete } = .first_word,
word: [4]u8 = undefined,
word_used: usize = 0,
pixel: usize = 0,
channel: usize = 0,
pending: usize = 0,
repeat_shift: u8 = 0,

/// Invalid scanline tag, repeat history or packet extent.
pub const Error = error{InvalidPacket};

/// The caller provides a live, nonempty scanline in disjoint storage.
pub fn init(pixels: [][4]u8) ScanlineDecoder {
    std.debug.assert(pixels.len != 0);
    return .{ .pixels = pixels };
}

/// Whether all four bytes of every pixel in this scanline have been reconstructed.
pub fn complete(self: ScanlineDecoder) bool {
    return self.phase == .complete;
}

/// Consumes a bounded fragment and returns its exact used prefix. When complete, leaves every
/// suffix byte untouched. An error can modify scratch and ends this decoder's use.
pub fn push(self: *ScanlineDecoder, input: []const u8) Error!usize {
    var used: usize = 0;
    while (used < input.len and !self.complete()) {
        switch (self.phase) {
            .first_word, .legacy_word => {
                const word = self.takeWord(input, &used) orelse break;
                if (self.phase == .first_word and try self.isComponentTag(word)) {
                    self.phase = .control;
                    continue;
                }
                try self.appendLegacy(word);
            },
            .control => {
                const code = input[used];
                used += 1;
                // An empty literal advances the input only.
                if (code == 0) continue;
                self.pending = if (code > 128) code - 128 else code;
                if (self.pending > self.pixels.len - self.pixel) return error.InvalidPacket;
                self.phase = if (code > 128) .repeat_value else .literals;
            },
            .repeat_value => {
                const value = input[used];
                used += 1;
                for (self.pixels[self.pixel..][0..self.pending]) |*pixel| {
                    pixel[self.channel] = value;
                }
                self.pixel += self.pending;
                self.pending = 0;
                self.finishComponentPacket();
            },
            .literals => {
                const count = @min(self.pending, input.len - used);
                const pixels = self.pixels[self.pixel..][0..count];
                for (pixels, input[used..][0..count]) |*pixel, value| {
                    pixel[self.channel] = value;
                }
                used += count;
                self.pixel += count;
                self.pending -= count;
                if (self.pending == 0) self.finishComponentPacket();
            },
            .complete => unreachable,
        }
    }
    return used;
}

fn takeWord(self: *ScanlineDecoder, input: []const u8, used: *usize) ?[4]u8 {
    const rest = input[used.*..];
    if (self.word_used == 0 and rest.len >= 4) {
        used.* += 4;
        return rest[0..4].*;
    }
    const count = @min(rest.len, 4 - self.word_used);
    @memcpy(self.word[self.word_used..][0..count], rest[0..count]);
    used.* += count;
    self.word_used += count;
    if (self.word_used != 4) return null;
    self.word_used = 0;
    return self.word;
}

fn isComponentTag(self: ScanlineDecoder, word: [4]u8) Error!bool {
    const length = self.pixels.len;
    if (length > scanline_format.maximum_component_length) return false;
    const declared = scanline_format.componentLength(word) orelse return false;
    if (declared == length) return true;
    // Historical short rows can begin with literal bytes that look like another row's tag.
    if (length < 8) return false;
    return error.InvalidPacket;
}

fn appendLegacy(self: *ScanlineDecoder, word: [4]u8) Error!void {
    if (scanline_format.legacyRepeat(word)) {
        // Successive repeats contribute base-256 digits to the same preceding sample. Four digits
        // cover the full u32 scanline range.
        if (self.pixel == 0 or self.repeat_shift >= 32) return error.InvalidPacket;
        const repeat = @as(u64, word[3]) << @intCast(self.repeat_shift);
        if (repeat > self.pixels.len - self.pixel) return error.InvalidPacket;
        const count: usize = @intCast(repeat);
        const previous = self.pixels[self.pixel - 1];
        @memset(self.pixels[self.pixel..][0..count], previous);
        self.pixel += count;
        self.repeat_shift += 8;
    } else {
        self.pixels[self.pixel] = word;
        self.pixel += 1;
        self.repeat_shift = 0;
    }
    self.phase = if (self.pixel == self.pixels.len) .complete else .legacy_word;
}

fn finishComponentPacket(self: *ScanlineDecoder) void {
    if (self.pixel == self.pixels.len) {
        self.channel += 1;
        self.pixel = 0;
    }
    self.phase = if (self.channel == 4) .complete else .control;
}

test "empty packets and a maximum literal preserve every word through fragment boundaries" {
    const word: [4]u8 = .{ 144, 85, 19, 132 };
    const empty_packets = [_]u8{ 2, 2, 0, 8, 0, 136, 144, 136, 85, 0, 0, 136, 19, 136, 132 };
    const repeated: [8][4]u8 = @splat(word);
    try expectFragments(&empty_packets, &repeated);

    var wire: [4 + 4 * 129]u8 = undefined;
    wire[0..4].* = .{ 2, 2, 0, 128 };
    var expected: [128][4]u8 = undefined;
    for (&expected, 0..) |*pixel, index| {
        const offset: u8 = @intCast(index);
        pixel.* = .{ 128 + offset, offset, 16 + offset, 132 };
    }
    for (0..4) |channel| {
        const start = 4 + 129 * channel;
        wire[start] = 128;
        for (expected, wire[start + 1 ..][0..128]) |pixel, *byte| byte.* = pixel[channel];
    }
    try expectFragments(&wire, &expected);
}

test "legacy counts carry between words and reset after a literal" {
    const word: [4]u8 = .{ 144, 85, 19, 132 };
    const other: [4]u8 = .{ 230, 12, 50, 128 };
    const wire = word ++ [_]u8{ 1, 1, 1, 0, 1, 1, 1, 1 } ++ other ++ [_]u8{ 1, 1, 1, 1 };
    const repeated: [257][4]u8 = @splat(word);
    const expected = repeated ++ [_][4]u8{ other, other };
    try expectFragments(&wire, &expected);
}

test "component tag admission covers short and maximum scanline lengths" {
    const word: [4]u8 = .{ 144, 85, 19, 132 };
    const backing = try testing.allocator.alloc([4]u8, 32768);
    defer testing.allocator.free(backing);
    for ([_]u16{ 1, 7, 8, 16, 17, 32767 }) |width| {
        var wire: [4096]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&wire);
        try writer.writeAll(&.{ 2, 2, @intCast(width >> 8), @truncate(width) });
        for (word) |component| {
            var left: u16 = width;
            while (left != 0) {
                const count: u8 = @intCast(@min(left, 127));
                try writer.writeAll(&.{ 128 + count, component });
                left -= count;
            }
        }
        const encoded = writer.buffered();
        var decoder: ScanlineDecoder = .init(backing[0..width]);
        try testing.expectEqual(encoded.len, try decoder.push(encoded));
        try testing.expect(decoder.complete());
        for (backing[0..width]) |pixel|
            try testing.expectEqual(word, pixel);
    }

    // Above the largest component row, old-style counts can still describe a complete scanline.
    const wide = word ++ [_]u8{ 1, 1, 1, 255, 1, 1, 1, 127 };
    var decoder: ScanlineDecoder = .init(backing);
    try testing.expectEqual(wide.len, try decoder.push(&wide));
    try testing.expect(decoder.complete());
    for (backing) |pixel|
        try testing.expectEqual(word, pixel);

    // A marker for another length is an ordinary first word in a historical short row.
    const literal: [4]u8 = .{ 2, 2, 0, 7 };
    try expectFragments(&literal, &.{literal});
}

test "bad packet widths, overrun and missing repeat history fail before a complete row" {
    const word: [4]u8 = .{ 144, 85, 19, 132 };
    const zero_counts: [5][4]u8 = @splat(.{ 1, 1, 1, 0 });
    const too_many_digits = word ++ @as([20]u8, @bitCast(zero_counts));
    var pixels: [8][4]u8 = undefined;
    for ([_][]const u8{
        &.{ 2, 2, 0, 9 },
        &.{ 2, 2, 0, 8, 9 },
        &.{ 2, 2, 0, 8, 137 },
        &.{ 1, 1, 1, 1 },
        &(word ++ [_]u8{ 1, 1, 1, 8 }),
        &too_many_digits,
    }) |wire| {
        var decoder: ScanlineDecoder = .init(&pixels);
        try testing.expectError(error.InvalidPacket, decoder.push(wire));
        try testing.expect(!decoder.complete());
    }
}

fn expectFragments(wire: []const u8, expected: []const [4]u8) !void {
    const scratch = try testing.allocator.alloc([4]u8, expected.len);
    defer testing.allocator.free(scratch);
    for (0..wire.len + 1) |split| {
        var decoder: ScanlineDecoder = .init(scratch);
        try testing.expectEqual(split, try decoder.push(wire[0..split]));
        try testing.expectEqual(split == wire.len, decoder.complete());
        try testing.expectEqual(wire.len - split, try decoder.push(wire[split..]));
        try testing.expect(decoder.complete());
        try testing.expectEqualSlices([4]u8, expected, scratch);
        try testing.expectEqual(0, try decoder.push(&.{0xff}));
    }
    var decoder: ScanlineDecoder = .init(scratch);
    for (wire) |byte| {
        var fragment: [1]u8 = .{byte};
        try testing.expectEqual(1, try decoder.push(&fragment));
        fragment[0] = 0;
    }
    try testing.expect(decoder.complete());
    try testing.expectEqualSlices([4]u8, expected, scratch);
}
