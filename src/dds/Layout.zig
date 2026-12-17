//! Locates stored texture data without loading it. Read the header with
//! [inspect](#wingman.dds.Layout.inspect) or use the layout from an open
//! [Container](#wingman.dds.Container) or a [TextureOutput](#wingman.dds.TextureOutput) plan. The
//! layout keeps no pointers to the header or file. Leave its fields unchanged.
//!
//! Use slice for a single plane, volumeMip for a stack of planes or mips to visit all ranges in
//! file order. Prepare a [MipTable](#wingman.dds.MipTable) for repeated lookups.

const std = @import("std");
const dds = @import("../dds.zig");
const topology = @import("topology.zig");
const RowLayout = @import("RowLayout.zig");
const fixture = @import("fixtures.zig");
const wire_header = @import("header.zig");
const read_admission = @import("read_admission.zig");
const mip_chain_size = @import("mip_chain_size.zig");
const TextureInfo = dds.TextureInfo;
const Layout = @This();

/// Dimensions, storage format, color transfer and alpha declarations copied from the texture.
texture: TextureInfo,
/// Header length in bytes, equal to the file offset where the payload starts.
header_size: usize,
/// The exact expected file size, including the header and every stored slice.
file_size: usize,
/// Row alignment in bytes. With automatic detection, equally sized layouts give one. Read the
/// actual distance between row starts from MipSpan.row_pitch.
row_alignment: u32,
/// Original ambiguous format identifier when the caller supplied its interpretation.
interpretation: ?Interpretation,
/// Bytes in one complete mip chain, including row padding and all depth planes. Each array element
/// has one chain per stored face, or one chain for a non-cube.
chain_bytes: usize,
/// Cached sizing data. Leave this field unchanged.
internal: State = .{},

const State = struct {
    // Zero means selection derives the pitch.
    single_plane_pitch: u32 = 0,
};

/// Wire identifier whose concrete storage layout was supplied by the caller.
pub const Interpretation = union(enum) {
    /// A DXGI code describing a family of compatible storage layouts.
    typeless_dxgi: u32,
    /// A legacy numeric FourCC without a standardized DDS interpretation.
    numeric_four_cc: u32,
};

/// Coordinates of one plane. All indices start at zero. A volume stores its depth planes together
/// within each mip. Arrays and cube maps store all mips of one element or face before the next.
pub const SliceSelection = struct {
    /// Zero-based level, with zero at the largest resolution.
    mip: u32 = 0,
    /// Zero-based array element or cube index. Volumes have one element.
    layer: u32 = 0,
    /// Cube face. Null selects the first present cube face or the sole chain of a non-cube.
    face: ?TextureInfo.Face = null,
    /// Zero-based depth plane within the selected mip. Non-volume textures use zero.
    depth_slice: u32 = 0,
};

/// Copied byte span of one plane or an entire volume mip. Keep returned spans intact when deriving
/// depth planes or using their byte ranges.
pub const MipSpan = struct {
    /// Logical width in texels, excluding any block padding.
    width: u32,
    /// Logical height in texels, excluding block padding. A 1D texture uses one.
    height: u32,
    /// Number of consecutive planes in the span. A selected plane has depth one.
    depth: u32,
    /// Distance in bytes between row starts, including padding. In a BC format, one stored row
    /// contains blocks covering up to four rows of texels.
    row_pitch: usize,
    /// First byte of the span relative to the start of the DDS file.
    offset: usize,
    /// Stored byte count, including all rows and their padding.
    byte_count: usize,

    /// Selects one stored plane by its zero-based depth index within the span. The returned offset
    /// remains relative to the file. Subtract this span's offset to index a slice of just this mip.
    /// Returns null if the plane is absent.
    pub fn depthSlice(self: MipSpan, index: u32) ?MipSpan {
        if (index >= self.depth) return null;
        if (self.depth == 1) return self;
        const plane_bytes = self.byte_count / self.depth;
        var span = self;
        span.depth = 1;
        span.offset += @as(usize, index) * plane_bytes;
        span.byte_count = plane_bytes;
        return span;
    }

    fn fromMip(mip: RowLayout.Mip, offset: usize) MipSpan {
        return .{
            .width = mip.extent.width,
            .height = mip.extent.height,
            .depth = mip.extent.depth,
            .row_pitch = mip.row_pitch,
            .offset = offset,
            .byte_count = mip.mip_bytes,
        };
    }

    // A measured mip carries the stored byte count of one depth plane.
    fn fromMipSelection(mip: RowLayout.Mip, offset: usize, depth_slice: ?u32) ?MipSpan {
        const plane = depth_slice orelse return .fromMip(mip, offset);
        if (plane >= mip.extent.depth) return null;
        return .{
            .width = mip.extent.width,
            .height = mip.extent.height,
            .depth = 1,
            .row_pitch = mip.row_pitch,
            .offset = offset + @as(usize, plane) * mip.plane_bytes,
            .byte_count = mip.plane_bytes,
        };
    }
};

