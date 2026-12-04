//! Header admission and exact payload geometry shared by the DDS reader.

const std = @import("std");
const dds = @import("../dds.zig");
const RowLayout = @import("RowLayout.zig");
const topology = @import("topology.zig");
const wire_header = @import("header.zig");
const mip_chain_size = @import("mip_chain_size.zig");
const Layout = dds.Layout;
const MipView = dds.Container.MipView;

const SpanProjection = fn ([]const u8, Layout.MipSpan) callconv(.@"inline") MipView;

// The container provides the projection from either form of admitted geometry.
const Projection = struct {
    span: SpanProjection,
    layout: fn ([]const u8, Layout, Layout.SliceSelection) callconv(.@"inline") ?MipView,
};

const Request = union(enum) { layout, plane: Projection };

pub inline fn borrowSlice(
    data: []const u8,
    selection: Layout.SliceSelection,
    options: dds.OpenOptions,
    comptime project: Projection,
) dds.Error!?MipView {
    const prefix = try wire_header.readPrefix(data);
    const tight_rows = (options.row_alignment orelse 1) == 1;
    if (hasBoundedExtents(options.limits) and tight_rows and isShortChainCandidate(data)) {
        return borrowShortChain(data, prefix, selection, options, project.span);
    }
    return borrowWithPrefix(data, prefix, selection, options, project);
}

// The fourth-level shortcut is for volumes. A raw depth word on a planar header can change dispatch
// only. Both paths validate and normalize the same header.
inline fn isShortChainCandidate(bytes: []const u8) bool {
    const levels = wire_header.declaredMipCount(bytes);
    return levels == 2 or levels == 3 or (levels == 4 and wire_header.declaredDepth(bytes) > 1);
}

pub inline fn inspectWithPrefix(
    bytes: []const u8,
    prefix: wire_header.Prefix,
    file_size: ?usize,
    options: dds.OpenOptions,
) Layout.InspectError!Layout {
    return admit(.layout, bytes, prefix, options, file_size);
}

inline fn borrowWithPrefix(
    data: []const u8,
    prefix: wire_header.Prefix,
    selection: Layout.SliceSelection,
    options: dds.OpenOptions,
    comptime project: Projection,
) dds.Error!?MipView {
    return admit(.{ .plane = project }, data, prefix, options, selection) catch |err| switch (err) {
        error.AmbiguousRowAlignment => unreachable, // The exact size is known.
        else => |failure| return failure,
    };
}

