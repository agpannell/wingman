//! Storage row geometry for every mip in a DDS chain. Raw rows store texels and block rows store
//! complete BC blocks. Width and height count texels. Depth counts whole planes.

const std = @import("std");
const dds = @import("../dds.zig");
const Format = dds.Format;
const RowLayout = @This();

unit_bytes: usize,
block_shift: u2,
alignment_mask: usize,

/// Width and height in texels and depth in planes. Each mip halves each axis and clamps it to one.
pub const Extent = struct {
    width: u32,
    height: u32,
    depth: u32,

    pub fn base(texture: dds.TextureInfo) Extent {
        return .{ .width = texture.width, .height = texture.height, .depth = texture.depth };
    }

    pub fn smaller(self: Extent, levels: u5) Extent {
        return .{
            .width = @max(1, self.width >> levels),
            .height = @max(1, self.height >> levels),
            .depth = @max(1, self.depth >> levels),
        };
    }
};

pub const Mip = struct {
    extent: Extent,
    // Stored rows. A BC row is four texels high.
    row_count: usize,
    // Bytes occupied by texels or blocks in a row.
    active_row_bytes: usize,
    // Stored byte stride between rows, including any alignment padding.
    row_pitch: usize,
    // All stored rows and their padding in one depth plane.
    plane_bytes: usize,
    // Stored bytes of every plane in the mip.
    mip_bytes: usize,
};

/// Requires a concrete DDS format and a positive power-of-two row alignment in bytes.
pub fn init(format: dds.Format, alignment: u32) RowLayout {
    return .fromStorageUnit(storageUnit(format), alignment);
}

/// Requires a concrete unit and positive power-of-two row alignment in bytes.
pub fn fromStorageUnit(unit: StorageUnit, alignment: u32) RowLayout {
    return .{
        .unit_bytes = unit.byte_count,
        .block_shift = unit.block_shift,
        .alignment_mask = @as(usize, alignment) - 1,
    };
}

const Row = struct { active: usize, pitch: usize };

/// Measures the active bytes and the stored pitch of one row of a nonzero width.
pub inline fn row(self: RowLayout, width: u32) error{SizeOverflow}!Row {
    return self.measureRow(width, true);
}

inline fn measureRow(self: RowLayout, width: u32, comptime checked: bool) error{SizeOverflow}!Row {
    const columns = coveringUnits(width, self.block_shift);
    const active_bytes = if (checked) std.math.mul(
        usize,
        columns,
        self.unit_bytes,
    ) catch return error.SizeOverflow else columns * self.unit_bytes;
    const mask = self.alignment_mask;
    const rounded = if (checked) std.math.add(
        usize,
        active_bytes,
        mask,
    ) catch return error.SizeOverflow else active_bytes + mask;
    return .{ .active = active_bytes, .pitch = rounded & ~mask };
}

/// Checks the size of a mip whose extents are already known to be positive.
pub inline fn measure(self: RowLayout, extent: Extent) error{SizeOverflow}!Mip {
    return self.measureMip(extent, true);
}

/// Requires positive extents and a proof that pitch rounding and all byte counts fit usize. An
/// admitted chain or an explicit extent/alignment bound supplies that proof.
pub inline fn measureAdmitted(self: RowLayout, extent: Extent) Mip {
    return self.measureMip(extent, false) catch unreachable;
}

inline fn measureMip(
    self: RowLayout,
    extent: Extent,
    comptime checked: bool,
) error{SizeOverflow}!Mip {
    const storage = try self.measureRow(extent.width, checked);
    const rows = coveringUnits(extent.height, self.block_shift);
    const plane_bytes = if (checked) std.math.mul(
        usize,
        storage.pitch,
        rows,
    ) catch return error.SizeOverflow else storage.pitch * rows;
    const mip_bytes = if (checked) std.math.mul(
        usize,
        plane_bytes,
        extent.depth,
    ) catch return error.SizeOverflow else plane_bytes * extent.depth;
    return .{
        .extent = extent,
        .row_count = rows,
        .active_row_bytes = storage.active,
        .row_pitch = storage.pitch,
        .plane_bytes = plane_bytes,
        .mip_bytes = mip_bytes,
    };
}

/// Byte count of a stored unit and its log2 texel extent along either axis.
pub const StorageUnit = packed struct(u8) { byte_count: u6, block_shift: u2 };

// Derive both properties from Format so the layout code can load them together.
const storage_units = blk: {
    const Units = std.enums.EnumArray(Format, StorageUnit);
    var units: Units = .initFill(.{ .byte_count = 0, .block_shift = 0 });
    for (std.enums.values(Format)) |format| {
        units.set(
            format,
            .{
                .byte_count = @intCast(format.unitByteCount()),
                .block_shift = if (format.isBlockCompressed()) 2 else 0,
            },
        );
    }
    break :blk units;
};

pub fn storageUnit(format: Format) StorageUnit {
    return storage_units.get(format);
}

/// Rounds up a positive texel extent to units of one texel or a power-of-two block.
pub fn coveringUnits(extent: u32, block_shift: u2) usize {
    // Subtract before rounding so the full u32 range fits on 32-bit targets.
    return ((extent - 1) >> block_shift) + 1;
}