/// The base header is incomplete or its signature or structure sizes are invalid.
pub const HeaderSizeError = error{InvalidDds};

/// Admission errors, including legacy row padding that needs an exact file size or alignment.
pub const InspectError = dds.Error || error{AmbiguousRowAlignment};

/// Reads the signature and structure sizes from the 128-byte prefix. Returns 128 for a legacy
/// header or 148 when the DX10 extension is declared. The extension need not be available yet.
pub fn headerSize(bytes: []const u8) HeaderSizeError!usize {
    return (try wire_header.readPrefix(bytes)).headerByteCount();
}

test "DDS common prefix reports the extended size only for a declared DX10 FourCC" {
    const header = fixture.dx10Header(.{ .width = 1, .height = 1 }, .{ .format_code = 61 });
    try std.testing.expectEqual(148, try headerSize(header[0..128]));
    try std.testing.expectError(error.InvalidDds, headerSize(header[0..127]));

    var legacy = fixture.l8Header(.{ .width = 7, .height = 5 });
    fixture.put(&legacy, 84, std.mem.readInt(u32, "DX10", .little));
    try std.testing.expectEqual(128, try headerSize(&legacy));
    const parsed = try inspect(&legacy, 128 + 7 * 5, .{});
    try std.testing.expectEqual(.l8, parsed.texture.format);
}

/// Reads the complete header and copies the layout. Pass the file length including the header to
/// check that all declared images fit exactly. With null, file_size in the result is a prediction.
/// Neither call reads the payload. For raw legacy rows, supply the file length or an explicit
/// alignment if four-byte padding could change the size.
pub fn inspect(bytes: []const u8, file_size: ?usize, options: dds.OpenOptions) InspectError!Layout {
    const available = @min(bytes.len, file_size orelse bytes.len);
    const header = bytes[0..available];
    return read_admission.inspectWithPrefix(
        header,
        try wire_header.readPrefix(header),
        file_size,
        options,
    );
}

test inspect {
    const input: dds.TextureInput = .{
        .texture = .{ .width = 3, .height = 2, .format = .l8 },
        .source = .{ .slices = &.{.{ .data = &.{ 1, 2, 3, 4, 5, 6 } }} },
    };
    var storage: [160]u8 = undefined;
    const file = try input.encodeInto(&storage, .{ .row_alignment = .dword });
    const prefix = file[0..128];
    const header_size = try Layout.headerSize(prefix);
    const header = file[0..header_size];
    try std.testing.expectError(error.AmbiguousRowAlignment, Layout.inspect(header, null, .{}));
    const layout = try Layout.inspect(header, file.len, .{});
    try std.testing.expectEqual(4, layout.slice(.{}).?.row_pitch);
}

/// Locates one stored plane, or returns null if any selection coordinate is absent.
pub fn slice(self: Layout, selection: SliceSelection) ?MipSpan {
    if (selection.mip == 0 and selection.depth_slice == 0) {
        // The first stored plane follows the header. Null face selects the first present face.
        if (selection.layer == 0 and selection.face == null) {
            return self.basePlane(self.header_size);
        }
        const chain_start = self.chainOffset(selection.layer, selection.face) orelse return null;
        return self.basePlane(chain_start);
    }
    if (selection.mip >= self.texture.mip_count) return null;
    const chain_start = self.chainOffset(selection.layer, selection.face) orelse return null;
    return self.mipSpan(selection.mip, chain_start, selection.depth_slice);
}

fn chainOffset(self: *const Layout, layer: u32, face: ?TextureInfo.Face) ?usize {
    const texture = self.texture;
    if (layer >= texture.array_count) return null;
    var face_index: usize = 0;
    if (face) |requested| {
        face_index = topology.storedFaceIndex(texture.face_mask, requested) orelse return null;
    }

    // Only later layers need to account for the number of faces in a layer.
    if (layer == 0 and face_index == 0) return self.header_size;
    const layer_index: usize = layer;
    const layer_base = if (layer == 0) 0 else layer_index * topology.chainsPerElement(
        texture.face_mask,
    );
    return self.header_size + (layer_base + face_index) * self.chain_bytes;
}

