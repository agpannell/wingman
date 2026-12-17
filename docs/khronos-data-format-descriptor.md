# Khronos data format descriptors

A texture pixel is called a **texel**. Suppose you have two bytes,
23 and 42. Are they two red values, or two parts of one larger value?
A **data format descriptor** tells a reader how to interpret the bits.
The texture data supplies the values.

Use `wingman.KhronosDataFormatDescriptor` on its own or through
[`ktx2.Container.descriptor`](ktx2.md#inspect-or-construct-a-format-descriptor).
If you already have an open container, you can go straight to
[reading the fields](#read-the-format).

## Describe one red byte

In the R8 format below, each texel has a single red channel that
occupies eight bits. This example describes the format once. The
same description works for a texture with two texels or two million.

Run the tests with the [package setup](../README.md#use-it-in-a-project).

```zig
const std = @import("std");
const Descriptor = @import("wingman").KhronosDataFormatDescriptor;

test "describe one red byte per texel" {
    const red: Descriptor.Sample = .{
        .bit_offset = 0,
        .bit_length = 8,
        .channel_type = 0,
        .lower = 0,
        .upper = 255,
    };
    const input: Descriptor.BasicInput = .{
        .color_model = 1,
        .bytes_plane = .{ 1, 0, 0, 0, 0, 0, 0, 0 },
        .samples = &.{red},
    };
    const size = try input.encodedSize();
    try std.testing.expectEqual(44, size);
    var output: [48]u8 = @splat(0xaa);
    try std.testing.expectError(error.DestinationTooSmall, input.encodeInto(output[0..43]));
    for (output) |byte| try std.testing.expectEqual(0xaa, byte);

    const bytes = try input.encodeInto(&output);
    try std.testing.expectEqual(size, bytes.len);
    try std.testing.expectEqual(0xaa, output[size]);
    const descriptor = try Descriptor.open(bytes);
    try std.testing.expectEqual(1, descriptor.sample_count);
    const sample = descriptor.sample(0) orelse return error.MissingRed;
    try std.testing.expectEqual(red, sample);
    try std.testing.expect(descriptor.sample(1) == null);
}
```

`BasicInput.encodedSize` counts four bytes for the total size,
24 for the basic block header and 16 for each sample declaration.
One sample needs **44 bytes**. Pass just the slice returned by
`encodeInto` to `open`. Passing the whole 48-byte buffer would include
four extra bytes and fail the size check.

`BasicInput` borrows `samples` during sizing and writing. The result
borrows only your output buffer. The written prefix must be separate
from the `BasicInput` itself and its sample array. An error leaves
all output unchanged. Success leaves spare capacity untouched.

## Read the format

Two kinds of block appear in a descriptor.

- A **texel block** is the region of the texture stored together.
  R8 stores one texel at a time. A compressed format might store
  a four-by-four tile as a unit.
- A **descriptor block** is a record about the format. The first
  record is a Khronos basic block, version 2. It describes the
  repeating texel block. Additional records can carry vendor data.

`Descriptor.open` borrows one complete descriptor without allocating.
Keep its bytes and the returned fields unchanged while using the
view. Copying the view shares the same bytes.

The following fields describe the first block. Use the same names
on `BasicInput` to write them.

| Field | How to read it |
| --- | --- |
| `color_model` | Selects the meaning of channel numbers. Model 1 is RGBSDA, where channel 0 is red. |
| `color_primaries` | Identifies the reference colors. The default zero leaves them unspecified. |
| `transfer_function` | Identifies how encoded values relate to light. The default zero leaves the relationship unspecified. |
| `flags` | Raw bits that can indicate whether color was multiplied by alpha. Defaults to zero. |
| `block_extent` | Number of texels along each of four axes. The default `.{ 1, 1, 1, 1 }` describes one texel. A four-by-four tile uses `.{ 4, 4, 1, 1 }`. |
| `bytes_plane` | Bytes per texel block in each of eight storage planes. In R8 the first plane contributes one byte and the rest are unused. Zero can also indicate unknown or variable size. |

A **plane** is a separately stored part of the texture. To locate
bits within a block, count the planes in sequence even when their
bytes live in separate parts of memory.

For a [worked EAC example](texture-layout.md#decode-a-ktx2-level-into-pixels),
compare the descriptor's eight bytes per 4×4 block with the 32 bytes
needed for sixteen decoded values.

### Read a sample declaration

`sample_count` counts the declarations in the basic block. Call
`sample(index)` with a zero-based index. An out-of-range index
returns `null`. A returned `Descriptor.Sample` is a copy you can
keep after releasing the file.

| Field | Meaning in one texel block |
| --- | --- |
| `bit_offset` | First bit of the sample, counting from zero across the planes. |
| `bit_length` | Number of bits occupied. The R8 sample starts at bit 0 and occupies bits 0 through 7. |
| `channel_type` | Low four bits select the channel within the color model. High four bits qualify how to interpret the sample. |
| `position` | Four raw bytes describing fractional position within the block. Defaults to four zeros. |
| `lower`, `upper` | Raw 32-bit endpoints. In this unsigned example they are 0 and 255. Other formats can give the bits a signed or floating-point meaning. |

Wingman reads little-endian fields into native Zig integers and
adds one to the stored lengths for `block_extent` and `bit_length`.
Supply actual counts when writing. The reader leaves color conversion
and the interpretation of numeric codes to you.

## Use the descriptor in KTX2

This example puts the descriptor and the two red values into a
single [KTX2 container](ktx2.md). Vulkan format 9 is R8_UNORM.
The unsigned byte range 0 through 255 represents intensities from
0 through 1. The level still contains the original bytes.

```zig
const std = @import("std");
const wingman = @import("wingman");
const Descriptor = wingman.KhronosDataFormatDescriptor;
const ktx2 = wingman.ktx2;

test "find the description and the texels in a KTX2 file" {
    const input: Descriptor.BasicInput = .{
        .color_model = 1,
        .bytes_plane = .{ 1, 0, 0, 0, 0, 0, 0, 0 },
        .samples = &.{
            .{ .bit_offset = 0, .bit_length = 8, .channel_type = 0, .lower = 0, .upper = 255 },
        },
    };
    var description: [44]u8 = undefined;
    const pixels = [_]u8{ 23, 42 };
    const texture: ktx2.TextureInput = .{
        .header = .{ .vk_format = 9, .width = 2, .height = 1 },
        .descriptor = try input.encodeInto(&description),
        .levels = &.{.{ .data = &pixels, .uncompressed_size = pixels.len }},
    };
    var storage: [256]u8 = undefined;
    const file = try texture.encodeInto(&storage, .{});
    const container = try ktx2.Container.open(file, .{});
    try std.testing.expectEqual(1, container.descriptor.bytes_plane[0]);
    try std.testing.expectEqualSlices(u8, &description, container.descriptor.data);
    const level = container.level(0) orelse return error.MissingLevel;
    try std.testing.expectEqualSlices(u8, &pixels, level.data);
}
```

The KTX2 header supplies the texture dimensions. Two one-byte
texel blocks explain why this level takes two bytes. Wingman checks
the declared level size when the block size is known. You still
need to choose a descriptor that agrees with the Vulkan format.

## Keep extra descriptor blocks

`descriptor.data` includes the total size and every descriptor block.
`blocks()` returns a fresh `Descriptor.Block.Iterator` that starts
after the size field. Its first `next()` returns the basic block.
Later calls return additional blocks in file order, then `null`.
Let `next` manage the iterator's `remaining` slice.

This example appends an eight-byte vendor record to a 44-byte
descriptor. It updates the four-byte size field before opening the
result. The extra record adds no samples to the basic block.

```zig
const std = @import("std");
const Descriptor = @import("wingman").KhronosDataFormatDescriptor;

test "retain a vendor record when copying a descriptor" {
    const input: Descriptor.BasicInput = .{
        .color_model = 1,
        .bytes_plane = .{ 1, 0, 0, 0, 0, 0, 0, 0 },
        .samples = &.{
            .{ .bit_offset = 0, .bit_length = 8, .channel_type = 0, .lower = 0, .upper = 255 },
        },
    };
    var bytes: [52]u8 = undefined;
    _ = try input.encodeInto(&bytes);
    std.mem.writeInt(u32, bytes[0..4], bytes.len, .little);
    bytes[44..52].* = .{ 41, 0, 0, 0, 7, 0, 8, 0 };

    const descriptor = try Descriptor.open(&bytes);
    var blocks = descriptor.blocks();
    const basic = blocks.next() orelse return error.MissingBasic;
    const extra = blocks.next() orelse return error.MissingVendor;
    try std.testing.expectEqual(40, basic.data.len);
    try std.testing.expectEqual(41, extra.vendor_id);
    try std.testing.expectEqual(0, extra.descriptor_type);
    try std.testing.expectEqual(7, extra.version);
    try std.testing.expect(blocks.next() == null);

    var copy: [52]u8 = undefined;
    @memcpy(&copy, descriptor.data);
    try std.testing.expectEqualSlices(u8, extra.data, copy[44..]);
}
```

Each `Descriptor.Block` copies `vendor_id` (zero for Khronos),
`descriptor_type` and `version`. Its `data` slice includes the
eight-byte block header and borrows the original bytes. Advancing
the iterator leaves earlier blocks usable. To preserve unknown
records, copy the full `descriptor.data` as above. `BasicInput`
always writes just one basic block.

## Diagnose a failure

| Error set | What to check |
| --- | --- |
| `Descriptor.OpenError` | `InvalidDescriptor` means malformed sizes or records. Check the total length, four-byte alignment, block boundaries and complete sample records. `UnsupportedDescriptor` means the first block is not the supported Khronos basic type at version 2. |
| `BasicInput.SizeError` | `InvalidDescriptor` means the sample count is outside 1 through 4,094 or a block dimension or bit length is outside 1 through 256. |
| `BasicInput.EncodeError` | Includes sizing errors. `DestinationTooSmall` needs at least `encodedSize()` bytes. For `OverlappingStorage`, move the written prefix away from the input and its samples. |

Opening checks the structure of the records. For example, a valid
bit length alone cannot tell you whether that channel belongs in
the selected color model. Consult the [Khronos Data Format specification](https://registry.khronos.org/DataFormat/specs/1.4/dataformat.1.4.html)
for the model and sample rules.

[Descriptor source](../src/common/KhronosDataFormatDescriptor.zig) ·
[KTX2 example](../examples/ktx2.zig)
