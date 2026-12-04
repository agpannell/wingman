//! Sizes the stored mips and complete file footprint. Each level halves the logical axes, rounding
//! down and clamping them to one. Round width and height up to storage units, align the row pitch,
//! then multiply by the stored rows for one plane and by depth for the mip. The payload repeats
//! that chain for every array element and present face. Range selection uses a prefix of the same
//! chain and adds the selected depth plane's displacement.
//!
//! The checked scalar walk is the reference for every path. It retains individual mip geometry when
//! the caller needs it. For totals, dispatch follows the available geometry:
//!
//! * Bounded short chains measure two to four mips directly. One-shot reads retain these
//!   measurements to select a plane. Arbitrary padding or wide extents use the checked walk.
//! * Tight power-of-two storage axes use geometric sums. A one-unit axis can turn the rest of the
//!   chain into a smaller calculation, even with irregular base extents.
//! * Tight irregular chains can use grouped vector sums when the CPU has eight u32 lanes and the
//!   storage products fit in those lanes. The narrow-vector block tables cover small extents and
//!   produce the same totals with packed lane products.
//! * The block solvers can retain the base or second mip's first volume plane while sizing the
//!   chain. Grouped sizing also retains smaller planes from the first group of a single-plane
//!   chain.
//! * For uncompressed legacy files, the reader can test whether DWORD padding changes the chain
//!   before it knows the file size. When the size selects DWORD rows, add padding to the tight
//!   total.
//!
//! Extent, lane-width, and alignment bounds prove the arithmetic. Minimum mip counts let setup pay
//! for itself. Reader dispatch is in read_admission.

const std = @import("std");
const dds = @import("../dds.zig");
const RowLayout = @import("RowLayout.zig");
const topology = @import("topology.zig");
const Extent = RowLayout.Extent;
const Mip = RowLayout.Mip;
const TextureInfo = dds.TextureInfo;

/// Extent bound that makes a tight DDS footprint representable on a 64-bit target.
pub const bounded_tight_extent = 4096;

// The bound assumes at most 16 bytes per stored texel or block.
comptime {
    for (std.enums.values(dds.Format)) |format|
        std.debug.assert(format.unitByteCount() <= 16);
}

const mip_group_size = 8;
const MipLanes = @Vector(mip_group_size, u32);
const MipShifts = @Vector(mip_group_size, u5);
const uses_grouped_mips = (std.simd.suggestVectorLength(u32) orelse 0) >= mip_group_size;

/// Seek crossover in mips. Shorter runs use direct geometry and avoid preparing a grouped sum.
pub const minimum_planar_seek_levels = if (uses_grouped_mips) 4 else 3;

/// Whether four-byte alignment adds padding to any declared row of a tight raw chain. This only
/// compares the row layouts. The padded byte count is needed when that layout is selected.
pub fn hasDwordPadding(texture: TextureInfo, texel_bytes: usize) bool {
    const texel_alignment_bits = @ctz(texel_bytes);
    if (texel_alignment_bits >= 2) return false;
    // Each mip consumes one trailing zero in the width. Each pitch needs two alignment bits.
    const required_width_bits = texture.mip_count - 1 + (2 - texel_alignment_bits);
    return @ctz(texture.width) < required_width_bits;
}

pub const Chain = struct {
    byte_count: usize,
    slice_count: usize,

    /// Returns the byte count with four-byte row alignment for a measured tight raw chain.
    pub noinline fn dwordPaddedByteCount(
        self: Chain,
        texture: TextureInfo,
        texel_bytes: usize,
    ) error{SizeOverflow}!usize {
        const texel_remainder: u2 = @truncate(texel_bytes);
        if (texel_remainder == 0) return self.byte_count;

        var byte_count = self.byte_count;
        var extent: Extent = .base(texture);
        for (0..texture.mip_count) |_| {
            const texel_count: u2 = @truncate(extent.width);
            // The low two bits of the row size determine the bytes needed for alignment.
            const row_padding: u2 = 0 -% (texel_count *% texel_remainder);
            // The tight chain includes at least one byte for every stored row.
            const row_count = @as(usize, extent.height) * extent.depth;
            const padding = std.math.mul(
                usize,
                row_count,
                row_padding,
            ) catch return error.SizeOverflow;
            byte_count = std.math.add(usize, byte_count, padding) catch return error.SizeOverflow;
            extent = extent.smaller(1);
        }
        return byte_count;
    }

    pub fn fileFootprint(
        self: Chain,
        chain_count: usize,
        header_size: usize,
    ) error{SizeOverflow}!FileFootprint {
        if (chain_count == 1) {
            const file_size = std.math.add(
                usize,
                header_size,
                self.byte_count,
            ) catch return error.SizeOverflow;
            return .{ .file_size = file_size, .slice_count = self.slice_count };
        }
        const slices = std.math.mul(
            usize,
            self.slice_count,
            chain_count,
        ) catch return error.SizeOverflow;
        const payload = std.math.mul(
            usize,
            self.byte_count,
            chain_count,
        ) catch return error.SizeOverflow;
        const file_size = std.math.add(usize, header_size, payload) catch return error.SizeOverflow;
        return .{ .file_size = file_size, .slice_count = slices };
    }
};

pub const FileFootprint = struct {
    file_size: usize,
    slice_count: usize,

    pub inline fn checkSizeAndLimits(
        self: FileFootprint,
        file_size: ?usize,
        limits: dds.Limits,
    ) error{ InvalidDds, LimitExceeded }!void {
        if (file_size) |size| {
            if (size != self.file_size) return error.InvalidDds;
        }
        try self.checkLimits(limits);
    }

    pub fn checkLimits(self: FileFootprint, limits: dds.Limits) error{LimitExceeded}!void {
        const too_many_planes = self.slice_count > limits.maximum_slices;
        if (too_many_planes or self.file_size > limits.maximum_encoded_bytes)
            return error.LimitExceeded;
    }
};

/// Requires positive admitted extents and mip count, a concrete format, and a positive power-of-two
/// alignment in bytes. Compressed rows use one. Optional geometry storage holds at least one slot
/// per mip.
pub fn measureChain(texture: TextureInfo, alignment: u32, mips: ?[]Mip) dds.Error!Chain {
    const rows: RowLayout = .init(texture.format, alignment);
    if (mips == null) return measureStoredChain(texture, rows, std.math.maxInt(u32));
    return measureMips(texture, rows, mips);
}

/// Measures the chain and retains its base mip for a caller that needs its geometry.
pub inline fn measureChainAndBase(
    texture: TextureInfo,
    rows: RowLayout,
    limits: dds.Limits,
    base: *Mip,
) dds.Error!Chain {
    if (texture.mip_count == 1) {
        const bounded_mip = canMeasureBoundedMip(texture, limits);
        base.* = if (bounded_mip) measureBoundedMip(
            texture,
            rows,
        ) else try rows.measure(.base(texture));
        return .{ .byte_count = base.mip_bytes, .slice_count = texture.depth };
    }
    const bounded_extent = limits.maximum_extent <= bounded_tight_extent;
    const bounded_tight = @bitSizeOf(usize) >= 64 and bounded_extent and rows.alignment_mask == 0;
    if (bounded_tight and texture.mip_count <= 3) {
        var measured: ShortChain = undefined;
        const chain = measureShortTightChain(.base(texture), texture.mip_count, rows, &measured);
        base.* = measured.first;
        return chain;
    }
    const chain = try measureStoredChain(texture, rows, limits.maximum_extent);
    base.* = try rows.measure(.base(texture));
    return chain;
}

pub inline fn canMeasureBoundedMip(texture: TextureInfo, limits: dds.Limits) bool {
    const wide_platform = @bitSizeOf(usize) >= 64;
    const within_single_mip_bound = limits.maximum_extent <= std.math.maxInt(u16);
    return texture.mip_count == 1 and wide_platform and within_single_mip_bound;
}

/// Measures one mip with admitted extents of at most 16 bits on a 64-bit target. Even the largest
/// valid u32 alignment gives a pitch of at most 2^31 bytes at these extents. Multiplying that pitch
/// by the row and depth counts fits in 64 bits.
pub inline fn measureBoundedMip(texture: TextureInfo, rows: RowLayout) Mip {
    return rows.measureAdmitted(.base(texture));
}

/// Whether this target can use the block-count lookup for tight volumes.
const uses_packed_block_volumes = !uses_grouped_mips and BlockMipTail.available;

inline fn fitsPackedBlockVolume(texture: TextureInfo, rows: RowLayout) bool {
    const max_plane_extent = @max(texture.width, texture.height);
    const within_tables = max_plane_extent < BlockMipTail.extent_limit * 2 and texture.depth <
        BlockMipTail.depth_limit * 2;
    return uses_packed_block_volumes and rows.alignment_mask == 0 and rows.block_shift == 2 and
        texture.mip_count >= 3 and max_plane_extent > 4 and within_tables;
}

/// Whether grouped sizing can retain plane geometry on this target.
pub const can_retain_grouped_plane = @bitSizeOf(usize) >= 64 and uses_grouped_mips;

/// Whether this target can retain a plane while measuring a tight block volume.
pub const has_block_volume_plane_solver = uses_packed_block_volumes or can_retain_grouped_plane;

pub const ChainWithPlane = struct {
    chain: Chain,
    row_pitch: usize,
    plane_bytes: usize,
    /// Bytes of complete mips before the selected plane's mip.
    preceding_bytes: usize,
};

