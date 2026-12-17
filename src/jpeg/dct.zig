//! JPEG's 8×8 discrete cosine transform maps a block of sample levels to spatial frequencies. The
//! forward transform divides each coefficient by its quantizer. The inverse restores the
//! coefficient scale before reconstructing sample levels. Both transforms evaluate one axis at a
//! time. For sequential eight-bit blocks, the inverse can use only the occupied frequencies or one
//! axis. The direct and packed paths preserve both rounding steps of the full transform.

const std = @import("std");
const builtin = @import("builtin");

pub const Block = [64]i16;
/// One positive rounding step for each of the 64 coefficients in a block. Supply the steps in row
/// order, with the block average at index zero. Scan ranges use a different, zigzag order.
pub const Quantization = [64]u16;

/// Maps increasing spectral position to natural row-major frequencies in the block.
pub const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,  12, 19, 26, 33, 40, 48, 41, 34,
    27, 20, 13, 6,  7,  14, 21, 28, 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

/// Coefficient layout within each frequency row.
pub const CoefficientOrder = enum {
    /// Keep each row in increasing horizontal frequency.
    natural,
    /// Place the horizontal dot product pairs (0, 2), (1, 3), (4, 6), and (5, 7) together.
    horizontal_pairs,

    /// Maps zigzag positions to the stored coefficient indices.
    pub fn indices(comptime self: CoefficientOrder) [64]u8 {
        return switch (self) {
            .natural => zigzag,
            .horizontal_pairs => paired_zigzag,
        };
    }
};

/// One-row SSE2 reconstruction can consume the horizontal pairs directly.
pub const sequential_band_order: CoefficientOrder = if (prefer_word_products)
    .horizontal_pairs
else
    .natural;

const horizontal_pair_order = [8]u8{ 0, 2, 1, 3, 4, 6, 5, 7 };

fn pairedIndex(index: usize) usize {
    return (index & ~@as(usize, 7)) + horizontal_pair_order[index & 7];
}

const paired_zigzag: [64]u8 = lanes: {
    var indices: [64]u8 = undefined;
    for (&indices, zigzag) |*stored, index| stored.* = @intCast(pairedIndex(index));
    break :lanes indices;
};

comptime {
    for (0..64) |index| {
        const paired = pairedIndex(index);
        std.debug.assert(pairedIndex(paired) == index);
        std.debug.assert(paired / 8 == index / 8 and (paired % 8 == 0) == (index % 8 == 0));
    }
}

/// Exchange the natural and horizontal-pair orders. The permutation is its own inverse.
pub fn pairCoefficientRows(comptime T: type, values: [64]T) [64]T {
    const order: [64]i32 = comptime lanes: {
        var indices: [64]i32 = undefined;
        for (&indices, 0..) |*source, index| source.* = @intCast(pairedIndex(index));
        break :lanes indices;
    };
    return @shuffle(T, @as(@Vector(64, T), values), undefined, order);
}

const CoefficientLanes = @Vector(64, i16);
const spectral_order: [64]i32 = order: {
    var indices: [64]i32 = undefined;
    for (&indices, zigzag) |*index, natural| index.* = natural;
    break :order indices;
};

inline fn inSpectralOrder(block: CoefficientLanes) CoefficientLanes {
    return @shuffle(i16, block, undefined, spectral_order);
}

/// Marks the nonzero entries of a block in its current coefficient order.
pub inline fn occupiedPositions(coefficients: CoefficientLanes) u64 {
    return @bitCast(coefficients != @as(CoefficientLanes, @splat(0)));
}

const natural_order: [64]i32 = order: {
    var indices: [64]i32 = undefined;
    for (zigzag, 0..) |natural, spectral| indices[natural] = @intCast(spectral);
    break :order indices;
};

/// Arranges a zigzag-ordered block for the inverse transform.
pub inline fn inNaturalOrder(block: CoefficientLanes) Block {
    return @shuffle(i16, block, undefined, natural_order);
}

test "occupied coefficient bits follow zigzag order" {
    var block: Block = @splat(0);
    block[zigzag[0]] = 4;
    block[zigzag[1]] = -94;
    block[zigzag[12]] = 8;
    block[zigzag[63]] = 1;
    const expected: u64 = (1 << 63) | (1 << 12) | (1 << 1) | 1;
    const spectral = inSpectralOrder(block);
    try std.testing.expectEqual(expected, occupiedPositions(spectral));
    try std.testing.expectEqual(block, inNaturalOrder(spectral));
}

const Lanes = @Vector(8, i32);
const basis_scale = 4096;
const basis_maximum = 5793;
// Each one-dimensional result sums at most eight products and adds a rounding bias.
const narrow_limit = @divTrunc(std.math.maxInt(i32) - (1 << 16), 8 * basis_maximum);

/// Applies the T.81 A.3.3 inverse transform. Fixed point retains two fractional bits after the
/// first axis. A known exclusive zigzag bound can select a shorter transform for 8-bit blocks. The
/// transforms share the same basis and rounding.
pub fn inverse(
    comptime Sample: type,
    block: *const Block,
    quantization: *const Quantization,
    precision: u8,
    samples: []Sample,
    stride: usize,
    zigzag_end: ?u7,
) void {
    inverseBlock(
        Sample,
        true,
        block,
        quantization,
        precision,
        false,
        samples,
        stride,
        zigzag_end,
        false,
        {},
        false,
    );
}

/// Reconstructs a hierarchical reference or correction. Preserve signed excursions as two's
/// complement words and apply the level shift only to an initial reference (Annex J.2.3.1).
pub fn inverseReference(
    block: *const Block,
    quantization: *const Quantization,
    precision: u8,
    differential: bool,
    samples: []u16,
    stride: usize,
    zigzag_end: ?u7,
) void {
    inverseBlock(
        u16,
        false,
        block,
        quantization,
        precision,
        differential,
        samples,
        stride,
        zigzag_end,
        false,
        {},
        false,
    );
}

/// Occupancy on both AC frequency axes. Use this when the axis shortcut is bypassed.
pub const both_frequency_axes: u6 = 0b001_001;

/// Reconstructs a checked sequential eight-bit block. AC magnitudes fit ten bits and quantizer
/// steps fit a byte. Coefficients and quantizer steps share the given order. `ac_axis_bits` is the
/// bitwise OR of occupied AC indices. The lower and upper three bits identify nonzero horizontal
/// and vertical frequencies, respectively.
pub fn inverseSequentialByte(
    block: *const Block,
    quantization: *const Quantization,
    samples: []u8,
    stride: usize,
    zigzag_end: u7,
    ac_axis_bits: u6,
    comptime order: CoefficientOrder,
) void {
    comptime if (order == .horizontal_pairs) std.debug.assert(prefer_word_products);
    inverseBlock(
        u8,
        true,
        block,
        quantization,
        8,
        false,
        samples,
        stride,
        zigzag_end,
        true,
        ac_axis_bits,
        order == .horizontal_pairs,
    );
}

fn inverseBlock(
    comptime Sample: type,
    comptime clip: bool,
    block: *const Block,
    quantization: *const Quantization,
    precision: u8,
    differential: bool,
    samples: []Sample,
    stride: usize,
    zigzag_end: ?u7,
    comptime sequential_bytes: bool,
    ac_axis_bits: if (sequential_bytes) u6 else void,
    comptime adjacent_pairs: bool,
) void {
    const center = @as(i32, 1) << @as(u5, @intCast(precision - 1));
    const midpoint = if (differential) 0 else center;
    const maximum = 2 * center - 1;
    const dc_only = if (zigzag_end) |end| end == 1 else inspect: {
        const Ac = @Vector(64, i16);
        var ac: Ac = block.*;
        ac[0] = 0;
        break :inspect @reduce(.Or, ac) == 0;
    };
    if (dc_only) {
        fillDcBlock(Sample, clip, block[0], quantization[0], midpoint, maximum, samples, stride);
        return;
    }
    const first_horizontal = if (adjacent_pairs) pairedIndex(1) else 1;
    const second_horizontal = if (adjacent_pairs) pairedIndex(2) else 2;
    const first_diagonal = 8 + first_horizontal;
    if (Sample == u8 and zigzag_end != null and zigzag_end.? <= 3 and inverseFirstTwoAc(
        block,
        quantization,
        samples,
        stride,
        adjacent_pairs,
    )) return;
    // The first six zigzag positions reach horizontal frequency two. If all vertical terms in that
    // prefix are zero, one inverse row supplies the entire block.
    if (Sample == u8 and zigzag_end == 6 and block[8] == 0 and block[16] == 0 and
        block[first_diagonal] == 0)
    {
        const dc = @as(i32, block[0]) * quantization[0];
        const first = @as(i32, block[first_horizontal]) * quantization[first_horizontal];
        const second = @as(i32, block[second_horizontal]) * quantization[second_horizontal];
        if (@max(@abs(dc), @abs(first), @abs(second)) <= std.math.maxInt(i16)) {
            const pair: @Vector(2, i16) = .{ @intCast(dc), @intCast(second) };
            const frequencies: Words = std.simd.repeat(8, pair);
            const weights: Words = comptime .{
                basis_scale,
                @intCast(basis(0, 2)),
                basis_scale,
                @intCast(basis(1, 2)),
                basis_scale,
                @intCast(basis(2, 2)),
                basis_scale,
                @intCast(basis(3, 2)),
            };
            const even = sumWordPairs(4, frequencies, weights);
            const odd = firstFrequencyProducts(@intCast(first));
            const row = packInverseWordSamples(even, odd, 15, 0);
            for (0..8) |y| samples[y * stride ..][0..8].* = row;
            return;
        }
    }

    if (Sample == u8 and precision == 8 and (zigzag_end orelse 0) > 3) {
        const axis: ?Axis = if (sequential_bytes)
            // Both orders keep the vertical frequency in the upper three bits.
            if (ac_axis_bits < 8) .horizontal else if (ac_axis_bits & 7 == 0) .vertical else null
        else
            singleAxis(block);
        if (axis) |direction| {
            inverseSingleAxisByte(
                direction,
                block,
                quantization,
                samples,
                stride,
                adjacent_pairs,
                false,
                sequential_bytes,
            );
            return;
        }
    }

    if (Sample == u8 and precision == 8) {
        const use_low_frequency_inverse = prefer_word_products or packed_horizontal_rows == 2;
        if (use_low_frequency_inverse and (zigzag_end orelse 64) <= low_frequency_zigzag_end and
            inverseLowFrequencies(
                block,
                quantization,
                samples,
                stride,
                adjacent_pairs,
            ))
        {
            return;
        }
        const wrote = if (prefer_word_products and sequential_bytes) inverseSequentialWordBlock(
            block,
            quantization,
            samples,
            stride,
            adjacent_pairs,
        ) else if (prefer_word_products or packed_horizontal_rows > 1) inverseWordBlock(
            block,
            quantization,
            samples,
            stride,
        ) else false;
        if (wrote) return;
    }

    if (adjacent_pairs) return inverseUnpaired(
        block,
        quantization,
        samples,
        stride,
        zigzag_end.?,
        ac_axis_bits,
    );

    var rows: [8]Lanes = undefined;
    inline for (0..8) |y| {
        const coefficients: @Vector(8, i16) = block[y * 8 ..][0..8].*;
        const scales: @Vector(8, u16) = quantization[y * 8 ..][0..8].*;
        rows[y] = @as(Lanes, @intCast(coefficients)) * @as(Lanes, @intCast(scales));
    }
    const vertical = inverseVectorAxis(
        rows,
        10,
    ) orelse return inverseWide(Sample, clip, rows, midpoint, maximum, samples, stride);
    if (Sample == u8 and precision == 8 and packed_horizontal_rows > 1 and writePackedInverseRows(
        packed_horizontal_rows,
        vertical,
        samples,
        stride,
    )) return;
    const horizontal = inverseVectorAxis(
        transpose(i32, vertical),
        17,
    ) orelse return inverseWide(Sample, clip, rows, midpoint, maximum, samples, stride);
    writeInverseRows(Sample, clip, horizontal, midpoint, maximum, samples, stride);
}

