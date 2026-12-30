//! BC6H endpoint quantization maps a fitted color component to a stored integer code. The fit uses
//! continuous interpolation coordinates. To choose between neighboring codes, compare their decoded
//! RGB values with the target in the original numeric domain. Transformed modes restrict later
//! endpoints to a signed delta from the first endpoint.

const std = @import("std");
const float = @import("../common/float.zig");
const bc6h = @import("bc6h.zig");

// Normal half values share the binary32 exponent and top fraction bits after rebiasing. Below the
// half normal range, each code is one fixed quantum of 2^-24.
pub fn interpolationCoordinate(value: f32, widened: f64, signed: bool) f64 {
    const bits: u32 = @bitCast(value);
    const magnitude = bits & 0x7fff_ffff;
    const first_normal: u32 = @bitCast(@as(f32, 0x1p-14));
    const exponent_bias = (127 - 15) << 23;
    const code = if (magnitude < first_normal) @abs(widened) * 0x1p24 else normal: {
        const rebased: f64 = @floatFromInt(magnitude - exponent_bias);
        break :normal rebased * 0x1p-13;
    };
    const scale: f64 = if (signed) 32.0 / 31.0 else 64.0 / 31.0;
    return if (bits > 0x8000_0000) -code * scale else code * scale;
}

pub const largest_half_code = 0x7bff;

pub const EndpointTarget = struct {
    // Numeric component used to measure reconstruction error.
    value: f64,
    // First half code whose numeric value reaches or exceeds the target.
    half_ceiling: i32,

    pub fn fromCoordinate(value: f64, signed: bool) EndpointTarget {
        const maximum: f64 = if (signed) 32767 else 65535;
        const scale: f64 = if (signed) 31.0 / 32.0 else 31.0 / 64.0;
        const coordinate = @min(
            @min(if (signed) @abs(value) else @max(value, 0), maximum) * scale,
            largest_half_code,
        );
        const code: u16 = @intFromFloat(coordinate);
        // Half codes are evenly spaced within an exponent band, including the step to the next
        // band. Subnormals share the first normal band's spacing of 2^-24.
        const exponent: u16 = @max(code >> 10, 1);
        const origin: f64 = @floatFromInt((exponent - 1) << 10);
        const spacing: f64 = @bitCast((@as(u64, exponent) + (1023 - 25)) << 52);
        const magnitude = (coordinate - origin) * spacing;
        if (signed and value < 0) return .{ .value = -magnitude, .half_ceiling = -@as(i32, code) };
        const above: i32 = @intFromBool(
            magnitude != 0 and coordinate > @as(f64, @floatFromInt(code)),
        );
        return .{ .value = magnitude, .half_ceiling = @as(i32, code) + above };
    }
};

const first_cached_precision: u5 = 6;
const last_cached_precision: u5 = 11;
const first_cached_grid = 1 << first_cached_precision;
const cached_endpoint_count = (1 << (last_cached_precision + 1)) - first_cached_grid;

// Both signs use contiguous grids, indexed by precision and endpoint code. The cached binary32
// values represent the decoder's binary16 endpoints exactly.
const endpoint_values = values: {
    @setEvalBranchQuota(2_000_000);
    var result: [2][cached_endpoint_count]f32 = undefined;
    for ([_]bool{ false, true }, &result) |signed, *grids| {
        for (first_cached_precision..last_cached_precision + 1) |precision| {
            const bounds = codeRange(@intCast(precision), signed);
            const count = @as(usize, 1) << @intCast(precision);
            for (0..count) |index| {
                const code = bounds[0] + @as(i32, @intCast(index));
                const half = bc6h.halfCode(
                    bc6h.unquantize(code, @intCast(precision), signed),
                    signed,
                );
                grids[count - first_cached_grid + index] = @floatCast(@as(f16, @bitCast(half)));
            }
        }
    }
    break :values result;
};

