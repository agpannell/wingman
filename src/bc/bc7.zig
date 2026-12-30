//! Eight BC7 modes reconstruct RGBA8 using one to three endpoint pairs. Each mode specifies the
//! stored endpoint precision and one or two selector streams. A precision bit (p-bit) supplies the
//! low bit shared by the stored components of an endpoint or by both endpoints in a subset.

const std = @import("std");
const bptc = @import("bptc.zig");
const Partition = bptc.Partition;
const fieldBits = bptc.fieldBits;

pub const Mode = struct {
    subsets: u2,
    color_bits: u4,
    // Selector widths per texel in wire order. The selection bit can put the scalar stream first.
    index_bits: u3,
    partition_bits: u3 = 0,
    alpha_bits: u4 = 0,
    has_rotation: bool = false,
    has_index_selection: bool = false,
    pbits: enum { none, endpoint, subset } = .none,
    secondary_index_bits: u3 = 0,

    pub fn precision(self: Mode, component: usize) u4 {
        const bits = if (component == 3) self.alpha_bits else self.color_bits;
        return bits + @intFromBool(bits != 0 and self.pbits != .none);
    }

    pub fn hasJointAlpha(self: Mode) bool {
        return self.alpha_bits != 0 and self.secondary_index_bits == 0;
    }

    pub fn colorIndexBits(self: Mode, selection: u1) u3 {
        if (self.has_index_selection and selection != 0) return self.secondary_index_bits;
        return self.index_bits;
    }

    pub fn alphaIndexBits(self: Mode, selection: u1) u3 {
        if (self.secondary_index_bits == 0 or selection != 0) return self.index_bits;
        return self.secondary_index_bits;
    }
};

// BC7 mode parameters derived from Khronos Data Format 1.3.1, table 109.
// https://registry.khronos.org/DataFormat/specs/1.3/dataformat.1.3.html#table-bptcmodes
pub const modes = [8]Mode{
    .{ .subsets = 3, .color_bits = 4, .index_bits = 3, .partition_bits = 4, .pbits = .endpoint },
    .{ .subsets = 2, .color_bits = 6, .index_bits = 3, .partition_bits = 6, .pbits = .subset },
    .{ .subsets = 3, .color_bits = 5, .index_bits = 2, .partition_bits = 6 },
    .{ .subsets = 2, .color_bits = 7, .index_bits = 2, .partition_bits = 6, .pbits = .endpoint },
    .{
        .subsets = 1,
        .color_bits = 5,
        .index_bits = 2,
        .alpha_bits = 6,
        .has_rotation = true,
        .has_index_selection = true,
        .secondary_index_bits = 3,
    },
    .{
        .subsets = 1,
        .color_bits = 7,
        .index_bits = 2,
        .alpha_bits = 8,
        .has_rotation = true,
        .secondary_index_bits = 2,
    },
    .{ .subsets = 1, .color_bits = 7, .index_bits = 4, .alpha_bits = 7, .pbits = .endpoint },
    .{
        .subsets = 2,
        .color_bits = 5,
        .index_bits = 2,
        .partition_bits = 6,
        .alpha_bits = 5,
        .pbits = .endpoint,
    },
};