/// Locates the complete selected volume mip. Returns null for other textures or an absent mip.
pub fn volumeMip(self: Layout, mip: u32) ?MipSpan {
    if (self.texture.dimension != .three or mip >= self.texture.mip_count) return null;
    return self.mipSpan(mip, self.header_size, null);
}

/// Visits each layer, then each stored face, then each mip from largest to smallest. A volume
/// yields one span per mip covering all its planes. The iterator copies the geometry and needs no
/// allocation or file bytes.
pub fn mips(self: Layout) MipIterator {
    var remaining_faces = self.texture.face_mask;
    const face = topology.takeFace(&remaining_faces);
    return .{
        .internal = .{
            .texture = self.texture,
            .rows = .init(self.texture.format, self.row_alignment),
            .extent = .base(self.texture),
            .offset = self.header_size,
            .remaining_faces = remaining_faces,
            .face = face,
        },
    };
}

/// File-order traversal of admitted mip ranges. Initialize with `Layout.mips` and advance with
/// `next`. Keep the cursor fields intact between calls.
pub const MipIterator = struct {
    /// Traversal state. Use `next` to advance it and read the coordinates and file range.
    internal: Cursor,

    const Cursor = struct {
        texture: TextureInfo,
        rows: RowLayout,
        extent: RowLayout.Extent,
        offset: usize,
        remaining_faces: u6,
        face: ?TextureInfo.Face,
        layer: u32 = 0,
        mip: u32 = 0,
    };

    /// One mip's coordinates and stored range.
    pub const Entry = struct {
        /// Zero-based mip level, with zero at the largest resolution.
        mip: u32,
        /// Zero-based array element or cube index.
        layer: u32,
        /// Stored cube face, or null for a non-cube.
        face: ?TextureInfo.Face,
        /// All the bytes of this mip, including consecutive planes of a volume.
        span: MipSpan,
    };

    /// Returns the next stored mip, or null after the last mip of the last array element.
    pub inline fn next(self: *MipIterator) ?Entry {
        const state = &self.internal;
        if (state.layer == state.texture.array_count) return null;
        // Reader admission or output sizing proved that every mip measurement fits.
        const mip = state.rows.measureAdmitted(state.extent);
        const entry: Entry = .{
            .mip = state.mip,
            .layer = state.layer,
            .face = state.face,
            .span = .fromMip(mip, state.offset),
        };
        state.offset += mip.mip_bytes;
        state.mip += 1;
        if (state.mip < state.texture.mip_count) {
            state.extent = state.extent.smaller(1);
        } else {
            state.mip = 0;
            state.extent = .base(state.texture);
            if (state.remaining_faces == 0) {
                state.layer += 1;
                state.remaining_faces = state.texture.face_mask;
            }
            state.face = topology.takeFace(&state.remaining_faces);
        }
        return entry;
    }
};

fn basePlane(self: Layout, offset: usize) MipSpan {
    if (self.internal.single_plane_pitch != 0) {
        return .{
            .width = self.texture.width,
            .height = self.texture.height,
            .depth = 1,
            .row_pitch = self.internal.single_plane_pitch,
            .offset = offset,
            .byte_count = self.chain_bytes,
        };
    }
    const texture = self.texture;
    const extent: RowLayout.Extent = .{
        .width = texture.width,
        .height = texture.height,
        .depth = 1,
    };
    const rows: RowLayout = .init(texture.format, self.row_alignment);
    const plane = rows.measureAdmitted(extent);
    return .fromMip(plane, offset);
}

test "DDS single-mip layouts distinguish the plane size from the row pitch" {
    const header = fixture.l8Header(.{ .width = 7, .height = 5 });
    const layout = try inspect(&header, header.len + 40, .{});
    try std.testing.expectEqual(
        MipSpan{
            .width = 7,
            .height = 5,
            .depth = 1,
            .row_pitch = 8,
            .offset = header.len,
            .byte_count = 40,
        },
        layout.slice(.{}).?,
    );
}