// A bracket compares adjacent decoded values. The midpoint is exact in binary32 for these grids
// and, for distinct endpoints, the next binary64 value wins the upper code.
const endpoint_midpoints = midpoints: {
    @setEvalBranchQuota(2_000_000);
    var result: [2][cached_endpoint_count]f32 = undefined;
    for (&result, &endpoint_values) |*midpoints, *values| {
        for (first_cached_precision..last_cached_precision + 1) |precision| {
            const count = @as(usize, 1) << @intCast(precision);
            const begin = count - first_cached_grid;
            midpoints[begin] = std.math.inf(f32);
            for (begin + 1..begin + count) |index| {
                const left: f64 = values[index - 1];
                const right: f64 = values[index];
                // The signed grid has two codes for the lowest value. Keep the lower code.
                const midpoint: f32 = @floatCast((left + right) * 0.5);
                midpoints[index] = if (left == right) std.math.inf(f32) else midpoint;
            }
        }
    }
    break :midpoints result;
};

fn cachedGridIndex(code: i32, precision: u5, signed: bool) usize {
    std.debug.assert(precision >= first_cached_precision and precision <= last_cached_precision);
    const count = @as(i32, 1) << precision;
    const first = if (signed) -(count >> 1) else 0;
    return @intCast(count - first_cached_grid + code - first);
}

/// Reconstruct the numeric RGB component at an endpoint before any selector interpolation.
pub fn endpointValue(code: i32, precision: u5, signed: bool) f64 {
    if (precision <= last_cached_precision) {
        return endpoint_values[@intFromBool(signed)][cachedGridIndex(code, precision, signed)];
    }
    const value = bc6h.unquantize(code, precision, signed);
    return bc6h.halfValue(bc6h.halfCode(value, signed));
}

// Below 16 bits the interior unquantized codes lie at the centers of equal-width bins.
fn gridFloor(unquantized: i32, precision: u5) i32 {
    if (precision == 16) return unquantized;
    const shift = 16 - precision;
    const midpoint = @as(i32, 1) << (shift - 1);
    return (unquantized - midpoint) >> shift;
}

/// Find the first endpoint code that reaches the requested signed half code, clamped to the grid.
/// Zero and saturated endpoints fall outside the center-of-bin rule.
pub fn bracketCode(ceiling: i32, precision: u5, signed: bool) i32 {
    const peak = codeRange(precision, signed)[1];
    if (ceiling <= 0) {
        if (!signed) return 0;
        if (ceiling == -largest_half_code) return -peak - @intFromBool(precision != 16);
        // For a negative code, the magnitude must scale down to at most -ceiling.
        const maximum = @divTrunc((1 - ceiling) * 32 - 1, 31);
        return -std.math.clamp(
            gridFloor(maximum, precision),
            0,
            peak - @intFromBool(precision != 16),
        );
    }
    const scale: i32 = if (signed) 32 else 64;
    const minimum = @divTrunc(ceiling * scale + 30, 31);
    return std.math.clamp(gridFloor(minimum - 1, precision) + 1, 1, peak);
}

// Compare adjacent codes in the caller's numeric domain, keeping the lower tie. Share one quantizer
// body across the full and delta endpoint ranges.
pub noinline fn nearestCode(
    target: EndpointTarget,
    precision: u5,
    signed: bool,
    low: i32,
    high: i32,
) i32 {
    return nearestInRange(
        target.value,
        bracketCode(target.half_ceiling, precision, signed),
        precision,
        signed,
        .{ low, high },
    );
}

/// Reuse a target's upper bracket when several candidates impose different code limits.
pub noinline fn nearestInRange(
    value: f64,
    bracket: i32,
    precision: u5,
    signed: bool,
    bounds: [2]i32,
) i32 {
    const low, const high = bounds;
    const begin = std.math.clamp(bracket, low, high);
    if (begin == low) return begin;
    if (precision <= last_cached_precision) {
        // After clamping, a target can lie beyond both values. Distinct half codes are far enough
        // apart for the closer one to win even at the largest finite target distance.
        const index = cachedGridIndex(begin, precision, signed);
        const midpoint: f64 = endpoint_midpoints[@intFromBool(signed)][index];
        return if (value <= midpoint) begin - 1 else begin;
    }
    return nearestAdjacentCode(value, begin, precision, signed);
}