// Layout inspection can use header bytes alone. A plane request supplies the complete file, so its
// slice length also gives the exact length to validate before borrowing.
inline fn admit(
    comptime request: Request,
    bytes: []const u8,
    prefix: wire_header.Prefix,
    options: dds.OpenOptions,
    query: if (request == .layout) ?usize else Layout.SliceSelection,
) Layout.InspectError!(if (request == .layout) Layout else ?MipView) {
    const file_size: ?usize = if (request == .layout) query else bytes.len;
    const selection = if (request == .plane) query else {};
    var declaration: wire_header.TextureDeclaration = undefined;
    const header_size = try wire_header.readTextureDeclaration(
        bytes,
        prefix,
        options.interpretation,
        &declaration,
    );
    const texture = declaration.texture;
    const chains_per_element = try topology.checkShape(texture, options.limits);

    var alignment: u32 = options.row_alignment orelse 1;
    if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return error.InvalidDds;
    const rows: RowLayout = .fromStorageUnit(declaration.storage_unit, alignment);
    const compressed = rows.block_shift != 0;
    if (compressed and alignment != 1) return error.UnsupportedFormat;
    // Multiple depth planes imply one chain. Retain only the geometry used by the borrow.
    const multiple_depth_planes = texture.depth > 1;
    const can_retain_volume_plane = request == .plane and mip_chain_size
        .has_block_volume_plane_solver;
    if (can_retain_volume_plane and compressed and multiple_depth_planes) {
        inline for (0..2) |mip| {
            if (std.meta.eql(selection, @as(Layout.SliceSelection, .{ .mip = mip }))) {
                if (mip_chain_size.measureBlockVolumeWithPlane(texture, rows, mip)) |volume| {
                    return try borrowMeasuredPlane(
                        bytes,
                        header_size,
                        texture,
                        options.limits,
                        volume,
                        mip,
                        request.plane.span,
                    );
                }
            }
        }
    }
    // Grouped sizing can also retain a smaller mip in a single block chain of depth one.
    if (request == .plane and mip_chain_size.can_retain_grouped_plane and compressed and selection
        .mip != 0 and selection.layer == 0 and selection.face == null and selection.depth_slice ==
        0 and texture.depth == 1 and texture.array_count == 1 and chains_per_element == 1)
    {
        if (mip_chain_size.measureBlockPlanarWithPlane(texture, rows, selection.mip)) |measured| {
            const mip: u5 = @intCast(selection.mip);
            return try borrowMeasuredPlane(
                bytes,
                header_size,
                texture,
                options.limits,
                measured,
                mip,
                request.plane.span,
            );
        }
    }
    const chain_count = std.math.mul(
        usize,
        texture.array_count,
        chains_per_element,
    ) catch return error.SizeOverflow;
    var single_plane_pitch: u32 = 0;
    var chain: mip_chain_size.Chain = if (mip_chain_size.canMeasureBoundedMip(
        texture,
        options.limits,
    )) measured: {
        const base_mip = mip_chain_size.measureBoundedMip(texture, rows);
        if (texture.depth == 1) single_plane_pitch = @intCast(base_mip.row_pitch);
        break :measured .{ .byte_count = base_mip.mip_bytes, .slice_count = texture.depth };
    } else try mip_chain_size.measureStoredChain(texture, rows, options.limits.maximum_extent);
    // A tight planar chain within this extent uses fewer than 2^29 bytes. Six faces per u32 array
    // element give fewer than 2^35 chains, so the product leaves room for the header in u64. A
    // volume has just one chain of up to thirteen mips of at most 2^40 bytes each.
    var footprint: mip_chain_size.FileFootprint = if (alignment == 1 and hasBoundedExtents(
        options.limits,
    )) .{
        .file_size = header_size + chain.byte_count * chain_count,
        .slice_count = chain.slice_count * chain_count,
    } else try chain.fileFootprint(chain_count, header_size);
    // Some producers write unreliable pitch fields. The total file size lets us select the row
    // alignment across the entire mip chain.
    const legacy = header_size != wire_header.extended_size;
    const can_infer_padding = options.row_alignment == null and !compressed and legacy;
    if (can_infer_padding) {
        if (file_size) |exact_size| {
            if (exact_size > footprint.file_size) {
                alignment = 4;
                if (single_plane_pitch != 0) {
                    // Bounded sizing already measured this plane's tight pitch.
                    single_plane_pitch = std.mem.alignForward(u32, single_plane_pitch, 4);
                    chain.byte_count = @as(usize, single_plane_pitch) * texture.height;
                } else {
                    chain.byte_count = try chain.dwordPaddedByteCount(texture, rows.unit_bytes);
                }
                footprint = try chain.fileFootprint(chain_count, header_size);
            }
        } else {
            // These bounds apply to both candidates. An exact file length still takes precedence
            // over the footprint limits when we have one.
            try footprint.checkLimits(options.limits);
            if (mip_chain_size.hasDwordPadding(texture, rows.unit_bytes)) {
                return error.AmbiguousRowAlignment;
            }
        }
    }
    try footprint.checkSizeAndLimits(file_size, options.limits);
    const layout: Layout = .{
        .texture = texture,
        .header_size = header_size,
        .file_size = footprint.file_size,
        .row_alignment = alignment,
        .interpretation = declaration.interpretation,
        .chain_bytes = chain.byte_count,
        .internal = .{ .single_plane_pitch = single_plane_pitch },
    };
    if (request == .layout) return layout;
    return request.plane.layout(bytes, layout, selection);
}

