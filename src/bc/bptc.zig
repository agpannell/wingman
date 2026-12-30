//! Shared partition and selector rules for BC6H and BC7, the BPTC formats. A partition assigns each
//! texel to a subset with its own endpoint pair. One texel per subset is an anchor whose selector
//! omits its high bit. Restoring those zero bits gives every selector the same width.

const std = @import("std");

pub const Partition = struct {
    /// Two bits per texel in row-major order, starting at the low bits.
    members: u32,
    /// Anchor texels after texel zero, sorted by position in the selector stream. Unused entries
    /// are zero. Use anchor() to look up a texel by subset ID.
    anchors: [2]u4,

    pub inline fn select(subset_count: u2, pattern: u6) Partition {
        return switch (subset_count) {
            1 => .{ .members = 0, .anchors = .{ 0, 0 } },
            2 => two_subsets[pattern],
            3 => three_subsets[pattern],
            else => unreachable,
        };
    }

    pub fn subset(self: Partition, texel: u4) u2 {
        return @truncate(self.members >> (@as(u5, texel) * 2));
    }

    /// Returns the subset ID for every texel in row-major order.
    pub fn subsetLanes(self: Partition) @Vector(16, u32) {
        const Members = @Vector(16, u32);
        const shifts = std.simd.iota(u5, 16) * @as(@Vector(16, u5), @splat(2));
        return (@as(Members, @splat(self.members)) >> shifts) & @as(Members, @splat(3));
    }

    /// Bit i is set when texel i belongs to this subset.
    pub fn subsetMask(self: Partition, id: u2) u16 {
        const different = self.members ^ (@as(u32, id) * 0x5555_5555);
        var matches = ~(different | (different >> 1)) & 0x5555_5555;
        // Compact one bit from each two-bit texel field into adjacent mask bits.
        matches = (matches | (matches >> 1)) & 0x3333_3333;
        matches = (matches | (matches >> 2)) & 0x0f0f_0f0f;
        matches = (matches | (matches >> 4)) & 0x00ff_00ff;
        return @truncate(matches | (matches >> 8));
    }

    /// Return the anchor of a present subset. The table sorts the nonzero anchors by texel.
    pub fn anchor(self: Partition, id: u2) u4 {
        if (id == 0) return 0;
        return if (self.subset(self.anchors[0]) == id) self.anchors[0] else self.anchors[1];
    }

    // Use full-width positions for both directions. Insert from low to high and remove from high to
    // low so moving the remaining bits never changes the next position.
    fn anchorBit(self: Partition, comptime ordinal: usize, comptime width: u3) u6 {
        const texel: u6 = if (ordinal == 0) 0 else self.anchors[ordinal - 1];
        return texel * width + (width - 1);
    }

    /// Restores the omitted selector bits for this partition. The first selector is lowest.
    pub fn expandIndices(
        self: Partition,
        comptime subset_count: u2,
        comptime width: u3,
        encoded: u64,
    ) u64 {
        var indices = encoded;
        inline for (0..subset_count) |ordinal| {
            indices = insertZero(indices, self.anchorBit(ordinal, width));
        }
        return indices;
    }

    /// Pack fixed-width selectors after checking that each omitted anchor bit is zero.
    pub fn packIndices(
        self: Partition,
        comptime subset_count: u2,
        comptime width: u3,
        indices: *const [16]u8,
    ) u64 {
        var packed_indices: u64 = 0;
        inline for (indices, 0..) |index, texel| {
            std.debug.assert(index < @as(u8, 1) << width);
            packed_indices |= @as(u64, index) << @intCast(texel * width);
        }
        inline for (0..subset_count) |ordinal| {
            const reverse = subset_count - 1 - ordinal;
            packed_indices = omitZero(packed_indices, self.anchorBit(reverse, width));
        }
        return packed_indices;
    }
};

/// Each subset omits one selector bit per stream. Width zero means the stream is absent.
pub fn selectorBitCount(comptime subsets: u2, comptime width: u3) comptime_int {
    return if (width == 0) 0 else 16 * @as(u8, width) - subsets;
}

fn omitZero(bits: u64, position: u6) u64 {
    const bit = @as(u64, 1) << position;
    std.debug.assert(bits & bit == 0);
    const low = bit - 1;
    return (bits & low) | ((bits >> 1) & ~low);
}

fn insertZero(bits: u64, position: u6) u64 {
    const low = (@as(u64, 1) << position) - 1;
    return (bits & low) | ((bits & ~low) << 1);
}

