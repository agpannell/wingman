//! Reads a complete DDS file without copying its texture data. Use openSlice for a single plane or
//! open for repeated selections and file-order traversal. A plane is one 2D image at a particular
//! resolution, such as one face of a cube or one slice through a volume.
//!
//! Views and iterators can outlive the Container itself. Keep the original file bytes alive and
//! unchanged while using them. Copying a view shares the same bytes.

const std = @import("std");
const dds = @import("../dds.zig");
const fixture = @import("fixtures.zig");
const Layout = dds.Layout;
const topology = @import("topology.zig");
const read_admission = @import("read_admission.zig");
const Container = @This();

/// Complete immutable file. It must outlive this view and all slices taken from it.
data: []const u8,
/// Copied dimensions, format declarations and file ranges. Leave these fields unchanged.
layout: Layout,

/// One plane or a whole volume mip. The span uses file offsets. The data slice starts at the first
/// byte of the selection and includes any stored row padding.
pub const MipView = struct {
    /// Geometry and byte range relative to the original file.
    span: Layout.MipSpan,
    /// Stored texels or blocks. To index these bytes with a plane's file offset, subtract
    /// `span.offset` from that offset.
    data: []const u8,
};

/// File-order traversal of mip views. Initialize with Container.mips and advance with next.
pub const MipIterator = struct {
    /// Traversal state. Advance with `next` and keep the original file bytes alive and immutable.
    internal: State,

    const State = struct { data: []const u8, ranges: Layout.MipIterator };

    /// Coordinates and borrowed bytes of one stored mip.
    pub const Entry = struct {
        /// Zero-based mip level, with zero at the largest resolution.
        mip: u32,
        /// Zero-based array element or cube index.
        layer: u32,
        /// Stored cube face, or null for a non-cube.
        face: ?dds.TextureInfo.Face,
        /// Entire mip, including every plane of a volume mip.
        view: MipView,
    };

    /// Returns the next mip and its bytes, or null at the end of the file.
    pub inline fn next(self: *MipIterator) ?Entry {
        const entry = self.internal.ranges.next() orelse return null;
        return .{
            .mip = entry.mip,
            .layer = entry.layer,
            .face = entry.face,
            .view = borrowSpan(self.internal.data, entry.span),
        };
    }
};

/// Checks a complete legacy or DX10 file without allocating. Pass exactly the file bytes. Missing
/// or extra payload bytes fail validation. The caller interprets texels or decodes compressed
/// blocks.
pub fn open(data: []const u8, options: dds.OpenOptions) dds.Error!Container {
    // The same byte count bounds the header and gives the exact file size.
    const layout = @call(
        .always_inline,
        Layout.inspect,
        .{ data, data.len, options },
    ) catch |err| switch (err) {
        error.AmbiguousRowAlignment => unreachable, // The exact size is known.
        else => |failure| return failure,
    };
    return .{ .data = data, .layout = layout };
}

/// Checks the entire file before selecting one plane. An invalid file returns an error even if the
/// requested coordinates are absent. A valid file with no such plane returns null. The result
/// borrows the original bytes just like a call to slice after open.
pub inline fn openSlice(
    data: []const u8,
    selection: Layout.SliceSelection,
    options: dds.OpenOptions,
) dds.Error!?MipView {
    return read_admission.borrowSlice(
        data,
        selection,
        options,
        .{ .span = borrowSpan, .layout = borrowFromLayout },
    );
}

test openSlice {
    const input: dds.TextureInput = .{
        .texture = .{ .width = 2, .mip_count = 2, .format = .l8 },
        .source = .{ .payload = &.{ 20, 60, 40 } },
    };
    var storage: [160]u8 = undefined;
    const file = try input.encodeInto(&storage, .{});
    const small = try Container.openSlice(file, .{ .mip = 1 }, .{});
    try std.testing.expectEqualSlices(u8, &.{40}, small.?.data);
    try std.testing.expectEqual(null, try Container.openSlice(file, .{ .mip = 2 }, .{}));
}