inline fn nearestAdjacentCode(value: f64, upper: i32, precision: u5, signed: bool) i32 {
    const first = endpointValue(upper - 1, precision, signed) - value;
    const second = endpointValue(upper, precision, signed) - value;
    return if (first * first <= second * second) upper - 1 else upper;
}

test "BC6H continuous half coordinates match interpolation of adjacent codes" {
    const Reference = struct {
        fn target(value: f64, signed: bool) EndpointTarget {
            const maximum: f64 = if (signed) 32767 else 65535;
            const scale: f64 = if (signed) 31.0 / 32.0 else 31.0 / 64.0;
            const coordinate = @min(if (signed) @abs(value) else @max(value, 0), maximum) * scale;
            const code: u16 = @intFromFloat(@min(coordinate, largest_half_code));
            const first: f64 = bc6h.halfValue(code);
            const second: f64 = if (code == largest_half_code) first else bc6h.halfValue(code + 1);
            const base: f64 = @floatFromInt(code);
            const magnitude = first + (coordinate - base) * (second - first);
            if (signed and value < 0) {
                const at_second = magnitude == second and second != first;
                const floor = @as(i32, code) + @intFromBool(at_second);
                return .{ .value = -magnitude, .half_ceiling = -floor };
            }
            return .{
                .value = magnitude,
                .half_ceiling = @as(i32, code) + @intFromBool(magnitude > first),
            };
        }

        fn expect(value: f64, signed: bool) !void {
            const expected = target(value, signed);
            const actual = EndpointTarget.fromCoordinate(value, signed);
            try std.testing.expectEqual(expected.half_ceiling, actual.half_ceiling);
            try std.testing.expectEqual(
                @as(u64, @bitCast(expected.value)),
                @as(u64, @bitCast(actual.value)),
            );
        }
    };
    for ([_]bool{ false, true }) |signed| {
        const scale: f64 = if (signed) 32.0 / 31.0 else 64.0 / 31.0;
        for (0..largest_half_code + 1) |code| {
            const start = @as(f64, @floatFromInt(code)) * scale;
            const end = @as(f64, @floatFromInt(code + 1)) * scale;
            for ([_]f64{
                start,
                std.math.nextAfter(f64, start, end),
                (start + end) * 0.5,
                std.math.nextAfter(f64, end, start),
            }) |value| {
                try Reference.expect(value, signed);
                try Reference.expect(-value, signed);
            }
        }
    }
}

test "BC6H endpoint midpoints preserve numeric ties and clipped brackets" {
    for ([_]bool{ false, true }) |signed| {
        for (first_cached_precision..last_cached_precision + 1) |bits| {
            const precision: u5 = @intCast(bits);
            const range = codeRange(precision, signed);
            var code = range[0] + 1;
            while (code <= range[1]) : (code += 1) {
                const left = endpointValue(code - 1, precision, signed);
                const right = endpointValue(code, precision, signed);
                const midpoint = (left + right) * 0.5;
                const bounds = [2]i32{ code - 1, code };
                const samples = [_]f64{
                    if (signed) -65504 else 0,
                    left,
                    std.math.nextAfter(f64, midpoint, -std.math.inf(f64)),
                    midpoint,
                    std.math.nextAfter(f64, midpoint, std.math.inf(f64)),
                    right,
                    65504,
                };
                for (samples) |value| {
                    const a = left - value;
                    const b = right - value;
                    const expected = if (a * a <= b * b) code - 1 else code;
                    try std.testing.expectEqual(
                        expected,
                        nearestInRange(value, code, precision, signed, bounds),
                    );
                    try std.testing.expectEqual(
                        expected,
                        nearestInRange(value, code + 1, precision, signed, bounds),
                    );
                }
            }
        }
    }
}

test "BC6H cached endpoint grids agree with the decoder" {
    for ([_]bool{ false, true }) |signed| {
        for (first_cached_precision..last_cached_precision + 1) |bits| {
            const precision: u5 = @intCast(bits);
            const grid = codeRange(precision, signed);
            const count = @as(usize, 1) << precision;
            for (0..count) |index| {
                const code = grid[0] + @as(i32, @intCast(index));
                const decoded = bc6h.halfValue(bc6h.halfCode(
                    bc6h.unquantize(code, precision, signed),
                    signed,
                ));
                try std.testing.expectEqual(
                    @as(u64, @bitCast(@as(f64, decoded))),
                    @as(u64, @bitCast(endpointValue(code, precision, signed))),
                );
            }
        }
    }
}