test "DDS single-mip spans can use a row pitch beyond u32" {
    const width = std.math.maxInt(u32);
    const header = fixture.dx10Header(
        .{ .width = width, .height = 1 },
        .{ .format_code = 28, .layers = 2 },
    );
    const options: dds.OpenOptions = .{
        .limits = .{ .maximum_extent = width, .maximum_encoded_bytes = std.math.maxInt(usize) },
    };
    if (@bitSizeOf(usize) >= 64) {
        const pitch = @as(usize, width) * 4;
        const measured = try inspect(&header, header.len + 2 * pitch, options);
        const first = measured.slice(.{}).?;
        const second = measured.slice(.{ .layer = 1 }).?;
        try std.testing.expectEqual(pitch, first.row_pitch);
        try std.testing.expectEqual(pitch, second.row_pitch);
        try std.testing.expectEqual(header.len + pitch, second.offset);
    } else {
        try std.testing.expectError(error.SizeOverflow, inspect(&header, null, options));
    }
}

fn mipSpan(self: Layout, index: u32, chain_start: usize, depth_slice: ?u32) ?MipSpan {
    // Reader admission or output sizing proved that each chain and its mips fit.
    const rows: RowLayout = .init(self.texture.format, self.row_alignment);
    var extent: RowLayout.Extent = .base(self.texture);
    var offset = chain_start;
    // The entire chain is this mip. Admission or output sizing may have retained its pitch.
    if (self.texture.mip_count == 1) {
        const cached_pitch = self.internal.single_plane_pitch;
        const pitch = if (cached_pitch != 0) cached_pitch else (rows.row(
            extent.width,
        ) catch unreachable).pitch;
        const whole_mip: MipSpan = .{
            .width = extent.width,
            .height = extent.height,
            .depth = extent.depth,
            .row_pitch = pitch,
            .offset = offset,
            .byte_count = self.chain_bytes,
        };
        const plane = depth_slice orelse return whole_mip;
        if (plane >= extent.depth) return null;
        if (extent.depth == 1) return whole_mip;
        const plane_bytes = pitch * RowLayout.coveringUnits(extent.height, rows.block_shift);
        return .{
            .width = extent.width,
            .height = extent.height,
            .depth = 1,
            .row_pitch = pitch,
            .offset = offset + @as(usize, plane) * plane_bytes,
            .byte_count = plane_bytes,
        };
    }
    const remaining = self.texture.mip_count - index;
    // Measure the prefix before the selected mip or subtract the suffix starting at the selected
    // mip. Use the shorter walk.
    const from_end = index >= remaining;
    const levels = @min(index, remaining);
    const level: u5 = @intCast(index);
    // Sum storage units before converting to bytes when the run is long enough.
    if (levels >= mip_chain_size.minimum_planar_seek_levels and self.row_alignment == 1) {
        // The suffix can use plane sizing if the selected mip and all later mips have depth one.
        const single_plane_run = extent.depth == 1 or (from_end and extent.depth >> level <= 1);
        if (single_plane_run) {
            const selected = extent.smaller(level);
            const first = if (from_end) selected else extent;
            const bytes = mip_chain_size.admittedPlaneBytes(
                first.width,
                first.height,
                levels,
                rows,
            );
            const mip = rows.measureAdmitted(selected);
            offset += if (from_end) self.chain_bytes - bytes else bytes;
            return MipSpan.fromMipSelection(mip, offset, depth_slice);
        }
    }
    if (from_end) {
        extent = extent.smaller(level);
    } else {
        for (0..index) |_| {
            const mip = rows.measureAdmitted(extent);
            offset += mip.mip_bytes;
            extent = extent.smaller(1);
        }
    }
    const mip = rows.measureAdmitted(extent);
    if (from_end) {
        var tail_bytes = mip.mip_bytes;
        var tail_extent = extent;
        for (1..remaining) |_| {
            tail_extent = tail_extent.smaller(1);
            const tail = rows.measureAdmitted(tail_extent);
            tail_bytes += tail.mip_bytes;
        }
        offset += self.chain_bytes - tail_bytes;
    }
    return MipSpan.fromMipSelection(mip, offset, depth_slice);
}