test "DDS one-shot selection matches a container borrow and validates exact size" {
    const bytes = fixture.l8Header(.{
        .width = 7,
        .height = 5,
        .mips = 3,
    }) ++ @as([52]u8, @splat(0x36));
    const selected: Layout.SliceSelection = .{ .mip = 1 };
    const file = try open(&bytes, .{});
    const view = (try openSlice(&bytes, selected, .{})).?;
    const first = (try openSlice(&bytes, .{}, .{})).?;

    try std.testing.expectEqual(file.slice(.{}).?.span, first.span);
    try std.testing.expectEqual(@as(usize, 8), first.span.row_pitch);
    try std.testing.expect(first.data.ptr == bytes[128..].ptr);
    try std.testing.expectEqual(file.slice(selected).?.span, view.span);
    try std.testing.expectEqual(@as(usize, 4), view.span.row_pitch);
    try std.testing.expectEqual(@as(usize, 8), view.data.len);
    try std.testing.expect(view.data.ptr == bytes[168..].ptr);
    try std.testing.expectEqual(null, try openSlice(&bytes, .{ .mip = 3 }, .{}));
    try std.testing.expectError(
        error.InvalidDds,
        openSlice(&bytes, selected, .{ .row_alignment = 1 }),
    );
    try std.testing.expectError(
        error.LimitExceeded,
        openSlice(&bytes, selected, .{ .limits = .{ .maximum_slices = 2 } }),
    );
    try std.testing.expectError(error.InvalidDds, openSlice(bytes[0..179], .{ .mip = 3 }, .{}));
}

test "DDS one-shot and admitted borrows match the stored plane across row and chain layouts" {
    const raw_header = fixture.l8Header(.{ .width = 3, .height = 2, .mips = 2 });
    const tight = raw_header ++ [_]u8{ 0, 1, 2, 3, 4, 5, 6 };
    const padded = raw_header ++ [_]u8{ 0, 1, 2, 0, 3, 4, 5, 0, 6, 0, 0, 0 };
    var cube_header = fixture.bc1Header(.{ .width = 5, .height = 5, .mips = 2 });
    fixture.put(&cube_header, 112, 0xa200); // Cube with -Y and -Z.
    const cube = cube_header ++ @as([80]u8, @splat(0x12));
    var volume_header = fixture.bc1Header(.{ .width = 9, .height = 5, .mips = 4 });
    fixture.put(&volume_header, 24, 3);
    fixture.put(&volume_header, 112, 0x200000);
    const volume = volume_header ++ @as([168]u8, @splat(0x34));

    const cases = [_]struct {
        file: []const u8,
        selected: Layout.SliceSelection,
        offset: usize,
        pitch: usize,
        length: usize,
    }{
        .{ .file = &tight, .selected = .{ .mip = 1 }, .offset = 134, .pitch = 1, .length = 1 },
        .{ .file = &padded, .selected = .{ .mip = 1 }, .offset = 136, .pitch = 4, .length = 4 },
        .{
            .file = &cube,
            .selected = .{ .mip = 1, .face = .negative_z },
            .offset = 200,
            .pitch = 8,
            .length = 8,
        },
        .{ .file = &volume, .selected = .{ .mip = 2 }, .offset = 280, .pitch = 8, .length = 8 },
    };
    const absent: Layout.SliceSelection = .{ .mip = 4 };
    for (cases) |case| {
        // The larger bound selects general sizing for the one-shot path's short chains.
        for ([_]u32{ 4096, 4097 }) |maximum_extent| {
            const options: dds.OpenOptions = .{ .limits = .{ .maximum_extent = maximum_extent } };
            const container = try open(case.file, options);
            const admitted = container.slice(case.selected).?;
            const selected = (try openSlice(case.file, case.selected, options)).?;
            try std.testing.expectEqual(admitted.span, selected.span);
            try std.testing.expectEqual(case.offset, selected.span.offset);
            try std.testing.expectEqual(case.pitch, selected.span.row_pitch);
            try std.testing.expectEqual(case.length, selected.data.len);
            try std.testing.expect(selected.data.ptr == case.file[case.offset..].ptr);
            try std.testing.expectEqual(null, container.slice(absent));
            try std.testing.expectEqual(null, try openSlice(case.file, absent, options));

            const short = case.file[0 .. case.file.len - 1];
            try std.testing.expectError(error.InvalidDds, open(short, options));
            try std.testing.expectError(error.InvalidDds, openSlice(short, absent, options));
        }
    }
}