pub fn fieldBits(comptime width: u4, wire: u128, comptime position: u7) @Int(.unsigned, width) {
    return @truncate(wire >> position);
}

/// Uniformly spaced interpolation weights, rounded to units of 1/64.
pub fn weight(comptime width: u3, index: @Int(.unsigned, width)) u16 {
    const weights = comptime interpolationWeights(width);
    return weights[index];
}

/// Expands equal-width selectors, after anchor restoration, to their blend weights.
pub fn selectorWeights(comptime width: u3, indices: u64) @Vector(16, u16) {
    const Codes = @Vector(16, u16);
    const last = (1 << width) - 1;
    const packed_indices: @Vector(16, u64) = @splat(indices);
    const shifts = std.simd.iota(u6, 16) * @as(@Vector(16, u6), @splat(width));
    const selectors = @as(Codes, @truncate(packed_indices >> shifts)) & @as(Codes, @splat(last));
    // Round selector * 64 / (2^width - 1) to the nearest interpolation weight.
    return switch (width) {
        2 => selectors * @as(Codes, @splat(21)) + (selectors >> @splat(1)),
        3 => selectors * @as(Codes, @splat(9)) + (selectors >> @splat(2)),
        4 => selectors * @as(Codes, @splat(4)) + ((selectors + @as(Codes, @splat(2))) >> @splat(2)),
        else => unreachable,
    };
}

pub fn paletteWeights(width: u3) []const u8 {
    return switch (width) {
        2 => &comptime interpolationWeights(2),
        3 => &comptime interpolationWeights(3),
        4 => &comptime interpolationWeights(4),
        else => unreachable,
    };
}

pub fn interpolationWeights(comptime width: u3) [1 << width]u8 {
    const last = (1 << width) - 1;
    var weights: [last + 1]u8 = undefined;
    for (&weights, 0..) |*entry, index| {
        entry.* = @intCast((64 * index + last / 2) / last);
    }
    return weights;
}

/// Append the fields of one BPTC block to two little-endian words. A field can cross bit 64.
pub const BlockWriter = struct {
    low: u64 = 0,
    high: u64 = 0,
    cursor: u8 = 0,

    pub inline fn put(self: *BlockWriter, value: u64, width: u8) void {
        std.debug.assert(width != 0 and width < 64 and @as(u16, self.cursor) + width <= 128);
        std.debug.assert(value < (@as(u64, 1) << @intCast(width)));
        if (self.cursor < 64) {
            self.low |= value << @intCast(self.cursor);
            const low_width = 64 - self.cursor;
            if (width > low_width) self.high |= value >> @intCast(low_width);
        } else {
            self.high |= value << @intCast(self.cursor - 64);
        }
        self.cursor += width;
    }

    pub fn finish(self: BlockWriter, output: *[16]u8) void {
        std.debug.assert(self.cursor == 128);
        std.mem.writeInt(u64, output[0..8], self.low, .little);
        std.mem.writeInt(u64, output[8..16], self.high, .little);
    }
};

test "BPTC vector weights use the same rounding as the selector tables" {
    inline for (2..5) |width| {
        var indices: u64 = 0;
        const mask = (1 << width) - 1;
        for (0..16) |texel| {
            indices |= @as(u64, texel & mask) << @as(u6, @intCast(texel * width));
        }
        const weights: [16]u16 = selectorWeights(@intCast(width), indices);
        for (weights, 0..) |actual, texel|
            try std.testing.expectEqual(weight(@intCast(width), @intCast(texel & mask)), actual);
    }
}

test "BPTC writer preserves fields that straddle bit 64" {
    var writer: BlockWriter = .{};
    writer.put(0x3fff_ffff_ffff_ffff, 62);
    writer.put(0b101101, 6);
    writer.put(0x0123_4567_89ab_cdef, 60);
    var wire: [16]u8 = undefined;
    writer.finish(&wire);
    try std.testing.expectEqual(0x7fff_ffff_ffff_ffff, std.mem.readInt(u64, wire[0..8], .little));
    try std.testing.expectEqual(0x1234_5678_9abc_defb, std.mem.readInt(u64, wire[8..16], .little));
}

