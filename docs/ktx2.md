# KTX2 texture containers

A texture can hold a detailed image for close views and smaller
versions for distant views. Each resolution is a **mip level**.
KTX2 stores these levels together with a description of the pixel
format and optional information such as the image orientation.

Use `wingman.ktx2` to read a complete file or package levels you
already have. The caller handles compression, pixel conversion
and uploading the texture to a graphics device.

For BC1–BC7, see [how to decode a compressed mip](bc.md#decode-a-mip-from-dds-or-ktx2).

## Inspect a container

The example builds a tiny file so you can run it with the
[package setup](../README.md#use-it-in-a-project). If you already
have a file in memory, start at `ktx2.Container.open`.

This texture stores one red byte per texture pixel, or **texel**.
The largest level has two texels, 23 and 42. A smaller level has
just one, 17. The writer takes both levels from the caller.

```zig
const std = @import("std");
const wingman = @import("wingman");
const ktx2 = wingman.ktx2;

test "find two resolutions of a red texture" {
    const format: wingman.KhronosDataFormatDescriptor.BasicInput = .{
        .color_model = 1,
        .bytes_plane = .{ 1, 0, 0, 0, 0, 0, 0, 0 },
        .samples = &.{
            .{ .bit_offset = 0, .bit_length = 8, .channel_type = 0, .lower = 0, .upper = 255 },
        },
    };
    var descriptor: [44]u8 = undefined;
    const texture: ktx2.TextureInput = .{
        .header = .{ .vk_format = 9, .width = 2, .height = 1, .levels = 2 },
        .descriptor = try format.encodeInto(&descriptor),
        .levels = &.{
            .{ .data = &.{ 23, 42 }, .uncompressed_size = 2 },
            .{ .data = &.{17}, .uncompressed_size = 1 },
        },
    };
    var storage: [256]u8 = undefined;
    const file = try texture.encodeInto(&storage, .{});

    const container = try ktx2.Container.open(file, .{});
    try std.testing.expectEqual(2, container.header.levelCount());
    const largest = container.level(0) orelse return error.MissingBase;
    const smallest = container.level(1) orelse return error.MissingPreview;
    try std.testing.expectEqualSlices(u8, &.{ 23, 42 }, largest.data);
    try std.testing.expectEqualSlices(u8, &.{17}, smallest.data);
    try std.testing.expect(container.level(2) == null);
    try std.testing.expectEqualSlices(u8, &.{ 17, 0, 0, 0, 23, 42 }, file[file.len - 6 ..]);

    const options: ktx2.Options = .{ .limits = .{ .maximum_uncompressed_bytes = 2 } };
    try std.testing.expectError(error.LimitExceeded, ktx2.Container.open(file, options));
}
```

**Level zero is the largest**, even though its bytes come last.
The file stores the small preview first, then three zero bytes to
align the next level on a four-byte boundary, then 23 and 42.
`level` leaves out the padding. The two levels together account for
three bytes, so the final check rejects a two-byte allowance.

`Container.open` needs the exact file slice returned by the writer.
Passing all of `storage` includes unused capacity after the last
level. Keep the file bytes unchanged while using any borrowed view.

From a checkout, run `zig build ktx2-example` for a
[one-level example](../examples/ktx2.zig).

## Choose a workflow

| What you need | Where to start |
| --- | --- |
| Dimensions, array layers, faces or mip counts | [Read the header](ktx2-inspection.md#read-the-header) |
| Bytes for a level, including a zlib example | [Read a complete level](ktx2-inspection.md#read-a-complete-level) |
| File validation and size limits | [Check a file before using it](ktx2-inspection.md#check-a-file-before-using-it) |
| Channel layout and sample declarations | [Inspect or construct a format descriptor](#inspect-or-construct-a-format-descriptor) |
| Key/value records | [Read metadata](#read-metadata) |
| ETC1S image slices and shared tables | [Inspect BasisLZ images and codebooks](#inspect-basislz-images-and-codebooks) |
| A new file from existing texture data | [Write supplied levels](#write-supplied-levels) |
| A DDS array or a level of EAC blocks | [Regroup layers or decode tiles](texture-layout.md) |

## Read metadata

Use `container.metadata.iterator()` to visit the key/value pairs
in an open file. The [metadata guide](ktx2-metadata.md) shows how
to find a value, read a separate metadata section and distinguish
a value's zero bytes from padding.

## Inspect BasisLZ images and codebooks

For an ETC1S texture stored with BasisLZ, `container.basisLz()`
locates the compressed pieces of each image and the shared tables
they refer to. It returns `null` for other storage schemes.
[Inspect a BasisLZ texture](ktx2-basislz.md) to find color and
alpha data and check whether a frame refers to an earlier one.

## Write supplied levels

Use `ktx2.TextureInput` to package levels you already have. Supply
them largest first. The [writing guide](ktx2-writing.md) shows how
to size a file, write it into a reusable buffer or allocate an
independent copy.

## Inspect or construct a format descriptor

Once you open a container, `container.descriptor` is already a
[`KhronosDataFormatDescriptor`](khronos-data-format-descriptor.md).
Use `container.descriptor.sample(0)` to copy the first channel declaration.
The actual texture bytes live in the levels.

When writing `TextureInput`, supply the complete descriptor bytes.
[Build a basic descriptor](khronos-data-format-descriptor.md#describe-one-red-byte)
for a new texture. To keep extra vendor records from an existing
container, pass `container.descriptor.data` while the original file
is still available.

If a descriptor fails to open, KTX2 reports `InvalidKtx2` for
`InvalidDescriptor` and `UnsupportedFormat` for `UnsupportedDescriptor`.

## Interpretation and limits

[Container checks and limits](ktx2-inspection.md#check-a-file-before-using-it)
cover file structure and declared sizes. Your application chooses
how to interpret color, orient the image and map channels to the
output. It also decides how to sample and upload the texture.

For PVRTC1 textures, Wingman accounts for a minimum grid of two
blocks across and two down, even at the smallest resolutions.
PVRTC2 uses the ordinary block grid. These size checks leave pixel
decoding and other format-specific checks to the codec.

See the [KTX2 source](../src/ktx2.zig), [KTX 2 specification](https://github.khronos.org/KTX-Specification/ktxspec.v2.html)
and [Khronos PVRTC data format](https://github.com/KhronosGroup/DataFormat/blob/main/pvrtc.txt).
