//! A BC7 endpoint has two representations. The encoder stores integer codes and compares
//! interpolated colors after expanding those codes to bytes. A precision bit constrains all
//! components to even or odd codes. Mode 1 shares the same bit across both endpoints.

const std = @import("std");
const bc7 = @import("bc7.zig");
const Bc7Endpoint = @This();

/// Quantized components, including any precision bit.
codes: Bytes,
/// Reconstructed component values used to build the palette.
colors: Bytes,

pub const Channels = @Vector(4, f32);
pub const Bytes = @Vector(4, u8);
pub const CodeLanes = @Vector(4, i16);
const Shifts = @Vector(4, u4);

/// Mode 6 stores the expanded bytes directly. Resolve ties toward the smaller code.
pub fn mode6Choices(color: Bytes) [2][4]u8 {
    const one: Bytes = @splat(1);
    return .{ color & ~one, (color -| one) | one };
}

/// With a precision bit we need both neighbors. The lower code identifies the closest even and odd
/// codes. A midpoint tie goes to the smaller code.
pub inline fn lowerSeedCode(comptime precision: u4, values: Channels) CodeLanes {
    const spacing = 1 << (8 - precision);
    return scaledSeedCode(precision, values, spacing - 1);
}

/// Without a precision bit, round directly to the nearest code. Eight-bit codes already store the
/// original bytes. At lower precisions the bias includes half a step.
pub inline fn seedChoice(comptime precision: u4, values: Channels) Bc7Endpoint {
    const spacing = 1 << (8 - precision);
    const bias = 127 + spacing / 2;
    const code: CodeLanes = if (precision == 8) direct: {
        break :direct @intFromFloat(values);
    } else scaledSeedCode(precision, values, bias);
    return .{ .codes = toBytes(code), .colors = toBytes(expand(precision, code)) };
}

// At integer byte positions, scaling by max_code / 256 with the appropriate bias puts every
// transition on the same byte as the midpoint between expanded codes. Refits can fall between bytes
// and need the full midpoint calculation below.
inline fn scaledSeedCode(
    comptime precision: u4,
    values: Channels,
    comptime offset: comptime_int,
) CodeLanes {
    comptime std.debug.assert(precision >= 5 and precision <= 8);
    const max_code = (1 << precision) - 1;
    const scale: Channels = @splat(max_code * (1.0 / 256.0));
    const bias: Channels = @splat(offset * (1.0 / 256.0));
    // All products and sums are exact, with at most sixteen significant bits.
    @setFloatMode(.optimized);
    return @intFromFloat(values * scale + bias);
}

/// Doubling turns every midpoint between byte colors into an integer. Count the positive half steps
/// strictly below each target so a tie stays with the smaller code.
pub inline fn midpointBins(values: Channels) CodeLanes {
    const low: Channels = @splat(0.5);
    const high: Channels = @splat(255);
    const clamped = @min(@max(values, low), high);

    // These positive, normal f32 values can be doubled by incrementing the exponent. Subtract one
    // from that bit pattern to get the predecessor of the doubled value. Truncation then gives
    // ceil(2 * clamped) - 1, in the range 0 to 509.
    const Bits = @Vector(4, u32);
    const exponent_step = 1 << 23;
    const bits: Bits = @bitCast(clamped);
    const below: Channels = @bitCast(bits + @as(Bits, @splat(exponent_step - 1)));
    return @intFromFloat(below);
}

/// Round midpoint bins to the nearest unrestricted endpoint codes.
pub inline fn quantize(comptime precision: u4, target: CodeLanes) Bc7Endpoint {
    // On a uniform grid, adding half a step to the bin rounds to the nearest code. midpointBins
    // already accounts for ties.
    const Units = @Vector(4, u16);
    const spacing = 1 << (8 - precision);
    const step: Units = @splat(2 * spacing);
    const shift: Shifts = @splat(9 - precision);
    const biased = @as(Units, @intCast(target)) + @as(Units, @splat(spacing));

    // Expanding a code repeats its high bits into the low bits of the byte. This raises the doubled
    // midpoint by the sum of those bits from the two neighboring codes. The sum is smaller than one
    // step, so the answer can drop by at most one code. Dropping 9 - precision bits selects the
    // grid cell. Dropping another 2 * precision - 8 gives the repeated bits. At the bottom of the
    // grid, saturating subtraction keeps the lower neighbor at zero.
    const repeat: Shifts = @splat(precision + 1);
    const lower_bits = (biased -| step) >> repeat;
    const upper_bits = biased >> repeat;
    const correction: Units = if (precision == 8) @splat(0) else lower_bits + upper_bits;
    const code: CodeLanes = @intCast((biased - correction) >> shift);
    return .{ .codes = toBytes(code), .colors = toBytes(expand(precision, code)) };
}