/// Quantized fields for one BC7 block. Selectors are in texel order and may still need endpoint
/// reversal at the anchors before packing.
pub const Encoding = struct {
    mode: u3,
    partition: u6 = 0,
    // Zero preserves RGBA. Values 1–3 exchange the scalar channel with red, green or blue.
    rotation: u2 = 0,
    // Mode 4 stores scalar selectors first when this bit is set.
    selection: u1 = 0,
    // Endpoint codes include any shared low bit (p-bit) and use stored channel order.
    endpoints: [6][4]u8 = @splat(@splat(0)),
    // Color selectors come first in memory, followed by scalar selectors in the two-stream modes.
    indices: [2][16]u8 = @splat(@splat(0)),

    /// Pack a complete block without changing the fitted endpoint order in memory.
    pub fn write(self: *const Encoding, output: *[16]u8) void {
        switch (self.mode) {
            inline else => |number| self.writeMode(number, output),
        }
    }

    // An anchor stores only the low bits of its selector. Reversing both the pair and its selectors
    // preserves the texels while moving the anchor into the encodable half.
    fn orientForAnchors(self: *Encoding, comptime mode: Mode, partition: Partition) void {
        const color_bits = mode.colorIndexBits(self.selection);
        const maximum = (@as(u8, 1) << color_bits) - 1;
        const separate = mode.secondary_index_bits != 0;
        for (0..mode.subsets) |subset| {
            if (self.indices[0][partition.anchor(@intCast(subset))] <= maximum / 2) continue;
            const first = &self.endpoints[subset * 2];
            const second = &self.endpoints[subset * 2 + 1];
            for (0..if (separate) @as(usize, 3) else 4) |component|
                std.mem.swap(u8, &first[component], &second[component]);
            for (&self.indices[0], 0..) |*index, texel| {
                if (mode.subsets == 1 or partition.subset(@intCast(texel)) == subset) {
                    index.* = maximum - index.*;
                }
            }
        }
        if (separate) {
            const scalar_maximum = (@as(u8, 1) << mode.alphaIndexBits(self.selection)) - 1;
            if (self.indices[1][0] > scalar_maximum / 2) {
                std.mem.swap(u8, &self.endpoints[0][3], &self.endpoints[1][3]);
                for (&self.indices[1]) |*index| index.* = scalar_maximum - index.*;
            }
        }
    }

    /// The fast fitter knows the mode at compile time and can omit the unused fields.
    pub fn writeMode(self: *const Encoding, comptime number: u3, output: *[16]u8) void {
        std.debug.assert(self.mode == number);
        const mode = modes[number];
        const partition = Partition.select(mode.subsets, self.partition);
        var oriented = self.*;
        oriented.orientForAnchors(mode, partition);
        var writer: bptc.BlockWriter = .{};
        writer.put(@as(u64, 1) << number, @as(u8, number) + 1);
        if (mode.partition_bits != 0) writer.put(oriented.partition, mode.partition_bits);
        if (mode.has_rotation) writer.put(oriented.rotation, 2);
        if (mode.has_index_selection) writer.put(oriented.selection, 1);
        const count = @as(u8, mode.subsets) * 2;
        const pbit_shift: u3 = @intFromBool(mode.pbits != .none);
        inline for (0..3) |component| {
            inline for (0..count) |endpoint| {
                writer.put(oriented.endpoints[endpoint][component] >> pbit_shift, mode.color_bits);
            }
        }
        if (mode.alpha_bits != 0) {
            inline for (0..count) |endpoint| {
                writer.put(oriented.endpoints[endpoint][3] >> pbit_shift, mode.alpha_bits);
            }
        }
        switch (mode.pbits) {
            .none => {},
            .subset => inline for (0..mode.subsets) |subset| {
                writer.put(oriented.endpoints[subset * 2][0] & 1, 1);
            },
            .endpoint => inline for (0..count) |endpoint| {
                writer.put(oriented.endpoints[endpoint][0] & 1, 1);
            },
        }
        const primary = partition.packIndices(
            mode.subsets,
            mode.index_bits,
            &oriented.indices[oriented.selection],
        );
        writer.put(primary, bptc.selectorBitCount(mode.subsets, mode.index_bits));
        if (mode.secondary_index_bits != 0) {
            const secondary = partition.packIndices(
                mode.subsets,
                mode.secondary_index_bits,
                &oriented.indices[1 - oriented.selection],
            );
            writer.put(secondary, bptc.selectorBitCount(mode.subsets, mode.secondary_index_bits));
        }
        writer.finish(output);
    }
};

