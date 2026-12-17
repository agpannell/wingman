# Read and write PNG metadata

Metadata describes a picture without changing its pixels. For example, a
printer can use the pixel density to choose a physical size, and a gallery
can show a caption without decoding the picture.

| What do you need? | Where to start |
| --- | --- |
| Find out whether a record exists | Check `source.metadata_presence` after [opening the PNG](png-inspection.md). |
| Read a density, color declaration or camera record | Call `try source.metadata().read(.{})`. |
| Find every caption, including translations | [Walk the text records](#read-every-caption). |
| Save these details with a picture | [Fill in the encoder's metadata input](#write-metadata). |
| Inspect a record Wingman does not interpret | [Read the original chunks](png-chunks.md). |

## Read a picture's print density

A PNG can say how many pixels fit into one metre. At 3780 pixels per metre,
a picture 378 pixels wide would print 10 cm across. Here we save the same
density on a single pixel to keep the example small.

Run the examples with the [Zig 0.17.0 package setup](../README.md#use-it-in-a-project).

```zig
const std = @import("std");
const png = @import("wingman").png;

test "read print density and the preferred color declaration" {
    const allocator = std.testing.allocator;
    const input = try png.ImageInput.rgba8(&.{ 1, 2, 3, 255 }, 1, 1);
    const attributes: png.Metadata.Input = .{
        .physical = .{ .x = 3780, .y = 3780, .metres = true },
        .gamma = 45455,
        .srgb_intent = 0,
    };
    const bytes = try png.encode.alloc(allocator, input, .{ .metadata = attributes });
    defer allocator.free(bytes);

    const source = try png.Source.open(bytes, .{});
    try std.testing.expect(source.metadata_presence.physical);

    const reader = source.metadata();
    try std.testing.expectError(error.MetadataLimitExceeded, reader.read(.{
        .maximum_records = source.record_count - 1,
    }));
    const details = try reader.read(.{});
    const density = details.physical orelse return error.MissingDensity;
    try std.testing.expect(density.metres);
    try std.testing.expectEqual(3780, density.x);
    try std.testing.expectEqual(png.Metadata.ColorSource.srgb, details.colorSource());
}
```

`Metadata.Presence` has one boolean for each field listed below, plus
`text` for any text record. Each defaults to false. A true flag means
the file contains that kind of record. [Its value can still be invalid](#handle-invalid-metadata).

`source.metadata()` gives you a `Metadata.Reader`. It borrows the complete
PNG in `source` and uses the image's `bit_depth` and `color_type` to check
channel precision. Neither the reader nor its results need cleanup.
`read` returns a `png.Metadata` with `null` for each missing field.
Numbers and fixed arrays are copies. Keep the PNG alive and unchanged while
using the reader, an iterator or any returned slice.

### Size, precision and animation

| Field | PNG chunk | How to use it |
| --- | --- | --- |
| `physical` | pHYs | `Metadata.Physical.x` and `y` give horizontal and vertical pixels per unit. If `metres` is false, only their ratio is known. Check for zeros before dividing. |
| `significant_bits` | sBIT | Each byte says how many high bits of a channel came from the original picture. For example, 5 means the original had 32 levels. |
| `animation` | acTL | `Metadata.AnimationInfo.frame_count` counts the animation frames, excluding any separate poster. `play_count` is the number of complete plays, with zero for endless looping. |

Significant bit counts follow the stored channel order, including alpha
when present. Each is between 1 and the stored bit depth. For indexed
pictures, the three counts describe red, green and blue in the palette,
each from 1 to 8.

The frame count must be positive. Use [`AnimationSource.open`](png-playback.md#inspect-the-animation)
to check the sequence of frames before playing the animation.

### Color and brightness

The same numbers can look different on different displays. A color
declaration explains how the author intended those numbers to look.
`details.colorSource()` returns the first applicable `Metadata.ColorSource`
in this table. Your application decides which declarations it understands
and whether to convert the pixels.

| Result | Field and chunk | Meaning |
| --- | --- | --- |
| `.cicp` | `cicp` (cICP) | Numeric codes for the colors, brightness response and sample range. |
| `.icc` | `icc_profile` (iCCP) | A compressed profile describing how to interpret the picture's colors. |
| `.srgb` | `srgb_intent` (sRGB) | Standard RGB with a preference for mapping colors to another device. |
| `.gamma_chromaticities` | `gamma` (gAMA) or `chromaticities` (cHRM) | A brightness curve, color coordinates or both. |
| `.unspecified` | None of these | The application chooses a fallback. |

Divide `gamma` by 100000 to get the image gamma. Zero is invalid.
`chromaticities` holds eight numbers on the same scale, one x and y
pair each for white, red, green and blue. The four sRGB rendering intents
are perceptual (0), relative colorimetric (1), saturation (2) and
absolute colorimetric (3).

`Metadata.Cicp.primaries` and `transfer` are H.273 codes for the primary
colors and the relationship between stored values and light. Wingman
preserves unknown codes. `matrix` must be zero for PNG. A false
`full_range` declares a narrower range of values. Reading it leaves the
sample values alone.

Two further records help a display reproduce bright scenes. Brightness
here is luminance, measured in candelas per square metre (cd/m²).
Divide stored luminance values by 10000. For example, 10000000 means
1000 cd/m².

- `mastering_display` (mDCV) describes the display used to prepare the
  picture. It requires `cicp`. `Metadata.MasteringDisplay.primaries`
  holds three xy pairs in file order (largest x, largest y, remaining
  primary). `white_point` is another xy pair. Divide each coordinate
  by 50000. `minimum_luminance` and `maximum_luminance` give the display
  limits. Zero for the maximum can indicate an unknown value.
- `content_light` (cLLI) describes the picture itself.
  `Metadata.ContentLight.maximum_content` is the brightest pixel across
  all frames. `maximum_frame_average` is the brightest whole frame
  after averaging its pixels. Zero means unknown for either field.

The [PNG specification](https://www.w3.org/TR/2025/REC-png-3-20250624/)
defines the color codes, units and rendering intents.

### Embedded profiles and camera settings

- `icc_profile` is a `Metadata.CompressedProfile`. Its `name` is a PNG
  keyword and `data` holds compressed bytes. Call
  `try profile.expandInto(destination, workspace)` and pass the returned
  slice to [`wingman.icc.Profile.open`](icc.md#expand-a-profile-from-png).
  Expansion checks the compressed stream. Opening the profile checks
  its own structure. Keep the expanded bytes intact while using the profile.
- `exif_payload` (eXIf) starts directly with a TIFF header. Pass it to
  [`wingman.exif.Metadata.open`](exif.md#read-the-stored-orientation)
  to inspect camera settings or find the intended orientation. Leave off
  the JPEG Exif prefix when writing. Your application decides whether to
  rotate the image.

## Read every caption

Several records can share a keyword. Use `reader.texts` to see them in
file order. Here the first description is ready to use. The second needs
space to expand the French text.

```zig
const std = @import("std");
const wingman = @import("wingman");
const png = wingman.png;

test "read two descriptions and retry a compressed one" {
    const allocator = std.testing.allocator;
    const input = try png.ImageInput.rgba8(&.{ 0, 0, 255, 255 }, 1, 1);
    const bytes = try png.encode.alloc(allocator, input, .{ .metadata = .{
        .texts = &.{
            .{ .keyword = "Description", .data = "Blue", .encoding = .latin1 },
            .{
                .keyword = "Description",
                .data = "Bleu ☃",
                .language = "fr",
                .translated_keyword = "Description",
                .compress = true,
            },
        },
    } });
    defer allocator.free(bytes);

    const source = try png.Source.open(bytes, .{});
    var records = source.metadata().texts(.{});
    const first = try records.next() orelse return error.MissingText;
    try std.testing.expect(!first.compressed and !first.utf8);
    try std.testing.expectEqualStrings("Blue", first.data);

    const second = try records.next() orelse return error.MissingText;
    try std.testing.expect(second.compressed and second.utf8);
    try std.testing.expectEqualStrings(first.keyword, second.keyword);
    try std.testing.expectEqualStrings("fr", second.language);

    const workspace = try wingman.deflate.decode.Workspace.create(allocator);
    defer workspace.destroy(allocator);
    var buffer: [64]u8 = undefined;
    try std.testing.expectError(error.OutputTooSmall, second.expandInto(buffer[0..1], workspace));
    try std.testing.expectEqualStrings("Bleu ☃", try second.expandInto(&buffer, workspace));
    try std.testing.expectEqual(null, try records.next());
}
```

`Metadata.Reader.TextIterator` manages its own `chunks` cursor.
Each `try records.next()` returns a `Metadata.Text` or `null` at the
end. `keyword` identifies the topic. `language` and `translated_keyword`
are empty when omitted. `utf8` and `compressed` tell you how to read `data`.

| Chunk | `utf8` | `compressed` | Contents of `data` |
| --- | --- | --- | --- |
| tEXt | false | false | Latin-1 bytes |
| zTXt | false | true | Compressed Latin-1 bytes |
| iTXt | true | Either | Plain or compressed UTF-8 bytes |

`Text.expandInto` also works on plain text by copying it. Latin-1 uses
one byte per character. Convert it yourself if your application needs
UTF-8. Plain text is checked as the reader encounters it. Compressed
text is checked after expansion. Neither may contain a zero byte.

For both text and profiles, keep the PNG, destination and workspace
separate. Only use the returned prefix of the destination after success.
An error may leave partial output. Reuse the workspace across records
and copy any result you need to keep before reusing its destination.

## Bound the work

Opening a PNG and reading its metadata have separate limits.
[Source options](png-inspection.md) cover the file as a whole. Each
call to `read` or `texts` starts again with its own `Metadata.Limits`.

| Limit | Default | What counts |
| --- | --- | --- |
| `maximum_records` | 4096 | Every visited chunk, including the header, each image data chunk and the end marker. |
| `maximum_bytes` | 16 MiB | Combined payloads of selected records, including names, flags and separators. Compressed data counts at its stored size. |

`read` checks all supported attributes and text records, but leaves
text retrieval to `texts`. The iterator counts only text toward its byte
limit. Neither operation expands compressed data. Choose a separate
maximum expanded size by limiting the destination you pass to `expandInto`.

## Handle invalid metadata

A checksum helps detect accidental changes to a record.
It cannot tell you whether the value makes sense. This example inserts
a zero gamma with a valid checksum and still recovers the pixel.

```zig
const std = @import("std");
const png = @import("wingman").png;

test "recover the picture when gamma is invalid" {
    const allocator = std.testing.allocator;
    const pixels = [_]u8{ 20, 40, 60, 255 };
    const input = try png.ImageInput.rgba8(&pixels, 1, 1);
    const original = try png.encode.alloc(allocator, input, .{});
    defer allocator.free(original);

    const bad: png.Chunk = .{ .name = "gAMA".*, .data = &.{ 0, 0, 0, 0 } };
    const edited = try allocator.alloc(u8, original.len + try bad.byteCount());
    defer allocator.free(edited);
    // Insert the record after the 8-byte signature and 25-byte header chunk.
    @memcpy(edited[0..33], original[0..33]);
    const written = try bad.writeInto(edited[33..]);
    @memcpy(edited[33 + written.len ..], original[33..]);

    const source = try png.Source.open(edited, .{});
    try std.testing.expect(source.metadata_presence.gamma);
    const reader = source.metadata();
    try std.testing.expectError(error.InvalidPngMetadata, reader.read(.{}));
    var texts = reader.texts(.{});
    try std.testing.expectEqual(null, try texts.next());

    var image = try png.decode.rgbaAlloc(u8, allocator, edited, .{});
    defer image.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &pixels, image.texels);
}
```

`read` accepts each supported non-text attribute once before image data.
Only physical density, Exif and animation control may follow a palette.
The text iterator skips non-text attributes, so it can still find captions
if one of those attributes is malformed.

| `Metadata.Error` | What to do |
| --- | --- |
| `InvalidPngMetadata` | Check field values, placement, duplicate attributes and text encoding. |
| `UnsupportedPngMetadata` | Compressed records require method zero. The method byte is ignored for plain iTXt. |
| `MetadataLimitExceeded` | Start a fresh query with a larger limit if your budget allows. |
| `OutputTooSmall` | Retry the same record with more destination space or skip it. |
| `InvalidStream` | Discard the expansion. The compressed data, checksum or end of stream failed validation. |
| `OverlappingStorage` | Provide separate storage for the input, output and workspace. |

The error set includes [DEFLATE decoder errors](deflate-reference.md#error-names).
Opening the PNG, interpreting an embedded profile and reading Exif have
their own errors.

## Write metadata

Pass `png.Metadata.Input` as `.metadata` in `png.encode.Options` or
`png.encode.animation.Options`. Optional attributes default to `null` and
`texts` defaults to empty. Keep all borrowed data unchanged until encoding
finishes. The encoder writes metadata before the image data.

- Use the same values and units as the reader for density, color and
  precision. Four-byte PNG integers can be at most 2147483647. Animation
  controls come from the [animation input](png-animation-encoding.md#describe-one-frame).
- Choose an ICC profile or sRGB. The reader accepts files with both and
  gives ICC priority. With sRGB, any supplied gamma must be 45455 and
  any supplied chromaticities must be
  `.{ 31270, 32900, 64000, 33000, 30000, 60000, 15000, 6000 }`.
- For `icc_profile`, supply `Metadata.Input.IccProfile.name` and raw
  uncompressed `bytes`. The encoder checks ICC v2/v4 storage and expects
  `GRAY` for grayscale or `"RGB "` (including the space) for color.
  For `exif_payload`, it checks the main chain of TIFF directories.
- For each `Metadata.Input.Text`, provide a `keyword` and uncompressed
  `data`. Choose `encoding` (default `.utf8` or explicit `.latin1`) and
  `compress` (default false) using the chunk table above. Compression
  uses the image encoder's settings.
- Keywords and profile names take 1–79 printable Latin-1 bytes (32–126
  or 161–255). Use single spaces between words and none at either end.
  Only UTF-8 records can include a `language` or a `translated_keyword`.
  Both default to empty. A translation must be UTF-8. Language tags such
  as `fr-CA` keep their case. Wingman checks RFC 5646 syntax and leaves
  registry checks to the application.

The [encoder](png.md#encode) checks its metadata byte budget separately
for input and encoded payloads. Its record budget also covers ICC tags
and Exif directory headers and entries. If encoding fails with `InvalidIcc`
or `UnsupportedIcc`, check the [profile size, signature and version](icc.md#understand-errors-and-validation-limits).
For `InvalidExif` or `UnsupportedExif`, check the [TIFF header and directories](exif.md#storage-and-errors).
Validate the uncompressed bytes you passed to the encoder.