// Only the checked wider transform needs natural order after the byte word path declines a block.
noinline fn inverseUnpaired(
    block: *const Block,
    quantization: *const Quantization,
    samples: []u8,
    stride: usize,
    zigzag_end: u7,
    ac_axis_bits: u6,
) void {
    @branchHint(.cold);
    const natural = pairCoefficientRows(i16, block.*);
    const steps = pairCoefficientRows(u16, quantization.*);
    inverseSequentialByte(&natural, &steps, samples, stride, zigzag_end, ac_axis_bits, .natural);
}

/// Reconstructs a complete eight-bit block whose only coefficient is DC.
pub inline fn inverseDcByte(coefficient: i16, quantizer: u16, samples: []u8, stride: usize) void {
    fillDcBlock(u8, true, coefficient, quantizer, 128, 255, samples, stride);
}

/// Reconstructs the shared sample level of a complete eight-bit DC-only block.
pub inline fn dcByteLevel(coefficient: i16, quantizer: u16) u8 {
    return sampleValue(u8, true, dcLevel(coefficient, quantizer, 128), 255);
}

inline fn dcLevel(coefficient: i16, quantizer: u16, midpoint: i32) i32 {
    const dc = @as(i32, coefficient) * quantizer;
    return ((dc + 4) >> 3) + midpoint;
}

const Axis = enum { horizontal, vertical };

/// Sample layout of a retained block. A single sample, a repeated row or column, or all 64 samples.
pub const SampleShape = enum(u2) {
    level,
    row,
    column,
    block,

    pub inline fn byteCount(self: SampleShape) usize {
        return switch (self) {
            .level => 1,
            .row, .column => 8,
            .block => 64,
        };
    }
};

/// Reconstructs a checked sequential block with byte-sized quantizer steps into retained samples.
/// Coefficients and quantizers use natural order.
pub fn inverseSequentialCompact(
    block: *const Block,
    quantization: *const Quantization,
    samples: *[64]u8,
    zigzag_end: u7,
    ac_axis_bits: u6,
) SampleShape {
    if (zigzag_end == 1) {
        samples[0] = dcByteLevel(block[0], quantization[0]);
        return .level;
    }
    const axis: ?Axis = if (ac_axis_bits < 8) .horizontal else if (ac_axis_bits & 7 == 0)
        .vertical
    else
        null;
    if (axis) |direction| {
        inverseSingleAxisByte(direction, block, quantization, samples, 8, false, true, true);
        return if (direction == .horizontal) .row else .column;
    }
    if (prefer_word_products) {
        // The checked scan already supplies the occupied axes and byte-sized quantizer steps.
        inverseSequentialByte(block, quantization, samples, 8, zigzag_end, ac_axis_bits, .natural);
    } else {
        inverse(u8, block, quantization, 8, samples, 8, zigzag_end);
    }
    return .block;
}

inline fn singleAxis(block: *const Block) ?Axis {
    // Check the low-frequency corner before testing the rest of the block.
    if (block[9] != 0 or (block[1] != 0 and block[8] != 0)) return null;
    const occupied = occupiedPositions(block.*);
    const first_row: u64 = 0xff;
    const first_column: u64 = 0x0101_0101_0101_0101;
    if (occupied & ~first_row == 0) return .horizontal;
    if (occupied & ~first_column == 0) return .vertical;
    return null;
}

fn inverseSingleAxisByte(
    axis: Axis,
    block: *const Block,
    quantizer: *const Quantization,
    samples: []u8,
    stride: usize,
    comptime adjacent_pairs: bool,
    comptime compact: bool,
    comptime byte_steps: bool,
) void {
    switch (axis) {
        inline else => |direction| {
            var overflow: Words = @splat(0);
            const products = dequantizeWords(
                8,
                axisCoefficients(i16, direction, block),
                axisCoefficients(u16, direction, quantizer),
                &overflow,
                byte_steps,
            );
            if (@reduce(.Or, overflow) == 0) {
                // For a vertical-only block, combine the shifts by ten and five. The first pass's
                // rounding bias remains in the numerator of the combined shift.
                const first_rounding = if (direction == .vertical) 1 << 9 else 0;
                const levels = inverseWordSamples(
                    products,
                    15,
                    first_rounding,
                    adjacent_pairs and direction == .horizontal,
                );
                if (compact) {
                    samples[0..8].* = levels;
                } else if (direction == .horizontal) {
                    for (0..8) |y| samples[y * stride ..][0..8].* = levels;
                } else {
                    inline for (0..8) |y| @memset(samples[y * stride ..][0..8], levels[y]);
                }
                return;
            }
            var frequencies: [8]i64 = undefined;
            inline for (&frequencies, 0..) |*value, i| {
                const across = if (adjacent_pairs) pairedIndex(i) else i;
                const index = if (direction == .horizontal) across else 8 * i;
                value.* = @as(i64, block[index]) * quantizer[index];
            }
            // Horizontal-only terms gain an exact factor of four in the first pass. Cancel it in
            // the final shift. Vertical-only terms keep the first rounding and each row then has
            // only DC, which reduces the second pass to a rounded shift by five.
            const values = inverseAxis(i64, frequencies, if (direction == .horizontal) 15 else 10);
            if (direction == .horizontal) {
                var row: [8]u8 = undefined;
                inline for (
                    &row,
                    values,
                ) |*byte, value| byte.* = sampleValue(u8, true, value + 128, 255);
                if (compact) {
                    samples[0..8].* = row;
                } else {
                    for (0..8) |y| samples[y * stride ..][0..8].* = row;
                }
            } else {
                inline for (values, 0..) |value, y| {
                    const level = sampleValue(u8, true, ((value + 16) >> 5) + 128, 255);
                    if (compact) samples[y] = level else @memset(
                        samples[y * stride ..][0..8],
                        level,
                    );
                }
            }
        },
    }
}

fn axisCoefficients(comptime T: type, comptime axis: Axis, values: *const [64]T) @Vector(8, T) {
    if (axis == .horizontal) return values[0..8].*;
    const column = [8]i32{ 0, 8, 16, 24, 32, 40, 48, 56 };
    return @shuffle(T, @as(@Vector(64, T), values.*), undefined, column);
}

inline fn fillDcBlock(
    comptime Sample: type,
    comptime clip: bool,
    coefficient: i16,
    quantizer: u16,
    midpoint: i32,
    maximum: i32,
    samples: []Sample,
    stride: usize,
) void {
    const level = sampleValue(Sample, clip, dcLevel(coefficient, quantizer, midpoint), maximum);
    for (0..8) |y|
        @memset(samples[y * stride ..][0..8], level);
}

inline fn writeInverseRows(
    comptime Sample: type,
    comptime clip: bool,
    horizontal: [8]Lanes,
    midpoint: i32,
    maximum: i32,
    samples: []Sample,
    stride: usize,
) void {
    for (transpose(i32, horizontal), 0..) |row, y| {
        const shifted = row + @as(Lanes, @splat(midpoint));
        const values = if (clip) @min(
            @max(shifted, @as(Lanes, @splat(0))),
            @as(Lanes, @splat(maximum)),
        ) else shifted;
        samples[y * stride ..][0..8].* = narrowSamples(Sample, values);
    }
}

fn inverseFirstTwoAc(
    block: *const Block,
    quantization: *const Quantization,
    samples: []u8,
    stride: usize,
    comptime adjacent_pairs: bool,
) bool {
    const dc = @as(i32, block[0]) * quantization[0];
    const first_horizontal = if (adjacent_pairs) pairedIndex(1) else 1;
    const across = @as(i32, block[first_horizontal]) * quantization[first_horizontal];
    const down = @as(i32, block[8]) * quantization[8];
    // Signed-word products bound the vertical sum below 2^29 and the horizontal sum below 2^30.
    if (@max(@abs(dc), @abs(across), @abs(down)) > std.math.maxInt(i16)) return false;
    const dc_sum: RowHalf = @splat(dc * basis_scale);
    if (across == 0) {
        // Fold the shifts by ten and five while keeping the first axis's rounding bias.
        const levels = packInverseWordSamples(
            dc_sum,
            firstFrequencyProducts(@intCast(down)),
            15,
            1 << 9,
        );
        inline for (0..8) |y| @memset(samples[y * stride ..][0..8], levels[y]);
        return true;
    }
    const horizontal = firstFrequencyProducts(@intCast(across));
    if (down == 0) {
        const row = packInverseWordSamples(dc_sum, horizontal, 15, 0);
        for (0..8) |y| samples[y * stride ..][0..8].* = row;
        return true;
    }
    const vertical = firstFrequencyProducts(@intCast(down));
    const biased_dc = dc_sum + @as(RowHalf, @splat(1 << 9));
    const shift: @Vector(4, u5) = @splat(10);
    const top = (biased_dc + vertical) >> shift;
    const bottom = (biased_dc - vertical) >> shift;
    // The first pass multiplies the horizontal AC by four. Cancel that exact factor from the
    // horizontal numerator and rounding shift.
    inline for (0..4) |y| {
        samples[y * stride ..][0..8].* = packInverseWordSamples(
            @splat(top[y] * (basis_scale / 4)),
            horizontal,
            15,
            0,
        );
        samples[(7 - y) * stride ..][0..8].* = packInverseWordSamples(
            @splat(bottom[y] * (basis_scale / 4)),
            horizontal,
            15,
            0,
        );
    }
    return true;
}

