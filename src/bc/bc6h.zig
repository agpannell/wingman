//! BC6H reconstructs unsigned or signed HDR RGB. Each mode defines one or two endpoint pairs.
//! Transformed modes store later endpoints as signed deltas from the first endpoint. After
//! restoring their precision, interpolate in the integer domain before interpreting the final codes
//! as binary16 and widening to binary32.

const std = @import("std");
const builtin = @import("builtin");
const float = @import("../common/float.zig");
const bptc = @import("bptc.zig");
const Partition = bptc.Partition;

pub const Mode = struct {
    // The little-endian prefix uses two bits for codes 0 and 1 and five for the others.
    code: u5,
    subsets: u2,
    // Endpoint precision after resolving deltas. Delta widths are in RGB order.
    precision: u5,
    delta_precision: ?[3]u5 = null,
    fields: []const Field,

    fn prefixWidth(comptime mode: Mode) u8 {
        return if (mode.code < 2) 2 else 5;
    }

    fn indexWidth(comptime mode: Mode) u3 {
        return if (mode.subsets == 2) 3 else 4;
    }

    const Block = struct {
        // Absolute endpoint codes, before mapping them to interpolation coordinates.
        endpoints: [4][3]i32,
        pattern: u5,
        partition: Partition,
        // Fixed-width selectors in texel order, including the restored anchor bits.
        indices: u64,
    };

    inline fn readBlock(comptime mode: Mode, wire: u128, signed: bool) Block {
        var endpoints: [4][3]i32 = @splat(@splat(0));
        var pattern: u5 = 0;
        comptime var position: u8 = mode.prefixWidth();
        inline for (mode.fields) |part| {
            const stored = bptc.fieldBits(part.width, wire, position);
            const value = if (part.reversed) @bitReverse(stored) else stored;
            if (part.destination == .partition) {
                pattern = @intCast(value);
            } else {
                const component = @backingInt(part.destination);
                endpoints[component / 3][component % 3] |= @as(i32, value) << part.low_bit;
            }
            position += part.width;
        }
        comptime std.debug.assert(
            position + bptc.selectorBitCount(mode.subsets, mode.indexWidth()) == 128,
        );

        const base = endpoints[0];
        const mask = (@as(i32, 1) << mode.precision) - 1;
        inline for (0..@as(usize, mode.subsets) * 2) |endpoint| {
            inline for (0..3) |channel| {
                var value = endpoints[endpoint][channel];
                if (endpoint != 0 and mode.delta_precision != null) {
                    const delta = signExtend(value, mode.delta_precision.?[channel]);
                    // The inverse transform wraps at the base precision before sign extension.
                    value = (base[channel] + delta) & mask;
                }
                if (signed) value = signExtend(value, mode.precision);
                endpoints[endpoint][channel] = value;
            }
        }

        const partition = Partition.select(mode.subsets, pattern);
        const width = comptime mode.indexWidth();
        const indices = partition.expandIndices(mode.subsets, width, @truncate(wire >> position));
        return .{
            .endpoints = endpoints,
            .pattern = pattern,
            .partition = partition,
            .indices = indices,
        };
    }

    /// Store absolute endpoint codes and selectors after the fitter has oriented each pair so its
    /// anchor selector fits in one fewer bit.
    pub fn writeBlock(
        comptime mode: Mode,
        endpoints: *const [4][3]i32,
        pattern: u5,
        indices: *const [16]u8,
        output: *[16]u8,
    ) void {
        var fields: [4][3]u16 = @splat(@splat(0));
        const mask = (@as(i32, 1) << mode.precision) - 1;
        for (0..@as(usize, mode.subsets) * 2) |endpoint| {
            for (0..3) |channel| {
                var value = endpoints[endpoint][channel];
                var precision = mode.precision;
                if (endpoint != 0 and mode.delta_precision != null) {
                    value = signExtend((value - endpoints[0][channel]) & mask, mode.precision);
                    precision = mode.delta_precision.?[channel];
                    const limit = @as(i32, 1) << (precision - 1);
                    std.debug.assert(value >= -limit and value < limit);
                }
                fields[endpoint][channel] = @intCast(value & ((@as(i32, 1) << precision) - 1));
            }
        }
        var writer: bptc.BlockWriter = .{};
        writer.put(mode.code, mode.prefixWidth());
        inline for (mode.fields) |part| {
            const raw = if (part.destination == .partition) pattern else blk: {
                const component = @backingInt(part.destination);
                break :blk fields[component / 3][component % 3];
            };
            const value: @Int(.unsigned, part.width) = @truncate(raw >> part.low_bit);
            writer.put(if (part.reversed) @bitReverse(value) else value, part.width);
        }
        const width = comptime mode.indexWidth();
        const partition = Partition.select(mode.subsets, pattern);
        const selectors = partition.packIndices(mode.subsets, width, indices);
        writer.put(selectors, bptc.selectorBitCount(mode.subsets, width));
        writer.finish(output);
    }
};