test "DDS header-only inspection handles legacy padding and retains no header borrow" {
    // L8, 3×2, with a 1×1 tail. Four-byte rows take 8 + 4 bytes rather than 6 + 1.
    var header = fixture.l8Header(.{ .width = 3, .height = 2, .mips = 2 });
    try std.testing.expectError(error.InvalidDds, inspect(&header, null, .{ .row_alignment = 0 }));
    try std.testing.expectError(error.AmbiguousRowAlignment, inspect(&header, null, .{}));
    const padded = try inspect(&header, 140, .{});
    const tight = try inspect(&header, null, .{ .row_alignment = 1 });
    @memset(&header, 0);

    try std.testing.expectEqual(4, padded.row_alignment);
    try std.testing.expectEqual(136, padded.slice(.{ .mip = 1 }).?.offset);
    try std.testing.expectEqual(4, padded.slice(.{ .mip = 1 }).?.byte_count);
    try std.testing.expectEqual(135, tight.file_size);
    try std.testing.expectEqual(134, tight.slice(.{ .mip = 1 }).?.offset);
    const table: dds.MipTable = .init(padded);
    try std.testing.expectEqual(padded.slice(.{ .mip = 1 }), table.slice(.{ .mip = 1 }));
    try std.testing.expectEqual(padded.slice(.{ .mip = 1 }), table.chain(0, null).?.slice(1, 0));
    try std.testing.expectEqual(null, table.slice(.{ .face = .positive_x }));
    try std.testing.expectEqual(null, table.chain(0, .positive_x));
}

test "DDS single-mip sizing handles the admitted extent and alignment bounds" {
    const edge: u32 = std.math.maxInt(u16);
    const alignment: u32 = 1 << 31;
    var header = fixture.l8Header(.{ .width = edge, .height = edge });
    fixture.put(&header, 24, edge);
    fixture.put(&header, 112, 0x200000);
    const options: dds.OpenOptions = .{
        .row_alignment = alignment,
        .limits = .{ .maximum_extent = edge, .maximum_encoded_bytes = std.math.maxInt(usize) },
    };
    if (@bitSizeOf(usize) >= 64) {
        const pitch: usize = alignment;
        const plane_bytes = pitch * edge;
        const file_size = header.len + plane_bytes * edge;
        const measured = try inspect(&header, file_size, options);
        try std.testing.expectEqual(file_size, measured.file_size);
        const first = measured.slice(.{}).?;
        try std.testing.expectEqual(pitch, first.row_pitch);
        try std.testing.expectEqual(plane_bytes, first.byte_count);
    } else {
        try std.testing.expectError(error.SizeOverflow, inspect(&header, null, options));
    }
}

test "DDS chains check accumulated storage units and byte counts" {
    const options: dds.OpenOptions = .{
        .limits = .{
            .maximum_extent = std.math.maxInt(u32),
            .maximum_encoded_bytes = std.math.maxInt(usize),
        },
    };
    const largest = std.math.maxInt(u32);
    const overflowing_sum = fixture.dx10Header(
        .{ .width = largest, .height = largest, .mips = 2 },
        .{ .format_code = 61 },
    );
    try std.testing.expectError(error.SizeOverflow, inspect(&overflowing_sum, null, options));
    const overflowing_bytes = fixture.dx10Header(
        .{ .width = 1 << 31, .height = 1 << 31, .mips = 2 },
        .{ .format_code = 28 },
    );
    try std.testing.expectError(error.SizeOverflow, inspect(&overflowing_bytes, null, options));

    // A DWORD-aligned row would have 2^32 bytes and the volume has 2^32 rows.
    var overflowing_padding = fixture.l8Header(.{ .width = largest, .height = 1 << 16 });
    fixture.put(&overflowing_padding, 24, 1 << 16);
    fixture.put(&overflowing_padding, 112, 0x200000);
    var dword = options;
    dword.row_alignment = 4;
    try std.testing.expectError(error.SizeOverflow, inspect(&overflowing_padding, null, dword));
}