inline fn firstFrequencyProducts(coefficient: i16) RowHalf {
    const coefficients: Words = @splat(coefficient);
    const weights: Words = comptime .{
        @intCast(basis(0, 1)),
        0,
        @intCast(basis(1, 1)),
        0,
        @intCast(basis(2, 1)),
        0,
        @intCast(basis(3, 1)),
        0,
    };
    return sumWordPairs(4, coefficients, weights);
}

fn narrowSamples(comptime Sample: type, values: Lanes) @Vector(8, Sample) {
    // Narrow unsigned lanes. A signed-to-byte vector cast can saturate at 127 on baseline x86.
    const unsigned: @Vector(8, u32) = @bitCast(values);
    return @truncate(unsigned);
}

fn sampleValue(comptime Sample: type, comptime clip: bool, value: i64, maximum: i64) Sample {
    return if (clip) @intCast(std.math.clamp(
        value,
        0,
        maximum,
    )) else @truncate(@as(u64, @bitCast(value)));
}

fn fitsAxis(rows: [8]Lanes) bool {
    var low: Lanes = @splat(0);
    var high: Lanes = @splat(0);
    inline for (rows) |row| {
        low = @min(low, row);
        high = @max(high, row);
    }
    return @reduce(
        .And,
        low >= @as(Lanes, @splat(-narrow_limit)),
    ) and @reduce(.And, high <= @as(Lanes, @splat(narrow_limit)));
}

fn inverseWide(
    comptime Sample: type,
    comptime clip: bool,
    coefficients: [8]Lanes,
    midpoint: i32,
    maximum: i32,
    samples: []Sample,
    stride: usize,
) void {
    var vertical: [8][8]i64 = undefined;
    inline for (0..8) |x| {
        var column: [8]i64 = undefined;
        for (&column, coefficients) |*value, row| value.* = row[x];
        for (inverseAxis(i64, column, 10), 0..) |value, y| vertical[y][x] = value;
    }
    for (vertical, 0..) |row, y| {
        for (inverseAxis(i64, row, 17), 0..) |value, x| {
            samples[y * stride + x] = sampleValue(Sample, clip, value + midpoint, maximum);
        }
    }
}

fn basis(comptime position: usize, comptime frequency: usize) i32 {
    if (frequency == 0) return basis_scale;
    const angle = @as(f64, @floatFromInt((2 * position + 1) * frequency)) * std.math.pi / 16;
    return @intFromFloat(@round(@sqrt(2.0) * @cos(angle) * basis_scale));
}

fn constant(comptime T: type, comptime value: i32) T {
    return if (T == Lanes) @splat(value) else value;
}

fn rounded(comptime T: type, value: T, comptime shift: u5) T {
    const biased = value + constant(T, 1 << (shift - 1));
    return if (T == Lanes) biased >> @as(@Vector(8, u5), @splat(shift)) else biased >> shift;
}

fn inverseAxis(comptime T: type, frequencies: [8]T, comptime shift: u5) [8]T {
    // Reflected spatial positions share the even-frequency sum and negate the odd sum. The four
    // even terms reduce to two DC/4 combinations and two rotations of frequencies 2 and 6.
    const low = (frequencies[0] + frequencies[4]) * constant(T, basis_scale);
    const high = (frequencies[0] - frequencies[4]) * constant(T, basis_scale);
    const first = frequencies[2] * constant(
        T,
        basis(0, 2),
    ) + frequencies[6] * constant(T, basis(0, 6));
    const second = frequencies[2] * constant(
        T,
        basis(1, 2),
    ) + frequencies[6] * constant(T, basis(1, 6));
    const even = [4]T{ low + first, high + second, high - second, low - first };
    var positions: [8]T = undefined;
    inline for (0..4) |position| {
        const odd = frequencies[1] * constant(
            T,
            basis(position, 1),
        ) + frequencies[3] * constant(
            T,
            basis(position, 3),
        ) + frequencies[5] * constant(
            T,
            basis(position, 5),
        ) + frequencies[7] * constant(T, basis(position, 7));
        positions[position] = rounded(T, even[position] + odd, shift);
        positions[7 - position] = rounded(T, even[position] - odd, shift);
    }
    return positions;
}

const Words = @Vector(8, i16);
const WordPairs = @Vector(16, i16);
// On x86 without AVX, one register holds the signed input pairs for four dot products.
const prefer_word_products = builtin.cpu.has(.x86, .sse2) and !builtin.cpu.has(.x86, .avx);

const packed_horizontal_rows = switch (builtin.cpu.arch) {
    .x86, .x86_64 => if (std.Target.x86.featureSetHas(
        builtin.cpu.features,
        .avx512bw,
    )) 4 else if (std.Target.x86.featureSetHas(builtin.cpu.features, .avx2)) 2 else 1,
    else => 1,
};

// Pack independent rows into each dot product. Every rounded vertical value must fit a signed word.
// Check the whole block before writing any samples.
fn writePackedInverseRows(
    comptime rows_per_vector: usize,
    vertical: [8]Lanes,
    samples: []u8,
    stride: usize,
) bool {
    const GroupLanes = @Vector(8 * rows_per_vector, i32);
    const HalfGroup = @Vector(4 * rows_per_vector, i32);
    const GroupWords = @Vector(8 * rows_per_vector, i16);
    const minimum: GroupLanes = @splat(std.math.minInt(i16));
    const maximum: GroupLanes = @splat(std.math.maxInt(i16));
    var range_bits: GroupLanes = @splat(0);
    var groups: [8 / rows_per_vector]GroupWords = undefined;
    inline for (&groups, 0..) |*group, i| {
        const rows: GroupLanes = @bitCast(vertical[i * rows_per_vector ..][0..rows_per_vector].*);
        // A signed word biased by 32768 occupies only the bottom sixteen bits.
        range_bits |= rows +% @as(GroupLanes, @splat(32768));
        group.* = @truncate(@min(@max(rows, minimum), maximum));
    }
    const outside: GroupLanes = @splat(~@as(i32, 65535));
    if (!@reduce(.And, (range_bits & outside) == @as(GroupLanes, @splat(0)))) return false;

    const rounding_and_level_shift = (1 << 16) + (128 << 17);
    // In the four-row kernel, add the offset once for each pair of reflected samples.
    const share_rounding = rows_per_vector == 4;
    const pair_bias: HalfGroup = @splat(if (share_rounding) rounding_and_level_shift else 0);
    const sample_bias: HalfGroup = @splat(if (share_rounding) 0 else rounding_and_level_shift);
    const shifts: @Vector(4 * rows_per_vector, u5) = @splat(17);
    comptime {
        // A signed-word row has at most eight products plus the rounding and level shift.
        const maximum_sum = 32768 * 8 * basis_maximum + rounding_and_level_shift;
        std.debug.assert(maximum_sum <= std.math.maxInt(i32));
        std.debug.assert(maximum_sum >> 17 <= std.math.maxInt(i16));
    }
    // Put the left half and its reflected right half next to each other for each row.
    const spatial_order: [8 * rows_per_vector]i32 = comptime indices: {
        var indices: [8 * rows_per_vector]i32 = undefined;
        for (0..rows_per_vector) |row| {
            for (0..4) |column| {
                const index: i32 = @intCast(row * 4 + column);
                indices[row * 8 + column] = index;
                indices[row * 8 + 7 - column] = ~index;
            }
        }
        break :indices indices;
    };
    for (groups, 0..) |frequencies, group| {
        const y = group * rows_per_vector;
        const dc_and_fourth = inverseRowPair(rows_per_vector, frequencies, 0, 4);
        const even = dc_and_fourth + inverseRowPair(rows_per_vector, frequencies, 2, 6) + pair_bias;
        const low_odds = inverseRowPair(rows_per_vector, frequencies, 1, 3);
        const odd = low_odds + inverseRowPair(rows_per_vector, frequencies, 5, 7);
        const left = (even + odd + sample_bias) >> shifts;
        const right = (even - odd + sample_bias) >> shifts;
        const values = @shuffle(i32, left, right, spatial_order);
        // AVX2 packs signed words directly to unsigned bytes. The shifted samples fit in i16.
        const Levels = if (rows_per_vector == 2) GroupWords else GroupLanes;
        const levels: Levels = if (rows_per_vector == 2) @truncate(values) else values;
        const clamped = @min(@max(levels, @as(Levels, @splat(0))), @as(Levels, @splat(255)));
        const bytes: @Vector(8 * rows_per_vector, u8) = @intCast(clamped);
        const packed_rows: [rows_per_vector][8]u8 = @bitCast(bytes);
        inline for (packed_rows, 0..) |row, i| {
            samples[(y + i) * stride ..][0..8].* = row;
        }
    }
    return true;
}

const reuse_unit_quantization = prefer_word_products or packed_horizontal_rows == 4;
const unit_quantization: Quantization = @splat(1);

/// Share the unit table so the byte inverse can reuse the coefficients as dequantized words.
pub fn prepareByteQuantization(quantization: *const Quantization) *const Quantization {
    if (reuse_unit_quantization and std.mem.allEqual(
        u16,
        quantization,
        1,
    )) return &unit_quantization;
    return quantization;
}

// Dequantized products up to this magnitude keep the rounded vertical results in signed words.
const sequential_product_limit = 1 << 10;

comptime {
    for (0..8) |position| {
        var weight_sum: u32 = 0;
        for (0..8) |frequency| weight_sum += @abs(basis(position, frequency));
        std.debug.assert(
            (sequential_product_limit * weight_sum + 512) >> 10 <= std.math.maxInt(i16),
        );
    }
}