/// Measures a tight block volume and the first plane of mip zero or one when a solver covers it.
/// Requires admitted geometry with more than one depth plane.
pub inline fn measureBlockVolumeWithPlane(
    texture: TextureInfo,
    rows: RowLayout,
    comptime mip: u1,
) ?ChainWithPlane {
    const base: Extent = .base(texture);
    if (can_retain_grouped_plane) {
        // The geometric volume sum handles depths that are powers of two.
        if (texture.mip_count < 4 or std.math.isPowerOfTwo(texture.depth)) return null;
        const axes = groupedVolumeAxes(
            base,
            texture.mip_count,
            rows.block_shift,
        ) orelse return null;
        if (mip == 0) {
            const row_pitch = axes.columns * rows.unit_bytes;
            return .{
                .chain = measureGroupedVolumeChain(
                    base,
                    texture.mip_count,
                    rows.block_shift,
                    rows.unit_bytes,
                ) catch unreachable,
                .row_pitch = row_pitch,
                .plane_bytes = row_pitch * axes.rows,
                .preceding_bytes = 0,
            };
        }
        const volume = measureGroupedVolumeUnits(
            base,
            texture.mip_count,
            rows.block_shift,
            .second_plane,
        );
        const width = @max(1, base.width >> 1);
        // Bounded u32 unit counts fit in usize when scaled on grouped targets.
        return .{
            .chain = .{
                .byte_count = @as(usize, volume.unit_count) * rows.unit_bytes,
                .slice_count = volume.slice_count,
            },
            .row_pitch = RowLayout.coveringUnits(width, rows.block_shift) * rows.unit_bytes,
            .plane_bytes = @as(usize, volume.plane_units) * rows.unit_bytes,
            .preceding_bytes = @as(usize, volume.preceding_units) * rows.unit_bytes,
        };
    }
    if (!fitsPackedBlockVolume(texture, rows)) {
        if (mip == 1 and texture.depth <= 3 and texture.mip_count >= 5 and @max(
            base.width,
            base.height,
        ) <= bounded_tight_extent) {
            return measureShallowBlockVolumeWithMipOne(base, texture.mip_count, rows);
        }
        return null;
    }
    const volume = BlockMipTail.measureVolume(
        base,
        texture.mip_count,
        rows.unit_bytes,
        if (mip == 0) .base_plane else .second_plane,
    );
    return .{
        .chain = .{ .byte_count = volume.byte_count, .slice_count = volume.slice_count },
        .row_pitch = volume.row_pitch,
        .plane_bytes = volume.plane_bytes,
        .preceding_bytes = volume.preceding_bytes,
    };
}

/// Measures a bounded volume with depth two or three. Every smaller mip holds one plane, so its
/// normal planar chain supplies the full tail size.
noinline fn measureShallowBlockVolumeWithMipOne(
    base: Extent,
    levels: u32,
    rows: RowLayout,
) ChainWithPlane {
    const prefix = rows.measureAdmitted(base);
    const tail = base.smaller(1);
    const plane = rows.measureAdmitted(tail);
    const tail_units = tightPlaneUnits(
        tail.width,
        tail.height,
        levels - 1,
        rows.block_shift,
        .measure_chain,
    ) catch unreachable;
    return .{
        .chain = .{
            .byte_count = prefix.mip_bytes + @as(usize, @intCast(tail_units)) * rows.unit_bytes,
            .slice_count = base.depth + levels - 1,
        },
        .row_pitch = plane.row_pitch,
        .plane_bytes = plane.plane_bytes,
        .preceding_bytes = prefix.mip_bytes,
    };
}

/// Measures a tight planar block chain and retains a plane from the first post-base group. Admitted
/// 16-bit dimensions bound the byte counts on grouped targets.
pub inline fn measureBlockPlanarWithPlane(
    texture: TextureInfo,
    rows: RowLayout,
    mip: u32,
) ?ChainWithPlane {
    std.debug.assert(can_retain_grouped_plane);
    std.debug.assert(rows.block_shift == 2 and rows.alignment_mask == 0 and texture.depth == 1);
    if (mip == 0 or mip > mip_group_size or mip >= texture.mip_count or texture.mip_count < 4)
        return null;
    if ((texture.width | texture.height) > std.math.maxInt(u16)) return null;
    const columns = RowLayout.coveringUnits(texture.width, 2);
    const row_count = RowLayout.coveringUnits(texture.height, 2);
    const base_bytes = columns * row_count * rows.unit_bytes;
    const tail = groupedMipTail(
        texture.width,
        texture.height,
        texture.mip_count,
        2,
        .selected_plane,
        @intCast(mip),
    );
    const width = @max(1, texture.width >> @as(u5, @intCast(mip)));
    return .{
        .chain = .{
            .byte_count = base_bytes + @as(usize, tail.unit_count) * rows.unit_bytes,
            .slice_count = texture.mip_count,
        },
        .row_pitch = RowLayout.coveringUnits(width, 2) * rows.unit_bytes,
        .plane_bytes = @as(usize, tail.plane_units) * rows.unit_bytes,
        .preceding_bytes = base_bytes + @as(usize, tail.preceding_units) * rows.unit_bytes,
    };
}

/// Measures the bytes and plane count of one chain. The admitted width, height, and depth are
/// positive and fit maximum_extent; the row layout already has a valid alignment.
pub inline fn measureStoredChain(
    texture: TextureInfo,
    rows: RowLayout,
    maximum_extent: u32,
) dds.Error!Chain {
    if (texture.mip_count == 1) {
        const mip = try rows.measure(.base(texture));
        return .{ .byte_count = mip.mip_bytes, .slice_count = texture.depth };
    }
    // On targets with narrow vectors, sum short tight chains before the general planar and volume
    // paths choose a walk or a lookup table.
    const bounded = @bitSizeOf(usize) >= 64 and maximum_extent <= bounded_tight_extent;
    const tight = rows.alignment_mask == 0;
    if (!uses_grouped_mips and bounded and texture.mip_count <= 3 and tight) {
        return measureShortTightChain(.base(texture), texture.mip_count, rows, null);
    }
    if (texture.depth == 1 and tight) {
        return measureTightPlaneChain(texture, rows);
    }
    const max_plane_extent = @max(texture.width, texture.height);
    // A one-block plane stays one block throughout the chain. The packed solver handles the
    // changing planes on targets that lack the wider grouped solver below.
    if (fitsPackedBlockVolume(texture, rows)) {
        return BlockMipTail.measureVolume(
            .base(texture),
            texture.mip_count,
            rows.unit_bytes,
            .totals,
        );
    }
    if (texture.mip_count >= 4 and tight) {
        const power_of_two_depth = std.math.isPowerOfTwo(texture.depth);
        if (power_of_two_depth or !uses_grouped_mips) {
            const columns = RowLayout.coveringUnits(texture.width, rows.block_shift);
            const row_count = RowLayout.coveringUnits(texture.height, rows.block_shift);
            const bounded_extents = maximum_extent <= bounded_tight_extent;
            const narrow_raw = rows.block_shift == 0 and @min(columns, row_count) == 1;
            if (!uses_grouped_mips and bounded_extents and narrow_raw) {
                return measureNarrowRawVolume(
                    max_plane_extent,
                    texture.depth,
                    texture.mip_count,
                    rows.unit_bytes,
                );
            }
            const power_of_two_columns = std.math.isPowerOfTwo(columns);
            const power_of_two_rows = std.math.isPowerOfTwo(row_count);
            if (power_of_two_columns and power_of_two_rows) {
                if (power_of_two_depth) {
                    return measurePowerOfTwoVolumeChain(
                        @intCast(columns),
                        @intCast(row_count),
                        texture.depth,
                        texture.mip_count,
                        rows.unit_bytes,
                    );
                }
                return measureVolumeWithPowerOfTwoPlanes(
                    @intCast(columns),
                    @intCast(row_count),
                    texture.depth,
                    texture.mip_count,
                    rows.unit_bytes,
                );
            }
            // A long irregular chain may reach power-of-two plane axes at mip 1. Leave short or
            // already narrow volumes to their existing calculations.
            if (!uses_grouped_mips and texture.mip_count >= 6 and texture.depth >= 4 and @min(
                columns,
                row_count,
            ) >= 4) {
                const next_columns = RowLayout.coveringUnits(texture.width >> 1, rows.block_shift);
                const next_rows = RowLayout.coveringUnits(texture.height >> 1, rows.block_shift);
                if (std.math.isPowerOfTwo(next_columns) and std.math.isPowerOfTwo(next_rows)) {
                    const suffix = try measureVolumeWithPowerOfTwoPlanes(
                        @intCast(next_columns),
                        @intCast(next_rows),
                        texture.depth >> 1,
                        texture.mip_count - 1,
                        rows.unit_bytes,
                    );
                    const base_units = std.math.mul(
                        u64,
                        @as(u64, columns) * row_count,
                        texture.depth,
                    ) catch return error.SizeOverflow;
                    const base_bytes = try storageByteCount(base_units, rows.unit_bytes);
                    const bytes = std.math.add(
                        usize,
                        base_bytes,
                        suffix.byte_count,
                    ) catch return error.SizeOverflow;
                    // Every plane uses at least one stored byte.
                    return .{
                        .byte_count = bytes,
                        .slice_count = texture.depth + suffix.slice_count,
                    };
                }
            }
            if (!uses_grouped_mips and texture.mip_count >= 5) {
                // Leave at least three levels with one depth plane or one stored row or column.
                const latest_tail: u5 = @intCast(texture.mip_count - 3);
                const unit_edge = @as(u32, 1) << rows.block_shift;
                const short_edge = @min(texture.width, texture.height);
                if (texture.depth >> latest_tail <= 1 or short_edge >> latest_tail <= unit_edge) {
                    return measureVolumeWithTail(
                        .base(texture),
                        texture.mip_count,
                        rows.block_shift,
                        @as(u64, columns) * row_count,
                        rows.unit_bytes,
                    );
                }
            }
        }
        if (uses_grouped_mips) {
            const base: Extent = .base(texture);
            if (groupedVolumeAxes(base, texture.mip_count, rows.block_shift) != null) {
                return measureGroupedVolumeChain(
                    base,
                    texture.mip_count,
                    rows.block_shift,
                    rows.unit_bytes,
                );
            }
        }
    }
    if (bounded) {
        return measureBoundedFallback(texture, rows);
    }
    return measureMips(texture, rows, null);
}

