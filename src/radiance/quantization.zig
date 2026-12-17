//! Conversion from stored RGB or XYZ components to three mantissas and one shared exponent.

const std = @import("std");
const testing = std.testing;

/// Small-value policy for shared-exponent samples. Both modes truncate mantissas toward zero.
pub const Quantization = enum {
    /// Greatest components at most 1e-32 become black, as in Radiance's setcolr.
    radiance,
    /// Greatest components below 2^-128 become black.
    full_range,
};

/// A negative or nonfinite component, or a greatest component at least 2^127.
pub const Error = error{ InvalidSample, SampleOutOfRange };

const Float3 = @Vector(3, f32);
const Bits3 = @Vector(3, u32);
const radiance_cutoff = 1e-32;
const rounded_cutoff: f32 = radiance_cutoff;
const radiance_cutoff_bits = @as(
    u32,
    @bitCast(rounded_cutoff),
) - @intFromBool(@as(f64, rounded_cutoff) > radiance_cutoff);
const full_range_cutoff_bits = @as(u32, @bitCast(@as(f32, 0x1p-128)));
const infinity_bits = @as(u32, @bitCast(std.math.inf(f32)));
const upper_limit_bits = @as(u32, @bitCast(@as(f32, 0x1p127)));
const sign_bit = @as(u32, 1) << 31;
const shared_exponent_bias = 128;

/// Packs one RGB or XYZ pixel into four bytes. The largest component sets the scale for all three,
/// so small components can lose precision. Negative zero is zero. A nonblack result has at least
/// one component byte of 128 or more.
pub fn quantize(samples: [3]f32, policy: Quantization) Error![4]u8 {
    const values: Float3 = samples;
    const maximum = try maximumBits(values);
    const cutoff = if (policy == .radiance) radiance_cutoff_bits else full_range_cutoff_bits - 1;
    if (maximum <= cutoff) return @splat(0);

    // For a greatest component with unbiased exponent E, multiply by 2^(7-E) to put its mantissa in
    // [128, 256). Full-range values near black can need binary64 scaling.
    const binary32_bias = 127;
    const exponent = maximum >> 23;
    const scale_exponent = 2 * binary32_bias + 7 - exponent;
    if (scale_exponent < 255) {
        const scale: f32 = @bitCast(scale_exponent << 23);
        const mantissas: @Vector(3, u8) = @intFromFloat(values * @as(Float3, @splat(scale)));
        const shared = exponent + shared_exponent_bias + 1 - binary32_bias;
        return .{ mantissas[0], mantissas[1], mantissas[2], @intCast(shared) };
    }
    const binary64_bias = 1023;
    const greatest: f64 = @as(f32, @bitCast(maximum));
    const widened_exponent = @as(u64, @bitCast(greatest)) >> 52;
    const scale: f64 = @bitCast((2 * binary64_bias + 7 - widened_exponent) << 52);
    const shared = widened_exponent + shared_exponent_bias + 1 - binary64_bias;
    return .{
        @intFromFloat(@as(f64, samples[0]) * scale),
        @intFromFloat(@as(f64, samples[1]) * scale),
        @intFromFloat(@as(f64, samples[2]) * scale),
        @intCast(shared),
    };
}

pub fn validate(samples: [3]f32) Error!void {
    _ = try maximumBits(samples);
}

inline fn maximumBits(values: Float3) Error!u32 {
    const bits: Bits3 = @bitCast(values);
    const maximum = @reduce(.Max, bits & @as(Bits3, @splat(sign_bit - 1)));
    if (maximum >= infinity_bits or @reduce(
        .Or,
        bits > @as(Bits3, @splat(sign_bit)),
    )) return error.InvalidSample;
    if (maximum >= upper_limit_bits) return error.SampleOutOfRange;
    return maximum;
}

test quantize {
    try testing.expectEqual([4]u8{ 128, 64, 32, 129 }, try quantize(.{ 1, 0.5, 0.25 }, .radiance));
    try testing.expectEqual(
        [4]u8{ 128, 0, 0, 1 },
        try quantize(.{ 0x1p-128, 0, -0.0 }, .full_range),
    );
    try testing.expectEqual(
        [4]u8{ 255, 0, 0, 255 },
        try quantize(.{ 0x1.fffffep126, 0, 0 }, .radiance),
    );
    try testing.expectEqual([4]u8{ 0, 0, 0, 0 }, try quantize(.{ 0, -0.0, 0x1p-128 }, .radiance));
    try testing.expectError(error.SampleOutOfRange, quantize(.{ 0x1p127, 0, 0 }, .full_range));
    for ([_]f32{
        -0x1p-149,
        std.math.inf(f32),
        -std.math.inf(f32),
        std.math.nan(f32),
    }) |bad| try testing.expectError(error.InvalidSample, quantize(.{ 0, bad, 0 }, .radiance));
}

test "cutoffs and shared exponent neighbors match binary64 powers of two" {
    for ([_]Quantization{ .radiance, .full_range }) |policy| {
        for ([_]u32{
            radiance_cutoff_bits, full_range_cutoff_bits, 0x007f_ffff, 0x0380_0000,
        }) |base| {
            for (base - 3..base + 4) |bits| {
                const value: f32 = @bitCast(@as(u32, @intCast(bits)));
                try checkPowerModel(.{ value, value * 0.75, value * 0.32 }, policy);
            }
        }
        for (1..254) |biased| {
            const center: u32 = @as(u32, @intCast(biased)) << 23;
            for (center - 1..center + 2) |bits| {
                const value: f32 = @bitCast(@as(u32, @intCast(bits)));
                try checkPowerModel(.{ value * 0.4125, value, value * 0.0025 }, policy);
            }
        }
    }
}

fn checkPowerModel(samples: [3]f32, policy: Quantization) !void {
    const greatest: f64 = @max(samples[0], samples[1], samples[2]);
    const minimum: f64 = if (policy == .radiance) radiance_cutoff else 0x1p-128;
    var expected: [4]u8 = @splat(0);
    if (greatest >= minimum and !(policy == .radiance and greatest == minimum)) {
        const exponent = std.math.frexp(greatest).exponent;
        for (
            samples,
            0..,
        ) |value, channel| expected[channel] = @intFromFloat(std.math.ldexp(
            @as(f64, value),
            8 - exponent,
        ));
        expected[3] = @intCast(exponent + 128);
    }
    try testing.expectEqual(expected, try quantize(samples, policy));
}