// Keep the transform separate from the entropy replay loop.
noinline fn inverseSequentialWordBlock(
    block: *const Block,
    quantization: *const Quantization,
    samples: []u8,
    stride: usize,
    comptime adjacent_pairs: bool,
) bool {
    var frequencies: [8]Words = undefined;
    var outside: Words = @splat(0);
    if (quantization == &unit_quantization) {
        // Unit steps preserve the checked ten-bit AC magnitudes. DC has its own predictor range.
        if (block[0] < -sequential_product_limit or block[0] > sequential_product_limit) {
            @branchHint(.cold);
            if (adjacent_pairs) return false;
            return @call(
                .never_inline,
                inverseWordBlock,
                .{ block, quantization, samples, stride },
            );
        }
        inline for (&frequencies, 0..) |*row, index| {
            row.* = block[index * 8 ..][0..8].*;
        }
    } else {
        inline for (&frequencies, 0..) |*row, index| {
            const coefficients: Words = block[index * 8 ..][0..8].*;
            const steps: @Vector(8, u16) = quantization[index * 8 ..][0..8].*;
            const factors: Words = @bitCast(steps);
            std.debug.assert(@reduce(.And, steps <= @as(@TypeOf(steps), @splat(255))));
            if (comptime builtin.cpu.has(.x86, .ssse3)) {
                // The rounded high word of coefficient * (step * 16) is (product + 1024) >> 11. It
                // is zero exactly when the dequantized product is in [-1024, 1023].
                const scaled = factors << @splat(4);
                // Produce both words together to release the inputs before the block-wide check.
                var low: Words = undefined;
                const range = asm (
                    \\pmullw %[coefficients], %[low]
                    \\pmulhrsw %[coefficients], %[range]
                    : [range] "=x" (-> Words),
                      [low] "=&x" (low),
                    : [scaled] "0" (scaled),
                      [steps] "1" (factors),
                      [coefficients] "x" (coefficients),
                );
                outside |= range;
                row.* = low;
            } else {
                // Scaling the steps by 64 gives the product shifted right by ten in the high word.
                // Compare it with the sign extension of the low word to prove the range.
                const scaled = factors << @splat(6);
                const product = @as(Lanes, @intCast(coefficients)) * @as(Lanes, @intCast(scaled));
                const high: Words = @truncate(product >> @splat(16));
                row.* = coefficients *% factors;
                outside |= high ^ (row.* >> @splat(15));
            }
        }
    }
    if (@reduce(.Or, outside) != 0) {
        @branchHint(.cold);
        if (adjacent_pairs) return false;
        return @call(.never_inline, inverseWordBlock, .{ block, quantization, samples, stride });
    }
    inverseWordRows(
        frequencies,
        10,
        .bounded_samples,
        .{ .bytes = samples, .stride = stride },
        adjacent_pairs,
    );
    return true;
}

fn inverseWordBlock(
    block: *const Block,
    quantization: *const Quantization,
    samples: []u8,
    stride: usize,
) bool {
    // AVX2 can dequantize and check two rows of signed words at a time.
    const coefficients_per_group = if (packed_horizontal_rows > 1) 16 else 8;
    const Coefficients = @Vector(coefficients_per_group, i16);
    const Steps = @Vector(coefficients_per_group, u16);
    var groups: [64 / coefficients_per_group]Coefficients = undefined;
    if (reuse_unit_quantization and quantization == &unit_quantization) {
        // Unit steps preserve the signed-word range of the coefficients.
        inline for (&groups, 0..) |*group, index| {
            const offset = index * coefficients_per_group;
            group.* = block[offset..][0..coefficients_per_group].*;
        }
    } else {
        var overflow: Coefficients = @splat(0);
        inline for (&groups, 0..) |*group, index| {
            const offset = index * coefficients_per_group;
            const coefficients: Coefficients = block[offset..][0..coefficients_per_group].*;
            const steps: Steps = quantization[offset..][0..coefficients_per_group].*;
            group.* = dequantizeWords(
                coefficients_per_group,
                coefficients,
                steps,
                &overflow,
                false,
            );
        }
        if (@reduce(.Or, overflow) != 0) return false;
    }

    const frequencies: [8]Words = @bitCast(groups);
    if (packed_horizontal_rows > 1) return writePackedInverseRows(
        packed_horizontal_rows,
        inverseWordRows(frequencies, 10, .intermediate, {}, false),
        samples,
        stride,
    );

    const rows = inverseWordRows(frequencies, 10, .samples, {}, false) orelse return false;
    for (rows, 0..) |row, y| {
        samples[y * stride ..][0..8].* = @bitCast(row);
    }
    return true;
}

const FourWords = @Vector(4, i16);

// These entries occupy only the first four frequencies on each axis.
const low_frequency_zigzag_end = 10;

comptime {
    for (zigzag[0..low_frequency_zigzag_end]) |index|
        std.debug.assert(index / 8 < 4 and index % 8 < 4);
}

// Compute the vertical inverse for four frequency columns. Keep the horizontal pairs adjacent so
// the second axis can broadcast each pair with one shuffle.
fn inverseLowFrequencies(
    block: *const Block,
    quantization: *const Quantization,
    samples: []u8,
    stride: usize,
    comptime adjacent_pairs: bool,
) bool {
    var products: [2]Words = undefined;
    var overflow: Words = @splat(0);
    inline for (&products, 0..) |*row, pair| {
        const offset = pair * 16;
        const a: FourWords = block[offset..][0..4].*;
        const b: FourWords = block[offset + 8 ..][0..4].*;
        const qa: @Vector(4, u16) = quantization[offset..][0..4].*;
        const qb: @Vector(4, u16) = quantization[offset + 8 ..][0..4].*;
        // Arrange each row as the two horizontal pairs (0, 2) and (1, 3).
        const indices = if (adjacent_pairs) [8]i32{
            0, 1, 2, 3, -1, -2, -3, -4,
        } else [8]i32{ 0, 2, 1, 3, -1, -3, -2, -4 };
        row.* = dequantizeWords(
            8,
            @shuffle(i16, a, b, indices),
            @shuffle(u16, qa, qb, indices),
            &overflow,
            false,
        );
    }
    if (@reduce(.Or, overflow) != 0) return false;

    const evens = @shuffle(i16, products[0], products[1], [8]i32{ 0, -1, 1, -2, 2, -3, 3, -4 });
    const odds = @shuffle(i16, products[0], products[1], [8]i32{ 4, -5, 5, -6, 6, -7, 7, -8 });
    var reflected_rows: [4]Words = undefined;
    var range_bits: RowHalf = @splat(0);
    inline for (&reflected_rows, 0..) |*rows, y| {
        const even = lowFrequencyPair(evens, basis_scale, basis(y, 2));
        const odd = lowFrequencyPair(odds, basis(y, 1), basis(y, 3));
        const bias: RowHalf = @splat(512);
        const shift: @Vector(4, u5) = @splat(10);
        const top = (even + odd + bias) >> shift;
        const bottom = (even - odd + bias) >> shift;
        // Bits above the biased word range signal a result that needs the wider inverse.
        const word_bias: RowHalf = @splat(32768);
        range_bits |= (top +% word_bias) | (bottom +% word_bias);
        const pair = @shuffle(i32, top, bottom, [8]i32{ 0, 1, 2, 3, -1, -2, -3, -4 });
        const minimum: Lanes = @splat(std.math.minInt(i16));
        const maximum: Lanes = @splat(std.math.maxInt(i16));
        rows.* = @truncate(@min(@max(pair, minimum), maximum));
    }
    if (@as(u32, @bitCast(@reduce(.Or, range_bits))) > 65535) return false;

    for (reflected_rows, 0..) |rows, y| {
        const top = @shuffle(i16, rows, undefined, [8]i32{ 0, 1, 2, 3, 0, 1, 2, 3 });
        const bottom = @shuffle(i16, rows, undefined, [8]i32{ 4, 5, 6, 7, 4, 5, 6, 7 });
        samples[y * stride ..][0..8].* = inverseLowFrequencyRow(top);
        samples[(7 - y) * stride ..][0..8].* = inverseLowFrequencyRow(bottom);
    }
    return true;
}

inline fn lowFrequencyPair(rows: Words, comptime first: i16, comptime second: i16) RowHalf {
    return sumWordPairs(4, rows, .{ first, second, first, second, first, second, first, second });
}

inline fn inverseLowFrequencyRow(frequencies: Words) @Vector(8, u8) {
    return packInverseWordSamples(
        inverseRowPairAt(1, frequencies, 0, 2, 0, 1),
        inverseRowPairAt(1, frequencies, 1, 3, 2, 3),
        17,
        0,
    );
}

inline fn dequantizeWords(
    comptime count: usize,
    coefficients: @Vector(count, i16),
    quantization: @Vector(count, u16),
    overflow: *@Vector(count, i16),
    comptime byte_steps: bool,
) @Vector(count, i16) {
    const Narrow = @Vector(count, i16);
    const Wide = @Vector(count, i32);
    // The high half of a fitting product is the sign extension of its low half. A quantizer that
    // fits in a byte already has a clear sign bit.
    const scales: Narrow = @bitCast(quantization);
    const product = @as(Wide, @intCast(coefficients)) * @as(Wide, @intCast(scales));
    const low: Narrow = @truncate(product);
    const high: Narrow = @truncate(product >> @splat(16));
    const step_overflow: Narrow = if (byte_steps) @splat(0) else scales >> @splat(15);
    if (byte_steps) std.debug.assert(@reduce(
        .And,
        quantization <= @as(@Vector(count, u16), @splat(std.math.maxInt(u8))),
    ));
    overflow.* |= (high ^ (low >> @splat(15))) | step_overflow;
    return low;
}

const RowHalf = @Vector(4, i32);

// Form the first four spatial samples and their reflections on one axis.
fn inverseWordSamples(
    frequencies: Words,
    comptime shift: u5,
    comptime first_rounding: i32,
    comptime adjacent_pairs: bool,
) @Vector(8, u8) {
    if (prefer_word_products) {
        // Arrange frequencies as 0, 2, 1, 3, 4, 6, 5, 7 for adjacent dot-product pairs. Keep the
        // shuffle after the signed-word pack. Moving it before the pack can make LLVM lower the
        // saturation to separate comparisons and masks.
        const pairs = if (adjacent_pairs)
            frequencies
        else
            asm ("pshuflw $0xd8, %[input], %[out]\npshufhw $0xd8, %[out], %[out]"
                : [out] "=x" (-> Words),
                : [input] "x" (frequencies),
            );
        const even_low = inverseRowPairAt(1, pairs, 0, 2, 0, 1);
        const odd_low = inverseRowPairAt(1, pairs, 1, 3, 2, 3);
        const even_high = inverseRowPairAt(1, pairs, 4, 6, 4, 5);
        const odd_high = inverseRowPairAt(1, pairs, 5, 7, 6, 7);
        return packInverseWordSamples(
            even_low + even_high,
            odd_low + odd_high,
            shift,
            first_rounding,
        );
    }
    const even = inverseRowPair(1, frequencies, 0, 4) + inverseRowPair(1, frequencies, 2, 6);
    const odd = inverseRowPair(1, frequencies, 1, 3) + inverseRowPair(1, frequencies, 5, 7);
    return packInverseWordSamples(even, odd, shift, first_rounding);
}