test "BC6H direct endpoint quantization agrees with monotonic search" {
    const Reference = struct {
        fn nearest(value: f64, precision: u5, signed: bool, low: i32, high: i32) i32 {
            var begin = low;
            var end = high;
            while (begin < end) {
                const middle = begin + @divTrunc(end - begin, 2);
                if (endpointValue(middle, precision, signed) < value) {
                    begin = middle + 1;
                } else {
                    end = middle;
                }
            }
            if (begin == low) return begin;
            const a = endpointValue(begin - 1, precision, signed) - value;
            const b = endpointValue(begin, precision, signed) - value;
            return if (a * a <= b * b) begin - 1 else begin;
        }
    };
    for ([_]bool{ false, true }) |signed| {
        const scale: f64 = if (signed) 32.0 / 31.0 else 64.0 / 31.0;
        for ([_]u5{ 6, 7, 8, 9, 10, 11, 12, 16 }) |precision| {
            const bounds = codeRange(precision, signed);
            const low = if (signed and precision == 16) -32767 else bounds[0];
            for (0..largest_half_code + 1) |half| {
                for ([_]f64{ 0, 0.5 }) |fraction| {
                    const coordinate = (@as(f64, @floatFromInt(half)) + fraction) * scale;
                    const target = EndpointTarget.fromCoordinate(coordinate, signed);
                    try std.testing.expectEqual(
                        Reference.nearest(target.value, precision, signed, low, bounds[1]),
                        nearestCode(target, precision, signed, low, bounds[1]),
                    );
                    if (signed) {
                        const negative = EndpointTarget.fromCoordinate(-coordinate, signed);
                        try std.testing.expectEqual(
                            Reference.nearest(negative.value, precision, signed, low, bounds[1]),
                            nearestCode(negative, precision, signed, low, bounds[1]),
                        );
                    }
                }
            }
        }
    }
}

/// Inclusive limits of the stored endpoint grid, including any nonfinite code.
pub fn codeRange(precision: u5, signed: bool) [2]i32 {
    const magnitude = @as(i32, 1) << (precision - @intFromBool(signed));
    return if (signed) .{ -magnitude, magnitude - 1 } else .{ 0, magnitude - 1 };
}

/// The signed 16-bit code −32768 decodes to negative infinity. At lower precisions both negative
/// saturation codes are finite and remain legal candidates.
pub fn finiteCodeRange(precision: u5, signed: bool) [2]i32 {
    const range = codeRange(precision, signed);
    return if (signed and precision == 16) .{ -32767, range[1] } else range;
}

/// A uniform block can use the full 16-bit grid with zero deltas.
pub fn fullPrecisionCode(value: f32, signed: bool) i32 {
    const coordinate = interpolationCoordinate(value, float.widen32(value), signed);
    const target = EndpointTarget.fromCoordinate(coordinate, signed);
    const low = finiteCodeRange(16, signed)[0];
    const bracket = bracketCode(target.half_ceiling, 16, signed);
    if (bracket <= low) return low;
    return nearestAdjacentCode(target.value, bracket, 16, signed);
}