/// Measures a chain whose extents have already been bounded on a 64-bit target.
noinline fn measureBoundedFallback(texture: TextureInfo, rows: RowLayout) Chain {
    if (texture.depth <= 1 or texture.mip_count > 3 or rows.alignment_mask != 0) {
        // The admitted extents are at most 4096 and there are at most thirteen mips. Even with the
        // largest u32 power-of-two row alignment, a mip holds at most 2^55 bytes.
        return sumMips(texture, rows, null, false) catch unreachable;
    }

    if ((std.simd.suggestVectorLength(u64) orelse 0) >= 4) {
        return measureShortVolumeGroup(texture, rows);
    }

    return measureShortTightChain(.base(texture), texture.mip_count, rows, null);
}

test "DDS bounded sizing handles the largest row alignment" {
    if (@bitSizeOf(usize) < 64) return;
    const texture: TextureInfo = .{
        .width = bounded_tight_extent,
        .height = bounded_tight_extent,
        .depth = bounded_tight_extent,
        .mip_count = 13,
        .dimension = .three,
        .format = .rgba32_float,
    };
    const rows: RowLayout = .init(texture.format, 1 << 31);
    try std.testing.expectEqual(
        try measureMips(texture, rows, null),
        try measureStoredChain(texture, rows, bounded_tight_extent),
    );
}

/// Measurements for two to four mips within the 64-bit extent bound. The first two measurements are
/// always present. The third and fourth are populated when the file declares those levels.
pub const ShortChain = struct {
    first: Mip,
    second: Mip,
    third: ?Mip,
    fourth: ?Mip = null,

    pub inline fn total(self: ShortChain) Chain {
        const third_bytes = if (self.third) |mip| mip.mip_bytes else 0;
        const fourth_bytes = if (self.fourth) |mip| mip.mip_bytes else 0;
        const base_depth: usize = self.first.extent.depth;
        const third_depth = if (self.third) |mip| mip.extent.depth else 0;
        const fourth_depth = if (self.fourth) |mip| mip.extent.depth else 0;
        return .{
            .byte_count = self.first.mip_bytes + self.second.mip_bytes + third_bytes + fourth_bytes,
            .slice_count = base_depth + self.second.extent.depth + third_depth + fourth_depth,
        };
    }

    /// Applies four-byte padding to tight raw texel rows within the short-chain bound.
    pub inline fn alignDwordRows(self: *ShortChain) Chain {
        self.first = padDwordRows(self.first);
        self.second = padDwordRows(self.second);
        if (self.third) |*mip| mip.* = padDwordRows(mip.*);
        if (self.fourth) |*mip| mip.* = padDwordRows(mip.*);
        return self.total();
    }

    inline fn padDwordRows(mip: Mip) Mip {
        var padded = mip;
        padded.row_pitch = std.mem.alignForward(usize, mip.row_pitch, 4);
        padded.plane_bytes = padded.row_pitch * mip.row_count;
        padded.mip_bytes = padded.plane_bytes * mip.extent.depth;
        return padded;
    }
};

/// Measures two to four tight mips on a 64-bit target and optionally retains their geometry. Each
/// positive extent fits bounded_tight_extent, so each level fits within 2^40 bytes.
pub inline fn measureShortTightChain(
    base: Extent,
    levels: u32,
    rows: RowLayout,
    measured: ?*ShortChain,
) Chain {
    const second = rows.measureAdmitted(base.smaller(1));
    const first = rows.measureAdmitted(base);
    var chain: Chain = .{
        .byte_count = first.mip_bytes + second.mip_bytes,
        .slice_count = @as(usize, base.depth) + second.extent.depth,
    };
    if (measured) |output| output.* = .{ .first = first, .second = second, .third = null };
    if (levels >= 3) {
        const third = rows.measureAdmitted(base.smaller(2));
        chain.byte_count += third.mip_bytes;
        chain.slice_count += third.extent.depth;
        if (measured) |output| output.third = third;
    }
    if (levels == 4) {
        const fourth = rows.measureAdmitted(base.smaller(3));
        chain.byte_count += fourth.mip_bytes;
        chain.slice_count += fourth.extent.depth;
        if (measured) |output| output.fourth = fourth;
    }
    return chain;
}

test "DDS short tight chains match the checked mip walk" {
    const cases = [_]TextureInfo{
        .{ .width = 127, .height = 65, .format = .bc1 },
        .{ .width = 127, .height = 65, .dimension = .three, .format = .bc1 },
        .{ .width = 133, .height = 1021, .depth = 17, .dimension = .three, .format = .bc1 },
        .{ .width = 1, .depth = 257, .dimension = .three, .format = .r8 },
        .{
            .width = 4096,
            .height = 4095,
            .depth = 7,
            .dimension = .three,
            .format = .rgba32_float,
        },
        .{ .width = 1, .height = 4096, .format = .bgr8 },
    };
    for (cases) |base| {
        var texture = base;
        const rows: RowLayout = .init(texture.format, 1);
        for (2..5) |levels| {
            texture.mip_count = @intCast(levels);
            var expected_mips: [4]Mip = undefined;
            const expected = try measureMips(texture, rows, &expected_mips);
            const measured = try measureStoredChain(texture, rows, bounded_tight_extent);
            try std.testing.expectEqual(expected, measured);
            if (@bitSizeOf(usize) >= 64) {
                var retained: ShortChain = undefined;
                const total = measureShortTightChain(
                    .base(texture),
                    texture.mip_count,
                    rows,
                    &retained,
                );
                try std.testing.expectEqual(expected, total);
                try std.testing.expectEqual(expected, retained.total());
                try std.testing.expectEqual(expected_mips[0], retained.first);
                try std.testing.expectEqual(expected_mips[1], retained.second);
                try std.testing.expectEqual(
                    if (levels >= 3) expected_mips[2] else null,
                    retained.third,
                );
                try std.testing.expectEqual(
                    if (levels == 4) expected_mips[3] else null,
                    retained.fourth,
                );
            }
        }
    }
}

/// Measures two or three tight volume mips within bounded_tight_extent in one SIMD group.
inline fn measureShortVolumeGroup(texture: TextureInfo, rows: RowLayout) Chain {
    const Axis = @Vector(4, u32);
    const Wide = @Vector(4, u64);
    const Shifts = @Vector(4, u5);
    const one: Axis = @splat(1);
    const levels: Shifts = .{ 0, 1, 2, 3 };
    const block_shift: Shifts = @splat(rows.block_shift);
    const rounding: Axis = @splat((@as(u32, 1) << rows.block_shift) - 1);

    const widths = @as(Axis, @splat(texture.width)) >> levels;
    const heights = @as(Axis, @splat(texture.height)) >> levels;
    const depths = @max(one, @as(Axis, @splat(texture.depth)) >> levels);
    const columns = @max(one, (widths + rounding) >> block_shift);
    const row_count = @max(one, (heights + rounding) >> block_shift);
    // Zero depth excludes undeclared levels from both totals.
    const live = @as(Axis, levels) < @as(Axis, @splat(texture.mip_count));
    const planes = @select(u32, live, depths, @as(Axis, @splat(0)));
    // Each plane fits in u32. Widen before multiplying by depth.
    const units = @reduce(.Add, @as(Wide, columns * row_count) * @as(Wide, planes));
    return .{
        .byte_count = @as(usize, @intCast(units)) * rows.unit_bytes,
        .slice_count = @reduce(.Add, planes),
    };
}

/// Walks the leading levels of a tight volume, then sizes the remaining one or two storage axes.
/// Requires at least one axis to reach a single stored unit within the chain. The base plane size
/// is supplied in storage units, before multiplying by depth or unit size.
noinline fn measureVolumeWithTail(
    base: Extent,
    levels: u32,
    block_shift: u2,
    base_plane_units: u64,
    unit_bytes: usize,
) error{SizeOverflow}!Chain {
    // Both edges halve at the same rate, so only the shorter edge can end the prefix.
    var short_edge = @min(base.width, base.height);
    var long_edge = @max(base.width, base.height);
    var depth = base.depth;
    const unit_edge = @as(u32, 1) << block_shift;
    var remaining = levels;
    var prefix_units: u64 = 0;
    var prefix_planes: u64 = 0;
    // Dispatch proved a single-plane or single-unit axis before declared levels run out. Every
    // prefix decrement therefore leaves at least one level for the tail.
    const base_units: u64 = if (depth > 1 and short_edge > unit_edge) first: {
        const units = std.math.mul(u64, base_plane_units, depth) catch return error.SizeOverflow;
        prefix_planes = depth;
        short_edge >>= 1;
        long_edge >>= 1;
        depth >>= 1;
        remaining -= 1;
        break :first units;
    } else 0;
    // Each later prefix level has at most half the previous level's depth and no larger plane. The
    // sum of these levels fits in the checked base size. Their halved edges also fit u32 after
    // adding the rounding bias.
    const rounding = unit_edge - 1;
    while (depth > 1 and short_edge > unit_edge) : (remaining -= 1) {
        const long_units: u64 = (long_edge + rounding) >> block_shift;
        const short_units: u64 = (short_edge + rounding) >> block_shift;
        prefix_units += long_units * short_units * depth;
        prefix_planes += depth;
        short_edge >>= 1;
        long_edge >>= 1;
        depth >>= 1;
    }
    const tail_units, const tail_planes = tail: {
        if (depth == 1) {
            const count = try tightPlaneUnits(
                long_edge,
                short_edge,
                remaining,
                block_shift,
                .measure_chain,
            );
            break :tail .{ count, @as(u64, remaining) };
        }
        if (long_edge <= unit_edge) {
            const count = countDepthPlanes(depth, remaining);
            break :tail .{ count, count };
        }
        if (block_shift == 0) {
            // Use the closed one-axis sum when at least five levels remain after depth reaches one.
            const minimum_planar_levels = 5;
            const long_planar_tail = remaining > minimum_planar_levels and depth >> @as(
                u5,
                @intCast(remaining - minimum_planar_levels),
            ) <= 1;
            if (long_planar_tail) {
                break :tail try measureNarrowVolumeTail(
                    long_edge,
                    depth,
                    remaining,
                    0,
                    .sum_single_axis,
                );
            }
            break :tail try measureNarrowVolumeTail(long_edge, depth, remaining, 0, .walk);
        }
        break :tail try measureNarrowVolumeTail(long_edge, depth, remaining, block_shift, .walk);
    };
    const units = std.math.add(u64, prefix_units, tail_units) catch return error.SizeOverflow;
    const total_units = std.math.add(u64, base_units, units) catch return error.SizeOverflow;
    const byte_count = try storageByteCount(total_units, unit_bytes);
    // Each plane occupies at least one byte, so the plane count also fits in usize.
    return .{ .byte_count = byte_count, .slice_count = @intCast(prefix_planes + tail_planes) };
}