inline fn packInverseWordSamples(
    even: RowHalf,
    odd: RowHalf,
    comptime shift: u5,
    comptime first_rounding: i32,
) @Vector(8, u8) {
    const level_shift = 128 << shift;
    const offset = (1 << (shift - 1)) + level_shift + first_rounding;
    comptime {
        // A reflected sample uses the same weight magnitudes as its partner.
        for (0..4) |position| {
            var weight_sum: i64 = 0;
            for (0..8) |frequency| weight_sum += @abs(basis(position, frequency));
            const bound = 32768 * weight_sum + offset;
            std.debug.assert(bound <= std.math.maxInt(i32));
            std.debug.assert(bound >> shift <= std.math.maxInt(i16));
        }
    }
    const bias: RowHalf = @splat(offset);
    const shifts: @Vector(4, u5) = @splat(shift);
    // Add the rounding bias to the common even sum before reflecting the samples.
    const biased_even = if (prefer_word_products) even + bias else even;
    const sample_bias = if (prefer_word_products) @as(RowHalf, @splat(0)) else bias;
    const left = (biased_even + odd + sample_bias) >> shifts;
    const right = (biased_even - odd + sample_bias) >> shifts;
    if (prefer_word_products) {
        // The rounded values fit signed words. Then one unsigned byte pack clips to 0–255.
        const reflected = @shuffle(i32, right, undefined, [4]i32{ 3, 2, 1, 0 });
        const Bytes = @Vector(16, u8);
        const samples = asm ("packssdw %[right], %[result]\npackuswb %[result], %[result]"
            : [result] "=x" (-> Bytes),
            : [left] "0" (left),
              [right] "x" (reflected),
        );
        return @shuffle(u8, samples, undefined, [8]i32{ 0, 1, 2, 3, 4, 5, 6, 7 });
    }
    const row: Words = @truncate(@shuffle(i32, left, right, [8]i32{ 0, 1, 2, 3, -4, -3, -2, -1 }));
    const clipped: Words = @min(@max(row, @as(Words, @splat(0))), @as(Words, @splat(255)));
    return @truncate(@as(@Vector(8, u16), @bitCast(clipped)));
}

inline fn inverseRowPair(
    comptime rows_per_vector: usize,
    frequencies: @Vector(8 * rows_per_vector, i16),
    comptime first: usize,
    comptime second: usize,
) @Vector(4 * rows_per_vector, i32) {
    return inverseRowPairAt(rows_per_vector, frequencies, first, second, first, second);
}

inline fn inverseRowPairAt(
    comptime rows_per_vector: usize,
    frequencies: @Vector(8 * rows_per_vector, i16),
    comptime first: usize,
    comptime second: usize,
    comptime at: i32,
    comptime following: i32,
) @Vector(4 * rows_per_vector, i32) {
    const factors: @TypeOf(frequencies) = comptime weights: {
        var lanes: @TypeOf(frequencies) = undefined;
        for (0..4 * rows_per_vector) |x| {
            lanes[2 * x] = basis(x % 4, first);
            lanes[2 * x + 1] = basis(x % 4, second);
        }
        break :weights lanes;
    };
    const indices: [8 * rows_per_vector]i32 = comptime pairs: {
        var lanes: [8 * rows_per_vector]i32 = undefined;
        for (0..4 * rows_per_vector) |x| {
            const row: i32 = @intCast(x / 4 * 8);
            lanes[2 * x] = row + at;
            lanes[2 * x + 1] = row + following;
        }
        break :pairs lanes;
    };
    const pairs = @shuffle(i16, frequencies, undefined, indices);
    return sumWordPairs(4 * rows_per_vector, pairs, factors);
}

fn inverseVectorAxis(frequencies: [8]Lanes, comptime shift: u5) ?[8]Lanes {
    if (prefer_word_products) {
        var words: [8]Words = undefined;
        var excess: Lanes = @splat(0);
        inline for (frequencies, &words) |row, *word| {
            const packed_row: Words = @truncate(row);
            word.* = packed_row;
            excess |= row ^ @as(Lanes, @intCast(packed_row));
        }
        if (@reduce(.Or, excess) == 0) {
            return inverseWordRows(words, shift, .intermediate, {}, false);
        }
    }
    if (!fitsAxis(frequencies)) return null;
    return inverseAxis(Lanes, frequencies, shift);
}

const WordRowOutput = enum { intermediate, samples, bounded_samples };

const SampleRows = struct { bytes: []u8, stride: usize };

fn inverseWordRows(
    frequencies: [8]Words,
    comptime shift: u5,
    comptime output: WordRowOutput,
    destination: if (output == .bounded_samples) SampleRows else void,
    comptime adjacent_pairs: bool,
) switch (output) {
    .intermediate => [8]Lanes,
    .samples => ?[8]u64,
    .bounded_samples => void,
} {
    // Each input fits i16. Eight products with the largest cosine weight fit i32.
    const dc_after_rounding = output == .bounded_samples;
    const dc_and_fourth = interleaveWords(frequencies[0], frequencies[4]);
    // The DC and fourth-frequency weights have magnitudes four times the first-axis rounding scale.
    // With bounded products, both their contribution and the remaining rounded sum fit in words.
    if (dc_after_rounding) comptime {
        std.debug.assert(basis_scale == 4 << shift);
        std.debug.assert(8 * sequential_product_limit <= std.math.maxInt(i16));
    };
    const dc_shift: @Vector(8, u4) = @splat(2);
    const dc_plus_fourth: Words = if (dc_after_rounding) (frequencies[0] +% frequencies[4]) <<
        dc_shift else @splat(
        0,
    );
    const dc_minus_fourth: Words = if (dc_after_rounding) (frequencies[0] -% frequencies[4]) <<
        dc_shift else @splat(
        0,
    );
    const even_pair = interleaveWords(frequencies[2], frequencies[6]);
    const odd_low = interleaveWords(frequencies[1], frequencies[3]);
    const odd_high = interleaveWords(frequencies[5], frequencies[7]);
    const bias = 1 << (shift - 1);
    // Share the rounding bias when it improves the packed output schedule.
    const share_rounding = packed_horizontal_rows == 4 or output == .bounded_samples;
    const pair_bias: Lanes = @splat(if (share_rounding) bias else 0);
    const sample_bias: Lanes = @splat(if (share_rounding) 0 else bias);
    const shifts: @Vector(8, u5) = @splat(shift);
    const low = if (dc_after_rounding) pair_bias else dotPair(
        dc_and_fourth,
        basis_scale,
        basis_scale,
    ) + pair_bias;
    const high = if (dc_after_rounding) pair_bias else dotPair(
        dc_and_fourth,
        basis_scale,
        -basis_scale,
    ) + pair_bias;
    const first = dotPair(even_pair, basis(0, 2), basis(0, 6));
    const second = dotPair(even_pair, basis(1, 2), basis(1, 6));
    const even = [4]Lanes{ low + first, high + second, high - second, low - first };
    var rows: switch (output) {
        .intermediate => [8]Lanes,
        .samples => [8]u64,
        .bounded_samples => void,
    } = undefined;
    const minimum: Lanes = @splat(std.math.minInt(i16));
    const maximum: Lanes = @splat(std.math.maxInt(i16));
    const range_bias: Lanes = @splat(32768);
    var range_bits: Lanes = @splat(0);
    inline for (0..4) |x| {
        const odd = dotPair(
            odd_low,
            basis(x, 1),
            basis(x, 3),
        ) + dotPair(odd_high, basis(x, 5), basis(x, 7));
        const top = (even[x] + odd + sample_bias) >> shifts;
        const bottom = (even[x] - odd + sample_bias) >> shifts;
        if (output != .intermediate) {
            // Keep the reflected rows live through both axes. A proven first-axis bound lets the
            // byte path store each pair immediately.
            if (output == .samples) range_bits |= (top +% range_bias) | (bottom +% range_bias);
            const dc_and_fourth_offset = if (x == 0 or x == 3) dc_plus_fourth else dc_minus_fourth;
            const top_words = @as(
                Words,
                @truncate(@min(@max(top, minimum), maximum)),
            ) +% dc_and_fourth_offset;
            const bottom_words = @as(
                Words,
                @truncate(@min(@max(bottom, minimum), maximum)),
            ) +% dc_and_fourth_offset;
            const first_row = inverseWordSamples(top_words, 17, 0, adjacent_pairs);
            const last_row = inverseWordSamples(bottom_words, 17, 0, adjacent_pairs);
            if (output == .bounded_samples) {
                destination.bytes[x * destination.stride ..][0..8].* = first_row;
                destination.bytes[(7 - x) * destination.stride ..][0..8].* = last_row;
            } else {
                rows[x] = @bitCast(first_row);
                rows[7 - x] = @bitCast(last_row);
            }
        } else {
            rows[x] = top;
            rows[7 - x] = bottom;
        }
    }
    if (output == .bounded_samples) return;
    if (output == .samples and @as(u32, @bitCast(@reduce(.Or, range_bits))) > 65535) return null;
    return rows;
}

inline fn interleaveWords(first: Words, second: Words) WordPairs {
    return @shuffle(
        i16,
        first,
        second,
        [16]i32{ 0, -1, 1, -2, 2, -3, 3, -4, 4, -5, 5, -6, 6, -7, 7, -8 },
    );
}

inline fn dotPair(values: WordPairs, comptime first: i16, comptime second: i16) Lanes {
    const factors: WordPairs = .{
        first, second, first, second, first, second, first, second, first, second, first, second,
        first, second, first, second,
    };
    return sumWordPairs(8, values, factors);
}