// Mode 5 stores alpha exactly. At selector 1, its weight of 21/64 can reconstruct the missing RGB
// code between any two seven-bit endpoints. The gap between 126 and 129 needs both endpoint orders
// to reach 127 and 128.
const solid_endpoints = table: {
    var pairs: [256]u16 = undefined;
    for (&pairs, 0..) |*pair, index| {
        const value: u8 = @intCast(index);
        const lower = (value - @intFromBool(value >= 128)) >> 1;
        const difference = value - expand(lower, 7);
        const first = lower + @intFromBool(difference == 2);
        const second = lower + @intFromBool(difference == 1);
        pair.* = first | (@as(u16, second) << 7);
    }
    break :table pairs;
};

/// Store a uniform tile exactly using mode 5 and a fixed RGB selector.
pub fn writeSolid(output: *[16]u8, color: [4]u8) void {
    const mode = modes[5];
    var writer: bptc.BlockWriter = .{};
    writer.put(1 << 5, 8); // Mode 5 with no channel rotation.
    inline for (color[0..3]) |value| writer.put(solid_endpoints[value], 2 * mode.color_bits);
    writer.put(color[3], mode.alpha_bits);
    writer.put(color[3], mode.alpha_bits);
    // One subset with two bits per selector. The anchor omits one bit from each stream.
    const indices: [16]u8 = @splat(1);
    const selectors = comptime Partition.select(1, 0).packIndices(1, mode.index_bits, &indices);
    writer.put(selectors, bptc.selectorBitCount(mode.subsets, mode.index_bits));
    // Both alpha endpoints are identical.
    writer.put(0, bptc.selectorBitCount(mode.subsets, mode.secondary_index_bits));
    writer.finish(output);
}

/// Reconstructs all sixteen texels, including RGB values under transparent alpha.
pub fn decode(encoded: *const [16]u8, output: *[16][4]u8) void {
    const wire = std.mem.readInt(u128, encoded, .little);
    switch (@ctz(encoded[0])) {
        inline 0...7 => |number| decodeMode(number, wire, output),
        else => output.* = @splat(.{ 0, 0, 0, 0 }),
    }
}

