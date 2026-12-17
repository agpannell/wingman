# PNG and APNG

PNG saves an image without losing any of its stored pixel values. An animated
PNG (APNG) adds a sequence of frames and instructions for displaying them.
Use `@import("wingman").png` to read or write either kind of file.

## Inspect and decode

Each pixel below has four numbers, one each for red, green, blue and opacity
(alpha). Together these are called RGBA. With eight bits per channel, 255
means fully on. The first pixel is red at roughly half opacity. The second
is opaque blue.

Run this test with the [Zig 0.17.0 package setup](../README.md#use-it-in-a-project).
It writes a two-pixel picture to memory, checks its dimensions and reads back
the same eight numbers.

```zig
const std = @import("std");
const png = @import("wingman").png;

test "write and read two RGBA pixels" {
    const allocator = std.testing.allocator;
    const pixels = [_]u8{ 255, 0, 0, 128, 0, 0, 255, 255 };
    const input = try png.ImageInput.rgba8(&pixels, 2, 1);
    const encoded = try png.encode.alloc(allocator, input, .{});
    defer allocator.free(encoded);

    const source = try png.Source.open(encoded, .{});
    const header = source.header();
    try std.testing.expectEqual(2, header.width);
    try std.testing.expectEqual(1, header.height);
    try std.testing.expectEqual(8, header.packed_row_bytes);
    try std.testing.expectEqual(9, header.filtered_byte_count);

    var image = try png.decode.rgbaAlloc(u8, allocator, encoded, .{});
    defer image.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &pixels, image.texels);
}
```

`ImageInput.rgba8` borrows your pixels. `encode.alloc` returns a separate
allocation containing the complete PNG. `Source.open` checks its structure
without allocating. Keep `encoded` alive and unchanged while using `source`.
The copied `Header` can outlive both. The stored row contains eight bytes and
one extra byte telling the decoder how to undo the row's filter.

If you already have a file in memory and just want pixels, pass its bytes
directly to `decode.rgbaAlloc`. It checks the file itself and returns an
independent `DecodedImage(u8)`. Read `image.texels` four samples at a time,
starting at the top left and moving across each row. The first red sample
stays 255 because the decoder keeps color and alpha separate.

## Choose a workflow

| What you need | Where to start |
| --- | --- |
| Dimensions and file checks | [Inspect the source and header](png-inspection.md) |
| 8-bit or 16-bit pixels | [Choose the output precision](png-inspection.md#choose-the-output-precision) |
| Memory and work budgets | [Set resource limits](png-inspection.md#set-resource-limits) |
| Reusable output storage | [Prepare buffers](#prepared-output-regions-and-fragments) |
| A crop or a single row | [Decode a crop](#decode-a-crop) or [read rows](#read-selected-rows) |
| Bytes arriving in pieces | [Decode fragments](#decode-fragments) |
| Color profiles, Exif or text | [Read metadata](png-metadata.md) |
| Frame rectangles, timing or playback | [Inspect and play an animation](png-playback.md) |
| Individual records | [Inspect and write chunks](#inspect-and-write-chunks) |
| A new PNG or animation | [Write a still PNG](png-encoding.md) or [write an APNG](png-animation-encoding.md) |

Static decoding reads the default picture of an APNG. That picture can be a
separate preview. Use the [player](png-playback.md) to display the sequence.

From a checkout, run `zig build png-example` for the [static example](../examples/png.zig)
or `zig build png-animation-example` for the [two-frame example](../examples/png_animation.zig).
The [PNG specification](https://www.w3.org/TR/2025/REC-png-3-20250624/) describes
the file format.

## Prepared output, regions and fragments

Use [reusable buffers](png-buffers.md) when you want to keep the output in
your own memory. Choose `decode.rgbaInto` for file bytes or `source.decodeRgbaInto`
for an open source. Both preserve the entire destination on failure by default.
The [failure example](png-buffers.md#decide-what-happens-on-failure) shows
what changes when you allow partial output.

### Decode a crop

The [image region guide](image-region.md) shows a four-by-three picture with
the letters G, H, K and L in its bottom right corner. This test puts each letter
in the red channel of one pixel so you can check exactly which pixels come back.

```zig
const std = @import("std");
const wingman = @import("wingman");
const png = wingman.png;

test "crop the bottom right corner of a PNG" {
    const allocator = std.testing.allocator;
    var pixels: [12 * 4]u8 = undefined;
    for ("ABCDEFGHIJKL", 0..) |letter, i| {
        pixels[i * 4 ..][0..4].* = .{ letter, 0, 0, 255 };
    }
    const image = try png.ImageInput.rgba8(&pixels, 4, 3);
    const bytes = try png.encode.alloc(allocator, image, .{});
    defer allocator.free(bytes);

    const source = try png.Source.open(bytes, .{});
    const crop: wingman.ImageRegion = .{ .x = 2, .y = 1, .width = 2, .height = 2 };
    const header = source.header();
    const plan = try header.regionRequirements(u8, crop, .{ .encoded_bytes = bytes.len });
    const sizes = try source.regionRequirements(u8, crop, .{});
    const from_bytes = try png.decode.regionRequirements(u8, bytes, crop, .{});
    try std.testing.expectEqual(plan.samples, sizes.samples);
    try std.testing.expectEqual(sizes.samples, from_bytes.samples);
    try std.testing.expectEqual(12, sizes.raster.source_pixels);
    try std.testing.expectEqual(4, sizes.pixels);
    try std.testing.expectEqual(8, sizes.row_samples);
    try std.testing.expectEqual(16, sizes.raster.conversion_row_samples);
    var output: [16]u8 = undefined;
    try std.testing.expectEqual(output.len, sizes.samples);

    var workspace = try png.decode.Workspace(u8).initAlloc(allocator, source.header());
    defer workspace.deinit(allocator);
    const view = try source.decodeRegionInto(u8, crop, &output, workspace.storage, .{});
    try std.testing.expectEqual(2, view.width);
    try std.testing.expectEqual(4, view.source_header.width);
    for ("GHKL", 0..) |letter, i| {
        try std.testing.expectEqual(letter, view.texels[i * 4]);
    }

    var other: [16]u8 = undefined;
    const direct = try png.decode.regionInto(u8, bytes, crop, &other, workspace.storage, .{});
    try std.testing.expectEqualSlices(u8, view.texels, direct.texels);
}
```

Each selected row needs eight samples. The workspace still converts all four
source pixels per row, so its conversion row needs 16 samples. Use the
[planning guide](png-buffers.md#plan-a-crop) to size these buffers separately.
The decoder checks pixels outside the rectangle too. Errors
leave the destination unchanged. The returned `texels` borrow the destination.
If you have encoded bytes, `decode.regionRequirements` and `decode.regionInto`
accept them directly. For an individual APNG frame's `image`, the rectangle
starts from that frame's top left, before placement on the animation canvas.

### Read selected rows

For complete input, [read a rectangle one row at a time](png-rows.md) with
`source.rowReader` or `decode.RowReader(Sample).init`. Each row borrows the
destination you supply to `read`. Its `x` and `y` locate the first pixel
in the source. Use `row.y - crop.y` to find the output row. Keep reading
until `null` to check the rest of the picture.

### Decode fragments

When bytes arrive in pieces, [feed the stream decoder](png-stream.md).
Use `decode.StreamDecoder(Sample).init(null, options)` to learn the buffer
sizes from the header. At `.need_storage`, read `requirements()` and supply
the buffers with `setStorage`. If you already have buffers, pass them to
`init` instead. Each call to `step` tells you how many bytes it accepted and
whether a row is ready. Save any unused bytes for the next call. Signal the
end of input and wait for `.complete` before accepting the picture.

Both readers check the full source even when you select a crop. Sequential
rows can arrive before a later error. Adam7 needs a reconstruction buffer
for the selection. See [buffer planning](png-buffers.md#plan-a-crop) for
sizes and [resource limits](png-inspection.md#set-resource-limits) for defaults.

## Metadata and APNG

[Read PNG metadata](png-metadata.md) to find a print density, inspect color declarations
or retrieve captions.
Set `const reader = source.metadata();` and call `try reader.read(.{})` for
picture attributes or `reader.texts(.{})` for text records. Keep the PNG bytes alive and
unchanged while using either result. The guide also shows how to find
[embedded profiles and camera settings](png-metadata.md#embedded-profiles-and-camera-settings).

[Inspect and play an APNG](png-playback.md) to see how a frame changes
the picture. `AnimationSource.open` reads the controls. `decode.animation.alloc`
decodes the rectangles. Each call to `player.next()` draws one rectangle
on a reusable canvas and returns the complete picture with its delay.
Your application decides when to advance.

## Inspect and write chunks

A chunk is a named record in the file. Use `source.chunks()` to list them
or `png.Chunk.Iterator.init(encoded)` to inspect records before opening the
image. Each `next` checks the record's boundaries and checksum. Use
`Source.open` to check the file structure as well.

The [chunk guide](png-chunks.md) shows how to add an application label,
find it again and verify that the pixels are unchanged. It also explains
[which unknown chunks an editor can keep](png-chunks.md#understand-the-four-letters)
and [how to validate a sequence](png-chunks.md#validate-the-sequence)
when you handle the bytes yourself.

## Encode

To [write a still PNG](png-encoding.md), describe the rows with `ImageInput`.
Use `encode.alloc` for an owned file or
[reserve storage](png-encoding.md#reserve-storage) for `encode.into`.
Both paths preserve the samples you supply.

To [write an APNG](png-animation-encoding.md), use `AnimationInput` to describe
the canvas and the sequence of
`AnimationInput.Frame` values. Use `encode.animation.alloc` or
`encode.animation.into` to write the frames with their playback controls.

Both encoders accept [metadata](png-metadata.md#write-metadata) and default
to adaptive filtering and level 6 compression with automatic lookahead.
See [encoder settings](png-encoding.md#tune-the-encoder) for row order,
filtering and compression. The default data chunk size differs between
[still pictures](png-encoding.md#row-order-and-chunk-size) and
[animations](png-animation-encoding.md#choose-options-and-limits).

## Reading the implementation

The [PNG module](../src/png.zig) lists the public types and groups operations
under `decode` and `encode`. Follow the part of the file you want to understand.

| Task | Start here |
| --- | --- |
| Check a file | [Source](../src/png/Source.zig) checks the file and borrows its bytes. [Header](../src/png/Header.zig) copies the layout. [Chunk](../src/png/Chunk.zig) reads records and checks their order. |
| Read or write attributes | [Metadata](../src/png/metadata.zig) defines the fields and readers. The [metadata encoder](../src/png/metadata_encode.zig) writes those fields. |
| Recover pixels | [Image decoding](../src/png/image_decode.zig) manages output and temporary storage. The [raster decoder](../src/png/raster_decoder.zig) reconstructs rows using [filters](../src/png/scanline_filters.zig). [RgbaConverter](../src/png/RgbaConverter.zig) interprets samples, transparency and palettes. |
| Read part of an image | [Region decoding](../src/png/region_decode.zig), the [row reader](../src/png/row_reader.zig) and the [fragment decoder](../src/png/stream_decoder.zig) share the rectangle calculations. |
| Follow compressed data | [ImageData](../src/png/ImageData.zig) supplies the compressed bytes from IDAT or fdAT chunks to the [zlib reader](../src/zlib/Reader.zig). |
| Write pictures | The [still](../src/png/image_encode.zig) and [animation](../src/png/animation_encode.zig) encoders share a [raster encoder](../src/png/raster_encode.zig) for packing, filtering and compression. [ChunkWriter](../src/png/ChunkWriter.zig) writes the records. |
| Play an animation | [AnimationSource](../src/png/AnimationSource.zig) finds frames and their [controls](../src/png/FrameControl.zig). [Animation](../src/png/animation.zig) owns the decoded rectangles and defines the player that draws them. |