inline fn sumWordPairs(
    comptime lanes: usize,
    values: @Vector(2 * lanes, i16),
    factors: @Vector(2 * lanes, i16),
) @Vector(lanes, i32) {
    const WidePairs = @Vector(2 * lanes, i32);
    const products = @as(WidePairs, @intCast(values)) * @as(WidePairs, @intCast(factors));
    const terms = std.simd.deinterlace(2, products);
    return terms[0] + terms[1];
}

test "packed inverse rows preserve reflection, rounding and row padding" {
    const stride = 11;
    var vertical: [8]Lanes = undefined;
    const untouched: [8 * stride]u8 = @splat(0xa5);
    var expected = untouched;
    for (&vertical, 0..) |*row, y| {
        var coefficients: [8]i64 = undefined;
        for (&coefficients, 0..) |*value, x| {
            const position: i64 = @intCast(8 * y + x);
            const small = @rem(position * 877, 3571) - 1785;
            const limit: i64 = if (x % 2 == y % 2) std.math.minInt(i16) else std.math.maxInt(i16);
            value.* = if (y < 6) small else limit;
        }
        row.* = @intCast(@as(@Vector(8, i64), coefficients));
        for (inverseAxis(i64, coefficients, 17), 0..) |value, x| {
            expected[y * stride + x] = sampleValue(u8, true, value + 128, 255);
        }
    }

    inline for ([_]usize{ 2, 4 }) |rows_per_vector| {
        var actual = untouched;
        try std.testing.expect(writePackedInverseRows(rows_per_vector, vertical, &actual, stride));
        try std.testing.expectEqual(expected, actual);

        var large = vertical;
        large[7][6] = 32768;
        actual = untouched;
        try std.testing.expect(!writePackedInverseRows(rows_per_vector, large, &actual, stride));
        try std.testing.expectEqual(untouched, actual);
        large[7][6] = -32769;
        try std.testing.expect(!writePackedInverseRows(rows_per_vector, large, &actual, stride));
        try std.testing.expectEqual(untouched, actual);
    }
}

test "signed-word products preserve both inverse axis roundings" {
    var words: [8]Words = undefined;
    var expanded: [8]Lanes = undefined;
    for (&words, &expanded, 0..) |*row, *wide, y| {
        var values: [8]i16 = undefined;
        for (
            &values,
            0..,
        ) |*value, x| value.* = @bitCast(@as(u16, @truncate(9037 * y + 17093 * x + 32768)));
        row.* = values;
        wide.* = @intCast(row.*);
    }
    inline for ([_]u5{ 10, 17 }) |shift| {
        try std.testing.expectEqual(
            inverseAxis(Lanes, expanded, shift),
            inverseWordRows(words, shift, .intermediate, {}, false),
        );
    }
    for (words) |row| {
        const frequencies: [8]i32 = @as(Lanes, @intCast(row));
        const spatial = inverseAxis(i32, frequencies, 17);
        var expected: [8]u8 = undefined;
        for (&expected, spatial) |*byte, value| byte.* = sampleValue(u8, true, value + 128, 255);
        try std.testing.expectEqual(expected, @as([8]u8, inverseWordSamples(row, 17, 0, false)));
    }
}

test "the low-frequency inverse keeps both rounding steps and byte clipping" {
    const coefficients = [_]i16{ -211, 59, -63, 121, 172, -135, 81, -77, 103, 129 };
    var block: Block = @splat(0);
    var quantization: Quantization = @splat(1);
    for (zigzag[0..low_frequency_zigzag_end], coefficients, 2..) |index, value, step| {
        block[index] = value;
        quantization[index] = @intCast(step);
    }

    var frequencies: [8]Lanes = undefined;
    for (&frequencies, 0..) |*row, y| {
        const start = y * 8;
        const values: Words = block[start..][0..8].*;
        const scales: @Vector(8, u16) = quantization[start..][0..8].*;
        row.* = @as(Lanes, @intCast(values)) * @as(Lanes, @intCast(scales));
    }
    var expected: [64]u8 = undefined;
    inverseWide(u8, true, frequencies, 128, 255, &expected, 8);
    var samples: [64]u8 = undefined;
    try std.testing.expect(inverseLowFrequencies(&block, &quantization, &samples, 8, false));
    try std.testing.expectEqual(expected, samples);
    if (prefer_word_products) {
        const paired = pairCoefficientRows(i16, block);
        const steps = pairCoefficientRows(u16, quantization);
        try std.testing.expect(inverseLowFrequencies(&paired, &steps, &samples, 8, true));
        try std.testing.expectEqual(expected, samples);
    }
}

test "the word inverse leaves large products and intermediate values to the general transform" {
    const cases = [_]struct {
        dc: i16,
        step: u16,
    }{ .{ .dc = 20_000, .step = 2 }, .{ .dc = 10_000, .step = 1 }, .{ .dc = 1, .step = 65_535 } };
    for (cases) |case| {
        var coefficients: Block = @splat(0);
        coefficients[0] = case.dc;
        var quantization: Quantization = @splat(1);
        quantization[0] = case.step;
        const guard: [64]u8 = @splat(0xa5);
        var samples = guard;
        try std.testing.expect(!inverseWordBlock(&coefficients, &quantization, &samples, 8));
        try std.testing.expectEqual(guard, samples);
        try std.testing.expect(!inverseLowFrequencies(
            &coefficients,
            &quantization,
            &samples,
            8,
            false,
        ));
        try std.testing.expectEqual(guard, samples);
    }
    var coefficients: Block = @splat(0);
    coefficients[62] = -219;
    var quantization: Quantization = @splat(1);
    quantization[62] = 200;
    const guard: [64]u8 = @splat(0xa5);
    var samples = guard;
    try std.testing.expect(!inverseWordBlock(&coefficients, &quantization, &samples, 8));
    try std.testing.expectEqual(guard, samples);
}

test "the sequential inverse preserves samples and padding at its product bounds" {
    const stride = 11;
    const cases = [_]struct {
        dc: i16,
        ac: i16,
        step: u16,
    }{
        .{ .dc = -1024, .ac = 1023, .step = 1 },
        .{ .dc = 1024, .ac = -1023, .step = 1 },
        .{ .dc = 1025, .ac = -1023, .step = 1 },
        .{ .dc = -40, .ac = -8, .step = 128 },
        .{ .dc = 40, .ac = 8, .step = 128 },
        .{ .dc = 50, .ac = -9, .step = 128 },
        .{ .dc = -30, .ac = 1023, .step = 255 },
    };
    for (cases) |case| {
        var block: Block = @splat(0);
        block[0] = case.dc;
        // The fourth vertical frequency adds to DC for two row pairs and subtracts for the others.
        block[32] = -1023;
        block[10] = 17;
        block[63] = case.ac;
        var quantization: Quantization = @splat(1);
        quantization[63] = case.step;
        if (case.step != 1) quantization[10] = 9;
        var products: [8]Lanes = @splat(@splat(0));
        products[0][0] = case.dc;
        products[4][0] = block[32];
        products[1][2] = @as(i32, block[10]) * quantization[10];
        products[7][7] = @as(i32, case.ac) * case.step;

        var expected: [8 * stride]u8 = @splat(0xa5);
        inverseWide(u8, true, products, 128, 255, &expected, stride);
        var actual: [8 * stride]u8 = @splat(0xa5);
        inverseSequentialByte(
            &block,
            prepareByteQuantization(&quantization),
            &actual,
            stride,
            64,
            both_frequency_axes,
            .natural,
        );
        try std.testing.expectEqual(expected, actual);
        if (prefer_word_products) {
            const paired = pairCoefficientRows(i16, block);
            const steps = pairCoefficientRows(u16, quantization);
            actual = @splat(0xa5);
            inverseSequentialByte(
                &paired,
                prepareByteQuantization(&steps),
                &actual,
                stride,
                64,
                both_frequency_axes,
                .horizontal_pairs,
            );
            try std.testing.expectEqual(expected, actual);
        }
    }
}

fn transpose(comptime T: type, input: [8]@Vector(8, T)) [8]@Vector(8, T) {
    var rows = input;
    // Join two row groups per pass. Each lane group holds twice as much of one source column.
    inline for ([_]usize{ 1, 2, 4 }) |group| {
        var next: [8]@Vector(8, T) = undefined;
        inline for (0..8 / (2 * group)) |pair| {
            const base = pair * 2 * group;
            inline for (0..group) |i| {
                const first = rows[base + i];
                const second = rows[base + group + i];
                next[base + 2 * i] = @shuffle(T, first, second, transposeMask(group, 0));
                next[base + 2 * i + 1] = @shuffle(T, first, second, transposeMask(group, 4));
            }
        }
        rows = next;
    }
    return rows;
}

fn transposeMask(comptime group: usize, comptime offset: usize) [8]i32 {
    return comptime lanes: {
        var mask: [8]i32 = undefined;
        for (&mask, 0..) |*lane, i| {
            const source: i32 = @intCast(offset + (i / (2 * group)) * group + i % group);
            lane.* = if (i / group % 2 == 0) source else ~source;
        }
        break :lanes mask;
    };
}

test "inverse DCT preserves exact DC and a single horizontal cosine" {
    const quantization: Quantization = @splat(1);
    var coefficients: Block = @splat(0);
    coefficients[0] = -32;
    var bytes: [64]u8 = undefined;
    inverse(u8, &coefficients, &quantization, 8, &bytes, 8, null);
    try std.testing.expectEqual(@as([64]u8, @splat(124)), bytes);

    coefficients[0] = 0;
    coefficients[1] = 32;
    inverse(u8, &coefficients, &quantization, 8, &bytes, 8, null);
    for (0..8) |row|
        try std.testing.expectEqual(
            [8]u8{ 134, 133, 131, 129, 127, 125, 123, 122 },
            bytes[row * 8 ..][0..8].*,
        );
    coefficients[1] = 32767;
    const wide_quantization: Quantization = @splat(65535);
    var words: [64]u16 = undefined;
    inverse(u16, &coefficients, &wide_quantization, 12, &words, 8, null);
    for (0..8) |row|
        try std.testing.expectEqual(
            [8]u16{ 4095, 4095, 4095, 4095, 0, 0, 0, 0 },
            words[row * 8 ..][0..8].*,
        );
}