/// Counts a tight raw volume with width or height fixed at one texel. Each mip is the product of
/// the other spatial axis and depth until one of them reaches one. Both extents must fit
/// bounded_tight_extent.
noinline fn measureNarrowRawVolume(
    base_axis: u32,
    base_depth: u32,
    levels: u32,
    unit_bytes: usize,
) Chain {
    // At the bounded extent, even thirteen full 4096×4096 mips of 16-byte texels fit in u32.
    var axis = base_axis;
    var depth = base_depth;
    var units: u32 = 0;
    var planes: u32 = 0;
    var remaining = levels;
    while (remaining != 0 and @min(axis, depth) > 1) : (remaining -= 1) {
        units += axis * depth;
        planes += depth;
        axis >>= 1;
        depth >>= 1;
    }
    if (remaining != 0) {
        // One remaining axis changes. If it is depth, the same sum counts the planes.
        const tail_units: u32 = @intCast(sumHalvedAxis(@max(axis, depth), remaining));
        units += tail_units;
        planes += if (depth == 1) remaining else tail_units;
    }
    return .{ .byte_count = @as(usize, units) * unit_bytes, .slice_count = planes };
}

test "DDS narrow raw volumes count every declared mip prefix" {
    const cases = [_]TextureInfo{
        .{ .width = 1, .height = 203, .depth = 65, .dimension = .three, .format = .r8 },
        .{ .width = 9, .height = 1, .depth = 2049, .dimension = .three, .format = .r8 },
        .{ .width = 1, .height = 1, .depth = 127, .dimension = .three, .format = .r8 },
        .{
            .width = 4096,
            .height = 1,
            .depth = 4096,
            .dimension = .three,
            .format = .rgba32_float,
        },
    };
    for (cases) |base| {
        const axis = @max(base.width, base.height);
        const largest = @max(axis, base.depth);
        const last_level = std.math.log2_int(u32, largest);
        const rows: RowLayout = .init(base.format, 1);
        var texture = base;
        for (1..@as(usize, last_level) + 2) |count| {
            texture.mip_count = @intCast(count);
            const expected = try measureMips(texture, rows, null);
            try std.testing.expectEqual(
                expected,
                measureNarrowRawVolume(axis, texture.depth, texture.mip_count, rows.unit_bytes),
            );
            try std.testing.expectEqual(expected, try measureStoredChain(texture, rows, largest));
        }
    }
}

/// Counts units and depth planes when each plane uses a single stored row or column. The planar sum
/// applies only to raw texel extents with a block shift of zero.
inline fn measureNarrowVolumeTail(
    base_edge: u32,
    base_depth: u32,
    levels: u32,
    block_shift: u2,
    comptime planar_tail: enum { walk, sum_single_axis },
) error{SizeOverflow}!struct { u64, u64 } {
    const base_units = @as(u64, RowLayout.coveringUnits(base_edge, block_shift)) * base_depth;
    var edge = base_edge;
    var depth = base_depth;
    var tail_units: u64 = 0;
    var planes: u64 = base_depth;
    // The sum after the base fits u64 even when both axes start at the u32 maximum.
    for (1..levels) |level| {
        edge = @max(1, edge >> 1);
        depth = @max(1, depth >> 1);
        const plane_units = RowLayout.coveringUnits(edge, block_shift);
        if (plane_units == 1) {
            const remaining = levels - @as(u32, @intCast(level));
            const count = countDepthPlanes(depth, remaining);
            tail_units += count;
            planes += count;
            break;
        }

        if (planar_tail == .sum_single_axis and depth == 1) {
            const remaining = levels - @as(u32, @intCast(level));
            tail_units += sumHalvedAxis(edge, remaining);
            planes += remaining;
            break;
        }
        tail_units += @as(u64, plane_units) * depth;
        planes += depth;
    }
    const units = std.math.add(u64, base_units, tail_units) catch return error.SizeOverflow;
    return .{ units, planes };
}

/// Sums a nonzero axis as each mip halves it, with a minimum extent of one.
inline fn sumHalvedAxis(base: u32, levels: u32) u64 {
    const shrinking_levels = @min(levels, std.math.log2_int(u32, base));
    const shift: u5 = @intCast(shrinking_levels);
    const shrunk = base >> shift;
    const discarded = base ^ (shrunk << shift);
    // Each shrinking extent is twice the next one plus the bit it discards. Pair adjacent levels to
    // cancel the interior terms, then add one per terminal level.
    return 2 * @as(u64, base - shrunk) - @popCount(discarded) + (levels - shrinking_levels);
}

fn countDepthPlanes(base: u32, levels: u32) u64 {
    var depth = base;
    // Every level contributes one plane. Count the extra planes while depth is still shrinking.
    var planes: u64 = levels;
    for (0..levels) |_| {
        if (depth == 1) break;
        planes += depth - 1;
        depth >>= 1;
    }
    return planes;
}

test "DDS halved-axis sum matches every prefix of representative extents" {
    for ([_]u32{ 1, 7, 4093, 1 << 31, std.math.maxInt(u32) }) |base| {
        var count: u64 = 0;
        for (0..topology.maximum_mip_count) |level| {
            count += @max(1, base >> @as(u5, @intCast(level)));
            try std.testing.expectEqual(count, sumHalvedAxis(base, @intCast(level + 1)));
        }
    }
}

test "DDS irregular volume tails match the checked mip walk" {
    const cases = [_]TextureInfo{
        .{ .width = 33, .height = 509, .depth = 35, .dimension = .three, .format = .bc1 },
        .{ .width = 509, .height = 33, .depth = 35, .dimension = .three, .format = .bc1 },
        .{ .width = 65, .height = 257, .depth = 63, .dimension = .three, .format = .bc7 },
        .{ .width = 133, .height = 1021, .depth = 17, .dimension = .three, .format = .bc1 },
        .{ .width = 69, .height = 509, .depth = 129, .dimension = .three, .format = .bc7 },
        .{ .width = 67, .height = 131, .depth = 37, .dimension = .three, .format = .rgba8 },
        .{ .width = 257, .height = 33, .depth = 19, .dimension = .three, .format = .rgba8 },
        .{ .width = 1, .height = 4093, .depth = 7, .dimension = .three, .format = .r8 },
        .{ .width = 1, .height = 17, .depth = 17, .dimension = .three, .format = .r8 },
        .{ .width = 4095, .height = 65, .depth = 3, .dimension = .three, .format = .bc7 },
        .{ .width = 1023, .height = 79, .depth = 27, .dimension = .three, .format = .bc7 },
        .{ .width = 9, .height = 7, .depth = 513, .dimension = .three, .format = .bc7 },
        .{ .width = 1, .height = 1, .depth = 513, .dimension = .three, .format = .r8 },
        .{ .width = 1, .height = 203, .depth = 65, .dimension = .three, .format = .r8 },
        .{ .width = 383, .height = 9, .depth = 65, .dimension = .three, .format = .bc7 },
    };
    for (cases) |texture| {
        const rows: RowLayout = .init(texture.format, 1);
        const base: Extent = .base(texture);
        const last_level = std.math.log2_int(u32, @max(base.width, base.height, base.depth));
        const unit_edge = @as(u32, 1) << rows.block_shift;
        var partial = texture;
        for (1..@as(usize, last_level) + 2) |count| {
            partial.mip_count = @intCast(count);
            const expected = try measureMips(partial, rows, null);
            const last = base.smaller(@intCast(count - 1));
            if (last.depth == 1 or @min(last.width, last.height) <= unit_edge) {
                try std.testing.expectEqual(
                    expected,
                    try measureVolumeWithTail(
                        base,
                        partial.mip_count,
                        rows.block_shift,
                        @as(
                            u64,
                            RowLayout.coveringUnits(base.width, rows.block_shift),
                        ) * RowLayout.coveringUnits(base.height, rows.block_shift),
                        rows.unit_bytes,
                    ),
                );
            }
            try std.testing.expectEqual(
                expected,
                try measureStoredChain(partial, rows, @max(base.width, base.height, base.depth)),
            );
        }
    }
    // The base alone fits in u64. Adding the planar tail overflows.
    const wide: Extent = .{ .width = 2_450_000_000, .height = 2_450_000_000, .depth = 3 };
    try std.testing.expectError(
        error.SizeOverflow,
        measureVolumeWithTail(wide, 32, 0, @as(u64, wide.width) * wide.height, 1),
    );
    const largest = std.math.maxInt(u32);
    const narrow: Extent = .{ .width = 1, .height = largest, .depth = largest };
    try std.testing.expectError(
        error.SizeOverflow,
        measureVolumeWithTail(narrow, 32, 0, narrow.height, 1),
    );
    // The irregular base fits u64, but the power-of-two mip 1 does not fit alongside it.
    const power_of_two_tail: TextureInfo = .{
        .width = (1 << 30) + 1,
        .height = (1 << 30) + 1,
        .depth = 15,
        .dimension = .three,
        .format = .r8,
        .mip_count = 31,
    };
    try std.testing.expectError(
        error.SizeOverflow,
        measureStoredChain(power_of_two_tail, .init(.r8, 1), std.math.maxInt(u32)),
    );
}