// Endpoint components in RGB order. R2 through B3 belong to the second subset when present.
const Destination = enum { r0, g0, b0, r1, g1, b1, r2, g2, b2, r3, g3, b3, partition };

const Field = struct { destination: Destination, low_bit: u4, width: u4, reversed: bool = false };

pub fn decode(encoded: *const [16]u8, output: *[16][3]f32, signed: bool) void {
    decodeRows(encoded, @ptrCast(output), 12, signed);
}

/// Reconstructs one complete tile. The destination has room for twelve RGB samples in each of four
/// rows, with pitch measured in samples.
pub fn decodeRows(encoded: *const [16]u8, output: [*]f32, pitch: usize, signed: bool) void {
    const wire = std.mem.readInt(u128, encoded, .little);
    const low: u2 = @truncate(wire);
    const code: u5 = if (low < 2) low else @truncate(wire);
    switch (code) {
        inline 0...31 => |value| {
            if (comptime modeForCode(value)) |mode| {
                decodeMode(mode, wire, output, pitch, signed);
            } else {
                inline for (0..4) |row| output[row * pitch ..][0..12].* = @splat(0);
            }
        },
    }
}

fn modeForCode(comptime code: u5) ?Mode {
    for (modes) |mode| {
        if (mode.code == code) return mode;
    }
    return null;
}

fn decodeMode(comptime mode: Mode, wire: u128, output: [*]f32, pitch: usize, signed: bool) void {
    const block = mode.readBlock(wire, signed);
    var endpoints = block.endpoints;
    inline for (0..@as(usize, mode.subsets) * 2) |endpoint| {
        inline for (0..3) |channel| {
            const code = endpoints[endpoint][channel];
            endpoints[endpoint][channel] = unquantize(code, mode.precision, signed);
        }
    }
    const width = comptime mode.indexWidth();
    const partition = block.partition;
    const indices = block.indices;
    if (signed) {
        reconstruct(mode.subsets, width, true, endpoints, partition, indices, output, pitch);
    } else {
        reconstruct(mode.subsets, width, false, endpoints, partition, indices, output, pitch);
    }
}

