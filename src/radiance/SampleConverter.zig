//! Prepares the interpretation of Radiance's stored triples once per decode. The native path
//! expands bin midpoints directly to binary32. An explicit transform linearizes, undoes file
//! corrections and changes basis in that order.

const std = @import("std");
const matrix = @import("../common/matrix3.zig");
const ColorDescription = @import("ColorDescription.zig");
const Source = @import("Source.zig");
const Options = @import("decode.zig").Options;
const SampleConverter = @This();
const Matrix = matrix.Matrix;
const Basis = ColorDescription.Basis;
const Primaries = ColorDescription.Primaries;
const testing = std.testing;

color: ColorDescription,
transform: ?Transform,

/// A requested transform lacks a usable linearization, correction scale or color basis.
pub const PrepareError = error{
    NonlinearSamples,
    InvalidGamma,
    InvalidCorrectionScale,
    InvalidPrimaries,
};

/// A selected pixel's interpretation exceeded finite binary32 output.
pub const TransformError = error{SampleOutOfRange};

pub fn prepare(header: Source.Header, options: Options) PrepareError!SampleConverter {
    const source: Basis = switch (header.format) {
        .rgbe => .{ .rgb = header.metadata.primaries orelse Primaries.radiance },
        .xyze => .xyz,
    };
    const basis: Basis = switch (options.target) {
        .stored => source,
        .xyz => .xyz,
        .rgb => |primaries| .{ .rgb = primaries },
    };
    const conversion = if (options.target == .stored) null else try basisMatrix(
        source,
        basis,
        options.white_adaptation == .sharp,
    );
    const gamma = header.metadata.gamma orelse 1;
    // A GAMMA record alone does not tell us which power the producer used. We can pass the values
    // through, but mixing channels or reversing exposure requires linear light.
    if (gamma != 1 and options.gamma == .preserve) {
        if (conversion != null or options.corrections == .original) {
            return error.NonlinearSamples;
        }
        return .{
            .color = .{
                .basis = basis,
                .transfer = .{ .producer_gamma = gamma },
                .units = .stored,
            },
            .transform = null,
        };
    }
    const power = switch (options.gamma) {
        .preserve, .assume_linear => 1,
        .header_power => gamma,
        .reciprocal_header_power => 1 / gamma,
    };
    if (!std.math.isFinite(power) or power <= 0) return error.InvalidGamma;

    var correction: [3]f64 = @splat(1);
    if (options.corrections == .original) {
        for (&correction, header.metadata.color_correction) |*scale, channel| {
            scale.* = try reciprocalProduct(header.metadata.exposure, channel);
        }
    }
    const units: ColorDescription.Units = if (options.corrections == .original) (if (basis == .xyz)
        .photometric
    else
        .radiometric) else .stored;
    const identity = power == 1 and conversion == null and correction[0] == 1 and correction[1] ==
        1 and correction[2] == 1;
    return .{
        .color = .{ .basis = basis, .transfer = .linear, .units = units },
        .transform = if (identity) null else .{
            .power = power,
            .correction = correction,
            .basis = conversion,
        },
    };
}

/// Writes an encoded span to its raster positions. Stride is measured in destination pixels.
pub inline fn writeSpan(
    self: *const SampleConverter,
    words: []const [4]u8,
    pixels: [][3]f32,
    stride: usize,
    reversed: bool,
) TransformError!void {
    if (self.transform) |*transform| {
        for (words, 0..) |word, index| {
            const forward = if (reversed) words.len - 1 - index else index;
            pixels[forward * stride] = try transform.apply(word);
        }
    } else if (stride == 1 and !reversed) {
        for (words, pixels[0..words.len]) |word, *pixel| pixel.* = expandNative(word);
    } else {
        for (words, 0..) |word, index| {
            const forward = if (reversed) words.len - 1 - index else index;
            pixels[forward * stride] = expandNative(word);
        }
    }
}