test "DDS first planes of block volume mips require the complete chain" {
    // Five mips hold 5×120, 2×48, 1×8, 1×8 and 1×8 bytes.
    var bytes = fixture.bc1Header(.{
        .width = 19,
        .height = 11,
        .mips = 5,
    }) ++ @as([720]u8, @splat(0x36));
    fixture.put(&bytes, 24, 5);
    fixture.put(&bytes, 112, 0x200000);

    const file = try open(&bytes, .{});
    const cases = [_]struct {
        mip: u32,
        pitch: usize,
        length: usize,
        offset: usize,
    }{
        .{ .mip = 0, .pitch = 40, .length = 120, .offset = 128 },
        .{ .mip = 1, .pitch = 24, .length = 48, .offset = 728 },
    };
    for (cases) |case| {
        const selection: Layout.SliceSelection = .{ .mip = case.mip };
        const view = (try openSlice(&bytes, selection, .{})).?;
        try std.testing.expectEqual(file.slice(selection).?.span, view.span);
        try std.testing.expectEqual(case.pitch, view.span.row_pitch);
        try std.testing.expectEqual(case.length, view.data.len);
        try std.testing.expect(view.data.ptr == bytes[case.offset..].ptr);

        try std.testing.expectError(
            error.InvalidDds,
            openSlice(bytes[0 .. bytes.len - 1], selection, .{}),
        );
        try std.testing.expectError(
            error.LimitExceeded,
            openSlice(&bytes, selection, .{ .limits = .{ .maximum_slices = 9 } }),
        );
    }

    const next: Layout.SliceSelection = .{ .mip = 1, .depth_slice = 1 };
    try std.testing.expectEqual(file.slice(next).?.span, (try openSlice(&bytes, next, .{})).?.span);
}

test "DDS planar mip borrows require the complete block chain" {
    // Five BC7 mips occupy 240, 96, 16, 16 and 16 bytes.
    const header = fixture.dx10Header(
        .{ .width = 19, .height = 11, .mips = 5 },
        .{ .format_code = 98 },
    );
    const bytes = header ++ @as([384]u8, @splat(0x62));
    const selection: Layout.SliceSelection = .{ .mip = 1 };
    const file = try open(&bytes, .{});
    const cases = [_]struct {
        mip: u32,
        pitch: usize,
        length: usize,
        offset: usize,
    }{
        .{ .mip = 1, .pitch = 48, .length = 96, .offset = 388 },
        .{ .mip = 2, .pitch = 16, .length = 16, .offset = 484 },
        .{ .mip = 4, .pitch = 16, .length = 16, .offset = 516 },
    };
    for (cases) |case| {
        const pick: Layout.SliceSelection = .{ .mip = case.mip };
        const view = (try openSlice(&bytes, pick, .{})).?;
        try std.testing.expectEqual(file.slice(pick).?.span, view.span);
        try std.testing.expectEqual(case.pitch, view.span.row_pitch);
        try std.testing.expectEqual(case.length, view.data.len);
        try std.testing.expect(view.data.ptr == bytes[case.offset..].ptr);
    }

    try std.testing.expectError(
        error.InvalidDds,
        openSlice(bytes[0 .. bytes.len - 1], selection, .{}),
    );
    try std.testing.expectError(
        error.LimitExceeded,
        openSlice(&bytes, selection, .{ .limits = .{ .maximum_slices = 4 } }),
    );
    try std.testing.expectEqual(null, try openSlice(&bytes, .{ .layer = 1, .mip = 1 }, .{}));
}

