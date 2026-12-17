//! Stages one Radiance scanline in caller storage and emits flat words or a bounded packet span.

const std = @import("std");
const scanline_format = @import("scanline_format.zig");

const ScanlineEncoder = @This();
const testing = std.testing;

plan: Plan,
words: [][4]u8,
plane: []u8,
packets: []u8,

/// How to store pixels after quantization. Run-length encoding (RLE) stores a repeated value with a
/// count. Scanline length means width for rows and height for columns. Every mode uses the same
/// RGBE or XYZE FORMAT record.
pub const PacketMode = enum {
    /// Component RLE for scanlines 17 through 32767 samples long, flat elsewhere.
    automatic,
    /// Four interleaved bytes per pixel.
    flat,
    /// Runs of identical four-byte pixels with base-256 repeat counts.
    legacy_rle,
    /// Independent component runs for lengths 8 through 32767, including historical short rows.
    component_rle,
};

/// The selected packet mode cannot represent the scanline length, or its backing overflows usize.
pub const PlanError = error{ UnsupportedScanlineLength, SizeOverflow };

/// An exact stored word would be interpreted as a packet marker in the selected mode.
pub const StoredError = error{ReservedPacketMarker};

pub const Plan = struct {
    length: usize,
    mode: PacketMode,
    raw_bytes: usize,
    maximum_packet_bytes: usize,
    scratch_bytes: usize,

    pub fn init(length: u32, requested: PacketMode) PlanError!Plan {
        const supported = length >= 8 and length <= scanline_format.maximum_component_length;
        if (requested == .component_rle and !supported) return error.UnsupportedScanlineLength;
        const mode = if (requested == .automatic) (if (supported and length >= 17) PacketMode
            .component_rle else .flat) else requested;
        const raw = std.math.mul(usize, length, 4) catch return error.SizeOverflow;
        // A run of at least three saves enough to pay for a split literal packet. Each component
        // therefore fits in the all-literal bound even when runs split the literal spans.
        const maximum = if (mode == .component_rle) raw + 4 + 4 * ((length + 127) / 128) else raw;
        const plane: usize = if (mode == .component_rle) length else 0;
        const extra = if (mode == .flat) 0 else maximum;
        const scratch = std.math.add(usize, raw + plane, extra) catch return error.SizeOverflow;
        return .{
            .length = length,
            .mode = mode,
            .raw_bytes = raw,
            .maximum_packet_bytes = maximum,
            .scratch_bytes = scratch,
        };
    }
};

pub fn init(plan: Plan, scratch: []u8) ScanlineEncoder {
    const plane_length = if (plan.mode == .component_rle) plan.length else 0;
    const plane_end = plan.raw_bytes + plane_length;
    return .{
        .plan = plan,
        .words = std.mem.bytesAsSlice([4]u8, scratch[0..plan.raw_bytes]),
        .plane = scratch[plan.raw_bytes..plane_end],
        .packets = scratch[plane_end..plan.scratch_bytes],
    };
}

/// Admits literal words before encoding them. Quantized triples cannot produce these markers.
pub fn checkStored(self: *const ScanlineEncoder) StoredError!void {
    if (self.plan.mode == .component_rle) return;
    if (self.words.len <= scanline_format.maximum_component_length) {
        if (scanline_format.componentLength(self.words[0])) |length| {
            if (self.words.len >= 8 or self.words.len == length) return error.ReservedPacketMarker;
        }
    }
    for (self.words) |word| {
        if (scanline_format.legacyRepeat(word)) return error.ReservedPacketMarker;
    }
}

/// Encodes admitted words. The returned bytes borrow the workspace until it is reused.
pub fn encode(self: *ScanlineEncoder) []const u8 {
    return switch (self.plan.mode) {
        .flat => std.mem.sliceAsBytes(self.words),
        .legacy_rle => self.packets[0..self.encodeLegacy(true)],
        .component_rle => self.packets[0..self.encodeComponents(true)],
        .automatic => unreachable,
    };
}

/// Counts the exact packets without copying their bytes.
pub fn encodedSize(self: *ScanlineEncoder) usize {
    return switch (self.plan.mode) {
        .flat => self.plan.raw_bytes,
        .legacy_rle => self.encodeLegacy(false),
        .component_rle => self.encodeComponents(false),
        .automatic => unreachable,
    };
}

fn encodeLegacy(self: *ScanlineEncoder, comptime write: bool) usize {
    var read: usize = 0;
    var written: usize = 0;
    while (read < self.words.len) {
        const word = self.words[read];
        if (write) self.packets[written..][0..4].* = word;
        written += 4;
        read += 1;
        const repeat_start = read;
        while (read < self.words.len and @as(
            u32,
            @bitCast(self.words[read]),
        ) == @as(u32, @bitCast(word))) : (read += 1) {}
        var repeats = read - repeat_start;
        while (repeats != 0) : (repeats >>= 8) {
            if (write) self.packets[written..][0..4].* = .{ 1, 1, 1, @truncate(repeats) };
            written += 4;
        }
    }
    return written;
}