pub const Transform = struct {
    power: f64,
    correction: [3]f64,
    basis: ?Matrix,

    pub fn apply(self: *const Transform, word: [4]u8) TransformError![3]f32 {
        const stored = expandNative(word);
        var original: [3]f64 = undefined;
        for (stored, self.correction, &original) |value, scale, *component| {
            const linear = if (self.power == 1) value else std.math.pow(f64, value, self.power);
            component.* = linear * scale;
            if (!std.math.isFinite(component.*)) return error.SampleOutOfRange;
        }
        const converted = if (self.basis) |basis| applyMatrix(basis, original) else original;
        var output: [3]f32 = undefined;
        for (converted, &output) |value, *component| {
            if (!std.math.isFinite(value) or @abs(value) > std.math.floatMax(f32)) {
                return error.SampleOutOfRange;
            }
            component.* = @floatCast(value);
        }
        return output;
    }
};

const scales = initScales();

fn initScales() [256]f32 {
    @setEvalBranchQuota(10_000);
    var result: [256]f32 = undefined;
    result[0] = 0;
    for (1..256) |byte| result[byte] = std.math.ldexp(@as(f32, 1), @as(i32, @intCast(byte)) - 136);
    return result;
}

/// The table includes a zero multiplier for exponent zero. For every other exponent, the half-step
/// midpoint is exactly representable in binary32, including below its normal range.
pub inline fn expandNative(word: [4]u8) [3]f32 {
    const mantissas: @Vector(3, u8) = word[0..3].*;
    const values: @Vector(3, f32) = @floatFromInt(mantissas);
    const scale: @Vector(3, f32) = @splat(scales[word[3]]);
    return (values + @as(@Vector(3, f32), @splat(0.5))) * scale;
}

fn reciprocalProduct(first: f64, second: f64) PrepareError!f64 {
    // The product of the significands fits even when the full product would overflow.
    const exposure = std.math.frexp(first);
    const correction = std.math.frexp(second);
    const scale = std.math.ldexp(
        1 / (exposure.significand * correction.significand),
        -exposure.exponent - correction.exponent,
    );
    if (!std.math.isFinite(scale) or scale <= 0) return error.InvalidCorrectionScale;
    return scale;
}

const identity_matrix: Matrix = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
const equal_energy = Primaries.radiance.white;
// Radiance uses 179 lumens per watt to relate its RGB scale to the luminance of XYZ white. Apply
// this factor only when crossing between the two scales.
const white_efficacy = 179.0;

fn basisMatrix(source: Basis, target: Basis, adapt_white: bool) PrepareError!?Matrix {
    if (source == .xyz and target == .xyz) return null;
    const relative_xyz = switch (source) {
        .rgb => |primaries| try rgbToXyz(primaries),
        .xyz => identity_matrix,
    };
    if (source == .rgb and target == .rgb and std.meta.eql(source.rgb, target.rgb)) return null;
    const from_xyz = switch (target) {
        .rgb => |primaries| try inverse(try rgbToXyz(primaries)),
        .xyz => identity_matrix,
    };
    const source_white = if (source == .rgb) source.rgb.white else equal_energy;
    const target_white = if (target == .rgb) target.rgb.white else equal_energy;
    const adapted = if (adapt_white and !std.meta.eql(
        source_white,
        target_white,
    )) matrix.multiply(try adaptWhite(source_white, target_white), relative_xyz) else relative_xyz;
    var converted = matrix.multiply(from_xyz, adapted);
    const scale: f64 = if (source == .xyz) 1.0 / white_efficacy else if (target == .xyz)
        white_efficacy
    else
        1;
    for (&converted) |*row| for (row) |*value| {
        value.* *= scale;
        if (!std.math.isFinite(value.*)) return error.InvalidPrimaries;
    };
    return converted;
}

fn rgbToXyz(primaries: Primaries) PrepareError!Matrix {
    // Each column has the primary's chromaticity and an arbitrary initial scale. Solve for the
    // column weights that make unit RGB produce the specified white.
    var columns: Matrix = undefined;
    for ([_][2]f64{ primaries.red, primaries.green, primaries.blue }, 0..) |xy, index| {
        columns[0][index] = xy[0];
        columns[1][index] = xy[1];
        columns[2][index] = 1 - xy[0] - xy[1];
    }
    const weights = applyMatrix(try inverse(columns), try whiteXyz(primaries.white));
    for (weights) |value| {
        if (!std.math.isFinite(value) or value == 0) return error.InvalidPrimaries;
    }
    for (&columns) |*row| for (row, weights) |*value, weight| {
        value.* *= weight;
        if (!std.math.isFinite(value.*)) return error.InvalidPrimaries;
    };
    return columns;
}

