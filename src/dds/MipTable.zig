//! Reuses the sizes and positions of DDS mip levels across array elements and cube faces. A chain
//! contains every resolution of one element or face. All chains share the same layout, so measuring
//! the first one is enough to locate the others.
//!
//! Call [init](#wingman.dds.MipTable.init) with a checked [Layout](#wingman.dds.Layout). Use slice
//! for individual planes or chain to look up several levels of the same face or element. Chains and
//! iterators borrow the table at its address. Returned spans are copies.

const std = @import("std");
const dds = @import("../dds.zig");
const Layout = dds.Layout;
const TextureInfo = dds.TextureInfo;
const MipSpan = Layout.MipSpan;
const SliceSelection = Layout.SliceSelection;
const topology = @import("topology.zig");
const RowLayout = @import("RowLayout.zig");
const fixture = @import("fixtures.zig");
const MipTable = @This();
const absent_face = std.math.maxInt(usize);

/// The admitted layout and its cached lookup data. Keep this field intact for all queries.
internal: State,

const State = struct {
    admitted_layout: Layout,
    // Only the admitted mip count's prefix is initialized.
    levels: [topology.maximum_mip_count]Level,
    // Face displacements from the start of the first layer. Missing faces use absent_face.
    face_deltas: [6]usize,
    layer_bytes: usize,
};

const Level = struct {
    /// Logical width in texels.
    width: u32,
    /// Logical height in texels.
    height: u32,
    /// Bytes per stored row, including padding.
    row_pitch: usize,
    /// File offset of this mip in the first stored chain.
    offset: usize,
    /// Bytes in the entire mip, including all its depth planes and row padding.
    byte_count: usize,
    /// Bytes in one depth plane, including row padding.
    plane_bytes: usize,
};

/// Measures the first chain and copies the layout into a fixed-capacity table. No allocation or
/// file bytes are needed. Leave the table unchanged while using it.
pub fn init(admitted_layout: Layout) MipTable {
    const texture = admitted_layout.texture;
    const rows: RowLayout = .init(texture.format, admitted_layout.row_alignment);
    const chains_per_element = topology.chainsPerElement(texture.face_mask);
    var level: RowLayout.Extent = .base(texture);
    var offset = admitted_layout.header_size;
    var table: MipTable = .{
        .internal = .{
            .admitted_layout = admitted_layout,
            .levels = undefined,
            .face_deltas = @splat(absent_face),
            .layer_bytes = admitted_layout.chain_bytes * chains_per_element,
        },
    };
    var faces = texture.face_mask;
    var face_delta: usize = 0;
    while (topology.takeFace(&faces)) |face| {
        table.internal.face_deltas[@backingInt(face)] = face_delta;
        face_delta += admitted_layout.chain_bytes;
    }
    for (table.internal.levels[0..texture.mip_count]) |*entry| {
        const mip = rows.measureAdmitted(level);
        entry.* = .{
            .width = level.width,
            .height = level.height,
            .row_pitch = mip.row_pitch,
            .offset = offset,
            .byte_count = mip.mip_bytes,
            .plane_bytes = mip.plane_bytes,
        };
        offset += mip.mip_bytes;
        level = level.smaller(1);
    }
    return table;
}

/// Copies the layout used to prepare the table.
pub inline fn layout(self: *const MipTable) Layout {
    return self.internal.admitted_layout;
}

/// Returns the file range of a single plane, or null if any coordinate is absent.
pub inline fn slice(self: *const MipTable, selection: SliceSelection) ?MipSpan {
    if (selection.mip >= self.internal.admitted_layout.texture.mip_count) return null;
    const offset_delta = self.chainOffsetDelta(selection.layer, selection.face) orelse return null;
    return self.planeAt(@intCast(selection.mip), offset_delta, selection.depth_slice);
}

/// Selects a chain for repeated access to its mip spans or depth planes. Null face selects the
/// first present cube face or the sole chain of a non-cube. Returns null for an absent layer or
/// face. Keep the table alive, intact and at the same address while using the chain.
pub inline fn chain(self: *const MipTable, layer: u32, face: ?TextureInfo.Face) ?Chain {
    const offset_delta = self.chainOffsetDelta(layer, face) orelse return null;
    var remaining_faces = self.internal.admitted_layout.texture.face_mask;
    return .{
        .internal = .{
            .layer = layer,
            .face = face orelse topology.takeFace(&remaining_faces),
            .offset_delta = offset_delta,
            .table = self,
        },
    };
}

