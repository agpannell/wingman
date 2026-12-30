//! Scalar endpoint and selector blocks for BC3 alpha, BC4 red and the two components in BC5.
//! Endpoint order selects six interpolants, or four interpolants followed by the range extrema.

const std = @import("std");
const builtin = @import("builtin");

const ScalarBlock = @This();

// BMI2 can select a byte directly from a register. Indexed loads are cheaper on baseline x86-64.
const packed_lookup = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(
    builtin.cpu.features,
    .bmi2,
);

// Eight sample bytes in selector order, starting at the low byte when packed.
palette: if (packed_lookup) u64 else [8]u8,
selectors: u64,

/// Read the endpoints and selectors of one unsigned (`u8`) or signed (`i8`) component.
pub fn init(comptime Sample: type, encoded: *const [8]u8) ScalarBlock {
    const first: Sample = @bitCast(encoded[0]);
    const second: Sample = @bitCast(encoded[1]);
    const palette = scalarPalette(Sample, first, second);
    return .{
        .palette = if (packed_lookup) std.mem.readInt(u64, &palette, .little) else palette,
        .selectors = std.mem.readInt(u64, encoded, .little) >> 16,
    };
}

/// Consume one selector and return its sample as a byte. Call once per texel in row-major order.
pub fn next(self: *ScalarBlock) u8 {
    const code: u3 = @truncate(self.selectors);
    self.selectors >>= 3;
    if (packed_lookup) {
        const shift = @as(u6, code) * 8;
        return @truncate(self.palette >> shift);
    }
    return self.palette[code];
}

pub fn decode(comptime Sample: type, encoded: *const [8]u8) [16]u8 {
    var block = init(Sample, encoded);
    var samples: [16]u8 = undefined;
    for (&samples) |*sample| sample.* = block.next();
    return samples;
}

pub fn decodePair(comptime Sample: type, encoded: *const [16]u8, output: *[16][2]u8) void {
    var red = init(Sample, encoded[0..8]);
    var green = init(Sample, encoded[8..16]);
    for (output) |*texel| texel.* = .{ red.next(), green.next() };
}

/// The two signed encodings of −1 both reconstruct as −127.
pub fn minimumCode(comptime Sample: type) comptime_int {
    return if (Sample == i8) -127 else 0;
}

pub fn maximumCode(comptime Sample: type) comptime_int {
    return std.math.maxInt(Sample);
}

/// Build the eight bytes in selector order for both decoding and endpoint scoring.
pub fn scalarPalette(comptime Sample: type, first: Sample, second: Sample) [8]u8 {
    const minimum: i16 = minimumCode(Sample);
    const maximum: i16 = maximumCode(Sample);
    // Both SNORM encodings of -1.0 participate in the endpoint comparison as -127.
    const start = @max(minimum, first);
    const end = @max(minimum, second);
    var palette: [8]u8 = undefined;
    palette[0] = sampleByte(Sample, start);
    palette[1] = sampleByte(Sample, end);
    if (start > end) {
        for (1..7) |weight| {
            palette[1 + weight] = interpolate(Sample, start, end, @intCast(weight), 7);
        }
    } else {
        for (1..5) |weight| {
            palette[1 + weight] = interpolate(Sample, start, end, @intCast(weight), 5);
        }
        palette[6] = sampleByte(Sample, minimum);
        palette[7] = sampleByte(Sample, maximum);
    }
    return palette;
}

fn interpolate(comptime Sample: type, start: i16, end: i16, weight: i16, comptime divisor: i16) u8 {
    const numerator = (divisor - weight) * start + weight * end;
    const half = @divTrunc(divisor, 2);
    // Bias in the signed sample's direction before truncating toward zero.
    const bias = if (Sample == i8) (if (numerator < 0) -half else half) else 0;
    return sampleByte(Sample, @divTrunc(numerator + bias, divisor));
}

fn sampleByte(comptime Sample: type, value: i16) u8 {
    return @bitCast(@as(Sample, @intCast(value)));
}

test "BC4 unsigned selectors address six interpolants or four and the extrema" {
    // Select indices 0 through 7 twice, including fields that cross byte boundaries.
    const descending = [8]u8{ 255, 0, 0x88, 0xc6, 0xfa, 0x88, 0xc6, 0xfa };
    const ascending = [8]u8{ 11, 233, 0x88, 0xc6, 0xfa, 0x88, 0xc6, 0xfa };
    const expected_descending = [8]u8{ 255, 0, 218, 182, 145, 109, 72, 36 };
    const expected_ascending = [8]u8{ 11, 233, 55, 99, 144, 188, 0, 255 };
    try std.testing.expectEqual(
        expected_descending ++ expected_descending,
        decode(u8, &descending),
    );
    try std.testing.expectEqual(expected_ascending ++ expected_ascending, decode(u8, &ascending));
}

test "BC4 signed endpoints interpolate in the canonical signed range" {
    const descending = [8]u8{ 0x7f, 0x80, 0x88, 0xc6, 0xfa, 0x88, 0xc6, 0xfa };
    const minimum = [8]u8{ 0x81, 0x80, 0x88, 0xc6, 0xfa, 0x88, 0xc6, 0xfa };
    const expected_descending = [8]i8{ 127, -127, 91, 54, 18, -18, -54, -91 };
    const expected_minimum = [8]i8{ -127, -127, -127, -127, -127, -127, -127, 127 };
    const actual_descending: [16]i8 = @bitCast(decode(i8, &descending));
    const actual_minimum: [16]i8 = @bitCast(decode(i8, &minimum));
    try std.testing.expectEqual(expected_descending ++ expected_descending, actual_descending);
    try std.testing.expectEqual(expected_minimum ++ expected_minimum, actual_minimum);
}

test "BC5 decodes both unsigned and signed channels in red-green order" {
    // Red walks its palette forward. Green walks its own palette backward.
    const unsigned = [16]u8{
        11, 233, 0x88, 0xc6, 0xfa, 0x88, 0xc6, 0xfa, 19, 211, 0x77, 0x39, 0x05, 0x77, 0x39, 0x05,
    };
    const signed = [16]u8{
        0xf9, 31, 0x88, 0xc6, 0xfa, 0x88, 0xc6, 0xfa, 0xa5, 11, 0x77, 0x39, 0x05, 0x77, 0x39, 0x05,
    };
    const expected_unsigned = [8][2]u8{
        .{ 11, 255 },
        .{ 233, 0 },
        .{ 55, 172 },
        .{ 99, 134 },
        .{ 144, 95 },
        .{ 188, 57 },
        .{ 0, 211 },
        .{ 255, 19 },
    };
    const expected_signed = [8][2]i8{
        .{ -7, 127 },
        .{ 31, -127 },
        .{ 1, -9 },
        .{ 8, -30 },
        .{ 16, -50 },
        .{ 23, -71 },
        .{ -127, 11 },
        .{ 127, -91 },
    };
    var texels: [16][2]u8 = undefined;
    decodePair(u8, &unsigned, &texels);
    try std.testing.expectEqual(expected_unsigned ++ expected_unsigned, texels);
    decodePair(i8, &signed, &texels);
    const actual_signed: [16][2]i8 = @bitCast(texels);
    try std.testing.expectEqual(expected_signed ++ expected_signed, actual_signed);
}
