//! Locates the compressed parts of an ETC1S texture stored with BasisLZ. Call Container.basisLz to
//! get this view. Use image to find one image's color and optional alpha bytes. Use codebooks to
//! find the tables shared by all images in the texture.
//!
//! The image bytes refer to entries in those tables. A BasisLZ decoder must resolve the references
//! before you can use the texture blocks. Passing the compressed slices directly to etc.decodeBlock
//! would interpret them as raw ETC1 blocks.
//!
//! Queries allocate nothing. Keep the original file alive and unchanged while using the view or any
//! of its slices. The Container object itself can go out of scope. Leave view fields unchanged.
const std = @import("std");
const ktx2 = @import("../ktx2.zig");
const layout = @import("layout.zig");
const fixtures = @import("fixtures.zig");
const BasisLz = @This();
const testing = std.testing;

/// Copied dimensions and counts used to locate an image.
header: ktx2.Header,
/// Complete file bytes, including the level index and the image data it locates.
container_data: []const u8,
/// The global section alone. It contains the image directory and shared compressed tables.
data: []const u8,

/// Compressed slices for one image. Both slices borrow bytes from the selected mip level. An
/// animation decoder may also need the previous frame.
pub const Image = struct {
    /// Encoded color data for this image.
    color: []const u8,
    /// Compressed alpha slice, empty when the descriptor declares no alpha.
    alpha: []const u8 = &.{},
    /// A value of 2 signals a reference to the previous animation layer. Zero means no such
    /// reference is declared. Only a decoder can verify the actual dependency.
    flags: u32 = 0,
};

/// Tables shared by every image in the texture. Counts refer to entries after decoding. The slices
/// borrow the compressed bytes in the global section.
pub const Codebooks = struct {
    /// Number of endpoint entries the decoder should reconstruct.
    endpoint_count: u16,
    /// Number of selector entries the decoder should reconstruct.
    selector_count: u16,
    /// Compressed table of color and intensity information.
    endpoints: []const u8,
    /// Compressed table of patterns that select values for individual texels.
    selectors: []const u8,
    /// Compressed Huffman-table bytes used by image slices.
    tables: []const u8,
};

/// Returns one image at the given zero-based coordinates, or null if any index is out of range. Mip
/// zero is the largest level. Use zero for a missing axis. For a volume, each smaller mip halves
/// the depth count, rounding down to a minimum of one.
pub fn image(self: BasisLz, mip: u32, layer: u32, face: u32, depth: u32) ?Image {
    const header = self.header;
    if (mip >= header.levelCount()) return null;
    const depth_count = layout.levelDepth(header, mip);
    if (layer >= @max(
        1,
        header.layers,
    ) or face >= header.faces or depth >= depth_count) return null;
    const first_index = layout.firstBasisLzImageIndex(header, mip);
    const level_image_index = (@as(usize, layer) * header.faces + face) * depth_count + depth;
    const index = first_index + level_image_index;
    // A 20-byte global header precedes the 20-byte image records. Their slice offsets address
    // encoded bytes within the selected mip; the level index supplies its absolute file range.
    const record = self.data[20 + index * 20 ..][0..20];
    const level_record = self.container_data[80 + @as(usize, mip) * 24 ..][0..24];
    const level_offset: usize = @intCast(read(u64, level_record, 0));
    const level_size: usize = @intCast(read(u64, level_record, 8));
    const level = self.container_data[level_offset..][0..level_size];
    const color_offset = read(u32, record, 4);
    const color_size = read(u32, record, 8);
    const alpha_offset = read(u32, record, 12);
    const alpha_size = read(u32, record, 16);
    return .{
        .color = level[color_offset..][0..color_size],
        .alpha = level[alpha_offset..][0..alpha_size],
        .flags = read(u32, record, 0),
    };
}

test image {
    const texture = try ktx2.Container.open(&fixtures.etc1s, .{});
    const slices = texture.basisLz().?.image(0, 0, 0, 0).?;
    try testing.expectEqualSlices(u8, texture.level(0).?.data, slices.color);
    try testing.expectEqual(0, slices.alpha.len);
    try testing.expectEqual(0, slices.flags);
    try testing.expectEqual(null, texture.basisLz().?.image(1, 0, 0, 0));
}

/// Locates the shared compressed tables without decoding them. Reuse the same result for all mip
/// levels, layers, faces and depth slices.
pub fn codebooks(self: BasisLz) Codebooks {
    // Shared tables follow the fixed header and every mip's layer/face/depth records.
    var count: usize = 0;
    for (0..self.header.levelCount()) |mip| {
        count += @intCast(layout.basisLzImageCount(self.header, @intCast(mip)) catch unreachable);
    }
    const position = 20 + count * 20;
    const endpoint_end = position + read(u32, self.data, 4);
    const selector_end = endpoint_end + read(u32, self.data, 8);
    const table_end = selector_end + read(u32, self.data, 12);
    return .{
        .endpoint_count = read(u16, self.data, 0),
        .selector_count = read(u16, self.data, 2),
        .endpoints = self.data[position..endpoint_end],
        .selectors = self.data[endpoint_end..selector_end],
        .tables = self.data[selector_end..table_end],
    };
}

test codebooks {
    const texture = try ktx2.Container.open(&fixtures.etc1s, .{});
    const tables = texture.basisLz().?.codebooks();
    try testing.expect(tables.endpoint_count > 0);
    try testing.expect(tables.selector_count > 0);
    try testing.expect(tables.endpoints.len > 0);
    try testing.expect(tables.selectors.len > 0);
    try testing.expect(tables.tables.len > 0);
    // These bytes are still compressed; inspecting their ranges does not prepare a codec.
    const ordinary = try ktx2.Container.open(&fixtures.r8_mips, .{});
    try testing.expectEqual(null, ordinary.basisLz());
}

fn read(comptime T: type, data: []const u8, offset: usize) T {
    return std.mem.readInt(T, data[offset..][0..@divExact(@bitSizeOf(T), 8)], .little);
}