test "DDS shallow block volumes store smaller mips as a planar chain" {
    // The width exceeds the packed-volume table. The base uses three 4,112-byte planes. The four
    // smaller levels hold 1,024, 512, 256 and 128 bytes.
    var bytes = fixture.bc1Header(.{
        .width = 1025,
        .height = 5,
        .mips = 5,
    }) ++ @as([14256]u8, @splat(0x36));
    fixture.put(&bytes, 24, 3);
    fixture.put(&bytes, 112, 0x200000);

    const file = try open(&bytes, .{});
    const selection: Layout.SliceSelection = .{ .mip = 1 };
    const view = (try openSlice(&bytes, selection, .{})).?;
    try std.testing.expectEqual(file.slice(selection).?.span, view.span);
    try std.testing.expectEqual(1024, view.span.row_pitch);
    try std.testing.expectEqual(1024, view.data.len);
    try std.testing.expect(view.data.ptr == bytes[12464..].ptr);

    try std.testing.expectError(
        error.InvalidDds,
        openSlice(bytes[0 .. bytes.len - 1], selection, .{}),
    );
    try std.testing.expectError(
        error.LimitExceeded,
        openSlice(&bytes, selection, .{ .limits = .{ .maximum_slices = 6 } }),
    );
}

test "DDS four-mip volume borrows use the admitted padded rows" {
    // Four mips hold 5×84, 2×12, 1×4 and 1×4 bytes with DWORD-aligned rows.
    var bytes = fixture.l8Header(.{
        .width = 9,
        .height = 7,
        .mips = 4,
    }) ++ @as([452]u8, @splat(0x36));
    fixture.put(&bytes, 24, 5);
    fixture.put(&bytes, 112, 0x200000);

    const file = try open(&bytes, .{});
    const selection: Layout.SliceSelection = .{ .mip = 1, .depth_slice = 1 };
    const second = (try openSlice(&bytes, selection, .{})).?;
    try std.testing.expectEqual(file.slice(selection).?.span, second.span);
    try std.testing.expectEqual(4, second.span.row_pitch);
    try std.testing.expectEqual(12, second.data.len);
    try std.testing.expect(second.data.ptr == bytes[560..].ptr);

    const last = (try openSlice(&bytes, .{ .mip = 3 }, .{})).?;
    try std.testing.expectEqual(4, last.data.len);
    try std.testing.expect(last.data.ptr == bytes[576..].ptr);
    try std.testing.expectError(error.InvalidDds, openSlice(bytes[0..579], selection, .{}));
    try std.testing.expectError(
        error.LimitExceeded,
        openSlice(&bytes, selection, .{ .limits = .{ .maximum_slices = 8 } }),
    );
}

test "DDS open borrows the complete file and its first mip" {
    const bytes = fixture.bc1Header(.{ .width = 5, .height = 3 }) ++ @as([16]u8, @splat(0x36));
    const container = try open(&bytes, .{});
    const base = container.slice(.{}).?;
    try std.testing.expectEqual(.bc1, container.layout.texture.format);
    try std.testing.expectEqual(16, base.span.row_pitch);
    try std.testing.expectEqualSlices(u8, bytes[128..], base.data);
    try std.testing.expect(bytes[128..].ptr == base.data.ptr);
}

/// Borrows one plane from an open file. The default selection picks the first plane of the largest
/// stored mip. Returns null for an absent mip, layer, face or depth plane. To gather a resolution
/// across an array, keep the mip fixed and select each layer in turn. The file stores each layer's
/// smaller mips before the next layer starts.
pub fn slice(self: Container, selection: Layout.SliceSelection) ?MipView {
    const first: Layout.SliceSelection = .{};
    // Null selects the first stored chain. Explicit faces are valid only on a cube.
    const first_layer_base = (selection.mip | selection.layer | selection.depth_slice) == 0;
    const faces = self.layout.texture.face_mask;
    if (first_layer_base and (if (selection.face) |face| topology.isFirstFace(
        faces,
        face,
    ) else true)) {
        const span = @call(
            .always_inline,
            Layout.slice,
            .{ self.layout, first },
        ) orelse unreachable;
        return borrowSpan(self.data, span);
    }
    // Passing the coordinates directly avoids materializing a SliceSelection across this call.
    return self.borrowSelected(
        selection.mip,
        selection.layer,
        selection.face,
        selection.depth_slice,
    );
}