fn whiteXyz(xy: [2]f64) PrepareError![3]f64 {
    const x, const y = xy;
    if (!std.math.isFinite(x) or !std.math.isFinite(y) or x < 0 or y <= 0 or x + y > 1) {
        return error.InvalidPrimaries;
    }
    const xyz = [3]f64{ x / y, 1, (1 - x - y) / y };
    if (!std.math.isFinite(xyz[0]) or !std.math.isFinite(xyz[2])) return error.InvalidPrimaries;
    return xyz;
}

// M_Sharp coefficients published by Süsstrunk, Holm and Finlayson in "Chromatic adaptation
// performance of different RGB sensors" (2001). Derive the inverse from these coefficients.
const sharp: Matrix = .{
    .{ 1.2694, -0.0988, -0.1706 },
    .{ -0.8364, 1.8006, 0.0357 },
    .{ 0.0297, -0.0315, 1.0018 },
};
const sharp_inverse = inverse(sharp) catch unreachable;

fn adaptWhite(source: [2]f64, target: [2]f64) PrepareError!Matrix {
    const from = applyMatrix(sharp, try whiteXyz(source));
    const to = applyMatrix(sharp, try whiteXyz(target));
    var shifted = sharp;
    for (&shifted, from, to) |*row, initial, final| {
        if (initial == 0) return error.InvalidPrimaries;
        const scale = final / initial;
        if (!std.math.isFinite(scale) or scale == 0) return error.InvalidPrimaries;
        for (row) |*value| value.* *= scale;
    }
    return matrix.multiply(sharp_inverse, shifted);
}

fn inverse(value: Matrix) PrepareError!Matrix {
    var magnitude: f64 = 0;
    for (value) |row| for (row) |component| {
        if (!std.math.isFinite(component)) return error.InvalidPrimaries;
        magnitude = @max(magnitude, @abs(component));
    };
    if (magnitude == 0) return error.InvalidPrimaries;

    // Normalize before taking the determinant so the singularity check is relative to scale.
    var normalized = value;
    for (&normalized) |*row| for (row) |*component| {
        component.* /= magnitude;
    };
    const cofactors = Matrix{
        cross(normalized[1], normalized[2]),
        cross(normalized[2], normalized[0]),
        cross(normalized[0], normalized[1]),
    };
    const determinant = dot(normalized[0], cofactors[0]);
    if (@abs(determinant) <= 32 * std.math.floatEps(f64)) return error.InvalidPrimaries;
    var result: Matrix = undefined;
    for (&result, 0..) |*row, y| for (row, 0..) |*component, x| {
        component.* = (cofactors[x][y] / determinant) / magnitude;
        if (!std.math.isFinite(component.*)) return error.InvalidPrimaries;
    };
    return result;
}

fn cross(a: [3]f64, b: [3]f64) [3]f64 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

fn dot(a: [3]f64, b: [3]f64) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn applyMatrix(value: Matrix, triple: [3]f64) [3]f64 {
    return .{ dot(value[0], triple), dot(value[1], triple), dot(value[2], triple) };
}

test "binary32 native expansion matches every shared exponent and midpoint" {
    for (0..256) |exponent| {
        const scale = if (exponent == 0) 0 else std.math.ldexp(
            @as(f64, 1),
            @as(i32, @intCast(exponent)) - 136,
        );
        for (0..256) |mantissa| {
            const m: u8 = @intCast(mantissa);
            const word: [4]u8 = .{ m, 255 - m, m ^ 0x63, @intCast(exponent) };
            var expected: [3]f32 = undefined;
            for (&expected, word[0..3]) |*value, channel| {
                value.* = @floatCast((@as(f64, @floatFromInt(channel)) + 0.5) * scale);
            }
            try testing.expectEqual(expected, expandNative(word));
        }
    }
}