noinline fn reconstruct(
    comptime subsets: u2,
    comptime width: u3,
    comptime signed: bool,
    endpoints: [4][3]i32,
    partition: Partition,
    indices: u64,
    output: [*]f32,
    pitch: usize,
) void {
    const Coordinates = @Vector(16, i32);
    const weights = bptc.selectorWeights(width, indices);
    const second_subset = if (subsets == 2) partition.subsetLanes() == @as(
        @Vector(16, u32),
        @splat(1),
    ) else undefined;
    var components: [3]@Vector(16, f32) = undefined;
    inline for (0..3) |channel| {
        const first: Coordinates = if (subsets == 1) @splat(
            endpoints[0][channel],
        ) else @select(
            i32,
            second_subset,
            @as(Coordinates, @splat(endpoints[2][channel])),
            @as(Coordinates, @splat(endpoints[0][channel])),
        );
        const second: Coordinates = if (subsets == 1) @splat(
            endpoints[1][channel],
        ) else @select(
            i32,
            second_subset,
            @as(Coordinates, @splat(endpoints[3][channel])),
            @as(Coordinates, @splat(endpoints[1][channel])),
        );
        const origin = first * @as(Coordinates, @splat(64)) + @as(Coordinates, @splat(32));
        const coordinates = (origin + (second - first) * @as(Coordinates, weights)) >> @splat(6);
        components[channel] = widenReconstructed(halfCodes(16, coordinates, signed));
    }
    // Repack the three channel vectors into interleaved RGB rows.
    inline for (0..4) |row| {
        output[row * pitch ..][0..12].* = std.simd.interlace(.{
            std.simd.extract(components[0], row * 4, 4),
            std.simd.extract(components[1], row * 4, 4),
            std.simd.extract(components[2], row * 4, 4),
        });
    }
}

pub const has_f16c = switch (builtin.cpu.arch) {
    .x86, .x86_64 => builtin.cpu.hasAll(.x86, &.{.f16c}),
    else => false,
};

pub fn halfValue(bits: u16) f32 {
    // F16C preserves half subnormals even when the caller flushes denormal inputs.
    const half: f16 = @bitCast(bits);
    return if (has_f16c) @floatCast(half) else float.widen16(half);
}

fn widenReconstructed(codes: @Vector(16, u16)) @Vector(16, f32) {
    const halves: @Vector(16, f16) = @bitCast(codes);
    // BC6H reconstructs finite values and negative infinity. x86 F16C preserves those values,
    // including half subnormals under the caller's denormal and flush controls.
    if (has_f16c) return @floatCast(halves);
    return float.widen16Lanes(16, halves);
}

fn signExtend(value: i32, precision: u5) i32 {
    const sign = @as(i32, 1) << (precision - 1);
    return (value ^ sign) - sign;
}

pub fn unquantize(value: i32, precision: u5, signed: bool) i32 {
    if (signed) {
        if (precision >= 16 or value == 0) return value;
        const magnitude = @abs(value);
        const limit = (@as(u32, 1) << (precision - 1)) - 1;
        const scaled: i32 = if (magnitude >= limit) 0x7fff else @intCast(
            ((magnitude << 15) + 0x4000) >> (precision - 1),
        );
        return if (value < 0) -scaled else scaled;
    }
    if (precision >= 15 or value == 0) return value;
    if (value == (@as(i32, 1) << precision) - 1) return 0xffff;
    return ((value << 16) + 0x8000) >> precision;
}

/// Scale one unquantized coordinate to its reconstructed binary16 code.
pub inline fn halfCode(value: i32, signed: bool) u16 {
    return halfCodes(1, .{value}, signed)[0];
}

/// Reconstruct one channel's palette from its two unquantized endpoints.
pub inline fn paletteHalfCodes(
    comptime width: u3,
    first: i32,
    second: i32,
    signed: bool,
) @Vector(1 << width, u16) {
    const count = 1 << width;
    const Coordinates = @Vector(count, i32);
    const weights: @Vector(count, u8) = bptc.interpolationWeights(width);
    // Weight interpolation uses the same round-before-shift rule as the decoder.
    const origin: Coordinates = @splat(first * 64 + 32);
    const delta: Coordinates = @splat(second - first);
    const values = (origin + delta * @as(Coordinates, @intCast(weights))) >> @splat(6);
    return halfCodes(count, values, signed);
}