noinline fn borrowSelected(
    self: *const Container,
    mip: u32,
    layer: u32,
    face: ?dds.TextureInfo.Face,
    depth_slice: u32,
) ?MipView {
    const span = self.layout.slice(.{
        .mip = mip,
        .layer = layer,
        .face = face,
        .depth_slice = depth_slice,
    }) orelse return null;
    return borrowSpan(self.data, span);
}

/// Borrows every plane of the given volume mip. Returns null for other textures or absent mips.
pub fn volumeMip(self: Container, mip: u32) ?MipView {
    const span = self.layout.volumeMip(mip) orelse return null;
    return borrowSpan(self.data, span);
}

/// Visits each layer, then each stored face within it, then each mip from largest to smallest. A
/// volume yields one entry per mip containing every depth plane. Advancing leaves earlier views
/// usable while the file bytes remain alive and unchanged.
pub fn mips(self: Container) MipIterator {
    return .{ .internal = .{ .data = self.data, .ranges = self.layout.mips() } };
}

// Borrows an admitted range from the same complete file.
inline fn borrowSpan(data: []const u8, span: Layout.MipSpan) MipView {
    return .{ .span = span, .data = data[span.offset..][0..span.byte_count] };
}

inline fn borrowFromLayout(
    data: []const u8,
    layout: Layout,
    selection: Layout.SliceSelection,
) ?MipView {
    const container: Container = .{ .data = data, .layout = layout };
    return container.slice(selection);
}

test "DDS admits exact legacy partial cube face chains and rejects absent coordinates" {
    var bytes = fixture.bc1Header(.{
        .width = 4,
        .height = 4,
        .mips = 2,
    }) ++ @as([32]u8, @splat(0));
    // Legacy cube flag, -Y and -Z. Each face stores two eight-byte BC1 levels.
    fixture.put(&bytes, 112, 0xa200);
    for (0..4) |index|
        @memset(bytes[128 + index * 8 ..][0..8], @intCast(index + 1));
    const container = try open(&bytes, .{});
    const first = container.slice(.{}).?;
    const explicit = container.slice(.{ .face = .negative_y }).?;
    try std.testing.expectEqual(1, first.data[0]);
    try std.testing.expectEqual(first.span, explicit.span);
    try std.testing.expect(first.data.ptr == explicit.data.ptr);
    try std.testing.expectEqual(2, container.slice(.{ .mip = 1 }).?.data[0]);
    try std.testing.expectEqual(3, container.slice(.{ .face = .negative_z }).?.data[0]);
    try std.testing.expectEqual(4, container.slice(.{ .face = .negative_z, .mip = 1 }).?.data[0]);
    try std.testing.expectEqual(null, container.slice(.{ .face = .positive_x }));
    try std.testing.expectEqual(null, container.slice(.{ .layer = 1 }));
    try std.testing.expectEqual(null, container.slice(.{ .mip = 2 }));
    try std.testing.expectEqual(null, container.slice(.{ .depth_slice = 1 }));
    try std.testing.expectEqual(null, container.volumeMip(0));

    var iterator = container.mips();
    for ([_]dds.TextureInfo.Face{ .negative_y, .negative_z }) |face| {
        for (0..2) |index| {
            const entry = iterator.next().?;
            const view = container.slice(.{ .face = face, .mip = @intCast(index) }).?;
            try std.testing.expectEqual(index, entry.mip);
            try std.testing.expectEqual(0, entry.layer);
            try std.testing.expectEqual(face, entry.face.?);
            try std.testing.expectEqual(view.span, entry.view.span);
            try std.testing.expect(view.data.ptr == entry.view.data.ptr);
        }
    }
    try std.testing.expectEqual(null, iterator.next());
    try std.testing.expectEqual(null, iterator.next());
}