test "BPTC subset masks, lanes and anchors agree on row-major membership" {
    for (1..4) |count| {
        for (0..64) |pattern| {
            const partition = Partition.select(@intCast(count), @intCast(pattern));
            const lanes: [16]u32 = partition.subsetLanes();
            for (0..16) |texel| {
                const id = partition.subset(@intCast(texel));
                try std.testing.expect(id < count);
                try std.testing.expectEqual(id, lanes[texel]);
            }
            for (0..count) |subset| {
                const anchor = partition.anchor(@intCast(subset));
                try std.testing.expectEqual(subset, partition.subset(anchor));
                const mask = partition.subsetMask(@intCast(subset));
                for (0..16) |index| {
                    const expected = partition.subset(@intCast(index)) == subset;
                    try std.testing.expectEqual(expected, (mask >> @intCast(index)) & 1 != 0);
                }
            }
        }
    }
}

test "BPTC each stored selector bit maps to its full texel coordinate" {
    // One-subset modes use all three widths. Only BC7 mode 0 uses three subsets with three-bit
    // selectors, and it stores a four-bit partition number.
    inline for (.{ 1, 2, 3 }) |count| {
        inline for (2..5) |width| {
            if (width == 4 and count != 1) continue;
            const patterns = if (count == 1) 1 else if (count == 3 and width == 3) 16 else 64;
            for (0..patterns) |pattern| {
                const partition = Partition.select(count, @intCast(pattern));
                var wire_bit: u8 = 0;
                for (0..16) |texel| {
                    const id = partition.subset(@intCast(texel));
                    const anchor = partition.anchor(id) == texel;
                    const stored_width = width - @as(u8, @intFromBool(anchor));
                    for (0..stored_width) |bit| {
                        var indices: [16]u8 = @splat(0);
                        indices[texel] = @as(u8, 1) << @intCast(bit);
                        const encoded = @as(u64, 1) << @intCast(wire_bit);
                        const expanded = @as(u64, 1) << @intCast(texel * width + bit);
                        try std.testing.expectEqual(
                            encoded,
                            partition.packIndices(count, width, &indices),
                        );
                        try std.testing.expectEqual(
                            expanded,
                            partition.expandIndices(count, width, encoded),
                        );
                        wire_bit += 1;
                    }
                }
                try std.testing.expectEqual(selectorBitCount(count, width), wire_bit);
            }
        }
    }
}

test "BPTC anchor omissions restore the high bits at the full texel coordinates" {
    const three = Partition.select(3, 0);
    try std.testing.expectEqual(0, three.subset(0));
    try std.testing.expectEqual(1, three.subset(3));
    try std.testing.expectEqual(2, three.subset(15));
    // With two-bit indices the anchors at 0, 3 and 15 omit bits 1, 7 and 31.
    try std.testing.expectEqual(
        0x7fff_ff7d,
        @as(u32, @truncate(three.expandIndices(3, 2, 0x1fff_ffff))),
    );
    const one = Partition.select(1, 0);
    try std.testing.expectEqual(
        0xffff_ffff_ffff_fff7,
        one.expandIndices(1, 4, 0x7fff_ffff_ffff_ffff),
    );
}