test "a known coefficient extent preserves inverse DCT rounding, clipping and row padding" {
    const Case = struct {
        dc: i16,
        horizontal: i16 = 0,
        horizontal_second: i16 = 0,
        vertical: i16 = 0,
        scale: u16 = 1,
        end: u7 = 3,
    };
    const cases = [_]Case{
        .{ .dc = -32, .end = 1 },
        .{ .dc = 0, .horizontal = 32, .end = 2 },
        .{ .dc = 3, .vertical = -4, .scale = 17 },
        .{ .dc = -10, .vertical = -29 },
        .{ .dc = -5, .horizontal = 7, .vertical = -9, .scale = 13 },
        .{ .dc = -12, .horizontal = -83, .horizontal_second = 169, .scale = 111, .end = 6 },
        .{ .dc = -12, .horizontal_second = -169, .vertical = 3, .scale = 111, .end = 6 },
        .{ .dc = 2, .horizontal_second = 600, .scale = 200, .end = 6 },
        .{ .dc = 32767, .horizontal = -32767, .vertical = 32767 },
        .{ .dc = -32768, .horizontal = 127, .vertical = -129 },
        .{ .dc = 2, .horizontal = -1, .vertical = 32767, .scale = 65535 },
        .{ .dc = 33, .end = 17 },
    };
    const stride = 11;
    for (cases) |case| {
        const quantization: Quantization = @splat(case.scale);
        var coefficients: Block = @splat(0);
        coefficients[0] = case.dc;
        coefficients[1] = case.horizontal;
        coefficients[2] = case.horizontal_second;
        coefficients[8] = case.vertical;
        var expected: [8 * stride]u8 = @splat(0xa5);
        var actual = expected;
        inverse(u8, &coefficients, &quantization, 8, &expected, stride, null);
        inverse(u8, &coefficients, &quantization, 8, &actual, stride, case.end);
        try std.testing.expectEqual(expected, actual);
        if (prefer_word_products and case.scale <= 255) {
            const paired_coefficients = pairCoefficientRows(i16, coefficients);
            const paired_quantization = pairCoefficientRows(u16, quantization);
            const first_coordinate: u6 = if (case.horizontal != 0) @intCast(pairedIndex(1)) else 0;
            const second_coordinate: u6 = if (case.horizontal_second != 0) @intCast(
                pairedIndex(2),
            ) else 0;
            const vertical_coordinate: u6 = if (case.vertical != 0) 8 else 0;
            const coordinates = first_coordinate | second_coordinate | vertical_coordinate;
            @memset(&actual, 0xa5);
            inverseSequentialByte(
                &paired_coefficients,
                &paired_quantization,
                &actual,
                stride,
                case.end,
                coordinates,
                .horizontal_pairs,
            );
            try std.testing.expectEqual(expected, actual);
        }
    }
}

test "vertical replay retains the first axis rounding" {
    const quantization: Quantization = @splat(1);
    var block: Block = @splat(0);
    block[16] = 3;
    var expected: [64]u8 = undefined;
    var actual: [64]u8 = undefined;
    inverse(u8, &block, &quantization, 8, &expected, 8, null);
    inverseSequentialByte(&block, &quantization, &actual, 8, 4, 16, .natural);
    try std.testing.expectEqual(@as([8]u8, @splat(129)), actual[0..8].*);
    try std.testing.expectEqual(expected, actual);
}

test "single-axis inverse matches the general transform at both quantizer widths" {
    const stride = 11;
    const amplitudes = [_]i16{ 53, -1023, 11, -5, 7, -12, 3, -1 };
    for ([_]usize{ 1, 8 }) |step| {
        var block: Block = @splat(0);
        for (amplitudes, 0..) |amplitude, frequency| block[frequency * step] = amplitude;
        for ([_]u16{ 7, 255, 65535 }) |quantizer| {
            var quantization: Quantization = @splat(1);
            for (
                0..8,
            ) |frequency| quantization[frequency * step] = quantizer - @as(
                u16,
                @intCast(frequency / 2),
            );
            var expected: [8 * stride]u8 = @splat(0xa5);
            var actual = expected;
            inverse(u8, &block, &quantization, 8, &expected, stride, null);
            inverse(u8, &block, &quantization, 8, &actual, stride, 64);
            try std.testing.expectEqual(expected, actual);
            if (quantizer <= 255) {
                const coordinates: u6 = if (step == 1) 7 else 56;
                const end: u7 = if (step == 1) 29 else 36;
                @memset(&actual, 0xa5);
                inverseSequentialByte(
                    &block,
                    &quantization,
                    &actual,
                    stride,
                    end,
                    coordinates,
                    .natural,
                );
                try std.testing.expectEqual(expected, actual);
                var compact: [64]u8 = undefined;
                const shape = inverseSequentialCompact(
                    &block,
                    &quantization,
                    &compact,
                    end,
                    coordinates,
                );
                if (step == 1) {
                    try std.testing.expectEqual(SampleShape.row, shape);
                    try std.testing.expectEqualSlices(u8, expected[0..8], compact[0..8]);
                } else {
                    try std.testing.expectEqual(SampleShape.column, shape);
                    for (compact[0..8], 0..) |sample, y|
                        try std.testing.expectEqual(expected[y * stride], sample);
                }
            }
        }
    }
}

test "the full byte inverse preserves one-axis replay rounding and clipping" {
    const stride = 11;
    const span = 8 * stride;
    const cases = .{
        .{ .coordinates = 0b000_101, .first = 1, .last = 4 },
        .{ .coordinates = 0b101_000, .first = 8, .last = 32 },
    };
    inline for (cases) |fixture| {
        var block: Block = @splat(0);
        block[0] = -4;
        block[fixture.first] = 18;
        block[fixture.last] = -5;
        for ([_]u16{ 3, 255, 65535 }) |scale| {
            const quantization: Quantization = @splat(scale);
            var expected: [span]u8 = @splat(0xa5);
            var actual = expected;
            if (scale > 255) {
                var products: [8]Lanes = undefined;
                for (&products, 0..) |*row, y| {
                    const values: Words = block[y * 8 ..][0..8].*;
                    row.* = @as(Lanes, @intCast(values)) * @as(Lanes, @splat(scale));
                }
                inverseWide(u8, true, products, 128, 255, &expected, stride);
                inverse(u8, &block, &quantization, 8, &actual, stride, 64);
                try std.testing.expectEqual(expected, actual);
                continue;
            }
            inverseSequentialByte(
                &block,
                &quantization,
                &expected,
                stride,
                64,
                fixture.coordinates,
                .natural,
            );
            inverseSequentialByte(
                &block,
                &quantization,
                &actual,
                stride,
                64,
                both_frequency_axes,
                .natural,
            );
            try std.testing.expectEqual(expected, actual);
        }
    }
}

const NarrowLanes = @Vector(8, u16);

const NarrowDivisor = struct {
    bias: NarrowLanes,
    reciprocal: NarrowLanes,
    scale: NarrowLanes,

    fn init(quantizers: NarrowLanes) NarrowDivisor {
        var result: NarrowDivisor = undefined;
        inline for (0..8) |x| {
            const step = @as(u32, quantizers[x]) * 2;
            const shift: u5 = @intCast(31 - @clz(step));
            const unit = @as(u32, 1) << (16 + shift);
            // Round the reciprocal up. The error in the product is less than one step's fraction
            // because the numerator is below 32768 and step is below 2^(shift + 1).
            const reciprocal = (unit + step - 1) / step;
            const power_of_two = reciprocal == 65536;
            // With a power of two the reciprocal needs one more bit. Adding one to the input makes
            // multiplication by 65535 and taking the high half recover the original value.
            result.bias[x] = quantizers[x] + @intFromBool(power_of_two);
            result.reciprocal[x] = @intCast(@min(reciprocal, 65535));
            result.scale[x] = @as(u16, 1) << @as(u4, @intCast(16 - shift));
        }
        return result;
    }

    inline fn divide(self: NarrowDivisor, magnitude: NarrowLanes) NarrowLanes {
        const product = multiplyHigh(magnitude + self.bias, self.reciprocal);
        return multiplyHigh(product, self.scale);
    }

    inline fn widerZeroThreshold(self: NarrowDivisor) NarrowLanes {
        // Only power-of-two steps use the extra bias to compensate for a saturated reciprocal.
        const powers_of_two = self.reciprocal == @as(NarrowLanes, @splat(65535));
        const step = self.bias - @select(
            u16,
            powers_of_two,
            @as(NarrowLanes, @splat(1)),
            @as(NarrowLanes, @splat(0)),
        );
        return step + (step + @as(NarrowLanes, @splat(3))) / @as(NarrowLanes, @splat(4));
    }

    inline fn multiplyHigh(a: NarrowLanes, b: NarrowLanes) NarrowLanes {
        const Products = @Vector(8, u32);
        const product = @as(Products, a) * @as(Products, b);
        return @truncate(product >> @splat(16));
    }
};

const WideDivisor = struct {
    step: u32,
    reciprocal: u32,

    inline fn coefficient(self: WideDivisor, value: i64, wider_zero_bin: bool) i16 {
        const magnitude_in_halves: u32 = @intCast(@abs(value) >> 16);
        const step = self.step / 2;
        if (wider_zero_bin and magnitude_in_halves < step + (step + 3) / 4) return 0;
        const numerator = magnitude_in_halves + step;
        var magnitude: u32 = @intCast((@as(u64, numerator) * self.reciprocal) >> 32);
        magnitude += @intFromBool(numerator - magnitude * self.step >= self.step);
        const signed: i16 = @intCast(magnitude);
        return if (value < 0) -signed else signed;
    }
};

// The two axes leave seventeen fractional bits. Shift the magnitude by sixteen before dividing by
// twice the quantizer so that signed halfway cases round away from zero.
pub const ForwardQuantizer = union(enum) {
    eight_bit: [8]NarrowDivisor,
    twelve_bit: [64]WideDivisor,

    pub fn init(values: *const Quantization, precision: u8) ForwardQuantizer {
        if (precision == 8) {
            var rows: [8]NarrowDivisor = undefined;
            for (&rows, 0..) |*row, y| {
                row.* = NarrowDivisor.init(values[y * 8 ..][0..8].*);
            }
            return .{ .eight_bit = rows };
        }

        std.debug.assert(precision == 12);
        var entries: [64]WideDivisor = undefined;
        for (&entries, values) |*entry, value| {
            const step = @as(u32, value) * 2;
            entry.* = .{ .step = step, .reciprocal = @intCast((@as(u64, 1) << 32) / step) };
        }
        return .{ .twelve_bit = entries };
    }
};