/// Locates the complete selected volume mip. Returns null for other textures or an absent mip.
pub inline fn volumeMip(self: *const MipTable, mip: u32) ?MipSpan {
    const texture = self.internal.admitted_layout.texture;
    if (texture.dimension != .three or mip >= texture.mip_count) return null;
    return self.mipAt(@intCast(mip), 0);
}

/// Visits chains in file order, skipping missing cube faces. Keep the table alive and at the same
/// address until you finish using the iterator and every chain it returned.
pub inline fn chains(self: *const MipTable) ChainIterator {
    var remaining_faces = self.internal.admitted_layout.texture.face_mask;
    const face = topology.takeFace(&remaining_faces);
    return .{ .internal = .{ .table = self, .remaining_faces = remaining_faces, .face = face } };
}

/// A selected layer and face with borrowed mip geometry. Keep its table alive, intact and at the
/// same address while using the chain. Use `MipTable.chain` to select different coordinates.
pub const Chain = struct {
    /// The table borrow and the selected chain's position. Keep this field intact.
    internal: Chain.State,

    const State = struct {
        // Byte displacement from the first stored chain.
        offset_delta: usize,
        table: *const MipTable,
        layer: u32,
        face: ?TextureInfo.Face,
    };

    /// Zero-based array element or cube index.
    pub inline fn layer(self: Chain) u32 {
        return self.internal.layer;
    }

    /// Stored cube face, or null for a non-cube.
    pub inline fn face(self: Chain) ?TextureInfo.Face {
        return self.internal.face;
    }

    /// Returns the complete mip span, or null past the last level. For a volume the span includes
    /// all depth planes.
    pub inline fn mip(self: Chain, mip_index: u32) ?MipSpan {
        const table = self.internal.table;
        if (mip_index >= table.internal.admitted_layout.texture.mip_count) return null;
        return table.mipAt(@intCast(mip_index), self.internal.offset_delta);
    }

    /// Selects one depth plane. Returns null if the level or plane is absent.
    pub inline fn slice(self: Chain, mip_index: u32, depth_slice: u32) ?MipSpan {
        const table = self.internal.table;
        if (mip_index >= table.internal.admitted_layout.texture.mip_count) return null;
        return table.planeAt(@intCast(mip_index), self.internal.offset_delta, depth_slice);
    }
};

/// Walks the table's chains in layer and present face order.
pub const ChainIterator = struct {
    /// Traversal state. Use `next` to advance it and read the selected chain.
    internal: Cursor,

    const Cursor = struct {
        table: *const MipTable,
        offset_delta: usize = 0,
        layer: u32 = 0,
        face: ?TextureInfo.Face,
        remaining_faces: u6,
    };

    /// Returns the next stored chain, or null after the final layer and face.
    pub inline fn next(self: *ChainIterator) ?Chain {
        const state = &self.internal;
        const admitted_layout = &state.table.internal.admitted_layout;
        if (state.layer == admitted_layout.texture.array_count) return null;
        const entry: Chain = .{
            .internal = .{
                .layer = state.layer,
                .face = state.face,
                .offset_delta = state.offset_delta,
                .table = state.table,
            },
        };
        state.offset_delta += admitted_layout.chain_bytes;
        if (state.remaining_faces == 0) {
            state.layer += 1;
            state.remaining_faces = admitted_layout.texture.face_mask;
        }
        state.face = topology.takeFace(&state.remaining_faces);
        return entry;
    }
};

inline fn mipAt(self: *const MipTable, index: u5, offset_delta: usize) MipSpan {
    const level = self.internal.levels[index];
    return .{
        .width = level.width,
        .height = level.height,
        .depth = @max(1, self.internal.admitted_layout.texture.depth >> index),
        .row_pitch = level.row_pitch,
        .offset = level.offset + offset_delta,
        .byte_count = level.byte_count,
    };
}