// Row-major membership and anchor coordinates derived from Khronos Data Format 1.3.1, chapter 20,
// tables 114–118. BC6H uses the first 32 entries of the two-subset table.
// https://registry.khronos.org/DataFormat/specs/1.3/dataformat.1.3.html#bptcP2subset
const two_subsets = [64]Partition{
    .{ .members = 0x50505050, .anchors = .{ 15, 0 } },
    .{ .members = 0x40404040, .anchors = .{ 15, 0 } },
    .{ .members = 0x54545454, .anchors = .{ 15, 0 } },
    .{ .members = 0x54505040, .anchors = .{ 15, 0 } },
    .{ .members = 0x50404000, .anchors = .{ 15, 0 } },
    .{ .members = 0x55545450, .anchors = .{ 15, 0 } },
    .{ .members = 0x55545040, .anchors = .{ 15, 0 } },
    .{ .members = 0x54504000, .anchors = .{ 15, 0 } },
    .{ .members = 0x50400000, .anchors = .{ 15, 0 } },
    .{ .members = 0x55555450, .anchors = .{ 15, 0 } },
    .{ .members = 0x55544000, .anchors = .{ 15, 0 } },
    .{ .members = 0x54400000, .anchors = .{ 15, 0 } },
    .{ .members = 0x55555440, .anchors = .{ 15, 0 } },
    .{ .members = 0x55550000, .anchors = .{ 15, 0 } },
    .{ .members = 0x55555500, .anchors = .{ 15, 0 } },
    .{ .members = 0x55000000, .anchors = .{ 15, 0 } },
    .{ .members = 0x55150100, .anchors = .{ 15, 0 } },
    .{ .members = 0x00004054, .anchors = .{ 2, 0 } },
    .{ .members = 0x15010000, .anchors = .{ 8, 0 } },
    .{ .members = 0x00405054, .anchors = .{ 2, 0 } },
    .{ .members = 0x00004050, .anchors = .{ 2, 0 } },
    .{ .members = 0x15050100, .anchors = .{ 8, 0 } },
    .{ .members = 0x05010000, .anchors = .{ 8, 0 } },
    .{ .members = 0x40505054, .anchors = .{ 15, 0 } },
    .{ .members = 0x00404050, .anchors = .{ 2, 0 } },
    .{ .members = 0x05010100, .anchors = .{ 8, 0 } },
    .{ .members = 0x14141414, .anchors = .{ 2, 0 } },
    .{ .members = 0x05141450, .anchors = .{ 2, 0 } },
    .{ .members = 0x01155440, .anchors = .{ 8, 0 } },
    .{ .members = 0x00555500, .anchors = .{ 8, 0 } },
    .{ .members = 0x15014054, .anchors = .{ 2, 0 } },
    .{ .members = 0x05414150, .anchors = .{ 2, 0 } },
    .{ .members = 0x44444444, .anchors = .{ 15, 0 } },
    .{ .members = 0x55005500, .anchors = .{ 15, 0 } },
    .{ .members = 0x11441144, .anchors = .{ 6, 0 } },
    .{ .members = 0x05055050, .anchors = .{ 8, 0 } },
    .{ .members = 0x05500550, .anchors = .{ 2, 0 } },
    .{ .members = 0x11114444, .anchors = .{ 8, 0 } },
    .{ .members = 0x41144114, .anchors = .{ 15, 0 } },
    .{ .members = 0x44111144, .anchors = .{ 15, 0 } },
    .{ .members = 0x15055054, .anchors = .{ 2, 0 } },
    .{ .members = 0x01055040, .anchors = .{ 8, 0 } },
    .{ .members = 0x05041050, .anchors = .{ 2, 0 } },
    .{ .members = 0x05455150, .anchors = .{ 2, 0 } },
    .{ .members = 0x14414114, .anchors = .{ 2, 0 } },
    .{ .members = 0x50050550, .anchors = .{ 15, 0 } },
    .{ .members = 0x41411414, .anchors = .{ 15, 0 } },
    .{ .members = 0x00141400, .anchors = .{ 6, 0 } },
    .{ .members = 0x00041504, .anchors = .{ 6, 0 } },
    .{ .members = 0x00105410, .anchors = .{ 2, 0 } },
    .{ .members = 0x10541000, .anchors = .{ 6, 0 } },
    .{ .members = 0x04150400, .anchors = .{ 8, 0 } },
    .{ .members = 0x50410514, .anchors = .{ 15, 0 } },
    .{ .members = 0x41051450, .anchors = .{ 15, 0 } },
    .{ .members = 0x05415014, .anchors = .{ 2, 0 } },
    .{ .members = 0x14054150, .anchors = .{ 2, 0 } },
    .{ .members = 0x41050514, .anchors = .{ 15, 0 } },
    .{ .members = 0x41505014, .anchors = .{ 15, 0 } },
    .{ .members = 0x40011554, .anchors = .{ 15, 0 } },
    .{ .members = 0x54150140, .anchors = .{ 15, 0 } },
    .{ .members = 0x50505500, .anchors = .{ 15, 0 } },
    .{ .members = 0x00555050, .anchors = .{ 2, 0 } },
    .{ .members = 0x15151010, .anchors = .{ 2, 0 } },
    .{ .members = 0x54540404, .anchors = .{ 15, 0 } },
};