// The delta is added modulo the endpoint precision. A wrapping range has two intervals, with the
// smallest and largest legal codes at opposite ends of the grid.
pub const DeltaEndpointRanges = struct {
    lower: [2]i32,
    upper: ?[2]i32 = null,

    pub inline fn init(
        base: i32,
        precision: u5,
        delta_bits: u5,
        signed: bool,
        comptime split: bool,
    ) DeltaEndpointRanges {
        const grid = codeRange(precision, signed);
        const half_delta = @as(i32, 1) << (delta_bits - 1);
        const low = base - half_delta;
        const high = base + half_delta - 1;
        const modulus = @as(i32, 1) << precision;
        if (split and low >= grid[0] and high <= grid[1]) {
            return .{ .lower = .{ low, high } };
        }
        // Split modes use at most eleven bits, so their entire endpoint grid is finite.
        const finite_low = if (split) grid[0] else finiteCodeRange(precision, signed)[0];
        if (!split and low >= grid[0] and high - modulus < finite_low) {
            return .{ .lower = .{ @max(low, finite_low), @min(high, grid[1]) } };
        }
        return if (low < grid[0]) .{
            .lower = .{ finite_low, high },
            .upper = .{ low + modulus, grid[1] },
        } else .{ .lower = .{ finite_low, high - modulus }, .upper = .{ low, grid[1] } };
    }

    // The split seed already has the nearest unrestricted code. Keep it when legal and otherwise
    // compare the adjacent legal codes. A single interval only needs a clamp.
    pub fn constrainSeed(
        self: DeltaEndpointRanges,
        code: i32,
        value: f64,
        precision: u5,
        signed: bool,
    ) i32 {
        const low, const high = self.lower;
        const upper = self.upper orelse return std.math.clamp(code, low, high);
        const repeated_low = signed and high == low + 1;
        if (code <= high) {
            // The two smallest signed codes in a split mode reconstruct to the same value. A range
            // that ends on this pair keeps the smaller code.
            return if (repeated_low and code == high) low else code;
        }
        const right = upper[0];
        if (code >= right) return code;
        const left = if (repeated_low) low else high;
        return closerEndpoint(value, left, right, precision, signed);
    }

    pub inline fn containsBracket(base: i32, bracket: i32, lowest: i32, half: i32, mask: i32) bool {
        // The minimum grid code has no predecessor. Both neighbors must be in the same modular
        // interval even when that interval wraps at the endpoint precision.
        const preceding: i32 = @intFromBool(bracket > lowest);
        const offset = (bracket - preceding - base + half) & mask;
        return offset + preceding < 2 * half;
    }

    pub inline fn nearest(
        self: DeltaEndpointRanges,
        target: EndpointTarget,
        precision: u5,
        signed: bool,
    ) i32 {
        const bracket = bracketCode(target.half_ceiling, precision, signed);
        return self.nearestAtBracket(target.value, bracket, precision, signed);
    }

    pub inline fn nearestAtBracket(
        self: DeltaEndpointRanges,
        value: f64,
        bracket: i32,
        precision: u5,
        signed: bool,
    ) i32 {
        if (self.upper) |upper| {
            // A target inside either interval cannot be closer to a code in the other interval.
            if (bracket > upper[0]) return nearestInRange(value, bracket, precision, signed, upper);
            const left = nearestInRange(value, bracket, precision, signed, self.lower);
            if (bracket <= self.lower[1]) return left;
            return closerEndpoint(value, left, upper[0], precision, signed);
        }
        return nearestInRange(value, bracket, precision, signed, self.lower);
    }
};

fn closerEndpoint(value: f64, left: i32, right: i32, precision: u5, signed: bool) i32 {
    const left_error = @abs(endpointValue(left, precision, signed) - value);
    const right_error = @abs(endpointValue(right, precision, signed) - value);
    return if (left_error <= right_error) left else right;
}