fn encodeComponents(self: *ScanlineEncoder, comptime write: bool) usize {
    const length = self.plan.length;
    if (write) self.packets[0..4].* = .{ 2, 2, @intCast(length >> 8), @truncate(length) };
    var written: usize = 4;
    inline for (0..4) |channel| {
        for (self.words, self.plane) |word, *value| value.* = word[channel];
        written += encodePlane(self.plane, if (write) self.packets[written..] else null);
    }
    return written;
}

fn encodePlane(plane: []const u8, packets: ?[]u8) usize {
    var position: usize = 0;
    var written: usize = 0;
    while (position < plane.len) {
        const literal_end = @min(position + 128, plane.len);
        const run = findRun(plane, position, @min(literal_end, plane.len -| 2));
        if (run) |start| {
            if (start == position) {
                const end = runEnd(plane, start);
                if (packets) |output| {
                    output[written..][0..2].* = .{ @intCast(128 + end - start), plane[start] };
                }
                position = end;
                written += 2;
                continue;
            }
        }
        const end = run orelse literal_end;
        const count = end - position;
        if (packets) |output| {
            output[written] = @intCast(count);
            @memcpy(output[written + 1 ..][0..count], plane[position..end]);
        }
        written += 1 + count;
        position = end;
    }
    return written;
}

const block_length = 16;
const ByteBlock = @Vector(block_length, u8);

fn findRun(plane: []const u8, start: usize, limit: usize) ?usize {
    var position = start;
    while (position + block_length <= limit) : (position += block_length) {
        const first: ByteBlock = plane[position..][0..block_length].*;
        const second: ByteBlock = plane[position + 1 ..][0..block_length].*;
        const third: ByteBlock = plane[position + 2 ..][0..block_length].*;
        const empty: @Vector(block_length, bool) = @splat(false);
        const matches = @select(bool, first == second, first == third, empty);
        if (std.simd.firstTrue(matches)) |lane| return position + lane;
    }
    while (position < limit) : (position += 1) {
        if (plane[position] == plane[position + 1] and plane[position] == plane[position + 2])
            return position;
    }
    return null;
}

fn runEnd(plane: []const u8, start: usize) usize {
    const limit = @min(start + 127, plane.len);
    const expected: ByteBlock = @splat(plane[start]);
    var position = start + 3;
    while (position + block_length <= limit) : (position += block_length) {
        const block: ByteBlock = plane[position..][0..block_length].*;
        if (std.simd.firstTrue(block != expected)) |lane| return position + lane;
    }
    while (position < limit and plane[position] == plane[start]) : (position += 1) {}
    return position;
}

test "repeat counts cross the byte carry and reset at the next literal" {
    const plan: Plan = try .init(258, .legacy_rle);
    var scratch: [258 * 8]u8 = undefined;
    var encoder: ScanlineEncoder = .init(plan, &scratch);
    @memset(encoder.words[0..257], .{ 133, 12, 3, 129 });
    encoder.words[257] = .{ 170, 11, 2, 130 };
    try encoder.checkStored();
    try testing.expectEqualSlices(
        u8,
        &.{ 133, 12, 3, 129, 1, 1, 1, 0, 1, 1, 1, 1, 170, 11, 2, 130 },
        encoder.encode(),
    );
}

test "component controls bound literal and run widths" {
    var plane: [260]u8 = undefined;
    for (plane[0..128], 0..) |*byte, index| byte.* = @intCast(index);
    @memset(plane[128..], 200);
    var packets: [300]u8 = undefined;
    try testing.expectEqual(133, encodePlane(&plane, null));
    try testing.expectEqual(133, encodePlane(&plane, &packets));
    try testing.expectEqual(128, packets[0]);
    try testing.expectEqualSlices(u8, plane[0..128], packets[1..129]);
    try testing.expectEqualSlices(u8, &.{ 255, 200, 133, 200 }, packets[129..133]);
}

test "automatic mode uses the current writer cutoff and explicit component covers short rows" {
    for ([_]u32{ 1, 7, 8, 16, 17, 32767, 32768 }) |length| {
        const plan = try Plan.init(length, .automatic);
        const expected: PacketMode = if (length >= 17 and length <= 32767)
            .component_rle
        else
            .flat;
        try testing.expectEqual(expected, plan.mode);
        if (length >= 8 and length <= 32767) {
            const explicit = try Plan.init(length, .component_rle);
            try testing.expectEqual(.component_rle, explicit.mode);
        } else {
            try testing.expectError(
                error.UnsupportedScanlineLength,
                Plan.init(length, .component_rle),
            );
        }
    }
}
