# Find the right texture bytes

Suppose you want a small preview from a texture file. You need to know
which bytes belong to that image and what those bytes mean. These are
separate questions. A container can give you several images at once,
and the bytes for one image can still be compressed.

- [Move a texture array from DDS to KTX2](#move-a-texture-array-from-dds-to-ktx2)
  to see why the same pixels can appear in a different order.
- [Decode a KTX2 level into pixels](#decode-a-ktx2-level-into-pixels)
  to see why a 16-byte level needs 30 bytes of output.

Run either test independently with the [package setup](../README.md#use-it-in-a-project).
Each builds its own input in memory.

## Move a texture array from DDS to KTX2

An array holds several images called **layers**. Each can have several
resolutions called **mip levels**. Level zero is the largest. Imagine
two images with a two-pixel original and a one-pixel preview each.

| Layer | Original | Preview |
| --- | --- | --- |
| 0 | 10, 30 | 20 |
| 1 | 50, 90 | 70 |

Each number is a single red byte. The
[DDS file](dds-inspection.md#walk-the-file-in-order) stores layer 0 and
its preview before layer 1 and its preview. Its six bytes are
`10, 30, 20, 50, 90, 70`. Taking the first four as the two originals
would put the preview value 20 into the second image.

Ask `dds.Container.slice` for one layer and resolution at a time. Group
the two originals together and the two previews together. The
[KTX2 writer](ktx2-writing.md#package-two-layers-at-two-resolutions)
takes the originals first, then the previews. It handles their physical
order and alignment in the file.

```zig
const std = @import("std");
const wingman = @import("wingman");
const dds = wingman.dds;
const ktx2 = wingman.ktx2;

test "regroup two DDS layers into two KTX2 levels" {
    const source: dds.TextureInput = .{
        .texture = .{ .width = 2, .height = 1, .array_count = 2, .mip_count = 2, .format = .r8 },
        .source = .{ .payload = &.{ 10, 30, 20, 50, 90, 70 } },
    };
    var original: [160]u8 = undefined;
    const file = try source.encodeInto(&original, .{});
    const texture = try dds.Container.open(file, .{});

    var base: [4]u8 = undefined;
    var preview: [2]u8 = undefined;
    for (0..2) |i| {
        const layer: u32 = @intCast(i);
        const large = texture.slice(.{ .layer = layer }) orelse return error.MissingBase;
        const small = texture.slice(.{ .layer = layer, .mip = 1 }) orelse return error.MissingMip;
        @memcpy(base[i * 2 ..][0..2], large.data);
        preview[i] = small.data[0];
    }
    @memset(&original, 0);

    const format: wingman.KhronosDataFormatDescriptor.BasicInput = .{
        .color_model = 1,
        .color_primaries = 1,
        .transfer_function = 1,
        .bytes_plane = .{ 1, 0, 0, 0, 0, 0, 0, 0 },
        .samples = &.{
            .{ .bit_offset = 0, .bit_length = 8, .channel_type = 0, .lower = 0, .upper = 255 },
        },
    };
    var descriptor: [44]u8 = undefined;
    const input: ktx2.TextureInput = .{
        .header = .{ .vk_format = 9, .width = 2, .height = 1, .layers = 2, .levels = 2 },
        .descriptor = try format.encodeInto(&descriptor),
        .levels = &.{
            .{ .data = &base, .uncompressed_size = base.len },
            .{ .data = &preview, .uncompressed_size = preview.len },
        },
    };
    var output: [256]u8 = undefined;
    const encoded = try input.encodeInto(&output, .{});
    const result = try ktx2.Container.open(encoded, .{});
    const full = result.level(0) orelse return error.MissingBase;
    const reduced = result.level(1) orelse return error.MissingMip;
    try std.testing.expectEqualSlices(u8, &.{ 10, 30, 50, 90 }, full.data);
    try std.testing.expectEqualSlices(u8, &.{ 20, 70 }, reduced.data);
}
```

The DDS views borrow `original`. After copying the six bytes into `base`
and `preview`, the test overwrites `original` to show that the copies
are independent. Keep both copies and `descriptor` until `encodeInto`
returns. The two levels obtained from `result` then borrow `output`.

This example chooses [R8_UNORM](khronos-data-format-descriptor.md#use-the-descriptor-in-ktx2)
with a linear transfer function. It preserves the sample bytes and assumes
the source already uses that interpretation. The example fixes the shape
and format when creating the DDS. For an existing file, check those
[declarations](dds-formats.md) before copying. For padded rows, advance by
the [row pitch](dds-layout.md#resolve-row-padding) and copy only the active
bytes of each row.

## Decode a KTX2 level into pixels

Now consider one image, five pixels across and three high. Its format is
unsigned EAC R11. Each pixel, also called a **texel**, has one value from
0 through 2047. A compressed eight-byte block describes a 4×4 square.

| Storage | Calculation | Size |
| --- | --- | ---: |
| KTX2 level | Two blocks across and one down | 16 bytes |
| Reusable tile | Sixteen `u16` values | 32 bytes |
| Finished image | Five columns × three rows × two bytes | 30 bytes |

The first block covers columns 0 through 3. The second starts at column 4,
so keep only its first column. Keep the first three rows of each tile.
The decoder writes all sixteen values each time, even for the right edge.

The [format descriptor](khronos-data-format-descriptor.md#read-the-format)
says how the data is stored. The example uses Vulkan format 153
(`VK_FORMAT_EAC_R11_UNORM_BLOCK`). Khronos groups this format under
color model 161 (ETC2). The red channel's 64 bits describe the entire
block. The descriptor's `upper` field describes the normalized encoding.
The [R11 decoder](etc.md#keep-all-eleven-bits) returns eleven-bit values.

```zig
const std = @import("std");
const wingman = @import("wingman");
const ktx2 = wingman.ktx2;

test "recover two unsigned R11 blocks from a five by three KTX2 level" {
    const format: wingman.KhronosDataFormatDescriptor.BasicInput = .{
        .color_model = 161,
        .color_primaries = 1,
        .transfer_function = 1,
        .block_extent = .{ 4, 4, 1, 1 },
        .bytes_plane = .{ 8, 0, 0, 0, 0, 0, 0, 0 },
        .samples = &.{
            .{
                .bit_offset = 0,
                .bit_length = 64,
                .channel_type = 0,
                .lower = 0,
                .upper = 0xffffffff,
            },
        },
    };
    const blocks = [_]u8{
        103, 0x2d, 0x6d, 0xb6, 0xdb, 0x6d, 0xb6, 0xdb,
        0,   0,    0,    0,    0,    0,    0,    0,
    };
    var descriptor: [44]u8 = undefined;
    const input: ktx2.TextureInput = .{
        .header = .{ .vk_format = 153, .width = 5, .height = 3 },
        .descriptor = try format.encodeInto(&descriptor),
        .levels = &.{.{ .data = &blocks, .uncompressed_size = blocks.len }},
    };
    var output: [192]u8 = undefined;
    const encoded = try input.encodeInto(&output, .{});
    const result = try ktx2.Container.open(encoded, .{});
    try std.testing.expectEqual(153, result.header.vk_format);
    try std.testing.expect(result.header.supercompression == .none);
    const level = result.level(0) orelse return error.MissingLevel;
    try std.testing.expectEqual(16, level.data.len);

    var image: [3][5]u16 = undefined;
    var tile: [16]u16 = undefined;
    for (0..2) |column| {
        try wingman.etc.decodeR11Block(level.data[column * 8 ..][0..8], &tile);
        const x = column * 4;
        const width = @min(4, 5 - x);
        for (&image, 0..) |*row, y| {
            @memcpy(row[x..][0..width], tile[y * 4 ..][0..width]);
        }
    }
    for (image) |row| {
        try std.testing.expectEqualSlices(u16, &.{ 668, 668, 668, 668, 1 }, &row);
    }
}
```

Here `.none` means no additional compression around the level. The
16 bytes still contain two EAC blocks. For a file you receive, check
the format, dimensions, layer and face counts, and
[compression scheme](ktx2-inspection.md#read-a-complete-level) before
using these offsets. The test creates exactly one image in the level.

A [BasisLZ image](ktx2-basislz.md) needs its shared tables and a separate
decoder. A DDS [BC block](dds-inspection.md#count-stored-rows) uses a
different encoding. Matching block sizes alone cannot tell you which
decoder to call.

Both examples use the [KTX2 file layout](https://registry.khronos.org/KTX/specs/2.0/ktxspec.v2.html).
For other formats, the Khronos [Vulkan format mappings](https://github.com/KhronosGroup/KTX-Software/blob/main/external/dfdutils/vk2dfd.inl)
show how the format identifier relates to the descriptor.