// Fast endpoints come from the supplied RGB extrema. The table maps their binary32 values to the
// absolute 10-bit grid without going through interpolation coordinates.
pub const FastEndpoints = struct {
    pub const mode_index = 10;
    pub const precision = bc6h.modes[mode_index].precision;
    const unsigned = boundaries(codeRange(precision, false)[1], false, false);
    const positive = boundaries(codeRange(precision, true)[1], true, false);
    const negative = boundaries(-codeRange(precision, true)[0], true, true);

    fn boundaries(
        comptime count: usize,
        comptime signed: bool,
        comptime negative_codes: bool,
    ) [count]f32 {
        @setEvalBranchQuota(1_000_000);
        const bounds = codeRange(precision, signed);
        const sign: i32 = if (negative_codes) -1 else 1;
        var result: [count]f32 = undefined;
        for (&result, 0..) |*boundary, index| {
            const code: i32 = @intCast(index);
            const left = @abs(endpointValue(sign * code, precision, signed));
            const right = @abs(endpointValue(sign * (code + 1), precision, signed));
            const middle: f32 = @floatCast((left + right) * 0.5);
            const bits: u32 = @bitCast(middle);
            const previous: f32 = @bitCast(bits - 1);
            const next: f32 = @bitCast(bits + 1);
            const samples = [3]f32{ previous, middle, next };
            var choices: [3]u32 = undefined;
            for (samples, &choices) |magnitude, *choice| {
                const sample = if (negative_codes) -magnitude else magnitude;
                const coordinate = interpolationCoordinate(sample, float.widen32(sample), signed);
                const target = EndpointTarget.fromCoordinate(coordinate, signed);
                choice.* = @abs(nearestCode(target, precision, signed, bounds[0], bounds[1]));
            }
            // The adjacent f32 values straddle the decision. Keep the largest magnitude that
            // selects the lower code, including the reference decision at a midpoint.
            std.debug.assert(choices[0] == index and choices[2] == index + 1);
            std.debug.assert(choices[1] == index or choices[1] == index + 1);
            boundary.* = if (choices[1] == index) middle else previous;
        }
        return result;
    }

    pub fn quantize(widened: f64, signed: bool) i32 {
        const is_negative = widened < 0;
        const magnitude = @abs(widened);
        const subnormal = magnitude < 0x1p-14;
        const half_floor: u32 = if (subnormal) @intFromFloat(magnitude * 0x1p24) else normal: {
            const bits: u64 = @bitCast(magnitude);
            break :normal @intCast((bits >> 42) - (1023 - 15) * 1024);
        };
        // Interior endpoints sit 31 half codes apart (62 for signed magnitudes). The nearest
        // endpoint is at most one grid entry from the bucket that contains the sample.
        const bucket = if (signed) half_floor / 62 else half_floor / 31;
        const thresholds: []const f32 = if (!signed) &unsigned else if (is_negative)
            &negative
        else
            &positive;
        var code: i32 = @intCast(bucket);
        if (bucket != 0 and magnitude <= thresholds[bucket - 1]) {
            code -= 1;
        } else if (bucket < thresholds.len and magnitude > thresholds[bucket]) {
            code += 1;
        }
        return if (is_negative) -code else code;
    }
};

test "BC6H absolute endpoint lookup agrees at both ends of each grid" {
    const signed_limits = [_]f32{ -65504, std.math.nextAfter(f32, -65504, 0), -0.0, 65504 };
    const unsigned_limits = [_]f32{ -0.0, 0x1p-149, 65504 };
    for ([_]bool{ false, true }) |signed| {
        const grid = codeRange(FastEndpoints.precision, signed);
        const samples: []const f32 = if (signed) &signed_limits else &unsigned_limits;
        for (samples) |sample| {
            const widened = float.widen32(sample);
            const coordinate = interpolationCoordinate(sample, widened, signed);
            const target = EndpointTarget.fromCoordinate(coordinate, signed);
            try std.testing.expectEqual(
                nearestCode(target, FastEndpoints.precision, signed, grid[0], grid[1]),
                FastEndpoints.quantize(widened, signed),
            );
        }
    }
}

test "BC6H fast quantization agrees with the general fit across every threshold" {
    const precision = FastEndpoints.precision;
    for ([_]bool{ false, true }) |signed| {
        const low, const high = codeRange(precision, signed);
        var code = low;
        while (code < high) : (code += 1) {
            const a = endpointValue(code, precision, signed);
            const b = endpointValue(code + 1, precision, signed);
            const midpoint: f32 = @floatCast((a + b) * 0.5);
            const samples = [_]f32{
                std.math.nextAfter(f32, midpoint, -std.math.inf(f32)),
                midpoint,
                std.math.nextAfter(f32, midpoint, std.math.inf(f32)),
            };
            for (samples) |sample| {
                if (@abs(sample) > 65504) continue;
                const widened = float.widen32(sample);
                const coordinate = interpolationCoordinate(sample, widened, signed);
                const target = EndpointTarget.fromCoordinate(coordinate, signed);
                try std.testing.expectEqual(
                    nearestCode(target, precision, signed, low, high),
                    FastEndpoints.quantize(widened, signed),
                );
            }
        }
    }
}