fn measureMips(texture: TextureInfo, rows: RowLayout, mips: ?[]Mip) dds.Error!Chain {
    return sumMips(texture, rows, mips, true);
}

fn sumMips(
    texture: TextureInfo,
    rows: RowLayout,
    mips: ?[]Mip,
    comptime checked: bool,
) error{SizeOverflow}!Chain {
    var extent: Extent = .base(texture);
    var chain: Chain = .{ .byte_count = 0, .slice_count = 0 };
    for (0..texture.mip_count) |index| {
        const mip = if (checked) try rows.measure(extent) else rows.measureAdmitted(extent);
        if (mips) |storage| storage[index] = mip;
        chain.byte_count = if (checked) std.math.add(
            usize,
            chain.byte_count,
            mip.mip_bytes,
        ) catch return error.SizeOverflow else chain.byte_count + mip.mip_bytes;
        chain.slice_count = if (checked) std.math.add(
            usize,
            chain.slice_count,
            extent.depth,
        ) catch return error.SizeOverflow else chain.slice_count + extent.depth;
        extent = extent.smaller(1);
    }
    return chain;
}

/// Counts units when both starting storage axes are powers of two. A BC axis with N blocks covers
/// from 4*N - 3 to 4*N texels. For even N, halving any of those extents uses N/2 blocks.
fn powerOfTwoMipUnits(columns: u32, row_count: u32, levels: u32) u64 {
    const base_units = @as(u64, columns) * row_count;
    // Areas shrink by quarters until the shorter axis reaches one, then by halves until the longer
    // axis reaches one. Any remaining mips each use one unit.
    const quarter_steps = @min(levels - 1, @as(u32, @ctz(columns | row_count)));
    const after_quarters = base_units >> @as(u6, @intCast(2 * quarter_steps));
    // For successive areas 64, 16, 4, the decrease is 64 - 4 = 3 * (16 + 4). Add the base once,
    // then add each later step from the difference of its endpoints.
    const quarter_sum = base_units + (base_units - after_quarters) / 3;
    const remaining_steps = levels - 1 - quarter_steps;
    const half_steps = @min(remaining_steps, @as(u32, @ctz(after_quarters)));
    const after_halves = after_quarters >> @as(u6, @intCast(half_steps));
    return quarter_sum + (after_quarters - after_halves) + (remaining_steps - half_steps);
}

/// Measures tight volume mips whose base dimensions in stored units are powers of two.
noinline fn measurePowerOfTwoVolumeChain(
    width: u32,
    height: u32,
    depth: u32,
    levels: u32,
    unit_bytes: usize,
) error{SizeOverflow}!Chain {
    const base_units = std.math.mul(
        u64,
        @as(u64, width) * height,
        depth,
    ) catch return error.SizeOverflow;
    const volume_steps = @min(levels - 1, @as(u32, @ctz(width | height | depth)));
    const after_volume = base_units >> @as(u6, @intCast(3 * volume_steps));
    // Volumes shrink by eighths. Each decrease equals seven times the smaller level. A power-of-two
    // base that fits u64 is at most 2^63, so this sum fits as well.
    const volume_sum = base_units + (base_units - after_volume) / 7;
    const remaining_levels = levels - volume_steps;
    const units = if (remaining_levels == 1) volume_sum else blk: {
        const shift: u5 = @intCast(volume_steps);
        const remaining_width = width >> shift;
        const remaining_height = height >> shift;
        const remaining_depth = depth >> shift;
        // One axis has reached one unit. Count the remaining levels using the other two axes.
        const first_axis, const second_axis = if (remaining_depth == 1) .{
            remaining_width, remaining_height,
        } else if (remaining_width == 1) .{
            remaining_height, remaining_depth,
        } else .{ remaining_width, remaining_depth };
        const tail = powerOfTwoMipUnits(first_axis, second_axis, remaining_levels);
        // Both sums include the level where the first axis reaches one unit.
        break :blk std.math.add(
            u64,
            volume_sum,
            tail - after_volume,
        ) catch return error.SizeOverflow;
    };
    const count = std.math.cast(usize, units) orelse return error.SizeOverflow;
    const byte_count = std.math.mul(usize, count, unit_bytes) catch return error.SizeOverflow;

    // Depth shrinks by halves up to one plane. Every subsequent mip contributes one plane.
    const depth_steps = @min(levels - 1, @as(u32, @ctz(depth)));
    const last_depth = depth >> @as(u5, @intCast(depth_steps));
    const planes = @as(u64, depth) + (depth - last_depth) + (levels - 1 - depth_steps);
    return .{ .byte_count = byte_count, .slice_count = @intCast(planes) };
}

/// Measures a tight volume with power-of-two stored row and column counts and arbitrary depth.
noinline fn measureVolumeWithPowerOfTwoPlanes(
    columns: u32,
    row_count: u32,
    base_depth: u32,
    levels: u32,
    unit_bytes: usize,
) error{SizeOverflow}!Chain {
    // Every plane already occupies one storage unit.
    if ((columns | row_count) == 1) {
        const count = countDepthPlanes(base_depth, levels);
        const byte_count = try storageByteCount(count, unit_bytes);
        return .{ .byte_count = byte_count, .slice_count = @intCast(count) };
    }
    var area = @as(u64, columns) * row_count;
    const base_units = std.math.mul(u64, area, base_depth) catch return error.SizeOverflow;
    var depth = base_depth;
    var units: u64 = 0;
    var planes: u64 = base_depth;
    // The prefix ends before any stored axis reaches one.
    const first_narrow: u32 = @ctz(columns | row_count);
    const first_planar: u32 = std.math.log2_int(u32, base_depth);
    const prefix_levels = @min(levels, first_narrow, first_planar);
    const prefix_base_units = if (prefix_levels == 0) 0 else base_units;
    // Each later level is bounded by maxInt(u64) >> level, which stays positive across 32 levels.
    // Their sum fits u64. A tail starting at level zero measures its own base.
    if (prefix_levels > 0) {
        for (1..prefix_levels) |_| {
            area >>= 2;
            depth >>= 1;
            units += area * depth;
            planes += depth;
        }
    } else {
        planes = 0;
    }
    if (prefix_levels < levels) {
        const shift: u5 = @intCast(prefix_levels);
        const tail_levels = levels - prefix_levels;
        const tail_depth = base_depth >> shift;
        const width = @max(1, columns >> shift);
        const height = @max(1, row_count >> shift);
        if (tail_depth == 1) {
            units += powerOfTwoMipUnits(width, height, tail_levels);
            planes += tail_levels;
        } else {
            const count, const tail_planes = try measureNarrowVolumeTail(
                @max(width, height),
                tail_depth,
                tail_levels,
                0,
                .walk,
            );
            units += count;
            planes += tail_planes;
        }
    }
    const total_units = std.math.add(u64, prefix_base_units, units) catch return error.SizeOverflow;
    const byte_count = try storageByteCount(total_units, unit_bytes);
    // Every stored plane uses at least one byte.
    return .{ .byte_count = byte_count, .slice_count = @intCast(planes) };
}

test "DDS volumes with power-of-two plane axes match the mip walk for every partial chain" {
    const cases = [_]TextureInfo{
        .{ .width = 128, .height = 64, .depth = 32, .dimension = .three, .format = .rgba8 },
        .{ .width = 127, .height = 63, .depth = 16, .dimension = .three, .format = .bc7 },
        .{ .width = 1, .height = 32, .depth = 128, .dimension = .three, .format = .r8 },
        .{ .width = 31, .height = 509, .depth = 35, .dimension = .three, .format = .bc1 },
        .{ .width = 127, .height = 127, .depth = 129, .dimension = .three, .format = .bc7 },
        .{ .width = 4, .height = 509, .depth = 17, .dimension = .three, .format = .bc7 },
        .{ .width = 512, .height = 512, .depth = 3, .dimension = .three, .format = .rgba8 },
        .{ .width = 1, .height = 1, .depth = 513, .dimension = .three, .format = .r8 },
    };
    for (cases) |base| {
        const rows: RowLayout = .init(base.format, 1);
        const largest = @max(base.width, base.height, base.depth);
        const levels = @bitSizeOf(u32) - @as(u32, @clz(largest));
        var texture = base;
        for (1..levels + 1) |count| {
            texture.mip_count = @intCast(count);
            const expected = try measureMips(texture, rows, null);
            try std.testing.expectEqual(expected, try measureStoredChain(texture, rows, largest));
            try std.testing.expectEqual(
                expected,
                try measureVolumeWithPowerOfTwoPlanes(
                    @intCast(RowLayout.coveringUnits(base.width, rows.block_shift)),
                    @intCast(RowLayout.coveringUnits(base.height, rows.block_shift)),
                    base.depth,
                    texture.mip_count,
                    rows.unit_bytes,
                ),
            );
        }
    }
    try std.testing.expectError(
        error.SizeOverflow,
        measurePowerOfTwoVolumeChain(1 << 31, 1 << 31, 4, 32, 1),
    );
    try std.testing.expectError(
        error.SizeOverflow,
        measureVolumeWithPowerOfTwoPlanes(1 << 30, 1 << 30, 15, 31, 1),
    );
}