test "DDS bounded tight footprints cover the largest declared cube array" {
    const edge = mip_chain_size.bounded_tight_extent;
    const levels = std.math.log2_int(u32, edge) + 1;
    const layers = std.math.maxInt(u32);
    var header = fixture.dx10Header(
        .{ .width = edge, .height = edge, .mips = levels },
        .{ .format_code = 2, .layers = layers },
    );
    fixture.put(&header, 136, 4);
    const options: dds.OpenOptions = .{
        .limits = .{
            .maximum_extent = edge,
            .maximum_encoded_bytes = std.math.maxInt(usize),
            .maximum_slices = std.math.maxInt(usize),
        },
    };
    if (@bitSizeOf(usize) >= 64) {
        // Each mip has one fourth the area of the previous one, down to one 16-byte texel.
        const chain_bytes = 16 * (4 * edge * edge - 1) / 3;
        const file_size = header.len + @as(usize, layers) * 6 * chain_bytes;
        const layout = try inspect(&header, file_size, options);
        try std.testing.expectEqual(chain_bytes, layout.chain_bytes);
        const last = layout.slice(.{
            .layer = layers - 1,
            .face = .negative_z,
            .mip = levels - 1,
        }).?;
        try std.testing.expectEqual(file_size - 16, last.offset);
        const table: dds.MipTable = .init(layout);
        const chain = table.chain(layers - 1, .negative_z).?;
        try std.testing.expectEqual(last, chain.slice(levels - 1, 0).?);
        try std.testing.expectError(error.InvalidDds, inspect(&header, file_size - 1, options));
    } else {
        try std.testing.expectError(error.SizeOverflow, inspect(&header, null, options));
    }
}

test "DDS tight mip spans match traversal for partial and complete chains" {
    const shapes = [_]struct { width: u32, height: u32, dxgi: u32 }{
        .{ .width = 256, .height = 128, .dxgi = 28 }, // RGBA8 with a one-axis tail.
        .{ .width = 511, .height = 255, .dxgi = 98 }, // BC7 with power-of-two block counts.
        .{ .width = 383, .height = 351, .dxgi = 98 }, // BC7 with irregular block counts.
        .{ .width = 4, .height = 4, .dxgi = 71 }, // One BC1 block at every level.
    };
    for (shapes) |shape| {
        const last_level = std.math.log2_int(u32, @max(shape.width, shape.height));
        for (1..@as(usize, last_level) + 2) |count| {
            const header = fixture.dx10Header(
                .{ .width = shape.width, .height = shape.height, .mips = @intCast(count) },
                .{ .format_code = shape.dxgi },
            );
            const layout = try inspect(&header, null, .{});
            var iterator = layout.mips();
            var end = layout.header_size;
            while (iterator.next()) |entry| {
                try std.testing.expectEqual(end, entry.span.offset);
                try std.testing.expectEqual(entry.span, layout.slice(.{ .mip = entry.mip }).?);
                end += entry.span.byte_count;
            }
            try std.testing.expectEqual(end, layout.file_size);
        }
    }
}

test "DDS short volume admission counts exactly the declared levels" {
    for (2..4) |levels| {
        var header = fixture.dx10Header(
            .{ .width = 8, .height = 4, .mips = @intCast(levels) },
            .{ .format_code = 28, .dimension = 4 },
        );
        fixture.put(&header, 24, 2);
        // The base has two 128-byte planes. The second and third levels use 32 and 8 bytes.
        const bytes: usize = if (levels == 2) 288 else 296;
        const file_size = header.len + bytes;
        const options: dds.OpenOptions = .{ .limits = .{ .maximum_slices = levels + 1 } };
        const layout = try inspect(&header, file_size, options);
        try std.testing.expectEqual(bytes, layout.chain_bytes);
        try std.testing.expectEqual(header.len + 256, layout.volumeMip(1).?.offset);
        try std.testing.expectError(error.InvalidDds, inspect(&header, file_size + 1, options));
        var wider = options;
        wider.limits.maximum_extent = mip_chain_size.bounded_tight_extent + 1;
        try std.testing.expectEqual(layout, try inspect(&header, file_size, wider));
        wider.limits.maximum_slices = levels;
        try std.testing.expectError(error.LimitExceeded, inspect(&header, file_size, wider));
    }
}

