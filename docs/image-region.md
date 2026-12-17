# Select part of an image

Use `wingman.ImageRegion` to ask a PNG, JPEG or Radiance decoder for a rectangular
crop. A crop keeps the selected pixels at their original size. For example, a
two-by-two crop gives you four pixels, even if the source contains millions.

## Choose the pixels

Count from zero at the top left of the source image. Moving right increases `x`.
Moving down increases `y`. All four fields are `u32` values measured in pixels.

| Field | Meaning | Example |
| --- | --- | --- |
| `x` | First column to include | 2 |
| `y` | First row to include | 1 |
| `width` | Number of columns to keep | 2 |
| `height` | Number of rows to keep | 2 |

Here is a four-by-three image with one letter per pixel. The brackets mark the
selected pixels. The decoder places G at the top left of the result.

```text
         Source               Crop
    x   0  1  2  3        x   0  1
y                     y
0       A  B  C  D    0       G  H
1       E  F [G  H]   1       K  L
2       I  J [K  L]
```

The last selected column is 3 and the last selected row is 2. The right and
bottom edges can touch the image boundary. To select just L, use `x = 3`,
`y = 2`, `width = 1` and `height = 1`.

## Check the bounds

Call `region.validate(source_width, source_height)` when you want to check a
selection before preparing buffers. Pass the full source dimensions in pixels.
The method returns `void` on success. It reads no image data and allocates nothing.

`ImageRegion.Error` contains one error, `InvalidRegion`. Either dimension being
zero, a starting point outside the source or any part extending past an edge
causes that error. The check never clips the rectangle. Even a width that would
overflow when added to `x` is safe to pass to `validate`.

Run this test with the [named Wingman dependency](../README.md#use-it-in-a-project)
and Zig 0.17.0.

```zig
const std = @import("std");
const ImageRegion = @import("wingman").ImageRegion;

test "select the bottom right four pixels" {
    const crop: ImageRegion = .{ .x = 2, .y = 1, .width = 2, .height = 2 };
    try crop.validate(4, 3);

    var moved = crop;
    moved.x = 3;
    try std.testing.expectError(error.InvalidRegion, moved.validate(4, 3));

    var empty = crop;
    empty.height = 0;
    try std.testing.expectError(error.InvalidRegion, empty.validate(4, 3));
}
```

For a crop that runs to the right edge, first check that `x < source_width`,
then set `width = source_width - x`. Apply the same rule to the bottom edge.
An empty source has no valid selection.

## Pass the region to a decoder

The decoder checks the rectangle too. A successful bounds check tells you which
pixels fit. Use the decoder's own sizing rules for output and temporary storage.
A small crop can still require reading or validating the entire file.

| Decoder | How to select the crop | Output for the four pixels above |
| --- | --- | --- |
| [PNG](png.md#decode-a-crop) | Pass the rectangle to `Source.decodeRegionInto` or `decode.regionInto`. | 16 consecutive RGBA samples, each `u8` or `u16`. |
| [JPEG](jpeg-decoding.md#reuse-a-buffer-for-a-crop) | Set `decode.RgbaOptions.region` for `rgbaAlloc` or `rgbaInto`. | Four RGBA pixels, each `[4]u8` or `[4]u16`. |
| [Radiance](radiance-decoding.md#decode-a-crop-with-padding) | Pass the rectangle to `decode.requirements` and `decode.regionInto`. | Four `[3]f32` pixels in the chosen color basis. |

JPEG and Radiance allow extra space between output rows. The *stride* is the
distance in pixels from one row's start to the next. A stride of zero requests
tightly packed rows. With a stride of three, G and H occupy positions 0 and 1,
position 2 is padding, and K and L occupy positions 3 and 4.

### Match rows to the source

[PNG](png-rows.md), [JPEG](jpeg-rows.md) and [Radiance](radiance-rows.md)
row readers report the source coordinates of each row's first pixel.
Subtract the crop's origin to find where the row belongs in the output.

| Pixels | Source position `(row.x, row.y)` | Output row `row.y - region.y` |
| --- | --- | --- |
| G and H | (2, 1) | 0 |
| K and L | (2, 2) | 1 |

This works even when Radiance delivers K and L first. For a single APNG
frame, the source is the frame itself. Add its position on the animation
canvas only when placing the decoded pixels on that canvas.
