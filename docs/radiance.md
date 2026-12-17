# Radiance HDR

A high dynamic range (HDR) picture can record a dim room and the bright
sky outside its window in the same image. A renderer can use those
intensities to light a scene. Values above 1 are useful here, so
Wingman returns floating-point numbers for each pixel.

Use `@import("wingman").radiance` to inspect, read or write a
[Radiance picture](https://radsite.lbl.gov/radiance/refer/filefmts.pdf#page=28).

## Read your first picture

This test builds a two-pixel picture directly from its bytes. The
text at the start describes the picture. The blank line ends the
header records. The resolution line `-Y 1 +X 2` says there is one
row with two pixels, read from left to right.

Run it with the [package setup](../README.md#use-it-in-a-project).

```zig
const std = @import("std");
const radiance = @import("wingman").radiance;

test "read a bright pixel and a black pixel" {
    const header = "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 2\n";
    const picture = header ++ [_]u8{ 128, 32, 16, 130, 0, 0, 0, 0 };
    const source = try radiance.Source.open(picture, .{});
    try std.testing.expectEqual(2, source.header.layout.width);
    try std.testing.expectEqual(1, source.header.layout.height);

    const allocator = std.testing.allocator;
    var image = try radiance.decode.alloc(allocator, source, .{});
    defer image.deinit(allocator);
    const bright = [3]f32{ 128.5 / 64.0, 32.5 / 64.0, 16.5 / 64.0 };
    try std.testing.expectEqual(bright, image.pixels[0]);
    try std.testing.expectEqual([3]f32{ 0, 0, 0 }, image.pixels[1]);
}
```

### Why four bytes become three numbers

In **RGBE**, the first three bytes give red, green and blue values.
The fourth, E, is an exponent that sets the scale for all three.
There is no alpha channel. **XYZE** uses the same packing for X, Y
and Z, the three components of the CIE XYZ color system.

In the first pixel, the exponent 130 sets a step of 1/64. The red
byte 128 represents an interval from 128/64 up to 129/64. Wingman
returns its midpoint, 128.5/64, just over 2. The green and blue bytes
use that same step. A brighter pixel can have a larger step, which
leaves less precision for its weaker channels.

For any nonzero exponent, each component expands to
`(component_byte + 0.5) × 2^(exponent - 136)`. Even a zero component
byte then gives a small positive value. A zero **exponent** makes
the whole pixel black, as in the second pixel.

From a checkout, run `zig build radiance-example` to
[write and read these intensities](../examples/radiance.zig).

## Choose a workflow

| What you need | Where to start |
| --- | --- |
| Dimensions, exposure or original header lines | [Inspect a picture](radiance-inspection.md) |
| Exact four-byte pixels in file order | [Read stored scanlines](radiance-inspection.md#read-stored-scanlines) |
| A complete image or a crop in your own memory | [Decode a picture or crop](radiance-decoding.md) |
| A different color space or brightness scale | [Interpret stored color](radiance-color.md) |
| One row at a time or input arriving in pieces | [Consume rows](#consume-rows) |
| A new picture or a change in packet storage | [Write or repack](#write-or-repack) |
| Bounds on memory and work | [Resource limits](#resource-limits) |

## Inspect and decode

`Source.open` borrows the input bytes. Keep them alive and unchanged
through decoding. [Header inspection](radiance-inspection.md) can
succeed even when the pixels are incomplete.

Use `decode.alloc` for an image that owns its pixels. If you already
have memory for the output, use `decode.into` for the whole picture
or `decode.regionInto` for a crop. [Decode a picture or crop](radiance-decoding.md)
shows how to size both buffers and read the result one row at a time.

## Interpret stored color

The default decoder keeps the file's color components and brightness
adjustments. Check `image.color` before comparing pictures or adding
their light together. [Interpret Radiance color](radiance-color.md)
shows how to handle gamma, undo exposure and channel adjustments,
and convert between RGB and XYZ.

## Consume rows

`Source.scanlines` yields exact stored words from one encoded row or column at a time.
`ScanLayout.rasterPosition` maps its scanline and sample indices to top-left coordinates.

To read floating-point pixels from an opened picture, follow
[Read one row at a time](radiance-rows.md). It shows how to size
the buffers, place a crop and tell when the file has passed validation.

If the file arrives in pieces, [decode input fragments](radiance-streaming.md)
with `decode.StreamDecoder`. Keep the bytes it has yet to consume and
continue until it reports `complete`.

## Write or repack

To save floating-point pixels, [write a Radiance picture](radiance-writing.md).
The guide builds the two-pixel example above, explains the precision
of the stored values and shows how to reuse output buffers.

If you produce pixels a row or column at a time,
[write scanlines to a writer](radiance-scanlines.md). Supply them in
file order and check the picture before flushing the writer.

To change compression while keeping the original header and every
four-byte pixel, [repack an existing picture](radiance-repacking.md).

## Resource limits

Set `radiance.Limits` to bound memory and work. A successful
[header inspection](radiance-inspection.md#check-inspection-limits-and-errors)
can still leave too little room for [decoded pixels and scratch](radiance-decoding.md#check-memory-and-work-limits).
A zero limit permits no use of that resource.
[All limit fields](../src/radiance/Limits.zig).