inline fn planeAt(
    self: *const MipTable,
    index: u5,
    offset_delta: usize,
    depth_slice: u32,
) ?MipSpan {
    // Mip depth clamps to one after shifting, so plane zero is always present.
    const depth = self.internal.admitted_layout.texture.depth;
    if (depth_slice != 0 and depth_slice >= depth >> index) return null;
    const level = self.internal.levels[index];
    return .{
        .width = level.width,
        .height = level.height,
        .depth = 1,
        .row_pitch = level.row_pitch,
        .offset = level.offset + offset_delta + @as(usize, depth_slice) * level.plane_bytes,
        .byte_count = level.plane_bytes,
    };
}

inline fn chainOffsetDelta(self: *const MipTable, layer: u32, face: ?TextureInfo.Face) ?usize {
    const admitted_layout = &self.internal.admitted_layout;
    if (layer >= admitted_layout.texture.array_count) return null;
    const face_delta = if (face) |f| self.internal.face_deltas[@backingInt(f)] else 0;
    if (face_delta == absent_face) return null;
    return @as(usize, layer) * self.internal.layer_bytes + face_delta;
}

test "DDS prepared table locates complete and partial cube face chains" {
    var header = fixture.dx10Header(
        .{ .width = 4, .height = 4, .mips = 2 },
        .{ .format_code = 98, .layers = 2 },
    );
    fixture.put(&header, 136, 4);
    const admitted_layout = try Layout.inspect(&header, header.len + 384, .{});
    const table: MipTable = .init(admitted_layout);
    try std.testing.expectEqual(admitted_layout, table.layout());
    var iterator = table.chains();
    for (0..2) |layer| {
        const layer_index: u32 = @intCast(layer);
        try std.testing.expectEqual(.positive_x, table.chain(layer_index, null).?.face().?);
        for (std.enums.values(TextureInfo.Face)) |face| {
            const visited = iterator.next().?;
            try std.testing.expectEqual(layer, visited.layer());
            try std.testing.expectEqual(face, visited.face().?);
            const selected = table.chain(layer_index, face).?;
            for (0..2) |index| {
                const mip: u32 = @intCast(index);
                const span = visited.mip(mip).?;
                const first = (layer * 6 + @backingInt(face)) * 32;
                try std.testing.expectEqual(header.len + first + index * 16, span.offset);
                try std.testing.expectEqual(16, span.byte_count);
                try std.testing.expectEqual(span, selected.slice(mip, 0).?);
                try std.testing.expectEqual(
                    span,
                    table.slice(.{ .layer = layer_index, .face = face, .mip = mip }).?,
                );
            }
            try std.testing.expectEqual(null, visited.mip(2));
            try std.testing.expectEqual(null, selected.slice(2, 0));
            try std.testing.expectEqual(null, selected.slice(0, 1));
        }
    }
    try std.testing.expectEqual(null, iterator.next());
    try std.testing.expectEqual(null, iterator.next());
    try std.testing.expectEqual(null, table.chain(2, null));
    try std.testing.expectEqual(null, table.slice(.{ .layer = 2 }));
    try std.testing.expectEqual(null, table.slice(.{ .mip = 2 }));
    try std.testing.expectEqual(null, table.slice(.{ .depth_slice = 1 }));
    try std.testing.expectEqual(null, table.volumeMip(0));

    var partial = fixture.bc1Header(.{ .width = 4, .height = 4, .mips = 2 });
    // The first stored face is -Y. Each face contains two eight-byte levels.
    fixture.put(&partial, 112, 0xa200);
    const partial_layout = try Layout.inspect(&partial, partial.len + 32, .{});
    const partial_table: MipTable = .init(partial_layout);
    const first = partial_table.chain(0, null).?;
    try std.testing.expectEqual(.negative_y, first.face().?);
    try std.testing.expectEqual(partial.len + 8, first.slice(1, 0).?.offset);
    try std.testing.expectEqual(
        partial.len + 24,
        partial_table.chain(0, .negative_z).?.mip(1).?.offset,
    );
    try std.testing.expectEqual(null, partial_table.chain(0, .positive_x));
}