/// Scale unquantized coordinates to their reconstructed binary16 codes.
pub inline fn halfCodes(
    comptime lanes: usize,
    coordinates: @Vector(lanes, i32),
    signed: bool,
) @Vector(lanes, u16) {
    const Unsigned = @Vector(lanes, u32);
    const Bits = @Vector(lanes, u16);
    const scale: Unsigned = @splat(31);
    const shift: @Vector(lanes, u5) = @splat(if (signed) 5 else 6);
    const magnitude = (@abs(coordinates) * scale) >> shift;
    const bits: Bits = @intCast(magnitude);
    // Direct3D 11.3 §19.5.13.10 scales the magnitude first and assigns positive zero.
    if (lanes == 1) {
        const sign: u16 = if (signed and coordinates[0] < 0 and magnitude[0] != 0) 0x8000 else 0;
        return .{bits[0] | sign};
    }
    if (!signed) return bits;

    const negative = @select(
        bool,
        coordinates < @as(@Vector(lanes, i32), @splat(0)),
        magnitude != @as(Unsigned, @splat(0)),
        @as(@Vector(lanes, bool), @splat(false)),
    );
    return bits | @select(u16, negative, @as(Bits, @splat(0x8000)), @as(Bits, @splat(0)));
}

test "BC6H preserves each payload bit through endpoint transforms and anchor packing" {
    inline for (modes) |mode| {
        const width = comptime mode.indexWidth();
        const mask = (@as(u64, 1) << width) - 1;
        for (mode.prefixWidth()..128) |bit| {
            const wire = mode.code | (@as(u128, 1) << @intCast(bit));
            for ([_]bool{ false, true }) |signed| {
                const block = mode.readBlock(wire, signed);
                var indices: [16]u8 = undefined;
                for (&indices, 0..) |*index, texel| {
                    index.* = @intCast((block.indices >> @intCast(texel * width)) & mask);
                }
                var encoded: [16]u8 = undefined;
                mode.writeBlock(&block.endpoints, block.pattern, &indices, &encoded);
                try std.testing.expectEqual(wire, std.mem.readInt(u128, &encoded, .little));
            }
        }
    }
}

test "BC6H returns positive zero for every reserved prefix" {
    for ([_]u8{ 19, 23, 27, 31 }) |code| {
        var block: [16]u8 = @splat(255);
        block[0] = 0xe0 | code;
        for ([_]bool{ false, true }) |signed| {
            var texels: [16][3]f32 = undefined;
            decode(&block, &texels, signed);
            for (texels) |texel|
                try std.testing.expectEqual([3]u32{ 0, 0, 0 }, @as([3]u32, @bitCast(texel)));
        }
    }
}