/// In a uniform grid cell the center code wins its parity. The midpoint of its neighbors decides
/// whether the other code is below or above it.
pub inline fn lowerParityCode(comptime precision: u4, target: CodeLanes) CodeLanes {
    const shift: Shifts = @splat(9 - precision);
    // Each neighbor contributes its replicated low bits to the midpoint. The upper edge of this bin
    // is the rounded-up doubled target. Move one code either way from that edge to find both
    // corrections.
    const edge = target + @as(CodeLanes, @splat(1));
    const spacing: CodeLanes = @splat(1 << (9 - precision));
    const repeat: Shifts = @splat(precision + 1);
    const repeated = ((edge - spacing) >> repeat) + ((edge + spacing) >> repeat);
    const offset: CodeLanes = if (precision == 8) @splat(0) else repeated;
    return (target - offset) >> shift;
}

/// Expand a lower code per component into the even endpoint followed by the odd endpoint.
pub inline fn parityChoices(comptime precision: u4, lower: CodeLanes) [2]Bc7Endpoint {
    const one: CodeLanes = @splat(1);
    const even = (lower + one) & ~one;
    const odd = lower | one;
    return .{
        .{ .codes = toBytes(even), .colors = toBytes(expand(precision, even)) },
        .{ .codes = toBytes(odd), .colors = toBytes(expand(precision, odd)) },
    };
}

inline fn toBytes(values: CodeLanes) Bytes {
    return @truncate(@as(@Vector(4, u16), @bitCast(values)));
}

inline fn expand(comptime precision: u4, codes: CodeLanes) CodeLanes {
    if (precision == 8) return codes;
    const shift = 8 - precision;
    const left: Shifts = @splat(shift);
    const right: Shifts = @splat(precision - shift);
    return (codes << left) | (codes >> right);
}

test "BC7 endpoint rounding distinguishes both sides of every half-integer and integer midpoint" {
    for (1..511) |i| {
        const midpoint = @as(f32, @floatFromInt(i)) * 0.5;
        const targets = midpointBins(.{
            std.math.nextAfter(f32, midpoint, 0),
            midpoint,
            std.math.nextAfter(f32, midpoint, 256),
            -midpoint,
        });
        const at: i16 = @intCast(i);
        try std.testing.expectEqual(CodeLanes{ at - 1, at - 1, @min(at, 509), 0 }, targets);
    }
}

test "BC7 byte seeds match midpoint rounding with and without precision bits" {
    inline for (5..9) |precision| {
        for (0..256) |sample| {
            const values: Channels = @splat(@floatFromInt(sample));
            const target = midpointBins(values);
            try std.testing.expectEqual(
                lowerParityCode(precision, target),
                lowerSeedCode(precision, values),
            );
            try std.testing.expectEqual(quantize(precision, target), seedChoice(precision, values));
        }
    }
}

test "BC7 endpoint quantization finds the closest permitted code" {
    inline for (4..9) |bits| {
        const precision: u4 = bits;
        inline for ([_]?u1{ null, 0, 1 }) |parity| {
            for (0..256) |sample| {
                const base: f32 = @floatFromInt(sample);
                const targets: Channels = .{ base, base + 0.25, base + 0.5, base + 0.75 };
                const bins = midpointBins(targets);
                const nearest = if (parity) |bit| parityChoices(
                    precision,
                    lowerParityCode(precision, bins),
                )[bit] else quantize(precision, bins);
                if (bits == 8 and parity != null) {
                    const choices = mode6Choices(@splat(@intCast(sample)));
                    try std.testing.expectEqual(nearest.codes[0], choices[parity.?][0]);
                }
                const values: [4]f32 = targets;
                const codes: [4]u8 = nearest.codes;
                const colors: [4]u8 = nearest.colors;
                for (values, codes, colors) |value, quantized, reconstructed| {
                    const target = @min(value, 255);
                    var best_distance = std.math.inf(f32);
                    var best_code: u8 = undefined;
                    for (0..@as(usize, 1) << bits) |code| {
                        if (parity) |bit| if (code & 1 != bit) continue;
                        const expanded: f32 = @floatFromInt(bc7.expand(@intCast(code), precision));
                        const distance = @abs(expanded - target);
                        if (distance < best_distance) {
                            best_distance = distance;
                            best_code = @intCast(code);
                        }
                    }
                    try std.testing.expectEqual(best_code, quantized);
                    try std.testing.expectEqual(bc7.expand(best_code, precision), reconstructed);
                }
            }
        }
    }
}