const three_subsets = [64]Partition{
    .{ .members = 0xaa685050, .anchors = .{ 3, 15 } },
    .{ .members = 0x6a5a5040, .anchors = .{ 3, 8 } },
    .{ .members = 0x5a5a4200, .anchors = .{ 8, 15 } },
    .{ .members = 0x5450a0a8, .anchors = .{ 3, 15 } },
    .{ .members = 0xa5a50000, .anchors = .{ 8, 15 } },
    .{ .members = 0xa0a05050, .anchors = .{ 3, 15 } },
    .{ .members = 0x5555a0a0, .anchors = .{ 3, 15 } },
    .{ .members = 0x5a5a5050, .anchors = .{ 8, 15 } },
    .{ .members = 0xaa550000, .anchors = .{ 8, 15 } },
    .{ .members = 0xaa555500, .anchors = .{ 8, 15 } },
    .{ .members = 0xaaaa5500, .anchors = .{ 6, 15 } },
    .{ .members = 0x90909090, .anchors = .{ 6, 15 } },
    .{ .members = 0x94949494, .anchors = .{ 6, 15 } },
    .{ .members = 0xa4a4a4a4, .anchors = .{ 5, 15 } },
    .{ .members = 0xa9a59450, .anchors = .{ 3, 15 } },
    .{ .members = 0x2a0a4250, .anchors = .{ 3, 8 } },
    .{ .members = 0xa5945040, .anchors = .{ 3, 15 } },
    .{ .members = 0x0a425054, .anchors = .{ 3, 8 } },
    .{ .members = 0xa5a5a500, .anchors = .{ 8, 15 } },
    .{ .members = 0x55a0a0a0, .anchors = .{ 3, 15 } },
    .{ .members = 0xa8a85454, .anchors = .{ 3, 15 } },
    .{ .members = 0x6a6a4040, .anchors = .{ 3, 8 } },
    .{ .members = 0xa4a45000, .anchors = .{ 6, 15 } },
    .{ .members = 0x1a1a0500, .anchors = .{ 8, 10 } },
    .{ .members = 0x0050a4a4, .anchors = .{ 3, 5 } },
    .{ .members = 0xaaa59090, .anchors = .{ 8, 15 } },
    .{ .members = 0x14696914, .anchors = .{ 6, 8 } },
    .{ .members = 0x69691400, .anchors = .{ 6, 10 } },
    .{ .members = 0xa08585a0, .anchors = .{ 8, 15 } },
    .{ .members = 0xaa821414, .anchors = .{ 5, 15 } },
    .{ .members = 0x50a4a450, .anchors = .{ 10, 15 } },
    .{ .members = 0x6a5a0200, .anchors = .{ 8, 15 } },
    .{ .members = 0xa9a58000, .anchors = .{ 8, 15 } },
    .{ .members = 0x5090a0a8, .anchors = .{ 3, 15 } },
    .{ .members = 0xa8a09050, .anchors = .{ 3, 15 } },
    .{ .members = 0x24242424, .anchors = .{ 5, 10 } },
    .{ .members = 0x00aa5500, .anchors = .{ 6, 10 } },
    .{ .members = 0x24924924, .anchors = .{ 8, 10 } },
    .{ .members = 0x24499224, .anchors = .{ 8, 9 } },
    .{ .members = 0x50a50a50, .anchors = .{ 10, 15 } },
    .{ .members = 0x500aa550, .anchors = .{ 6, 15 } },
    .{ .members = 0xaaaa4444, .anchors = .{ 3, 15 } },
    .{ .members = 0x66660000, .anchors = .{ 8, 15 } },
    .{ .members = 0xa5a0a5a0, .anchors = .{ 5, 15 } },
    .{ .members = 0x50a050a0, .anchors = .{ 3, 15 } },
    .{ .members = 0x69286928, .anchors = .{ 6, 15 } },
    .{ .members = 0x44aaaa44, .anchors = .{ 6, 15 } },
    .{ .members = 0x66666600, .anchors = .{ 8, 15 } },
    .{ .members = 0xaa444444, .anchors = .{ 3, 15 } },
    .{ .members = 0x54a854a8, .anchors = .{ 3, 15 } },
    .{ .members = 0x95809580, .anchors = .{ 5, 15 } },
    .{ .members = 0x96969600, .anchors = .{ 5, 15 } },
    .{ .members = 0xa85454a8, .anchors = .{ 5, 15 } },
    .{ .members = 0x80959580, .anchors = .{ 8, 15 } },
    .{ .members = 0xaa141414, .anchors = .{ 5, 15 } },
    .{ .members = 0x96960000, .anchors = .{ 10, 15 } },
    .{ .members = 0xaaaa1414, .anchors = .{ 5, 15 } },
    .{ .members = 0xa05050a0, .anchors = .{ 10, 15 } },
    .{ .members = 0xa0a5a5a0, .anchors = .{ 8, 15 } },
    .{ .members = 0x96000000, .anchors = .{ 13, 15 } },
    .{ .members = 0x40804080, .anchors = .{ 3, 15 } },
    .{ .members = 0xa9a8a9a8, .anchors = .{ 12, 15 } },
    .{ .members = 0xaaaaaa44, .anchors = .{ 3, 15 } },
    .{ .members = 0x2a4a5254, .anchors = .{ 3, 8 } },
};