test "DDS volume seeks match traversal through the single-plane mip tail" {
    const volumes = [_]struct {
        width: u32,
        height: u32,
        depth: u32,
        dxgi: u32,
    }{
        .{ .width = 2048, .height = 32, .depth = 64, .dxgi = 28 },
        .{ .width = 1023, .height = 79, .depth = 27, .dxgi = 98 },
    };
    for (volumes) |shape| {
        const last_level = std.math.log2_int(u32, @max(shape.width, shape.height, shape.depth));
        for (1..@as(usize, last_level) + 2) |count| {
            var header = fixture.dx10Header(
                .{ .width = shape.width, .height = shape.height, .mips = @intCast(count) },
                .{ .format_code = shape.dxgi, .dimension = 4 },
            );
            fixture.put(&header, 24, shape.depth);
            const layout = try inspect(&header, null, .{});
            const table: dds.MipTable = .init(layout);
            const chain = table.chain(0, null).?;
            try std.testing.expectEqual(null, chain.face());
            var iterator = layout.mips();
            while (iterator.next()) |entry| {
                try std.testing.expectEqual(entry.span, layout.volumeMip(entry.mip).?);
                try std.testing.expectEqual(entry.span, table.volumeMip(entry.mip).?);
                try std.testing.expectEqual(entry.span, chain.mip(entry.mip).?);
                const last_plane = entry.span.depth - 1;
                try std.testing.expectEqual(
                    entry.span.depthSlice(last_plane).?,
                    layout.slice(.{ .mip = entry.mip, .depth_slice = last_plane }).?,
                );
                try std.testing.expectEqual(
                    entry.span.depthSlice(last_plane),
                    table.slice(.{ .mip = entry.mip, .depth_slice = last_plane }),
                );
                try std.testing.expectEqual(
                    entry.span.depthSlice(last_plane),
                    chain.slice(entry.mip, last_plane),
                );
                try std.testing.expectEqual(null, chain.slice(entry.mip, entry.span.depth));
                try std.testing.expectEqual(
                    null,
                    table.slice(.{ .mip = entry.mip, .depth_slice = entry.span.depth }),
                );
            }
        }
    }
}

test "DDS file size selects the row layout before enforcing its byte budget" {
    const header = fixture.l8Header(.{ .width = 3, .height = 2, .mips = 2 });
    const tight_size = 135;
    const padded_size = 140;
    const options: dds.OpenOptions = .{ .limits = .{ .maximum_encoded_bytes = tight_size } };
    try std.testing.expectError(error.InvalidDds, inspect(&header, tight_size - 1, options));
    try std.testing.expectError(error.InvalidDds, inspect(&header, tight_size + 1, options));
    try std.testing.expectError(error.LimitExceeded, inspect(&header, padded_size, options));
    try std.testing.expectEqual(tight_size, (try inspect(&header, tight_size, options)).file_size);
}

test "DDS rejects limits exceeded by either legacy row layout before reporting ambiguity" {
    const header = fixture.l8Header(.{ .width = 3, .height = 2 });
    const too_few_bytes: dds.OpenOptions = .{ .limits = .{ .maximum_encoded_bytes = 133 } };
    const too_few_planes: dds.OpenOptions = .{ .limits = .{ .maximum_slices = 0 } };
    try std.testing.expectError(error.LimitExceeded, inspect(&header, null, too_few_bytes));
    try std.testing.expectError(error.LimitExceeded, inspect(&header, null, too_few_planes));
    try std.testing.expectError(error.InvalidDds, inspect(&header, 135, too_few_bytes));
    try std.testing.expectError(
        error.AmbiguousRowAlignment,
        inspect(&header, null, .{ .limits = .{ .maximum_encoded_bytes = 134 } }),
    );
}

test "DDS legacy alignment considers only the declared mip rows" {
    const two_levels = fixture.l8Header(.{ .width = 8, .height = 16, .mips = 2 });
    const tight = try inspect(&two_levels, null, .{});
    try std.testing.expectEqual(1, tight.row_alignment);
    try std.testing.expectEqual(two_levels.len + 8 * 16 + 4 * 8, tight.file_size);

    // The third mip has two active bytes per row. Only that mip needs padding.
    const three_levels = fixture.l8Header(.{ .width = 8, .height = 16, .mips = 3 });
    try std.testing.expectError(error.AmbiguousRowAlignment, inspect(&three_levels, null, .{}));
    const padded = try inspect(&three_levels, tight.file_size + 4 * 4, .{});
    const last = padded.slice(.{ .mip = 2 }).?;
    try std.testing.expectEqual(4, padded.row_alignment);
    try std.testing.expectEqual(tight.file_size, last.offset);
    try std.testing.expectEqual(16, last.byte_count);
}