const PlaneAxes = struct { columns: usize, rows: usize };

/// Returns the base plane's dimensions in storage units if the vector sums fit in u32 lanes.
inline fn groupedVolumeAxes(base: Extent, levels: u32, block_shift: u2) ?PlaneAxes {
    // Limit the axes so that an area fits in u32 and this upper bound fits in u64.
    if (@max(base.width, base.height, base.depth) > std.math.maxInt(u16)) return null;
    const columns = RowLayout.coveringUnits(base.width, block_shift);
    const rows = RowLayout.coveringUnits(base.height, block_shift);
    // No plane exceeds the base area. The halving depth series sums to less than twice the base
    // depth before clamping, and each mip can add at most one plane through clamping.
    const plane_bound = 2 * @as(u64, base.depth) + levels;
    if (@as(u64, columns) * rows * plane_bound > std.math.maxInt(u32)) return null;
    return .{ .columns = columns, .rows = rows };
}

/// Measures a tight volume whose bounds have been checked by groupedVolumeAxes.
inline fn measureGroupedVolumeChain(
    base: Extent,
    levels: u32,
    block_shift: u2,
    unit_bytes: usize,
) error{SizeOverflow}!Chain {
    const counts = measureGroupedVolumeUnits(base, levels, block_shift, .totals);
    return .{
        .byte_count = std.math.mul(
            usize,
            counts.unit_count,
            unit_bytes,
        ) catch return error.SizeOverflow,
        .slice_count = counts.slice_count,
    };
}

// Fixed field layout for small internal call results.
const GroupedVolumeCounts = extern struct { unit_count: u32, slice_count: u32 };
const GroupedVolumeSecondMip = extern struct {
    unit_count: u32,
    slice_count: u32,
    plane_units: u32,
    preceding_units: u32,
};

/// Sums the admitted mip levels independently in vector lanes.
noinline fn measureGroupedVolumeUnits(
    base: Extent,
    levels: u32,
    block_shift: u2,
    comptime result: enum { totals, second_plane },
) if (result == .second_plane) GroupedVolumeSecondMip else GroupedVolumeCounts {
    const retain_second = result == .second_plane;
    // The u16 extent bound gives at most sixteen levels. Each group uses fixed shifts, with depth
    // set to zero for undeclared levels so they add neither storage units nor planes.
    const end: MipLanes = @splat(levels);
    const mip_indices = std.simd.iota(u32, mip_group_size);
    var planes = groupedMipDepths(base.depth, end, mip_indices);
    const area = groupedMipAxis(
        base.width,
        block_shift,
        mip_indices,
    ) * groupedMipAxis(base.height, block_shift, mip_indices);
    var units = area * planes;
    // Lane zero supplies the prefix and lane one supplies the selected plane.
    const preceding = if (retain_second) units[0] else 0;
    if (levels > mip_group_size) {
        const tail = mip_indices + @as(MipLanes, @splat(mip_group_size));
        const depths = groupedMipDepths(base.depth, end, tail);
        units += groupedMipAxis(
            base.width,
            block_shift,
            tail,
        ) * groupedMipAxis(base.height, block_shift, tail) * depths;
        planes += depths;
    }
    return if (retain_second) .{
        .unit_count = @reduce(.Add, units),
        .slice_count = @reduce(.Add, planes),
        .plane_units = area[1],
        .preceding_units = preceding,
    } else .{ .unit_count = @reduce(.Add, units), .slice_count = @reduce(.Add, planes) };
}

inline fn groupedMipAxis(extent: u32, block_shift: u2, comptime indices: MipLanes) MipLanes {
    const shifted = @as(MipLanes, @splat(extent)) >> @as(MipShifts, @intCast(indices));
    const block_mask = (@as(u32, 1) << block_shift) - 1;
    const rounded = (shifted + @as(
        MipLanes,
        @splat(block_mask),
    )) >> @as(MipShifts, @splat(block_shift));
    return @max(@as(MipLanes, @splat(1)), rounded);
}

inline fn groupedMipDepths(base_depth: u32, levels: MipLanes, comptime indices: MipLanes) MipLanes {
    const depth = groupedMipAxis(base_depth, 0, indices);
    return @select(u32, indices < levels, depth, @as(MipLanes, @splat(0)));
}

test "DDS grouped volume storage matches a mip walk for every partial chain" {
    const cases = [_]TextureInfo{
        .{ .width = 9, .height = 7, .depth = 5, .dimension = .three, .format = .rg16_float },
        .{ .width = 1023, .height = 79, .depth = 27, .dimension = .three, .format = .bc7 },
        .{ .width = 9, .height = 13, .depth = 1023, .dimension = .three, .format = .rg16_float },
        .{ .width = 65535, .height = 13, .depth = 19, .dimension = .three, .format = .r8 },
    };
    for (cases) |base| {
        const rows: RowLayout = .init(base.format, 1);
        const extent: Extent = .base(base);
        const last = std.math.log2_int(u32, @max(base.width, base.height, base.depth));
        var texture = base;
        for (1..@as(usize, last) + 2) |count| {
            texture.mip_count = @intCast(count);
            try std.testing.expect(
                groupedVolumeAxes(extent, texture.mip_count, rows.block_shift) != null,
            );
            try std.testing.expectEqual(
                try measureMips(texture, rows, null),
                try measureGroupedVolumeChain(
                    extent,
                    texture.mip_count,
                    rows.block_shift,
                    rows.unit_bytes,
                ),
            );
        }
    }
    try std.testing.expectEqual(
        null,
        groupedVolumeAxes(.{ .width = 65536, .height = 31, .depth = 3 }, 17, 0),
    );
    try std.testing.expectEqual(
        null,
        groupedVolumeAxes(.{ .width = 4095, .height = 4095, .depth = 127 }, 12, 0),
    );
}

test "DDS grouped volume scales its unit total to the platform byte count" {
    const extent: Extent = .{ .width = 4095, .height = 4095, .depth = 255 };
    const rows: RowLayout = .init(.bc7, 1);
    const levels = 12;
    try std.testing.expect(groupedVolumeAxes(extent, levels, rows.block_shift) != null);
    const chain = measureGroupedVolumeChain(extent, levels, rows.block_shift, rows.unit_bytes);
    if (@bitSizeOf(usize) < 64) {
        try std.testing.expectError(error.SizeOverflow, chain);
    } else {
        const measured = try chain;
        try std.testing.expect(measured.byte_count > std.math.maxInt(u32));
        try std.testing.expectEqual(
            try measureMips(
                .{
                    .width = extent.width,
                    .height = extent.height,
                    .depth = extent.depth,
                    .mip_count = levels,
                    .dimension = .three,
                    .format = .bc7,
                },
                rows,
                null,
            ),
            measured,
        );
    }
}

fn measureTightPlaneChain(texture: TextureInfo, rows: RowLayout) error{SizeOverflow}!Chain {
    const width = texture.width;
    const height = texture.height;
    const levels = texture.mip_count;
    // A short edge of at most fifteen texels leaves at least five single-axis levels in a chain of
    // eight mips. Reuse the axis sum when grouped sizing is unavailable.
    const narrow_raw = rows.block_shift == 0 and @min(width, height) <= 15 and levels >= 8;
    const small_square_blocks = rows.block_shift == 2 and width == height and width <
        SquareBlockChain.extent_limit;

    const bytes = if (!uses_grouped_mips and narrow_raw) try storageByteCount(
        sumNarrowRawChain(width, height, levels),
        rows.unit_bytes,
    ) else if (!uses_grouped_mips and small_square_blocks) SquareBlockChain.units(
        width,
        levels,
    ) * rows.unit_bytes else try tightPlaneBytes(width, height, levels, rows);
    return .{ .byte_count = bytes, .slice_count = levels };
}

/// Prefix totals for small, tightly packed square BC mip chains. One lookup covers exactly the
/// declared levels, including partial chains.
const SquareBlockChain = struct {
    const extent_limit = 256;
    const maximum_levels = std.math.log2_int(u32, extent_limit);
    // Index by the positive texel edge (strictly below extent_limit) and the last mip. Row zero is
    // a placeholder so the edge can be used directly.
    const totals: [extent_limit][maximum_levels]u16 = table: {
        @setEvalBranchQuota(40_000);
        var entries: [extent_limit][maximum_levels]u16 = undefined;
        for (&entries, 0..) |*prefix, extent| {
            var total: u16 = 0;
            for (prefix, 0..) |*prefix_total, mip| {
                const edge: u32 = @max(1, @as(u32, @intCast(extent)) >> @as(u5, @intCast(mip)));
                const blocks: u16 = @intCast(RowLayout.coveringUnits(edge, 2));
                total += blocks * blocks;
                prefix_total.* = total;
            }
        }
        break :table entries;
    };

    /// The edge is below extent_limit and admission has bounded the level count.
    inline fn units(edge: u32, levels: u32) usize {
        return totals[edge][levels - 1];
    }
};

test "DDS square block mip totals match each partial chain" {
    const rows: RowLayout = .init(.bc7, 1);
    for (1..SquareBlockChain.extent_limit) |edge| {
        var texture: TextureInfo = .{
            .width = @intCast(edge),
            .height = @intCast(edge),
            .format = .bc7,
        };
        const last = std.math.log2_int(usize, edge);
        for (1..last + 2) |levels| {
            texture.mip_count = @intCast(levels);
            const measured = try measureMips(texture, rows, null);
            const units = SquareBlockChain.units(texture.width, texture.mip_count);
            try std.testing.expectEqual(measured.byte_count, units * rows.unit_bytes);
        }
    }
}