// The measured footprint covers the file's single mip chain.
inline fn borrowMeasuredPlane(
    data: []const u8,
    header_size: usize,
    texture: dds.TextureInfo,
    limits: dds.Limits,
    measured: mip_chain_size.ChainWithPlane,
    mip: u5,
    comptime project: SpanProjection,
) dds.Error!MipView {
    const footprint: mip_chain_size.FileFootprint = .{
        .file_size = header_size + measured.chain.byte_count,
        .slice_count = measured.chain.slice_count,
    };
    try footprint.checkSizeAndLimits(data.len, limits);
    return project(
        data,
        .{
            .width = @max(1, texture.width >> mip),
            .height = @max(1, texture.height >> mip),
            .depth = 1,
            .row_pitch = measured.row_pitch,
            .offset = header_size + measured.preceding_bytes,
            .byte_count = measured.plane_bytes,
        },
    );
}

inline fn hasBoundedExtents(limits: dds.Limits) bool {
    return @bitSizeOf(usize) >= 64 and limits.maximum_extent <= mip_chain_size.bounded_tight_extent;
}

// Requires a bounded chain of two to four mips with tight or inferred rows on a 64-bit target.
// Retain the measured mips until the file length and resource limits are checked.
inline fn borrowShortChain(
    data: []const u8,
    prefix: wire_header.Prefix,
    selection: Layout.SliceSelection,
    options: dds.OpenOptions,
    comptime project: SpanProjection,
) dds.Error!?MipView {
    var declaration: wire_header.TextureDeclaration = undefined;
    const header_size = try wire_header.readTextureDeclaration(
        data,
        prefix,
        options.interpretation,
        &declaration,
    );
    const texture = declaration.texture;
    const chains_per_element = try topology.checkShape(texture, options.limits);
    const rows: RowLayout = .fromStorageUnit(declaration.storage_unit, 1);
    var mips: mip_chain_size.ShortChain = undefined;
    var chain = mip_chain_size.measureShortTightChain(
        .base(texture),
        texture.mip_count,
        rows,
        &mips,
    );
    const chain_count = @as(usize, texture.array_count) * chains_per_element;
    // A DWORD-aligned raw row still fits in 4096 * 16 bytes. The footprint bound also covers this
    // case since each mip's row alignment is at most four.
    var footprint: mip_chain_size.FileFootprint = .{
        .file_size = header_size + chain.byte_count * chain_count,
        .slice_count = chain.slice_count * chain_count,
    };
    const legacy = header_size != wire_header.extended_size;
    const can_infer_padding = options.row_alignment == null and rows.block_shift == 0 and legacy;
    if (can_infer_padding and data.len > footprint.file_size) {
        chain = mips.alignDwordRows();
        footprint.file_size = header_size + chain.byte_count * chain_count;
    }
    try footprint.checkSizeAndLimits(data.len, options.limits);

    const base_coordinates = (selection.layer | selection.mip | selection.depth_slice) == 0;
    const first_plane = base_coordinates and selection.face == null;
    const plane, const offset = if (first_plane) .{ mips.first, header_size } else selected: {
        if (selection.layer >= texture.array_count or selection.mip >= texture.mip_count)
            return null;
        const face = if (selection.face) |face| topology.storedFaceIndex(
            texture.face_mask,
            face,
        ) orelse return null else 0;
        const chosen, const preceding_bytes = switch (selection.mip) {
            0 => .{ mips.first, @as(usize, 0) },
            1 => .{ mips.second, mips.first.mip_bytes },
            2 => .{ mips.third.?, mips.first.mip_bytes + mips.second.mip_bytes },
            else => .{
                mips.fourth.?,
                mips.first.mip_bytes + mips.second.mip_bytes + mips.third.?.mip_bytes,
            },
        };
        if (selection.depth_slice >= chosen.extent.depth) return null;
        const chain_index = @as(usize, selection.layer) * chains_per_element + face;
        const depth_offset = @as(usize, selection.depth_slice) * chosen.plane_bytes;
        const plane_offset = header_size + chain_index * chain.byte_count + preceding_bytes +
            depth_offset;
        break :selected .{ chosen, plane_offset };
    };
    const span: Layout.MipSpan = .{
        .width = plane.extent.width,
        .height = plane.extent.height,
        .depth = 1,
        .row_pitch = plane.row_pitch,
        .offset = offset,
        .byte_count = plane.plane_bytes,
    };
    return project(data, span);
}