test "gamma precedes file corrections and basis conversion" {
    const source = try Source.open(
        "FORMAT=32-bit_rle_rgbe\nEXPOSURE=4\nCOLORCORR=.5 1 2\nGAMMA=2\n" ++
            "PRIMARIES=1 0 0 1 0 0 .3333333333333333 .3333333333333333\n\n-Y 1 +X 1\n",
        .{},
    );
    const word: [4]u8 = .{ 63, 127, 255, 129 };
    const stored = try prepare(source.header, .{});
    try testing.expect(stored.transform == null);
    try testing.expectEqual(2, stored.color.transfer.producer_gamma);
    try testing.expectError(error.NonlinearSamples, prepare(source.header, .{ .target = .xyz }));
    try testing.expectError(
        error.NonlinearSamples,
        prepare(source.header, .{ .corrections = .original }),
    );
    const squared = try prepare(
        source.header,
        .{ .target = .xyz, .gamma = .header_power, .corrections = .original },
    );
    try testing.expectEqual(.linear, squared.color.transfer);
    try testing.expectEqual(.photometric, squared.color.units);
    const values = try squared.transform.?.apply(word);
    for (
        values,
        [_]f64{ 63.5 / 128.0, 127.5 / 128.0, 255.5 / 128.0 },
        [_]f64{ 2, 4, 8 },
    ) |actual, value, factor|
        try testing.expectApproxEqAbs(
            @as(f32, @floatCast(179 * value * value / factor)),
            actual,
            0.00002,
        );
    const inverse_gamma = try prepare(source.header, .{ .gamma = .reciprocal_header_power });
    const linear = try inverse_gamma.transform.?.apply(word);
    try testing.expectApproxEqAbs(@sqrt(@as(f32, 63.5 / 128.0)), linear[0], 0.000001);
    try testing.expectApproxEqAbs(@as(f64, 10), try reciprocalProduct(1e-309, 1e308), 1e-12);
}

test "RGB white reproduces its chromaticity and explicitly adapts to equal energy" {
    const source = try Source.open(
        "FORMAT=32-bit_rle_rgbe\nPRIMARIES=.64 .33 .30 .60 .15 .06 .3127 .329\n\n-Y 1 +X 1\n",
        .{},
    );
    const unadapted = try prepare(source.header, .{ .target = .xyz, .corrections = .original });
    const white: [4]u8 = .{ 128, 128, 128, 129 };
    const actual = try unadapted.transform.?.apply(white);
    const luminance = 179.0 * (128.5 / 128.0);
    const expected = [_]f32{
        (0.3127 / 0.329) * luminance,
        luminance,
        ((1 - 0.3127 - 0.329) / 0.329) * luminance,
    };
    for (expected, actual) |before, after|
        try testing.expectApproxEqAbs(before, after, 0.00003);

    const adapted = try prepare(source.header, .{ .target = .xyz, .white_adaptation = .sharp });
    for (try adapted.transform.?.apply(white)) |value|
        try testing.expectApproxEqAbs(@as(f32, luminance), value, 0.00003);
}

test "unusable primaries fail conversion and signed RGB is preserved" {
    const singular = try Source.open(
        "FORMAT=32-bit_rle_rgbe\nPRIMARIES=.64 .33 .64 .33 .15 .06 .33 .33\n\n-Y 1 +X 1\n",
        .{},
    );
    try testing.expect((try prepare(singular.header, .{})).transform == null);
    try testing.expectError(error.InvalidPrimaries, prepare(singular.header, .{ .target = .xyz }));
    const xyz = try Source.open("FORMAT=32-bit_rle_xyze\n\n-Y 1 +X 1\n", .{});
    const rgb = try prepare(
        xyz.header,
        .{ .target = .{ .rgb = .radiance }, .corrections = .original },
    );
    try testing.expectEqual(.radiometric, rgb.color.units);
    const values = try rgb.transform.?.apply(.{ 200, 0, 0, 128 });
    try testing.expect(values[0] > 0 and values[1] < 0);
}

test "selecting the stored XYZ basis preserves producer gamma" {
    const source = try Source.open("FORMAT=32-bit_rle_xyze\nGAMMA=2\n\n-Y 1 +X 1\n", .{});
    const xyz = try prepare(source.header, .{ .target = .xyz });
    try testing.expect(xyz.transform == null);
    try testing.expectEqual(2, xyz.color.transfer.producer_gamma);
}