test "DDS header-only alignment defers sizing an unselected padded footprint" {
    if (@bitSizeOf(usize) != 64) return;
    const middle: u32 = 1 << 31;
    const dimensions = [_]struct {
        height: u32,
        depth: u32,
    }{ .{ .height = middle, .depth = middle }, .{ .height = middle - 1, .depth = middle + 1 } };
    for (dimensions) |shape| {
        var header = fixture.l8Header(.{ .width = 1, .height = shape.height });
        fixture.put(&header, 24, shape.depth);
        fixture.put(&header, 112, 0x200000);
        var options: dds.OpenOptions = .{
            .limits = .{
                .maximum_extent = shape.depth,
                .maximum_encoded_bytes = std.math.maxInt(usize),
                .maximum_slices = std.math.maxInt(usize),
            },
        };
        try std.testing.expectError(error.AmbiguousRowAlignment, inspect(&header, null, options));
        options.row_alignment = 1;
        const tight = try inspect(&header, null, options);
        const tight_size = header.len + @as(u64, shape.height) * shape.depth;
        try std.testing.expectEqual(tight_size, tight.file_size);
        try std.testing.expectEqual(
            tight,
            try inspect(&header, tight.file_size, .{ .limits = options.limits }),
        );
        options.row_alignment = 4;
        try std.testing.expectError(error.SizeOverflow, inspect(&header, null, options));
    }
}

test "DDS one-mip volumes count every aligned depth plane" {
    var header = fixture.dx10Header(
        .{ .width = 3, .height = 2 },
        .{ .format_code = 61, .dimension = 4 },
    );
    fixture.put(&header, 24, 3);
    // Three 3×2 planes with four-byte rows.
    const file_size = header.len + 24;
    var options: dds.OpenOptions = .{ .row_alignment = 4 };
    const layout = try inspect(&header, file_size, options);
    try std.testing.expectEqual(24, layout.chain_bytes);
    const last = layout.slice(.{ .depth_slice = 2 }).?;
    try std.testing.expectEqual(4, last.row_pitch);
    try std.testing.expectEqual(8, last.byte_count);
    try std.testing.expectEqual(header.len + 16, last.offset);
    try std.testing.expectEqual(null, layout.slice(.{ .depth_slice = 3 }));
    options.limits.maximum_slices = 2;
    try std.testing.expectError(error.LimitExceeded, inspect(&header, file_size, options));
}

test "DDS DWORD padding includes every row of every volume mip" {
    var header = fixture.l8Header(.{ .width = 5, .height = 3, .mips = 3 });
    fixture.put(&header, 24, 3);
    fixture.put(&header, 112, 0x200000);
    try std.testing.expectError(error.AmbiguousRowAlignment, inspect(&header, null, .{}));

    // The 5×3×3 base uses 72 bytes. Each of the two smaller mips takes four bytes.
    const file_size = header.len + 80;
    const layout = try inspect(&header, file_size, .{ .limits = .{ .maximum_slices = 5 } });
    try std.testing.expectEqual(4, layout.row_alignment);
    try std.testing.expectEqual(80, layout.chain_bytes);
    try std.testing.expectEqual(
        MipSpan{
            .width = 5,
            .height = 3,
            .depth = 1,
            .row_pitch = 8,
            .offset = header.len,
            .byte_count = 24,
        },
        layout.slice(.{}).?,
    );
    const last_base_plane = layout.slice(.{ .depth_slice = 2 }).?;
    try std.testing.expectEqual(header.len + 48, last_base_plane.offset);
    try std.testing.expectEqual(24, last_base_plane.byte_count);
    try std.testing.expectEqual(header.len + 76, layout.slice(.{ .mip = 2 }).?.offset);
    try std.testing.expectError(error.InvalidDds, inspect(&header, file_size - 1, .{}));
}

test "DDS layout retains explicit interpretations and rejects mismatched typeless formats" {
    const typeless = fixture.dx10Header(.{ .width = 5, .height = 2 }, .{ .format_code = 79 });
    try std.testing.expectError(error.UnsupportedFormat, inspect(&typeless, null, .{}));
    try std.testing.expectError(
        error.UnsupportedFormat,
        inspect(&typeless, null, .{ .interpretation = .bc5 }),
    );
    const signed = try inspect(&typeless, null, .{ .interpretation = .bc4_snorm });
    try std.testing.expectEqual(.bc4_snorm, signed.texture.format);
    try std.testing.expectEqual(79, signed.interpretation.?.typeless_dxgi);
    try std.testing.expectEqual(164, signed.file_size);

    const numeric = fixture.legacyHeader(
        .{ .width = 2, .height = 2 },
        .{ .flags = 4, .four_cc = 114 },
    );
    const float = try inspect(&numeric, 144, .{ .interpretation = .r32_float });
    try std.testing.expectEqual(114, float.interpretation.?.numeric_four_cc);
    try std.testing.expectEqual(8, float.slice(.{}).?.row_pitch);
}