fn sumNarrowRawChain(width: u32, height: u32, levels: u32) u64 {
    var shorter = @min(width, height);
    var longer = @max(width, height);
    var remaining = levels;
    var units: u64 = 0;
    while (remaining != 0 and shorter > 1) : (remaining -= 1) {
        units += @as(u64, shorter) * longer;
        shorter >>= 1;
        longer >>= 1;
    }
    if (remaining != 0) units += sumHalvedAxis(@max(1, longer), remaining);
    return units;
}

test "DDS narrow raw chain totals match the mip walk" {
    const shapes = [_]Extent{
        .{ .width = 1, .height = 4063, .depth = 1 },
        .{ .width = 4057, .height = 1, .depth = 1 },
        .{ .width = 11, .height = 4079, .depth = 1 },
        .{ .width = 2097, .height = 15, .depth = 1 },
        .{ .width = 4077, .height = 16, .depth = 1 },
    };
    for (shapes) |extent| {
        const last = std.math.log2_int(u32, @max(extent.width, extent.height));
        for (1..@as(usize, last) + 2) |levels| {
            const texture: TextureInfo = .{
                .width = extent.width,
                .height = extent.height,
                .mip_count = @intCast(levels),
                .format = .rgba8,
            };
            const rows: RowLayout = .init(texture.format, 1);
            try std.testing.expectEqual(
                try measureMips(texture, rows, null),
                try measureStoredChain(texture, rows, @max(texture.width, texture.height)),
            );
        }
    }
}

/// Measures consecutive nonempty, tightly packed two-dimensional mips.
inline fn tightPlaneBytes(
    width: u32,
    height: u32,
    levels: u32,
    rows: RowLayout,
) error{SizeOverflow}!usize {
    const units = try tightPlaneUnits(width, height, levels, rows.block_shift, .measure_chain);
    return storageByteCount(units, rows.unit_bytes);
}

/// Measures tight planes whose total byte count is bounded by an admitted chain.
pub inline fn admittedPlaneBytes(width: u32, height: u32, levels: u32, rows: RowLayout) usize {
    const units = tightPlaneUnits(
        width,
        height,
        levels,
        rows.block_shift,
        .seek_admitted_chain,
    ) catch unreachable;
    return @as(usize, @intCast(units)) * rows.unit_bytes;
}

inline fn storageByteCount(units: u64, unit_bytes: usize) error{SizeOverflow}!usize {
    const count = std.math.cast(usize, units) orelse return error.SizeOverflow;
    return std.math.mul(usize, count, unit_bytes) catch return error.SizeOverflow;
}

inline fn tightPlaneUnits(
    width: u32,
    height: u32,
    levels: u32,
    block_shift: u2,
    comptime operation: enum { measure_chain, seek_admitted_chain },
) error{SizeOverflow}!u64 {
    const checked = operation == .measure_chain;
    const columns = RowLayout.coveringUnits(width, block_shift);
    const row_count = RowLayout.coveringUnits(height, block_shift);
    const base_units = @as(u64, columns) * row_count;
    // Once a plane fits in one unit, all smaller planes use one unit.
    if (levels == 1 or base_units == 1) return base_units * levels;
    if (std.math.isPowerOfTwo(columns) and std.math.isPowerOfTwo(row_count)) {
        return powerOfTwoMipUnits(@intCast(columns), @intCast(row_count), levels);
    }
    // Four or more mips after the base can amortize the block lookup during whole-chain sizing.
    const use_block_tail = checked and !uses_grouped_mips and BlockMipTail.available and
        block_shift == 2 and levels >= 5;
    const tail = if (use_block_tail) sumScalarMipTail(
        width,
        height,
        levels,
        2,
        true,
    ) else sumMipTail(width, height, levels, block_shift);
    return if (checked) std.math.add(
        u64,
        base_units,
        tail,
    ) catch error.SizeOverflow else base_units + tail;
}

/// Counts the storage units after the base mip, which fit in u64 even for maximum u32 extents.
fn sumMipTail(base_width: u32, base_height: u32, levels: u32, block_shift: u2) u64 {
    if (uses_grouped_mips) {
        const extent_limit = std.math.maxInt(u16);
        if (levels >= 4 and (base_width | base_height) <= extent_limit) {
            return groupedMipTail(base_width, base_height, levels, block_shift, .totals, {});
        }
        // Short chains and wide extents use a direct walk on grouped targets.
        var width = base_width;
        var height = base_height;
        var tail: u64 = 0;
        for (1..levels) |_| {
            width = @max(1, width >> 1);
            height = @max(1, height >> 1);
            const columns: u64 = RowLayout.coveringUnits(width, block_shift);
            const rows: u64 = RowLayout.coveringUnits(height, block_shift);
            tail += columns * rows;
        }
        return tail;
    }
    return if (block_shift == 0) sumScalarMipTail(
        base_width,
        base_height,
        levels,
        0,
        false,
    ) else sumScalarMipTail(base_width, base_height, levels, 2, false);
}

/// Each row is indexed by a texel extent. Its lanes give the block counts at consecutive mips. The
/// volume path measures the base directly, then indexes the tables with halved extents. It accepts
/// base axes below 1,024 texels and base depth below 512 planes.
const BlockMipTail = struct {
    const extent_limit = 512;
    const depth_limit = 256;
    const lane_count = 8;
    const available = (std.simd.suggestVectorLength(u16) orelse 0) >= lane_count;
    const StoredAxis = @Vector(lane_count, u8);
    const Axis = @Vector(lane_count, u16);

    // An axis shorter than 512 texels needs at most 128 blocks. Even the largest eight-mip tail has
    // fewer than 2^15 blocks, so the plane products and their sum fit in u16.
    const axes: [extent_limit]StoredAxis = table: {
        @setEvalBranchQuota(15_000);
        var entries: [extent_limit]StoredAxis = undefined;
        for (&entries, 0..) |*axis, extent| {
            for (0..lane_count) |level| {
                axis[level] = @intCast(@max(1, ((extent >> level) + 3) >> 2));
            }
        }
        break :table entries;
    };

    // Depth counts planes directly. Only the row and column counts use block rounding.
    const depths: [depth_limit]StoredAxis = table: {
        @setEvalBranchQuota(15_000);
        var entries: [depth_limit]StoredAxis = undefined;
        for (&entries, 0..) |*axis, depth| {
            for (0..lane_count) |level| axis[level] = @intCast(@max(1, depth >> level));
        }
        break :table entries;
    };

    const masks: [lane_count + 1]Axis = table: {
        var entries: [lane_count + 1]Axis = undefined;
        for (&entries, 0..) |*mask, count| {
            for (0..lane_count) |lane| mask[lane] = if (lane < count) std.math.maxInt(u16) else 0;
        }
        break :table entries;
    };

    // The base limits give fewer than 1,024 planes across the chain and at most 4,096 bytes per
    // row. These fields fit in sixteen bytes with a fixed layout for internal calls.
    const Volume = extern struct {
        byte_count: u32,
        preceding_bytes: u32,
        plane_bytes: u32,
        row_pitch: u16,
        slice_count: u16,
    };

    /// Measures a tight block volume. The base must halve into the table bounds and use a supported
    /// storage unit. The base has fewer than 2^25 blocks. Each of its up to nine smaller mips has
    /// fewer than 2^22. At 16 bytes per block the chain fits in 31 bits.
    noinline fn measureVolume(
        base: Extent,
        levels: u32,
        unit_bytes: usize,
        comptime result: enum { totals, base_plane, second_plane },
    ) if (result == .totals) Chain else Volume {
        const mip = if (result == .base_plane) 0 else 1;
        // Count the base directly so the tables only need to cover the halved extents.
        const base_columns: usize = RowLayout.coveringUnits(base.width, 2);
        const base_rows = RowLayout.coveringUnits(base.height, 2);
        const base_blocks_per_plane = base_columns * base_rows;
        const tail_levels = levels - 1;
        const live = masks[@min(tail_levels, lane_count)];
        const columns: Axis = axes[base.width >> 1];
        const rows: Axis = axes[base.height >> 1];
        const planes = @as(Axis, depths[base.depth >> 1]) & live;
        const Signed = @Vector(lane_count, i16);
        const Products = @Vector(lane_count, i32);
        // Each plane holds at most 128 squared blocks and each depth fits in a byte. Signed
        // widening lets SSE2 multiply and add adjacent lanes together.
        const plane_blocks = columns * rows;
        const blocks_per_plane: Signed = @bitCast(plane_blocks);
        const live_depths: Signed = @bitCast(planes);
        const tail_blocks: usize = @intCast(@reduce(
            .Add,
            @as(Products, blocks_per_plane) * @as(Products, live_depths),
        ));
        // Beyond the table, each mip holds one block in one plane.
        const terminal_levels = tail_levels -| lane_count;
        const base_blocks = base_blocks_per_plane * base.depth;
        const bytes = (base_blocks + tail_blocks + terminal_levels) * unit_bytes;
        const slices = @as(usize, base.depth) + @reduce(.Add, planes) + terminal_levels;
        return if (result != .totals) .{
            .byte_count = @intCast(bytes),
            .slice_count = @intCast(slices),
            .preceding_bytes = if (mip == 0) 0 else @intCast(base_blocks * unit_bytes),
            .row_pitch = @intCast((if (mip == 0) base_columns else columns[0]) * unit_bytes),
            .plane_bytes = @intCast(
                (if (mip == 0) base_blocks_per_plane else plane_blocks[0]) * unit_bytes,
            ),
        } else .{ .byte_count = bytes, .slice_count = slices };
    }

    /// Counts extra blocks beyond the one block already counted for each declared level. Beyond
    /// these lanes both axes fit in one block. The mask handles partial chains ending sooner.
    inline fn excessBlocks(width: u32, height: u32, remaining: u32) u16 {
        const columns: Axis = axes[width];
        const rows: Axis = axes[height];
        const excess = columns * rows - @as(Axis, @splat(1));
        return @reduce(.Add, masks[@min(remaining, lane_count)] & excess);
    }
};