test "DDS DX10 arrays of cubes store all face mips per cube" {
    const header = fixture.dx10Header(
        .{ .width = 4, .height = 4, .mips = 2 },
        .{ .format_code = 99, .layers = 2 },
    );
    var bytes = header ++ @as([384]u8, @splat(0));
    fixture.put(&bytes, 136, 4);
    fixture.put(&bytes, 144, 2);
    // DX10 topology takes precedence over advisory legacy caps.
    fixture.put(&bytes, 112, 0x200000);
    const face_offset = 148 + (6 + 4) * 32;
    bytes[face_offset] = 0xab;
    bytes[face_offset + 16] = 0xcd;
    const container = try open(&bytes, .{});
    const first = container.slice(.{ .face = .positive_x }).?;
    try std.testing.expectEqual(container.slice(.{}).?.span, first.span);
    const second_cube = container.slice(.{ .layer = 1, .face = .positive_x }).?;
    try std.testing.expectEqual(148 + 6 * 32, second_cube.span.offset);
    const base = container.slice(.{ .layer = 1, .face = .positive_z }).?;
    try std.testing.expectEqualSlices(u8, bytes[face_offset..][0..16], base.data);
    try std.testing.expectEqual(face_offset, base.span.offset);
    const selected = container.slice(.{ .layer = 1, .face = .positive_z, .mip = 1 }).?;
    try std.testing.expectEqual(0xcd, selected.data[0]);
    try std.testing.expectEqual(16, selected.data.len);
    try std.testing.expectEqual(.bc7, container.layout.texture.format);
    try std.testing.expectEqual(.srgb, container.layout.texture.transfer);
    try std.testing.expectEqual(.premultiplied, container.layout.texture.alpha_mode);

    var iterator = container.mips();
    for (0..2) |layer| {
        for (std.enums.values(dds.TextureInfo.Face)) |face| {
            for (0..2) |level| {
                const view = container.slice(.{
                    .layer = @intCast(layer),
                    .face = face,
                    .mip = @intCast(level),
                }).?;
                const entry = iterator.next().?;
                try std.testing.expectEqual(layer, entry.layer);
                try std.testing.expectEqual(face, entry.face.?);
                try std.testing.expectEqual(level, entry.mip);
                try std.testing.expectEqual(view.span, entry.view.span);
                try std.testing.expectEqual(view.data.ptr, entry.view.data.ptr);
            }
        }
    }
    try std.testing.expectEqual(null, iterator.next());

    try std.testing.expectError(
        error.LimitExceeded,
        open(&bytes, .{ .limits = .{ .maximum_slices = 23 } }),
    );
    try std.testing.expectError(
        error.LimitExceeded,
        open(&bytes, .{ .limits = .{ .maximum_encoded_bytes = bytes.len - 1 } }),
    );
    try std.testing.expectError(
        error.LimitExceeded,
        open(&bytes, .{ .limits = .{ .maximum_mip_count = 1 } }),
    );
    try std.testing.expectError(
        error.LimitExceeded,
        open(&bytes, .{ .limits = .{ .maximum_extent = 3 } }),
    );
}