test "BC6H widens signed subnormals, scaled zero and the legal negative infinity" {
    const cases = [_]struct {
        block: [16]u8,
        bits: [3]u32,
    }{
        .{
            .block = .{ 0x4f, 0, 0xff, 1, 0, 0, 0x7e, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            .bits = .{ 0x3380_0000, 0xb380_0000, 0 },
        },
        .{
            .block = .{ 0xef, 0x7f, 0, 0, 0x80, 0x1f, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            .bits = .{ 0, 0, 0 },
        },
        .{
            .block = .{ 0x0f, 0, 0, 0, 0, 0, 0, 0x08, 0, 0, 0, 0, 0, 0, 0, 0 },
            .bits = .{ 0, 0, 0xff80_0000 },
        },
    };
    for (cases) |case| {
        var texels: [16][3]f32 = undefined;
        decode(&case.block, &texels, true);
        for (texels) |texel|
            try std.testing.expectEqual(case.bits, @as([3]u32, @bitCast(texel)));
    }
}

test "BC6H unsigned endpoint reaches the largest finite binary16 value" {
    const block = [16]u8{ 0xe3, 0x7f, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    var texels: [16][3]f32 = undefined;
    decode(&block, &texels, false);
    for (texels) |texel|
        try std.testing.expectEqual([3]f32{ 65504, 0, 0 }, texel);
}

fn field(destination: Destination, low_bit: u4, width: u4) Field {
    return .{ .destination = destination, .low_bit = low_bit, .width = width };
}

fn reversedField(destination: Destination, low_bit: u4, width: u4) Field {
    return .{ .destination = destination, .low_bit = low_bit, .width = width, .reversed = true };
}

// Consecutive fields after the mode prefix, derived from Khronos Data Format 1.3.1, tables 121–124.
// Some high endpoint bits occur earlier in the header or are stored in reverse order.
// https://registry.khronos.org/DataFormat/specs/1.3/dataformat.1.3.html#table-bptcblockformat
pub const modes = [14]Mode{
    .{
        .code = 0,
        .subsets = 2,
        .precision = 10,
        .delta_precision = .{ 5, 5, 5 },
        .fields = &.{
            field(.g2, 4, 1),
            field(.b2, 4, 1),
            field(.b3, 4, 1),
            field(.r0, 0, 10),
            field(.g0, 0, 10),
            field(.b0, 0, 10),
            field(.r1, 0, 5),
            field(.g3, 4, 1),
            field(.g2, 0, 4),
            field(.g1, 0, 5),
            field(.b3, 0, 1),
            field(.g3, 0, 4),
            field(.b1, 0, 5),
            field(.b3, 1, 1),
            field(.b2, 0, 4),
            field(.r2, 0, 5),
            field(.b3, 2, 1),
            field(.r3, 0, 5),
            field(.b3, 3, 1),
            field(.partition, 0, 5),
        },
    },
    .{
        .code = 1,
        .subsets = 2,
        .precision = 7,
        .delta_precision = .{ 6, 6, 6 },
        .fields = &.{
            field(.g2, 5, 1),
            field(.g3, 4, 1),
            field(.g3, 5, 1),
            field(.r0, 0, 7),
            field(.b3, 0, 1),
            field(.b3, 1, 1),
            field(.b2, 4, 1),
            field(.g0, 0, 7),
            field(.b2, 5, 1),
            field(.b3, 2, 1),
            field(.g2, 4, 1),
            field(.b0, 0, 7),
            field(.b3, 3, 1),
            field(.b3, 5, 1),
            field(.b3, 4, 1),
            field(.r1, 0, 6),
            field(.g2, 0, 4),
            field(.g1, 0, 6),
            field(.g3, 0, 4),
            field(.b1, 0, 6),
            field(.b2, 0, 4),
            field(.r2, 0, 6),
            field(.r3, 0, 6),
            field(.partition, 0, 5),
        },
    },
    .{
        .code = 2,
        .subsets = 2,
        .precision = 11,
        .delta_precision = .{ 5, 4, 4 },
        .fields = &.{
            field(.r0, 0, 10),
            field(.g0, 0, 10),
            field(.b0, 0, 10),
            field(.r1, 0, 5),
            field(.r0, 10, 1),
            field(.g2, 0, 4),
            field(.g1, 0, 4),
            field(.g0, 10, 1),
            field(.b3, 0, 1),
            field(.g3, 0, 4),
            field(.b1, 0, 4),
            field(.b0, 10, 1),
            field(.b3, 1, 1),
            field(.b2, 0, 4),
            field(.r2, 0, 5),
            field(.b3, 2, 1),
            field(.r3, 0, 5),
            field(.b3, 3, 1),
            field(.partition, 0, 5),
        },
    },
    .{
        .code = 6,
        .subsets = 2,
        .precision = 11,
        .delta_precision = .{ 4, 5, 4 },
        .fields = &.{
            field(.r0, 0, 10),
            field(.g0, 0, 10),
            field(.b0, 0, 10),
            field(.r1, 0, 4),
            field(.r0, 10, 1),
            field(.g3, 4, 1),
            field(.g2, 0, 4),
            field(.g1, 0, 5),
            field(.g0, 10, 1),
            field(.g3, 0, 4),
            field(.b1, 0, 4),
            field(.b0, 10, 1),
            field(.b3, 1, 1),
            field(.b2, 0, 4),
            field(.r2, 0, 4),
            field(.b3, 0, 1),
            field(.b3, 2, 1),
            field(.r3, 0, 4),
            field(.g2, 4, 1),
            field(.b3, 3, 1),
            field(.partition, 0, 5),
        },
    },
    .{
        .code = 10,
        .subsets = 2,
        .precision = 11,
        .delta_precision = .{ 4, 4, 5 },
        .fields = &.{
            field(.r0, 0, 10),
            field(.g0, 0, 10),
            field(.b0, 0, 10),
            field(.r1, 0, 4),
            field(.r0, 10, 1),
            field(.b2, 4, 1),
            field(.g2, 0, 4),
            field(.g1, 0, 4),
            field(.g0, 10, 1),
            field(.b3, 0, 1),
            field(.g3, 0, 4),
            field(.b1, 0, 5),
            field(.b0, 10, 1),
            field(.b2, 0, 4),
            field(.r2, 0, 4),
            field(.b3, 1, 1),
            field(.b3, 2, 1),
            field(.r3, 0, 4),
            field(.b3, 4, 1),
            field(.b3, 3, 1),
            field(.partition, 0, 5),
        },
    },
    .{
        .code = 14,
        .subsets = 2,
        .precision = 9,
        .delta_precision = .{ 5, 5, 5 },
        .fields = &.{
            field(.r0, 0, 9),
            field(.b2, 4, 1),
            field(.g0, 0, 9),
            field(.g2, 4, 1),
            field(.b0, 0, 9),
            field(.b3, 4, 1),
            field(.r1, 0, 5),
            field(.g3, 4, 1),
            field(.g2, 0, 4),
            field(.g1, 0, 5),
            field(.b3, 0, 1),
            field(.g3, 0, 4),
            field(.b1, 0, 5),
            field(.b3, 1, 1),
            field(.b2, 0, 4),
            field(.r2, 0, 5),
            field(.b3, 2, 1),
            field(.r3, 0, 5),
            field(.b3, 3, 1),
            field(.partition, 0, 5),
        },
    },
    .{
        .code = 18,
        .subsets = 2,
        .precision = 8,
        .delta_precision = .{ 6, 5, 5 },
        .fields = &.{
            field(.r0, 0, 8),
            field(.g3, 4, 1),
            field(.b2, 4, 1),
            field(.g0, 0, 8),
            field(.b3, 2, 1),
            field(.g2, 4, 1),
            field(.b0, 0, 8),
            field(.b3, 3, 1),
            field(.b3, 4, 1),
            field(.r1, 0, 6),
            field(.g2, 0, 4),
            field(.g1, 0, 5),
            field(.b3, 0, 1),
            field(.g3, 0, 4),
            field(.b1, 0, 5),
            field(.b3, 1, 1),
            field(.b2, 0, 4),
            field(.r2, 0, 6),
            field(.r3, 0, 6),
            field(.partition, 0, 5),
        },
    },
    .{
        .code = 22,
        .subsets = 2,
        .precision = 8,
        .delta_precision = .{ 5, 6, 5 },
        .fields = &.{
            field(.r0, 0, 8),
            field(.b3, 0, 1),
            field(.b2, 4, 1),
            field(.g0, 0, 8),
            field(.g2, 5, 1),
            field(.g2, 4, 1),
            field(.b0, 0, 8),
            field(.g3, 5, 1),
            field(.b3, 4, 1),
            field(.r1, 0, 5),
            field(.g3, 4, 1),
            field(.g2, 0, 4),
            field(.g1, 0, 6),
            field(.g3, 0, 4),
            field(.b1, 0, 5),
            field(.b3, 1, 1),
            field(.b2, 0, 4),
            field(.r2, 0, 5),
            field(.b3, 2, 1),
            field(.r3, 0, 5),
            field(.b3, 3, 1),
            field(.partition, 0, 5),
        },
    },
    .{
        .code = 26,
        .subsets = 2,
        .precision = 8,
        .delta_precision = .{ 5, 5, 6 },
        .fields = &.{
            field(.r0, 0, 8),
            field(.b3, 1, 1),
            field(.b2, 4, 1),
            field(.g0, 0, 8),
            field(.b2, 5, 1),
            field(.g2, 4, 1),
            field(.b0, 0, 8),
            field(.b3, 5, 1),
            field(.b3, 4, 1),
            field(.r1, 0, 5),
            field(.g3, 4, 1),
            field(.g2, 0, 4),
            field(.g1, 0, 5),
            field(.b3, 0, 1),
            field(.g3, 0, 4),
            field(.b1, 0, 6),
            field(.b2, 0, 4),
            field(.r2, 0, 5),
            field(.b3, 2, 1),
            field(.r3, 0, 5),
            field(.b3, 3, 1),
            field(.partition, 0, 5),
        },
    },
    .{
        .code = 30,
        .subsets = 2,
        .precision = 6,
        .fields = &.{
            field(.r0, 0, 6),
            field(.g3, 4, 1),
            field(.b3, 0, 1),
            field(.b3, 1, 1),
            field(.b2, 4, 1),
            field(.g0, 0, 6),
            field(.g2, 5, 1),
            field(.b2, 5, 1),
            field(.b3, 2, 1),
            field(.g2, 4, 1),
            field(.b0, 0, 6),
            field(.g3, 5, 1),
            field(.b3, 3, 1),
            field(.b3, 5, 1),
            field(.b3, 4, 1),
            field(.r1, 0, 6),
            field(.g2, 0, 4),
            field(.g1, 0, 6),
            field(.g3, 0, 4),
            field(.b1, 0, 6),
            field(.b2, 0, 4),
            field(.r2, 0, 6),
            field(.r3, 0, 6),
            field(.partition, 0, 5),
        },
    },
    .{
        .code = 3,
        .subsets = 1,
        .precision = 10,
        .fields = &.{
            field(.r0, 0, 10),
            field(.g0, 0, 10),
            field(.b0, 0, 10),
            field(.r1, 0, 10),
            field(.g1, 0, 10),
            field(.b1, 0, 10),
        },
    },
    .{
        .code = 7,
        .subsets = 1,
        .precision = 11,
        .delta_precision = .{ 9, 9, 9 },
        .fields = &.{
            field(.r0, 0, 10),
            field(.g0, 0, 10),
            field(.b0, 0, 10),
            field(.r1, 0, 9),
            field(.r0, 10, 1),
            field(.g1, 0, 9),
            field(.g0, 10, 1),
            field(.b1, 0, 9),
            field(.b0, 10, 1),
        },
    },
    .{
        .code = 11,
        .subsets = 1,
        .precision = 12,
        .delta_precision = .{ 8, 8, 8 },
        .fields = &.{
            field(.r0, 0, 10),
            field(.g0, 0, 10),
            field(.b0, 0, 10),
            field(.r1, 0, 8),
            reversedField(.r0, 10, 2),
            field(.g1, 0, 8),
            reversedField(.g0, 10, 2),
            field(.b1, 0, 8),
            reversedField(.b0, 10, 2),
        },
    },
    .{
        .code = 15,
        .subsets = 1,
        .precision = 16,
        .delta_precision = .{ 4, 4, 4 },
        .fields = &.{
            field(.r0, 0, 10),
            field(.g0, 0, 10),
            field(.b0, 0, 10),
            field(.r1, 0, 4),
            reversedField(.r0, 10, 6),
            field(.g1, 0, 4),
            reversedField(.g0, 10, 6),
            field(.b1, 0, 4),
            reversedField(.b0, 10, 6),
        },
    },
};
