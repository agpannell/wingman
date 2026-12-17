# Read an Exif thumbnail

A thumbnail gives you a small preview without decoding the main picture.
Start with [Exif metadata](exif.md) and call `try metadata.thumbnail()`.
A `null` result means the first directory has no successor. Otherwise the
returned `Metadata.Thumbnail` has a `directory` for that second directory
(IFD1) and an optional `jpeg` slice. Keep the TIFF bytes alive and unchanged
while using either field or any view you create from it.

## Choose a decoder

Wingman reads the Compression tag (`0x0103`) in IFD1. A missing or duplicate
tag gives `InvalidExif`.

| Compression | What to do |
| --- | --- |
| 6 | Pass the bytes in `thumbnail.jpeg` to the [JPEG reader](jpeg.md#decode-samples-or-pixels). |
| 1 | Call `try exif.ThumbnailRaster.open(thumbnail.directory, .{})` for uncompressed pixels. |
| Other | Inspect the directory yourself. `jpeg` is null and the raster reader returns `UnsupportedExif`. |

For compression 6, JPEGInterchangeFormat (`0x0201`) gives the byte offset
and JPEGInterchangeFormatLength (`0x0202`) gives the length. Both must be
present exactly once. Wingman checks that the range is nonempty and fits
in the TIFF bytes. The JPEG decoder checks its contents.

If you're already reading a JPEG and want a preview from any supported
source, [JPEG thumbnail iteration](jpeg-thumbnails.md) also covers
JFIF and JFXX previews.

## Read strips and pixels

A *strip* stores one or more rows of the picture. Use `directory.strips()`
to copy or inspect the original bytes. Use `ThumbnailRaster` to get a pixel
without having to locate its strip or interpret the color channels yourself.
You can open the raster directly. This example uses both views to show how
the last three bytes in a strip represent one green pixel.

```zig
const std = @import("std");
const exif = @import("wingman").exif;

test "read the second pixel of a two-pixel preview" {
    const bytes = [_]u8{
        // The empty primary directory points to IFD1 at byte 14.
        'I', 'I', 42, 0, 8, 0, 0, 0,
        0,   0,   14, 0, 0, 0,
        // Nine entries, each with a tag, type, count and value or offset.
        9, 0,
        0, 1, 4, 0, 1, 0, 0, 0, 2, 0, 0, 0, // Width
        1, 1, 4, 0, 1, 0, 0, 0, 1, 0, 0, 0, // Height
        2, 1, 3, 0, 3, 0, 0, 0, 128, 0, 0, 0, // BitsPerSample
        3, 1, 3, 0, 1, 0, 0, 0, 1, 0, 0, 0, // Compression
        6, 1, 3, 0, 1, 0, 0, 0, 2, 0, 0, 0, // RGB
        0x11, 1, 4, 0, 1, 0, 0, 0, 134, 0, 0, 0, // StripOffsets
        0x15, 1, 3, 0, 1, 0, 0, 0, 3, 0, 0, 0, // SamplesPerPixel
        0x16, 1, 4, 0, 1, 0, 0, 0, 1, 0, 0, 0, // RowsPerStrip
        0x17, 1, 4, 0, 1, 0, 0, 0, 6, 0, 0, 0, // StripByteCounts
        0, 0, 0, 0, // End of the directory chain
        8, 0, 8, 0, 8, 0, // Three 16-bit values at byte 128
        255, 0, 0, 0, 255, 0, // Red and green at byte 134
    };
    const metadata = try exif.Metadata.open(&bytes, .{});
    const preview = (try metadata.thumbnail()) orelse return error.MissingPreview;
    try std.testing.expectEqual(null, preview.jpeg);

    var strips = try preview.directory.strips();
    const first = (try strips.strip(0)) orelse return error.MissingStrip;
    try std.testing.expectEqualSlices(u8, bytes[134..], first);
    try std.testing.expectEqualSlices(u8, first, (try strips.next()).?);
    try std.testing.expectEqual(null, try strips.next());

    const Raster = exif.ThumbnailRaster;
    try std.testing.expectError(
        error.MetadataLimitExceeded,
        Raster.open(preview.directory, .{ .limits = .{ .records = 10 } }),
    );
    const raster = try Raster.open(preview.directory, .{ .limits = .{ .records = 11 } });
    try std.testing.expectEqual(2, raster.width);
    try std.testing.expectEqual(1, raster.height);
    try std.testing.expectEqual([3]u8{ 0, 255, 0 }, raster.rgb(1, 0));
}
```

`Metadata.Directory.strips` pairs each StripOffsets entry with a length
from StripByteCounts. Both lists must have the same positive count, within
`Metadata.Limits.entries`. Wingman checks every range before returning
`Metadata.Directory.Strips`. This check alone says nothing about whether
the bytes make a complete picture.

The iterator stores the borrowed `metadata`, two entry views (`offsets`
and `byte_counts`) and a zero-based `next_index`. Read `offsets.value_count`
for the number of strips. `try strips.strip(index)` leaves the cursor alone.
`try strips.next()` advances it after returning a strip. An out-of-range
index or an exhausted iterator gives `null`. Further calls at the end keep
returning `null`.

## Check the layout

`ThumbnailRaster.open` checks dimensions, sample declarations, color
conversion, strip count and exact strip lengths up front. Its `OpenOptions`
has two fields. `limits` controls how much structure to inspect and
`ycbcr_reference_defaults` chooses a fallback for missing color information.

`ThumbnailRaster.Limits.records` defaults to 4096. The example needs one
directory header, nine entries and one strip offset/length pair. This
eleven-record budget is independent of the earlier `Metadata.open` call.
Check `width` and `height` separately before allocating output or looping
over every pixel.

| `ThumbnailRaster.Error` | What failed |
| --- | --- |
| `MetadataLimitExceeded` | The directory or its strip pairs exceed the record budget. |
| `InvalidExif` | Required data is missing, inconsistent or outside the source. |
| `UnsupportedExif` | The compression, field representation or sample layout is unsupported. |
| `InvalidImageExtent` | A dimension is zero. |
| `SizeOverflow` | A required size cannot be represented. |

Call `raster.rgb(x, y)` only with **`x < width` and `y < height`**.
Coordinates start at zero on the stored grid. Each call returns an independent
`[3]u8` in red, green, blue order. Apply orientation or an ICC profile separately.
No raster operation allocates or requires cleanup.

Keep the returned fields unchanged. They describe how to find each pixel.

| Fields | Meaning |
| --- | --- |
| `source`, `endian` | Complete borrowed TIFF bytes and the byte order of the numbers in them. |
| `width`, `height`, `rows_per_strip` | Stored dimensions and rows in a full strip. The last strip can be shorter. |
| `planar`, `strips_per_plane` | With separate red, green and blue planes, each has this many strips. Otherwise this is the total. |
| `reverse_bits` | FillOrder 2 requires reversing the bits in each byte. FillOrder 1 uses them as stored. |
| `strip_offsets`, `strip_byte_counts` | Checked tables of strip positions and lengths in the source. |
| `ycbcr_converter` | Color conversion state for YCbCr, or `null` for direct RGB. |

## Understand the colors

RGB stores eight bits each for red, green and blue, either together per pixel
(*chunky*) or in separate planes. YCbCr stores brightness (Y) and two color
differences (Cb and Cr). In the supported chunky layouts, two horizontal
pixels share a pair of color samples (4:2:2), or a two-by-two group shares
one pair (4:2:0, the default). The reader handles padded odd edges. With
multiple strips, each full strip must hold a whole number of sample groups.

Color samples can sit at the center of a group or align with its first pixel.
Wingman interpolates between neighboring samples even across strip boundaries.
The TIFF ReferenceBlackWhite field tells the converter how to scale each
channel. When it's missing, choose `ThumbnailRaster.YcbcrReferenceDefaults`
according to how the producer wrote the image.

| Choice | Y pair | Cb pair | Cr pair |
| --- | --- | --- | --- |
| `.full_range` (default) | 0, 255 | 128, 255 | 128, 255 |
| `.exif_2012` | 0, 255 | 0, 128 | 0, 128 |

An explicit field always takes precedence. The second choice follows
[CIPA DC-008-2012 section 4.6.5.2](https://www.cipa.jp/std/documents/e/DC-008-2012_E.pdf).
Sampling and coefficient defaults follow
[TIFF 6.0](https://www.itu.int/itudoc/itu-t/com16/tiff-fx/docs/tiff6.pdf).

Wingman keeps the original fractions for cases where floating-point arithmetic
could change the rounded pixel, including nearly equal reference values.
It clips only the final RGB components to 0 through 255 and rounds to the
nearest integer. Either neighbor is valid for an exact halfway value.