fn decodeMode(comptime number: u4, wire: u128, output: *[16][4]u8) void {
    const mode = modes[number];
    const count = @as(u8, mode.subsets) * 2;
    const partition_start = @as(u8, number) + 1;
    const rotation_start = partition_start + mode.partition_bits;
    const rotation_bits: u8 = if (mode.has_rotation) 2 else 0;
    const selection_start = rotation_start + rotation_bits;
    const color_start = selection_start + @intFromBool(mode.has_index_selection);
    const alpha_start = color_start + 3 * count * mode.color_bits;
    const pbit_start = alpha_start + count * mode.alpha_bits;
    const index_start = pbit_start + switch (mode.pbits) {
        .none => @as(u8, 0),
        .endpoint => count,
        .subset => mode.subsets,
    };
    const secondary_start = index_start + bptc.selectorBitCount(mode.subsets, mode.index_bits);
    const secondary_bits = bptc.selectorBitCount(mode.subsets, mode.secondary_index_bits);
    comptime std.debug.assert(secondary_start + secondary_bits == 128);

    const pattern = fieldBits(mode.partition_bits, wire, partition_start);
    const partition = Partition.select(mode.subsets, pattern);
    const rotation = if (mode.has_rotation) fieldBits(2, wire, rotation_start) else 0;
    // In mode 4 the selection bit assigns the secondary stream to RGB instead of alpha.
    const secondary_color = mode.has_index_selection and fieldBits(1, wire, selection_start) != 0;

    const has_pbit: u1 = @intFromBool(mode.pbits != .none);
    var endpoints: [count][4]u8 = undefined;
    inline for (0..count) |endpoint| {
        const pbit: u8 = switch (mode.pbits) {
            .none => 0,
            .endpoint => fieldBits(1, wire, pbit_start + endpoint),
            .subset => fieldBits(1, wire, pbit_start + endpoint / 2),
        };
        inline for (0..3) |channel| {
            const position = color_start + (channel * count + endpoint) * mode.color_bits;
            const value: u8 = fieldBits(mode.color_bits, wire, position);
            endpoints[endpoint][channel] = expand(
                (value << has_pbit) | pbit,
                mode.color_bits + has_pbit,
            );
        }
        if (mode.alpha_bits == 0) {
            endpoints[endpoint][3] = 255;
        } else {
            const value: u8 = fieldBits(
                mode.alpha_bits,
                wire,
                alpha_start + endpoint * mode.alpha_bits,
            );
            endpoints[endpoint][3] = expand((value << has_pbit) | pbit, mode.alpha_bits + has_pbit);
        }
    }

    var indices = partition.expandIndices(
        mode.subsets,
        mode.index_bits,
        @truncate(wire >> index_start),
    );
    // A partitioned tile benefits from vector subset selection when sixteen lanes fit in a native
    // vector. Mode 6 has one subset and uses the vector path on every target.
    const tile_lanes = std.simd.suggestVectorLength(i16) orelse 1;
    if (number == 6 or (mode.secondary_index_bits == 0 and tile_lanes >= 16)) {
        reconstructJoint(mode.subsets, mode.index_bits, endpoints, partition, indices, output);
        return;
    }
    var secondary: u64 = if (mode.secondary_index_bits != 0) partition.expandIndices(
        mode.subsets,
        mode.secondary_index_bits,
        @truncate(wire >> secondary_start),
    ) else 0;
    for (output, 0..) |*texel, index| {
        const subset = @as(usize, partition.subset(@intCast(index))) * 2;
        const primary_weight = bptc.weight(mode.index_bits, @truncate(indices));
        const secondary_weight = if (mode.secondary_index_bits != 0) bptc.weight(
            mode.secondary_index_bits,
            @truncate(secondary),
        ) else primary_weight;
        const rgb_weight = if (secondary_color) secondary_weight else primary_weight;
        const alpha_weight = if (secondary_color) primary_weight else secondary_weight;
        texel.* = interpolate(endpoints[subset], endpoints[subset + 1], rgb_weight, alpha_weight);
        if (rotation != 0) std.mem.swap(u8, &texel[rotation - 1], &texel[3]);
        indices >>= mode.index_bits;
        secondary >>= mode.secondary_index_bits;
    }
}

pub inline fn expand(value: u8, precision: u4) u8 {
    if (precision == 8) return value;
    const shift: u3 = @intCast(8 - precision);
    return (value << shift) | (value >> @as(u3, @intCast(precision - shift)));
}

pub inline fn interpolateComponent(first: u8, second: u8, weight: u16) u8 {
    return @intCast((first * (64 - weight) + second * weight + 32) >> 6);
}

fn interpolate(first: [4]u8, second: [4]u8, rgb_weight: u16, alpha_weight: u16) [4]u8 {
    const a: @Vector(4, u16) = @intCast(@as(@Vector(4, u8), first));
    const b: @Vector(4, u16) = @intCast(@as(@Vector(4, u8), second));
    const weight = @Vector(4, u16){ rgb_weight, rgb_weight, rgb_weight, alpha_weight };
    const inverse: @Vector(4, u16) = @as(@Vector(4, u16), @splat(64)) - weight;
    const sum = a * inverse + b * weight + @as(@Vector(4, u16), @splat(32));
    return @as(@Vector(4, u8), @truncate(sum >> @splat(6)));
}