test "DDS 1D arrays normalize unused height and keep each layer's mip chain" {
    var bytes = fixture.dx10Header(
        .{ .width = 3, .height = 23, .mips = 2 },
        .{ .format_code = 61, .dimension = 2, .layers = 2 },
    ) ++ [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    // DDSD_HEIGHT is absent, so the legacy height word is unused by this 1D texture.
    fixture.put(&bytes, 8, 0x1005);
    const container = try open(&bytes, .{});
    try std.testing.expectEqual(null, container.slice(.{ .face = .positive_x }));
    try std.testing.expectEqual(.one, container.layout.texture.dimension);
    try std.testing.expectEqual(1, container.layout.texture.height);
    try std.testing.expectEqualSlices(u8, &.{ 5, 6, 7 }, container.slice(.{ .layer = 1 }).?.data);
    try std.testing.expectEqualSlices(u8, &.{8}, container.slice(.{ .layer = 1, .mip = 1 }).?.data);
    fixture.put(&bytes, 8, 0x1007);
    try std.testing.expectError(error.InvalidDds, open(&bytes, .{}));
    try std.testing.expectError(error.InvalidDds, openSlice(&bytes, .{}, .{}));
}

test "DDS DX10 volume topology supplies depth when the legacy flag is absent" {
    var header = fixture.dx10Header(
        .{ .width = 1, .height = 2 },
        .{ .format_code = 61, .dimension = 4 },
    );
    fixture.put(&header, 24, 2);
    const omitted_flag = header ++ [_]u8{ 10, 20, 30, 40 };
    var declared_depth = omitted_flag;
    fixture.put(&declared_depth, 8, 0x801007);
    for ([_][]const u8{ &omitted_flag, &declared_depth }) |bytes| {
        const admitted = try open(bytes, .{});
        try std.testing.expectEqual(.three, admitted.layout.texture.dimension);
        try std.testing.expectEqual(2, admitted.layout.texture.depth);
        const second = (try openSlice(bytes, .{ .depth_slice = 1 }, .{})).?;
        try std.testing.expectEqualSlices(u8, &.{ 30, 40 }, second.data);
    }
}

test "DDS volume mips halve odd depth and span exactly their consecutive planes" {
    var bytes = fixture.dx10Header(
        .{ .width = 3, .height = 2, .mips = 2 },
        .{ .format_code = 61, .dimension = 4 },
    ) ++ @as([19]u8, @splat(0));
    fixture.put(&bytes, 24, 3);
    bytes[148 + 12] = 0xcd;
    bytes[148 + 18] = 0x93;
    const container = try open(&bytes, .{});
    const base = container.volumeMip(0).?;
    try std.testing.expectEqual(3, base.span.depth);
    try std.testing.expectEqual(18, base.data.len);
    try std.testing.expectEqual(0xcd, container.slice(.{ .depth_slice = 2 }).?.data[0]);
    try std.testing.expectEqual(160, base.span.depthSlice(2).?.offset);
    try std.testing.expectEqualSlices(u8, &.{0x93}, container.volumeMip(1).?.data);
    try std.testing.expectEqual(null, container.slice(.{ .mip = 1, .depth_slice = 1 }));
    var iterator = container.layout.mips();
    try std.testing.expectEqual(base.span, iterator.next().?.span);
    try std.testing.expectEqual(container.volumeMip(1).?.span, iterator.next().?.span);
    try std.testing.expectEqual(null, iterator.next());
    const retained = container.layout;
    @memset(&bytes, 0);
    try std.testing.expectEqual(166, retained.volumeMip(1).?.offset);
}

test "DDS rejects conflicting legacy pixel storage flags" {
    var masked = fixture.legacyHeader(
        .{ .width = 1, .height = 1 },
        .{ .flags = 0x41 },
    ) ++ [_]u8{ 1, 2, 3, 4 };
    fixture.put(&masked, 88, 32);
    fixture.put(&masked, 92, 0xff);
    fixture.put(&masked, 96, 0xff00);
    fixture.put(&masked, 100, 0xff0000);
    fixture.put(&masked, 104, 0xff000000);
    const block = @as([8]u8, @splat(0));
    var legacy = fixture.legacyHeader(
        .{ .width = 4, .height = 4 },
        .{ .flags = 5, .four_cc = 0x31545844 },
    ) ++ block;
    var dx10 = fixture.dx10Header(.{ .width = 4, .height = 4 }, .{ .format_code = 71 }) ++ block;
    fixture.put(&dx10, 80, 5);

    // ALPHAPIXELS can accompany RGB masks or a FourCC, including DX10.
    try std.testing.expectEqual(.rgba8, (try open(&masked, .{})).layout.texture.format);
    _ = (try openSlice(&legacy, .{}, .{})).?;
    _ = (try openSlice(&dx10, .{}, .{})).?;
    for ([_]u32{
        0x8,    0x10,   0x20,    0x100,   0x200, 0x400, 0x800, 0x1000,
        0x2000, 0x4000, 0x40000, 0x80000,
    }) |conflict| {
        fixture.put(&masked, 80, 0x41 | conflict);
        fixture.put(&legacy, 80, 5 | conflict);
        fixture.put(&dx10, 80, 5 | conflict);
        for ([_][]const u8{ &masked, &legacy, &dx10 }) |wire| {
            try std.testing.expectError(error.UnsupportedFormat, open(wire, .{}));
            try std.testing.expectError(error.UnsupportedFormat, openSlice(wire, .{}, .{}));
        }
    }
}

test "DDS opens padded DX10 raw rows with an explicit alignment" {
    const header = fixture.dx10Header(.{ .width = 1, .height = 2 }, .{ .format_code = 61 });
    const bytes = header ++ [_]u8{ 0x11, 0, 0, 0, 0x55, 0, 0, 0 };
    const options: dds.OpenOptions = .{ .row_alignment = 4 };
    try std.testing.expectError(error.InvalidDds, open(&bytes, .{}));
    const file = try open(&bytes, options);
    const base = (try openSlice(&bytes, .{}, options)).?;
    try std.testing.expectEqual(file.slice(.{}).?.span, base.span);
    try std.testing.expectEqual(4, base.span.row_pitch);
    try std.testing.expectEqualSlices(u8, bytes[148..], base.data);
}

test "DDS ignores unused DX10 depth and treats zero mips as one" {
    var header = fixture.dx10Header(
        .{ .width = 1, .height = 1, .mips = 0 },
        .{ .format_code = 61 },
    );
    fixture.put(&header, 24, 22);
    fixture.put(&header, 112, 0x200000);
    const bytes = header ++ [_]u8{0x65};
    const file = try open(&bytes, .{});
    try std.testing.expectEqual(1, file.layout.texture.depth);
    try std.testing.expectEqual(1, file.layout.texture.mip_count);
    try std.testing.expectEqual(.two, file.layout.texture.dimension);
    try std.testing.expectEqualSlices(u8, &.{0x65}, (try openSlice(&bytes, .{}, .{})).?.data);
}

test "DDS rejects short or trailing data and invalid DX10 alpha, array and resource flags" {
    var bytes = fixture.dx10Header(
        .{ .width = 4, .height = 4, .mips = 2 },
        .{ .format_code = 71 },
    ) ++ @as([17]u8, @splat(0));
    const exact = bytes.len - 1;
    for (0..exact) |size|
        try std.testing.expectError(error.InvalidDds, open(bytes[0..size], .{}));
    _ = try open(bytes[0..exact], .{});
    try std.testing.expectError(error.InvalidDds, open(&bytes, .{}));
    for ([_]u32{ 5, 8, 0x80000001 }) |alpha| {
        fixture.put(&bytes, 144, alpha);
        try std.testing.expectError(error.UnsupportedFormat, open(bytes[0..exact], .{}));
        try std.testing.expectError(error.UnsupportedFormat, openSlice(bytes[0..exact], .{}, .{}));
    }
    fixture.put(&bytes, 144, 0);
    fixture.put(&bytes, 136, 0x08);
    try std.testing.expectError(error.UnsupportedFormat, open(bytes[0..exact], .{}));
    try std.testing.expectError(error.UnsupportedFormat, openSlice(bytes[0..exact], .{}, .{}));
    fixture.put(&bytes, 136, 0);
    fixture.put(&bytes, 140, 0);
    try std.testing.expectError(error.InvalidDds, open(bytes[0..exact], .{}));
}