test "DDS block tail counts only the declared levels" {
    const extents = [_]u32{ 0, 1, 4, 5, 31, 32, 255, 256, 511 };
    for (extents) |width| {
        for (extents) |height| {
            var extra: u16 = 0;
            for (0..12) |level| {
                const shift: u5 = @intCast(level);
                const columns = (@max(1, width >> shift) + 3) / 4;
                const rows = (@max(1, height >> shift) + 3) / 4;
                extra += @intCast(columns * rows - 1);
                try std.testing.expectEqual(
                    extra,
                    BlockMipTail.excessBlocks(width, height, @intCast(level + 1)),
                );
            }
        }
    }
}

test "DDS packed block volume sizing matches every declared mip prefix" {
    const cases = [_]TextureInfo{
        .{ .width = 1023, .height = 1023, .depth = 511, .dimension = .three, .format = .bc7 },
        .{ .width = 133, .height = 1021, .depth = 17, .dimension = .three, .format = .bc1 },
        .{ .width = 383, .height = 9, .depth = 65, .dimension = .three, .format = .bc7 },
        .{ .width = 1, .height = 7, .depth = 257, .dimension = .three, .format = .bc1 },
    };
    for (cases) |texture| {
        const rows: RowLayout = .init(texture.format, 1);
        const base: Extent = .base(texture);
        const last_level = std.math.log2_int(u32, @max(base.width, base.height, base.depth));
        var partial = texture;
        for (3..@as(usize, last_level) + 2) |count| {
            partial.mip_count = @intCast(count);
            const expected = try measureMips(partial, rows, null);
            try std.testing.expectEqual(
                expected,
                BlockMipTail.measureVolume(base, partial.mip_count, rows.unit_bytes, .totals),
            );
            const base_mip = try rows.measure(base);
            inline for (0..2) |mip| {
                const selected = try rows.measure(base.smaller(mip));
                const measured = BlockMipTail.measureVolume(
                    base,
                    partial.mip_count,
                    rows.unit_bytes,
                    if (mip == 0) .base_plane else .second_plane,
                );
                try std.testing.expectEqual(expected.byte_count, measured.byte_count);
                try std.testing.expectEqual(expected.slice_count, measured.slice_count);
                try std.testing.expectEqual(selected.row_pitch, measured.row_pitch);
                try std.testing.expectEqual(selected.plane_bytes, measured.plane_bytes);
                try std.testing.expectEqual(
                    if (mip == 0) 0 else base_mip.mip_bytes,
                    measured.preceding_bytes,
                );
            }
        }
    }
}

/// Counts storage units after the base in a tight planar chain.
inline fn sumScalarMipTail(
    base_width: u32,
    base_height: u32,
    levels: u32,
    comptime block_shift: u2,
    comptime use_block_tail: bool,
) u64 {
    const rounding = (@as(u32, 1) << block_shift) - 1;
    var width = base_width >> 1;
    var height = base_height >> 1;
    // After the base, the largest possible axes halve from u32 maxima on every level. The sum of
    // those smaller areas fits u64, so only adding the base needs a check. Count one unit for every
    // level up front. Once an area reaches one, the rest are covered.
    var units: u64 = levels - 1;
    for (1..levels) |level| {
        if (use_block_tail and (width | height) < BlockMipTail.extent_limit) {
            const remaining = levels - @as(u32, @intCast(level));
            return units + BlockMipTail.excessBlocks(width, height, remaining);
        }
        const columns: u64 = @max(1, (width + rounding) >> block_shift);
        const rows: u64 = @max(1, (height + rounding) >> block_shift);
        const area = columns * rows;
        if (!use_block_tail and area == 1) break;
        units += area - 1;
        width >>= 1;
        height >>= 1;
    }
    return units;
}

test "DDS scalar mip sizing covers full and partial single-unit tails" {
    for ([_]Extent{
        .{ .width = 1535, .height = 987, .depth = 1 },
        .{ .width = 19, .height = 2043, .depth = 1 },
        .{ .width = 4079, .height = 11, .depth = 1 },
        .{ .width = 1, .height = 4063, .depth = 1 },
        .{ .width = 4, .height = 3, .depth = 1 },
    }) |base| {
        const levels = @bitSizeOf(u32) - @as(u32, @clz(@max(base.width, base.height)));
        inline for ([_]u2{ 0, 2 }) |block_shift| {
            var extent = base;
            var units: u64 = 0;
            for (1..levels) |index| {
                extent = extent.smaller(1);
                const columns: u64 = RowLayout.coveringUnits(extent.width, block_shift);
                const rows: u64 = RowLayout.coveringUnits(extent.height, block_shift);
                units += columns * rows;
                try std.testing.expectEqual(
                    units,
                    sumScalarMipTail(
                        base.width,
                        base.height,
                        @intCast(index + 1),
                        block_shift,
                        false,
                    ),
                );
            }
        }
    }
}

/// Counts stored units after the base for a chain with 16-bit base dimensions. At most two groups
/// cover every declared mip, using fixed shifts for each group's mip range.
fn groupedMipTail(
    width: u32,
    height: u32,
    levels: u32,
    block_shift: u2,
    comptime result: enum { totals, selected_plane },
    mip: if (result == .selected_plane) u4 else void,
) if (result == .selected_plane) GroupedPlanarTail else u64 {
    const retain_plane = result == .selected_plane;
    const first = std.simd.iota(u32, mip_group_size) + @as(MipLanes, @splat(1));
    const columns = groupedMipAxis(width, block_shift, first);
    const rows = groupedMipAxis(height, block_shift, first);
    var units = columns * @select(
        u32,
        first < @as(MipLanes, @splat(levels)),
        rows,
        @as(MipLanes, @splat(0)),
    );
    // Capture the prefix and plane before adding the second group into the same lanes.
    const chosen = if (retain_plane) @as([mip_group_size]u32, units)[mip - 1] else 0;
    const preceding = if (retain_plane) @reduce(
        .Add,
        @select(u32, first < @as(MipLanes, @splat(mip)), units, @as(MipLanes, @splat(0))),
    ) else 0;
    const first_later_mip = mip_group_size + 1;
    // Once both axes fit in one storage unit, each later mip consumes one unit.
    var terminal_units: u32 = 0;
    if (levels > first_later_mip) {
        const unit_edge = @as(u32, 1) << block_shift;
        if (@max(width, height) >> first_later_mip <= unit_edge) {
            terminal_units = levels - first_later_mip;
        } else {
            const last = first + @as(MipLanes, @splat(mip_group_size));
            units += groupedPlaneUnits(width, height, levels, block_shift, last);
        }
    }
    const count = @reduce(.Add, units) + terminal_units;
    return if (retain_plane) .{
        .unit_count = count,
        .plane_units = chosen,
        .preceding_units = preceding,
    } else count;
}

// Fixed field layout for small internal call results.
const GroupedPlanarTail = extern struct { unit_count: u32, plane_units: u32, preceding_units: u32 };

inline fn groupedPlaneUnits(
    width: u32,
    height: u32,
    levels: u32,
    block_shift: u2,
    comptime indices: MipLanes,
) MipLanes {
    const columns = groupedMipAxis(width, block_shift, indices);
    const rows = groupedMipAxis(height, block_shift, indices);
    return columns * @select(
        u32,
        indices < @as(MipLanes, @splat(levels)),
        rows,
        @as(MipLanes, @splat(0)),
    );
}

test "DDS grouped mip totals cover partial batches and the largest 16-bit extents" {
    const extents = [_]Extent{
        .{ .width = 383, .height = 351, .depth = 1 },
        // Last extents whose second group is one unit per mip, and their successors.
        .{ .width = 1023, .height = 763, .depth = 1 },
        .{ .width = 1024, .height = 763, .depth = 1 },
        .{ .width = 2559, .height = 1935, .depth = 1 },
        .{ .width = 2560, .height = 1935, .depth = 1 },
        .{ .width = 65535, .height = 65533, .depth = 1 },
        .{ .width = 65535, .height = 1, .depth = 1 },
    };
    for (extents) |base| {
        const last_mip = std.math.log2_int(u32, @max(base.width, base.height));
        for ([_]u2{ 0, 2 }) |block_shift| {
            var extent = base;
            var units: u64 = 0;
            for (1..@as(u32, last_mip) + 1) |index| {
                extent = extent.smaller(1);
                const columns: u64 = RowLayout.coveringUnits(extent.width, block_shift);
                const rows: u64 = RowLayout.coveringUnits(extent.height, block_shift);
                units += columns * rows;
                try std.testing.expectEqual(
                    units,
                    groupedMipTail(
                        base.width,
                        base.height,
                        @intCast(index + 1),
                        block_shift,
                        .totals,
                        {},
                    ),
                );
                var prefix: u64 = 0;
                var selected = base;
                for (1..@min(index, mip_group_size) + 1) |mip| {
                    selected = selected.smaller(1);
                    const plane_units = RowLayout.coveringUnits(
                        selected.width,
                        block_shift,
                    ) * RowLayout.coveringUnits(selected.height, block_shift);
                    const measured = groupedMipTail(
                        base.width,
                        base.height,
                        @intCast(index + 1),
                        block_shift,
                        .selected_plane,
                        @intCast(mip),
                    );
                    try std.testing.expectEqual(units, measured.unit_count);
                    try std.testing.expectEqual(prefix, measured.preceding_units);
                    try std.testing.expectEqual(plane_units, measured.plane_units);
                    prefix += plane_units;
                }
            }
        }
    }
}