// Joint palettes use one selector for all four components. Select the endpoints for each texel's
// subset, then interpolate the whole tile with a shared weight vector.
fn reconstructJoint(
    comptime subsets: u2,
    comptime width: u3,
    endpoints: [@as(usize, subsets) * 2][4]u8,
    partition: Partition,
    indices: u64,
    output: *[16][4]u8,
) void {
    const Values = @Vector(16, i16);
    const IDs = @Vector(16, u32);
    const weights: Values = @intCast(bptc.selectorWeights(width, indices));
    const active_subsets = if (subsets > 1) partition.subsetLanes() else undefined;
    var channels: [4]@Vector(16, u8) = undefined;
    inline for (0..4) |channel| {
        var first: Values = @splat(endpoints[0][channel]);
        var second: Values = @splat(endpoints[1][channel]);
        inline for (1..subsets) |subset| {
            const active = active_subsets == @as(IDs, @splat(subset));
            first = @select(
                i16,
                active,
                @as(Values, @splat(endpoints[2 * subset][channel])),
                first,
            );
            second = @select(
                i16,
                active,
                @as(Values, @splat(endpoints[2 * subset + 1][channel])),
                second,
            );
        }
        const base = first * @as(Values, @splat(64)) + @as(Values, @splat(32));
        const codes: @Vector(16, u16) = @bitCast((base + (second - first) * weights) >> @splat(6));
        channels[channel] = @truncate(codes);
    }
    output.* = @bitCast(std.simd.interlace(channels));
}

test "BC7 mode 6 blends all four channels at each palette weight" {
    const first = [4]u8{ 255, 23, 1, 99 };
    const second = [4]u8{ 0, 89, 255, 42 };
    var output: [16][4]u8 = undefined;
    reconstructJoint(
        1,
        4,
        .{ first, second },
        Partition.select(1, 0),
        0xfedc_ba98_7654_3210,
        &output,
    );
    for (bptc.interpolationWeights(4), output) |weight, actual|
        try std.testing.expectEqual(interpolate(first, second, weight, weight), actual);
}

test "BC7 modes 4 and 5 orient color and scalar anchors independently before rotation" {
    // Select only the endpoints so expected bytes need no interpolation or rounding.
    for ([_]u3{ 4, 5 }) |number| {
        const rgb_max: u8 = if (number == 4) 31 else 127;
        const alpha_max: u8 = if (number == 4) 63 else 255;
        for (0..if (number == 4) @as(usize, 2) else 1) |selection| {
            const rgb_last: u8 = if (selection == 1) 7 else 3;
            const alpha_last: u8 = if (number == 4 and selection == 0) 7 else 3;
            for (0..4) |rotation| {
                for (0..4) |anchor| {
                    var block: Encoding = .{
                        .mode = number,
                        .rotation = @intCast(rotation),
                        .selection = @intCast(selection),
                    };
                    block.endpoints[0] = .{ rgb_max, 0, 0, 0 };
                    block.endpoints[1] = .{ 0, rgb_max, rgb_max, alpha_max };
                    var expected: [16][4]u8 = undefined;
                    for (&expected, 0..) |*texel, index| {
                        const choice = index ^ anchor;
                        const rgb = choice & 1 != 0;
                        const alpha = choice & 2 != 0;
                        block.indices[0][index] = if (rgb) rgb_last else 0;
                        block.indices[1][index] = if (alpha) alpha_last else 0;
                        texel.* = if (rgb) .{ 0, 255, 255, 0 } else .{ 255, 0, 0, 0 };
                        if (alpha) texel[3] = 255;
                        if (rotation != 0) std.mem.swap(u8, &texel[3], &texel[rotation - 1]);
                    }
                    var wire: [16]u8 = undefined;
                    block.write(&wire);
                    var decoded: [16][4]u8 = undefined;
                    decode(&wire, &decoded);
                    try std.testing.expectEqual(expected, decoded);
                }
            }
        }
    }
}

