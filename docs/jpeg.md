# JPEG

Use `@import("wingman").jpeg` to inspect a JPEG, recover its pixels or
write a picture. If you already have a file in memory, start with
`jpeg.Source.open(bytes, .{})`. You can read its dimensions before
deciding whether to allocate space for the pixels.

## Read your first picture

This test writes a strip of three gray pixels so you can run it without
an image file. The values 0, 128 and 255 represent black, medium gray
and white. The test uses predictive coding to preserve them exactly.
Ordinary JPEG photographs usually trade some detail for a smaller file,
so their decoded values can differ from the original samples.

Run the test with the [Zig 0.17.0 package setup](../README.md#use-it-in-a-project).

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "read a grayscale JPEG as display pixels" {
    const allocator = std.testing.allocator;
    const input: jpeg.ImageInput = .{
        .width = 3,
        .height = 1,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &.{ 0, 128, 255 } } }},
    };
    const bytes = try jpeg.encode.alloc(allocator, input, .{ .coding = .{ .predictive = .{} } });
    defer allocator.free(bytes);

    const source = try jpeg.Source.open(bytes, .{});
    try std.testing.expectEqual(3, source.header.width);
    try std.testing.expectEqual(1, source.header.height);

    var image = try jpeg.decode.rgbaAlloc(u8, allocator, source, .{});
    defer image.deinit(allocator);
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 255 }, image.pixels[0]);
    try std.testing.expectEqual([4]u8{ 128, 128, 128, 255 }, image.pixels[1]);
    try std.testing.expectEqual([4]u8{ 255, 255, 255, 255 }, image.pixels[2]);
}
```

The source borrows the JPEG bytes. Keep them alive and unchanged while
using it. The decoded image owns a separate array. Each element contains
red, green, blue and opacity (alpha), in that order. A gray pixel has
equal amounts of all three colors. JPEG supplies no alpha channel, so
the decoder sets opacity to 255 for every eight-bit pixel.

From a checkout, run `zig build jpeg-example` to try the
[twelve-bit example](../examples/jpeg.zig). It reads the stored grayscale
values directly, before scaling them to a display range.

## Choose a workflow

| What you need | Where to start |
| --- | --- |
| Dimensions or one picture inside a larger buffer | [Inspect a JPEG](jpeg-inspection.md) |
| Density, orientation or color information | [Read JPEG metadata](jpeg-metadata.md) |
| Small previews | [Read a thumbnail](jpeg-thumbnails.md) |
| A picture in an MPO file | [Select an indexed JPEG](jpeg-multipicture.md) |
| Component values or display pixels | [Decode a JPEG](jpeg-decoding.md) |
| A crop in reusable memory | [Choose a stride](jpeg-decoding.md#reuse-a-buffer-for-a-crop) |
| One row at a time or input arriving in pieces | [Read JPEG rows](jpeg-rows.md) |
| A picture that relies on earlier coding definitions | [Share JPEG tables](jpeg-tables.md) |
| A JPEG made from your own samples | [Write a JPEG](jpeg-writing.md) |
| Supported coding methods and resource budgets | [Check support and limits](#supported-processes-and-limits) |

## Inspect pictures

Use [`Source.open` or `Source.openPrefix`](jpeg-inspection.md#choose-where-the-picture-ends)
to locate one complete picture. Its copied `header` gives the stored
dimensions and precision. The [inspection guide](jpeg-inspection.md)
explains how components, frames and scans describe the picture and what
remains to be checked during decoding.

[Read JPEG metadata](jpeg-metadata.md) to find the intended print size,
check how to interpret color channels or read the camera orientation.
Use `source.icc` to find [embedded profile fragments](jpeg-metadata.md#assemble-a-color-profile).
Keep the JPEG bytes alive until you finish with borrowed metadata.

For a [small preview](jpeg-thumbnails.md), call `source.thumbnails(.{})`.
Use `rgbAt` to sample uncompressed pixels or `decode.thumbnailAlloc` and
`decode.thumbnailInto` to decode a preview, including an embedded JPEG.

For a [file with an index of pictures](jpeg-multipicture.md), pass the
whole file to `MultiPicture.open`. Call `picture(index)` to borrow one
complete JPEG and decode it like any other picture.

## Decode samples or pixels

Choose `jpeg.decode.nativeAlloc` to read each component at its own
resolution and precision. For example, twelve-bit grayscale white has
the value 4095. Choose `jpeg.decode.rgbaAlloc` for one red, green, blue
and alpha value per pixel. The same white becomes 255 in each `u8`
channel or 65535 in each `u16` channel.

[Decode a JPEG](jpeg-decoding.md) walks through both results and shows
how to fill an existing buffer with `jpeg.decode.rgbaInto`. All three
calls finish reading the source before returning.

## Consume rows

When you already have the whole JPEG, `decode.RowReader.initAlloc` verifies
it before you read the first row. When bytes arrive in pieces, use
`decode.StreamDecoder` and wait for `.complete` before accepting the
result. Both readers keep the decoded component planes and reuse one
row of RGBA pixels.

[Read JPEG rows](jpeg-rows.md) shows how to locate a crop in the
original picture, copy a row and handle the end of a fragmented file.

## Write a picture

Start with [Write a JPEG](jpeg-writing.md) to describe the samples
in `jpeg.ImageInput` and choose who supplies the output buffer. Use
`jpeg.encode.alloc` for owned bytes, `jpeg.encode.into` for an existing
buffer or `jpeg.encode.Prepared` to measure the file before writing it.

[Choose JPEG compression settings](jpeg-coding.md) to control how
much detail survives and how the file delivers it. The default writes
a sequential picture. Progressive coding can send a rough picture
first. Predictive coding with a zero point transform preserves every
input sample.

[Choose how JPEG packs the data](jpeg-entropy.md) explains when to
use automatic Huffman tables, supply your own or select arithmetic
coding. [Set encoder limits](jpeg-writing.md#set-encoder-limits) to
bound the file size, temporary memory and work.

[Write metadata](jpeg-metadata.md#write-metadata) to include JFIF density and a packed RGB preview, an Exif TIFF
payload, an ICC profile split into APP2 records, and comments. The input
color declaration selects the corresponding Adobe marker where needed.

[Encode API](../src/jpeg/encode.zig) · [Measure before writing](jpeg-writing.md#measure-before-writing)

## Supported processes and limits

| Process | Read | Write |
| --- | --- | --- |
| Baseline DCT | Eight-bit Huffman | Eight-bit Huffman |
| Extended sequential and progressive DCT | 8 or 12 bits, Huffman or arithmetic | 8 or 12 bits, Huffman or arithmetic |
| Predictive JPEG | 2–16 bits, Huffman or arithmetic | 2–16 bits, Huffman or arithmetic |
| Hierarchical JPEG | Initial frames and DCT or predictive corrections | — |

Pixel decoding supports up to four components. Two-component pictures use
native output. RGBA supports grayscale, RGB, YCbCr, CMYK and Adobe YCCK.
Hierarchy and MPF APIs read existing pictures. Each encode writes a single
frame. Progressive pixel output represents the completed image.

An abbreviated JPEG can omit definitions supplied by an earlier picture
or a separate stream. [Share JPEG tables](jpeg-tables.md) shows how to
read these definitions and pass them to the decoder.

`Source.Limits` bounds encoded bytes, dimensions, markers and metadata.
Decode limits bound stored pixels, raster bytes, row bytes, temporary
allocations and coded unit visits. Encode limits bound the stored image
and the work and storage needed to prepare its scans. Use the copied
header geometry to choose application limits before allocating output.
