# Read and write JPEG metadata

A JPEG can tell a printer how large to make a picture, a viewer which
edge belongs at the top, or a decoder how to interpret the color channels.
You can read those details without decoding the pixels.

[Open the picture](jpeg-inspection.md) once. Each method below looks
for a particular signature inside a JPEG application record (APP).
It returns `null` if the declaration is absent. If it finds the signature,
it checks the record and can return an error even when opening the
picture succeeded.

| What you need | Method | Record |
| --- | --- | --- |
| [Pixel density and a small RGB preview](#read-print-density-and-orientation) | `try source.jfif()` | APP0 |
| [Camera settings and orientation](#read-camera-settings) | `try source.exif(.{})` | APP1 |
| [Color channel interpretation](#interpret-the-color-channels) | `try source.adobe()` | APP14 |
| [An embedded color profile](#assemble-a-color-profile) | `try source.icc(maximum_profile_bytes)` | APP2 |

Keep the original JPEG alive and unchanged while using the source,
preview bytes, Exif views or ICC fragments. The methods above need
no allocator. To save a new image with these records, see
[writing metadata](#write-metadata).

## Read print density and orientation

A 600-pixel row at 300 pixels per inch spans two inches. Changing the
density changes the intended print size. The stored row still has 600
pixels. Orientation is a separate instruction that tells a viewer how
to position those rows.

This test uses a two-pixel picture with a single-pixel preview. The
camera orientation asks for a quarter turn clockwise. The JPEG header
still describes a horizontal strip.

Run the tests with the [Zig 0.17.0 package setup](../README.md#use-it-in-a-project).

```zig
const std = @import("std");
const wingman = @import("wingman");
const jpeg = wingman.jpeg;

test "read the print density, preview and orientation" {
    const allocator = std.testing.allocator;
    // A TIFF header and one directory containing only the orientation tag.
    const tiff = [_]u8{
        'I', 'I', 42,   0, 8, 0, 0, 0,
        1,   0,   0x12, 1, 3, 0, 1, 0,
        0,   0,   6,    0, 0, 0, 0, 0,
        0,   0,
    };
    const metadata: jpeg.encode.Metadata = .{
        .jfif = .{
            .density_unit = .pixels_per_inch,
            .horizontal_density = 300,
            .vertical_density = 300,
            .thumbnail = .{ .width = 1, .height = 1, .pixels = &.{.{ 128, 128, 128 }} },
        },
        .exif = &tiff,
    };
    const bytes = try jpeg.encode.alloc(allocator, .{
        .width = 2,
        .height = 1,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &.{ 0, 255 } } }},
    }, .{ .metadata = metadata });
    defer allocator.free(bytes);

    const source = try jpeg.Source.open(bytes, .{});
    const jfif = (try source.jfif()) orelse return error.MissingDensity;
    try std.testing.expectEqual(.pixels_per_inch, jfif.density_unit);
    try std.testing.expectEqual(300, jfif.horizontal_density);
    const preview = jfif.thumbnail orelse return error.MissingPreview;
    try std.testing.expectEqualSlices(u8, &.{ 128, 128, 128 }, preview.rgb);

    const camera = (try source.exif(.{})) orelse return error.MissingExif;
    const orientation = (try camera.orientation()) orelse return error.MissingOrientation;
    try std.testing.expectEqual(wingman.exif.Metadata.Orientation.right_top, orientation);
    try std.testing.expectEqual(2, source.header.width);
    try std.testing.expectEqual(1, source.header.height);
}
```

### Interpret the JFIF fields

The JPEG File Interchange Format (JFIF) puts its declaration immediately
after the start-of-image marker. A different APP0 signature is skipped.
The JFIF declaration itself can appear only once and must be first.

| `jpeg.Source.Jfif` field | Meaning |
| --- | --- |
| `version` | Two bytes, major and minor. The reader accepts 1.00, 1.01 and 1.02. |
| `density_unit` | How to interpret both density values. |
| `horizontal_density`, `vertical_density` | Positive counts along the stored horizontal and vertical axes. |
| `thumbnail` | Optional `Source.Jfif.Thumbnail` with `width`, `height` and borrowed `rgb` bytes. |

`Source.Jfif.DensityUnit` has three choices. For `.pixels_per_inch` or
`.pixels_per_centimeter`, divide each stored dimension by the density
on that axis. With `.aspect_ratio`, only the shape of a pixel is known.
Its width divided by its height equals vertical density divided by
horizontal density. Equal values mean square pixels.

The preview contains three bytes per pixel in red, green, blue order.
Rows run from top to bottom without padding. If either dimension is
zero the record must have no preview bytes and `thumbnail` is `null`.
For other preview formats, use [`source.thumbnails(.{})`](jpeg-thumbnails.md).

`Source.Jfif.Error` contains `InvalidJfif`. Check placement, duplicates,
version, units, zero densities and the exact preview length.

### Read camera settings

`source.exif(.{})` locates the Exif signature and opens the following
TIFF data as `wingman.exif.Metadata`. A picture may have no Exif record,
and a valid Exif record may have no orientation tag. The test treats
both as errors because it expects to find that tag.

A second Exif record gives `InvalidExif`. The TIFF reader checks its
own [directory and entry limits](exif.md#bound-each-traversal).
See the [orientation table](exif.md#read-the-stored-orientation)
for all eight values and the [camera setting example](exif.md#follow-a-camera-setting-into-a-child-directory)
for reading other fields. Select a [crop](jpeg-decoding.md#reuse-a-buffer-for-a-crop)
on the stored grid before applying rotation.

## Interpret the color channels

Three stored channels might hold red, green and blue (RGB), or they
might hold brightness and two color differences (YCbCr). An Adobe
APP14 record can identify the intended interpretation. Read its
`transform` together with `source.header.component_count`.

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "read an RGB declaration without a JFIF record" {
    const allocator = std.testing.allocator;
    const bytes = try jpeg.encode.alloc(allocator, .{
        .width = 1,
        .height = 1,
        .color = .rgb,
        .components = &.{
            .{ .id = 'R', .samples = .{ .bytes = &.{255} } },
            .{ .id = 'G', .samples = .{ .bytes = &.{0} } },
            .{ .id = 'B', .samples = .{ .bytes = &.{0} } },
        },
    }, .{});
    defer allocator.free(bytes);

    const source = try jpeg.Source.open(bytes, .{});
    try std.testing.expect((try source.jfif()) == null);
    const adobe = (try source.adobe()) orelse return error.MissingAdobe;
    try std.testing.expectEqual(3, source.header.component_count);
    try std.testing.expectEqual(0, adobe.transform);
}
```

`jpeg.Source.Adobe` copies `version`, `flags0`, `flags1` and `transform`.
The reader preserves unknown transform codes and ignores any extra
bytes after these fields. Repeated declarations must agree on all four
values. A short record or a disagreement gives `InvalidAdobe`, the error
in `Source.Adobe.Error`.

The RGBA decoder's default `.automatic` color selection uses these rules.

| Components | Declaration | Interpretation |
| --- | --- | --- |
| 1 | Any | Grayscale |
| 3 | JFIF, optionally with Adobe transform 1 | YCbCr |
| 3 | Adobe alone, transform 0 or 1 | RGB for 0, YCbCr for 1 |
| 3 | Neither | Component identifiers `R`, `G`, `B` mean RGB. Numbers 1, 2, 3 mean YCbCr. |
| 4 | Adobe alone, transform 0 or 2 | Inverted CMYK for 0, YCCK for 2 |
| 4 | Neither | Direct CMYK |

CMYK represents cyan, magenta, yellow and black ink. In direct CMYK
zero means no ink. Inverted CMYK reverses that scale. YCCK stores
the first three channels using YCbCr and inverts the black channel.

JFIF with four components or with three components and an Adobe transform
other than 1 gives `ConflictingColorDeclarations`. An unrecognized
combination can give `UnsupportedColor`. When you know the layout, set
`jpeg.decode.RgbaOptions.color` explicitly. It must match the component
count. Applying an ICC profile is a separate step for your application.

## Assemble a color profile

A color profile describes how a device or color space represents colors.
JPEG can split one International Color Consortium (ICC) profile across
numbered APP2 records. There are three separate checks.

1. `try source.icc(limit)` checks fragment numbering and the combined
   profile size. It returns `null` when the picture has no ICC fragments.
2. `try chunks.assembleInto(buffer)` joins the fragments in sequence
   order. Alternatively, `try chunks.assembleAlloc(allocator)` allocates
   the exact space. Free that result with the same allocator.
3. `try wingman.icc.Profile.open(assembled, .{ .tags = 64 })` checks the profile
   structure. Choose a maximum number of tag records to inspect. This
   example allows 64. Keep the assembled bytes alive and unchanged
   while using the profile.

This test deliberately supplies four bytes that cannot form a valid
profile. It shows how to retry assembly with a larger buffer and where
the invalid contents are detected. For a complete two-fragment example
using allocated storage, see [assemble a profile from JPEG](icc.md#assemble-a-profile-from-jpeg).

```zig
const std = @import("std");
const wingman = @import("wingman");
const jpeg = wingman.jpeg;

test "separate JPEG fragment checks from ICC profile checks" {
    const allocator = std.testing.allocator;
    const bytes = try jpeg.encode.alloc(allocator, .{
        .width = 1,
        .height = 1,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &.{128} } }},
    }, .{ .metadata = .{ .icc_profile = "abcd" } });
    defer allocator.free(bytes);

    const source = try jpeg.Source.open(bytes, .{});
    try std.testing.expectError(error.MetadataLimitExceeded, source.icc(3));
    const chunks = (try source.icc(4)) orelse return error.MissingProfile;
    try std.testing.expectEqual(1, chunks.chunk_count);
    try std.testing.expectEqual(4, chunks.byte_count);

    var buffer: [5]u8 = @splat(0xaa);
    try std.testing.expectError(error.DestinationTooSmall, chunks.assembleInto(buffer[0..3]));
    try std.testing.expect(std.mem.allEqual(u8, &buffer, 0xaa));
    const assembled = try chunks.assembleInto(&buffer);
    try std.testing.expectEqualStrings("abcd", assembled);
    try std.testing.expectEqual(0xaa, buffer[4]);
    try std.testing.expectError(
        error.InvalidIcc,
        wingman.icc.Profile.open(assembled, .{ .tags = 64 }),
    );
}
```

`Source.IccChunks.source` borrows the original JPEG. `chunk_count` is
the number of fragments, from 1 to 255. `byte_count` is the exact
destination size. The fragments can occur in any order in the file.
You can release the JPEG after assembly if no other views still need it.

| Where the error occurs | What to check |
| --- | --- |
| `IccChunks.Error.InvalidIcc` | Fragment numbers must run from 1 through the declared count without gaps or duplicates. Each fragment must declare the same count. |
| `IccChunks.Error.MetadataLimitExceeded` | The combined profile data exceeds the byte limit passed to `icc`. Fragment headers are excluded. |
| `IccChunks.AssembleError.DestinationTooSmall` | Reserve at least `byte_count` bytes. |
| `IccChunks.AssembleError.OverlappingStorage` | The written prefix must be separate from the entire encoded picture. |
| `OutOfMemory` | The allocator could not supply the assembled bytes. |

Both `assembleInto` errors leave the destination unchanged. On success
only the returned prefix is written. If `Profile.open` later reports
`InvalidIcc`, check the [profile contents](icc.md#understand-errors-and-validation-limits).

## Write metadata

Pass `jpeg.encode.Metadata` in `jpeg.encode.Options.metadata`. The default
`.{}` supplies no optional records. Keep all supplied slices unchanged
until encoding finishes, including every use of a prepared encoder.

| Field | What to supply |
| --- | --- |
| `jfif` | Optional `encode.Metadata.Jfif` for eight-bit grayscale or YCbCr. Number components from 1 in frame order. The writer emits version 1.02. |
| `exif` | Up to 65,527 TIFF bytes. The writer adds the Exif signature. |
| `icc_profile` | Complete profile bytes. The writer splits them into at most 255 fragments of up to 65,519 bytes each. |
| `comments` | A list of byte slices. Each becomes a COM record of at most 65,533 bytes, in the supplied order. |

An empty Exif or ICC slice omits that record. The writer copies both
payloads without checking their internal structure.

`encode.Metadata.Jfif` defaults to `.aspect_ratio` with `horizontal_density`
and `vertical_density` both 1. Set `density_unit` and both nonzero counts
for a print size. Its optional `thumbnail` takes an
`encode.Metadata.Jfif.Thumbnail` with positive `width` and `height` and
exactly `width * height` RGB triples in `pixels`. The preview must fit
in the same APP0 record, leaving 65,519 bytes for RGB data.

`jpeg.ImageInput.color` selects the Adobe marker. The writer uses
transform 0 for `.rgb` and `.adobe_cmyk`, 1 for `.ycbcr` without JFIF,
and 2 for `.ycck`. It omits the marker for other cases.

Invalid field combinations and oversized records give `InvalidMetadata`.
Both [inspection](jpeg-inspection.md#set-inspection-limits) and writing
default to a 1 MiB metadata limit. Inspection counts APP and COM payloads.
The writer's `limits.maximum_metadata_bytes` also counts their marker
and length bytes. Exceeding either budget gives `MetadataLimitExceeded`.