test "BC7 reverses separate selector streams into a known mode 4 block" {
    // Both anchors select the high half. Swap RGB and alpha endpoints independently, then write
    // alpha first because index selection is one.
    const candidate: Encoding = .{
        .mode = 4,
        .rotation = 2,
        .selection = 1,
        .endpoints = .{
            .{ 31, 0, 31, 63 },
            .{ 0, 0, 31, 0 },
            @splat(0),
            @splat(0),
            @splat(0),
            @splat(0),
        },
        .indices = .{ [2]u8{ 4, 0 } ++
            @as([14]u8, @splat(7)), [2]u8{ 2, 0 } ++
            @as([14]u8, @splat(3)) },
    };
    var wire: [16]u8 = undefined;
    candidate.write(&wire);
    try std.testing.expectEqual(
        [16]u8{ 0xd0, 0xe0, 0x03, 0xf0, 0x3f, 0xf0, 0x1f, 0, 0, 0, 0x3e, 0, 0, 0, 0, 0 },
        wire,
    );
}

test "BC7 mode 4 selects separate RGB and alpha indices before rotating green" {
    const block = [16]u8{ 0xd0, 0xe0, 0x03, 0xf0, 0x3f, 0xf0, 0x1f, 0, 0, 0, 0x3e, 0, 0, 0, 0, 0 };
    var texels: [16][4]u8 = undefined;
    decode(&block, &texels);
    try std.testing.expectEqual([4]u8{ 108, 84, 255, 0 }, texels[0]);
    try std.testing.expectEqual([4]u8{ 255, 255, 255, 0 }, texels[1]);
    for (texels[2..]) |texel|
        try std.testing.expectEqual([4]u8{ 0, 0, 255, 0 }, texel);
}

test "BC7 mode 6 retains hidden RGB and reconstructs both endpoint p-bits" {
    const transparent = [16]u8{ 0xc0, 0xff, 0x9f, 0x42, 0x39, 0x9d, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const translucent = [16]u8{
        0xc0, 0xff, 0x7f, 0xb1, 0x20, 0x12, 0x01, 0x80, 1, 0, 0, 0, 0, 0, 0, 0,
    };
    var texels: [16][4]u8 = undefined;
    decode(&transparent, &texels);
    try std.testing.expectEqual(@as([16][4]u8, @splat(.{ 254, 40, 78, 0 })), texels);
    decode(&translucent, &texels);
    try std.testing.expectEqual(@as([16][4]u8, @splat(.{ 255, 23, 137, 1 })), texels);
}

test "BC7 reserved mode returns transparent black regardless of the unused bits" {
    const block = [1]u8{0} ++ @as([15]u8, @splat(0xff));
    var texels: [16][4]u8 = undefined;
    decode(&block, &texels);
    try std.testing.expectEqual(@as([16][4]u8, @splat(.{ 0, 0, 0, 0 })), texels);
}

test "BC7 mode 7 uses anchor omissions at the partition's texel coordinates" {
    const block = [16]u8{
        0x80, 0x11, 0xf8, 0x1f, 0x20, 0, 0x7e, 1, 0xea, 0x83, 0xff, 1, 0xcb, 0xe4, 0xe4, 0xe4,
    };
    const expected = [16][4]u8{
        .{ 0, 65, 40, 0 },
        .{ 173, 86, 141, 173 },
        .{ 255, 4, 85, 255 },
        .{ 4, 255, 255, 4 },
        .{ 0, 65, 40, 0 },
        .{ 82, 44, 27, 82 },
        .{ 169, 21, 13, 169 },
        .{ 4, 255, 255, 4 },
        .{ 0, 65, 40, 0 },
        .{ 82, 44, 27, 82 },
        .{ 169, 21, 13, 169 },
        .{ 251, 0, 0, 251 },
        .{ 0, 65, 40, 0 },
        .{ 82, 44, 27, 82 },
        .{ 169, 21, 13, 169 },
        .{ 251, 0, 0, 251 },
    };
    var texels: [16][4]u8 = undefined;
    decode(&block, &texels);
    try std.testing.expectEqual(expected, texels);
}