/// Applies the separable T.81 A.3.3 forward transform to a level-shifted block. Opposite sample
/// positions share the even terms and negate the odd terms. Eight lanes transform independent rows
/// or columns. Twelve-bit input widens the second axis before the sum can exceed i32. Stores the
/// quantized coefficients in JPEG zigzag order and returns the occupied AC positions.
pub fn forwardZigzag(
    samples: *const [64]u16,
    quantizer: *const ForwardQuantizer,
    destination: *Block,
    comptime wider_zero_bin: bool,
) u64 {
    if (prefer_word_products and quantizer.* == .eight_bit) {
        var rows: [8]Words = undefined;
        for (&rows, 0..) |*row, y| {
            const values: Words = @bitCast(samples[y * 8 ..][0..8].*);
            row.* = values - @as(Words, @splat(128));
        }
        const horizontal = forwardWordAxis(transpose(i16, rows));
        for (&rows, horizontal) |*row, values| row.* = @truncate(rounded(Lanes, values, 10));
        var natural: Block = undefined;
        quantizeNarrow(
            forwardWordAxis(transpose(i16, rows)),
            &quantizer.eight_bit,
            &natural,
            wider_zero_bin,
        );
        return storeSpectral(natural, destination);
    }
    const center: i32 = if (quantizer.* == .eight_bit) 128 else 2048;
    var rows: [8]Lanes = undefined;
    for (&rows, 0..) |*row, y| {
        const values: @Vector(8, u16) = samples[y * 8 ..][0..8].*;
        row.* = @as(Lanes, @intCast(values)) - @as(Lanes, @splat(center));
    }
    var horizontal = forwardAxis(Lanes, transpose(i32, rows));
    for (&horizontal) |*value| value.* = rounded(Lanes, value.*, 10);
    const columns = transpose(i32, horizontal);
    var natural: Block = undefined;
    switch (quantizer.*) {
        .eight_bit => |*divisors| quantizeNarrow(
            forwardAxis(Lanes, columns),
            divisors,
            &natural,
            wider_zero_bin,
        ),
        .twelve_bit => |*divisors| {
            const Wide = @Vector(8, i64);
            var widened: [8]Wide = undefined;
            for (&widened, columns) |*result, column| result.* = @intCast(column);
            const transformed = forwardAxis(Wide, widened);
            for (transformed, 0..) |row, y| {
                inline for (0..8) |x| {
                    const index = y * 8 + x;
                    natural[index] = divisors[index].coefficient(
                        row[x],
                        wider_zero_bin and index != 0,
                    );
                }
            }
        },
    }
    return storeSpectral(natural, destination);
}

inline fn storeSpectral(natural: CoefficientLanes, destination: *Block) u64 {
    if (prefer_word_products) {
        // A sparse block can avoid the full cross-register shuffle on SSE2.
        const prefix_size = 8;
        const mask: u64 = comptime initial: {
            var positions: u64 = 0;
            for (zigzag[0..prefix_size]) |index| positions |= @as(u64, 1) << @intCast(index);
            break :initial positions;
        };
        if (occupiedPositions(natural) & ~mask == 0) {
            const prefix = @shuffle(i16, natural, undefined, spectral_order[0..prefix_size].*);
            destination[0..prefix_size].* = prefix;
            @memset(destination[prefix_size..], 0);
            return @as(u8, @bitCast(prefix != @as(Words, @splat(0)))) & ~@as(u8, 1);
        }
    }
    const spectral = inSpectralOrder(natural);
    destination.* = spectral;
    return occupiedPositions(spectral) & ~@as(u64, 1);
}

fn quantizeNarrow(
    rows: [8]Lanes,
    divisors: *const [8]NarrowDivisor,
    destination: *Block,
    comptime wider_zero_bin: bool,
) void {
    const Coefficients = @Vector(8, i16);
    for (rows, divisors, 0..) |row, divisor, y| {
        // The first axis rounds to at most basis_maximum. The second sums four pairs with weights
        // bounded by basis_maximum. After shifting, the magnitude is at most 4096.
        const magnitude: NarrowLanes = @truncate(@abs(row) >> @splat(16));
        var quotient: Coefficients = @intCast(divisor.divide(magnitude));
        if (wider_zero_bin) {
            var round_to_zero = magnitude < divisor.widerZeroThreshold();
            if (y == 0) round_to_zero[0] = false;
            quotient = @select(i16, round_to_zero, @as(Coefficients, @splat(0)), quotient);
        }
        destination[y * 8 ..][0..8].* = @select(
            i16,
            row < @as(Lanes, @splat(0)),
            -quotient,
            quotient,
        );
    }
}

fn forwardAxis(comptime V: type, samples: [8]V) [8]V {
    const symmetric = [4]V{
        samples[0] + samples[7],
        samples[1] + samples[6],
        samples[2] + samples[5],
        samples[3] + samples[4],
    };
    const skew = [4]V{
        samples[0] - samples[7],
        samples[1] - samples[6],
        samples[2] - samples[5],
        samples[3] - samples[4],
    };
    var transformed: [8]V = undefined;
    inline for (0..8) |frequency| {
        const terms = if (frequency % 2 == 0) symmetric else skew;
        var sum: V = @splat(0);
        inline for (0..4) |position| {
            const weight: V = @splat(basis(position, frequency));
            sum += terms[position] * weight;
        }
        transformed[frequency] = sum;
    }
    return transformed;
}

fn forwardWordAxis(samples: [8]Words) [8]Lanes {
    // Eight-bit sample pairs fit in signed words on both axes. Rounding the first axis leaves at
    // most basis_maximum in each lane, so even a difference of four terms fits.
    const outer_sum = samples[0] + samples[7];
    const middle_left_sum = samples[1] + samples[6];
    const middle_right_sum = samples[2] + samples[5];
    const inner_sum = samples[3] + samples[4];
    const even_sums = interleaveWords(outer_sum + inner_sum, middle_left_sum + middle_right_sum);
    const even_differences = interleaveWords(
        outer_sum - inner_sum,
        middle_left_sum - middle_right_sum,
    );
    const odd_first = interleaveWords(samples[0] - samples[7], samples[1] - samples[6]);
    const odd_second = interleaveWords(samples[2] - samples[5], samples[3] - samples[4]);

    var frequencies: [8]Lanes = undefined;
    frequencies[0] = dotPair(even_sums, basis_scale, basis_scale);
    frequencies[2] = dotPair(even_differences, basis(0, 2), basis(1, 2));
    frequencies[4] = dotPair(even_sums, basis_scale, -basis_scale);
    frequencies[6] = dotPair(even_differences, basis(0, 6), basis(1, 6));
    inline for (.{ 1, 3, 5, 7 }) |f| {
        frequencies[f] = dotPair(
            odd_first,
            basis(0, f),
            basis(1, f),
        ) + dotPair(odd_second, basis(2, f), basis(3, f));
    }
    return frequencies;
}

test "packed forward products agree with the full-width transform on both axes" {
    var random: std.Random.DefaultPrng = .init(0x819a70);
    for (0..64) |_| {
        var words: [8]Words = undefined;
        var wide: [8]Lanes = undefined;
        for (&words, &wide) |*row, *expanded| {
            var samples: [8]i16 = undefined;
            for (
                &samples,
            ) |*sample| sample.* = random.random().intRangeAtMost(
                i16,
                -basis_maximum,
                basis_maximum,
            );
            row.* = samples;
            expanded.* = @intCast(row.*);
        }
        try std.testing.expectEqual(forwardAxis(Lanes, wide), forwardWordAxis(words));
    }
}

test "forward DCT leaves a constant in DC and rounds a signed half away from zero" {
    const quantization: Quantization = @splat(16);
    const eight_bit = ForwardQuantizer.init(&quantization, 8);
    const twelve_bit = ForwardQuantizer.init(&quantization, 12);
    var block: Block = undefined;
    const byte_ac = forwardZigzag(&@as([64]u16, @splat(127)), &eight_bit, &block, false);
    try std.testing.expectEqual(0, byte_ac);
    try std.testing.expectEqual(-1, block[0]);
    try std.testing.expectEqualSlices(i16, &@as([63]i16, @splat(0)), block[1..]);
    const word_ac = forwardZigzag(&@as([64]u16, @splat(4095)), &twelve_bit, &block, false);
    try std.testing.expectEqual(0, word_ac);
    try std.testing.expectEqual(1024, block[0]);
    try std.testing.expectEqualSlices(i16, &@as([63]i16, @splat(0)), block[1..]);
}

test "a wider zero bin suppresses small signed AC values while preserving DC" {
    const byte_steps: Quantization = @splat(17);
    const bytes = ForwardQuantizer.init(&byte_steps, 8);
    const half_coefficient = 1 << 16;
    var rows: [8]Lanes = @splat(@splat(0));
    rows[0] = .{
        21 * half_coefficient,
        -21 * half_coefficient,
        22 * half_coefficient,
        -22 * half_coefficient,
        0,
        0,
        0,
        0,
    };
    var block: Block = undefined;
    quantizeNarrow(rows, &bytes.eight_bit, &block, false);
    try std.testing.expectEqual([4]i16{ 1, -1, 1, -1 }, block[0..4].*);
    quantizeNarrow(rows, &bytes.eight_bit, &block, true);
    try std.testing.expectEqual([4]i16{ 1, 0, 1, -1 }, block[0..4].*);

    const word_steps: Quantization = @splat(513);
    const words = ForwardQuantizer.init(&word_steps, 12);
    const divisor = words.twelve_bit[1];
    try std.testing.expectEqual(1, divisor.coefficient(641 * half_coefficient, false));
    try std.testing.expectEqual(0, divisor.coefficient(641 * half_coefficient, true));
    try std.testing.expectEqual(-1, divisor.coefficient(-642 * half_coefficient, true));
}

test "packed forward quantization rounds every eight-bit magnitude exactly" {
    for (1..256) |value| {
        const quantizer: u16 = @intCast(value);
        const step = 2 * quantizer;
        const divisor = NarrowDivisor.init(@splat(quantizer));
        for (0..4096 / 8 + 1) |group| {
            const first: u16 = @intCast(group * 8);
            const magnitude = @as(NarrowLanes, @splat(first)) + std.simd.iota(u16, 8);
            const quotient = divisor.divide(magnitude);
            inline for (0..8) |lane| {
                try std.testing.expectEqual((magnitude[lane] + quantizer) / step, quotient[lane]);
            }
        }
    }
}
