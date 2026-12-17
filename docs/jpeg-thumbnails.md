# Read a JPEG thumbnail

A thumbnail is a small preview stored inside the main picture. A gallery
can show it without decoding the full photograph. A JPEG can have several
previews or none at all. If the file contains an index of complete JPEGs,
see [selecting an indexed picture](jpeg-multipicture.md).

| Task | Where to start |
| --- | --- |
| Find previews and check their dimensions | [Walk the thumbnails](#walk-the-thumbnails) with `source.thumbnails(.{})`. |
| Sample one uncompressed pixel | Call `thumbnail.rgbAt(x, y)`. |
| Get RGBA pixels for any supported preview | [Decode a thumbnail](#decode-an-embedded-jpeg) with `jpeg.decode.thumbnailAlloc` or `thumbnailInto`. |
| Limit the size of embedded pictures | [Choose limits](#choose-limits) before starting the search. |

## Walk the thumbnails

Start with a [JPEG source](jpeg-inspection.md). Each call to
`source.thumbnails(.{})` creates a fresh `jpeg.Source.Thumbnail.Iterator`.
Call `try previews.next()` until it returns `null`. Previews arrive in
file order. Check `size()` to choose one that suits your display.

This example saves a two-pixel preview inside a grayscale JPEG. The
preview has its own colors. It reads one RGB pixel directly, then
decodes just that pixel into a buffer with four 16-bit channels.

Run the examples with the [Zig 0.17.0 package setup](../README.md#use-it-in-a-project).

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "select the second pixel of an inline preview" {
    const allocator = std.testing.allocator;
    const bytes = try jpeg.encode.alloc(allocator, .{
        .width = 3,
        .height = 1,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &.{ 0, 128, 255 } } }},
    }, .{ .metadata = .{ .jfif = .{ .thumbnail = .{
        .width = 2,
        .height = 1,
        .pixels = &.{ .{ 255, 0, 0 }, .{ 0, 128, 255 } },
    } } } });
    defer allocator.free(bytes);

    const source = try jpeg.Source.open(bytes, .{});
    var previews = source.thumbnails(.{});
    const preview = (try previews.next()) orelse return error.MissingPreview;
    try std.testing.expectEqual(.jfif, preview.origin);
    try std.testing.expectEqual(2, preview.size().width);
    try std.testing.expect((try previews.next()) == null);

    const rgb = preview.rgbAt(1, 0) orelse return error.MissingPixel;
    try std.testing.expectEqual([3]u8{ 0, 128, 255 }, rgb);
    try std.testing.expect(preview.rgbAt(2, 0) == null);

    var pixels: [1][4]u16 = undefined;
    const view = try jpeg.decode.thumbnailInto(u16, allocator, preview, &pixels, 0, .{
        .region = .{ .x = 1, .y = 0, .width = 1, .height = 1 },
    });
    try std.testing.expectEqual([4]u16{ 0, 128 * 257, 65535, 65535 }, view.pixels[0]);
}
```

Each `Source.Thumbnail` borrows the original picture through `parent_bytes`.
Keep that JPEG alive and unchanged while using a thumbnail or its iterator.
Advancing the iterator leaves earlier results usable. The iterator and
the borrowed previews need no cleanup.

### Find out where a preview came from

`thumbnail.origin` (`Thumbnail.Origin`) tells you which record supplied
the preview. `thumbnail.storage` (`Thumbnail.Storage`) tells you how the
pixels are represented.

| Origin | Where it appears | Possible storage |
| --- | --- | --- |
| `.jfif` | Inside the [JFIF density record](jpeg-metadata.md#interpret-the-jfif-fields) | `.rgb` |
| `.jfxx` | An extension immediately after JFIF 1.02 or another such extension | `.jpeg`, `.indexed`, `.rgb` |
| `.exif` | In the [Exif thumbnail directory](exif-thumbnails.md#choose-a-decoder) | `.jpeg`, `.tiff` |

JFIF and JFXX use JPEG application records called APP0. Exif uses APP1.
A JFIF record can introduce extensions even if it has no inline preview.

### Choose how to read the pixels

`thumbnail.size()` returns a copied `Thumbnail.Size` with `width` and
`height` in stored pixels. Coordinates start at zero in the top left
of this preview, before any display rotation. `rgbAt` returns a copy of
three eight-bit values in red, green, blue order. It returns `null` for
coordinates outside the preview and for all `.jpeg` storage.

| Storage | What the value contains |
| --- | --- |
| `.rgb` | `Thumbnail.Rgb` holds `width`, `height` and `pixels`, one RGB triple per pixel, row by row without padding. |
| `.indexed` | `Thumbnail.Indexed` holds `width`, `height`, a 256-color `palette` and a byte per pixel in `indices`. Each byte selects one RGB triple. |
| `.tiff` | An `exif.ThumbnailRaster` reads [uncompressed RGB or YCbCr strips](exif-thumbnails.md#read-strips-and-pixels). |
| `.jpeg` | A `jpeg.Source` with its own header and metadata. Decode this picture to check its compressed pixels. |

## Decode an embedded JPEG

A compressed preview is itself a JPEG. The following test makes a
one-pixel JPEG and inserts it in a JFXX extension. When reading an
existing file, start at `Source.open`. The helper at the end only
builds the example file.

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "decode a JPEG stored inside another JPEG" {
    const allocator = std.testing.allocator;
    const bytes = try pictureWithPreview(allocator);
    defer allocator.free(bytes);

    const source = try jpeg.Source.open(bytes, .{});
    var previews = source.thumbnails(.{});
    const preview = (try previews.next()) orelse return error.MissingPreview;
    try std.testing.expectEqual(.jfxx, preview.origin);
    try std.testing.expect(preview.storage == .jpeg);
    try std.testing.expect(preview.rgbAt(0, 0) == null);

    var image = try jpeg.decode.thumbnailAlloc(u8, allocator, preview, .{});
    defer image.deinit(allocator);
    try std.testing.expectEqual([4]u8{ 80, 80, 80, 255 }, image.pixels[0]);
}

fn pictureWithPreview(allocator: std.mem.Allocator) ![]u8 {
    const small = try jpeg.encode.alloc(allocator, .{
        .width = 1,
        .height = 1,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &.{80} } }},
    }, .{ .coding = .{ .predictive = .{} } });
    defer allocator.free(small);
    const parent = try jpeg.encode.alloc(allocator, .{
        .width = 2,
        .height = 1,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &.{ 0, 160 } } }},
    }, .{ .metadata = .{ .jfif = .{} } });
    defer allocator.free(parent);

    // Skip the start marker and the writer's JFIF record.
    const after_jfif = 4 + @as(usize, std.mem.readInt(u16, parent[4..6], .big));
    var extension = [_]u8{ 0xff, 0xe0, 0, 0, 'J', 'F', 'X', 'X', 0, 0x10 };
    std.mem.writeInt(u16, extension[2..4], @intCast(8 + small.len), .big);
    return std.mem.concat(allocator, u8, &.{
        parent[0..after_jfif], &extension, small, parent[after_jfif..],
    });
}
```

Both thumbnail decoders take `jpeg.decode.RgbaOptions`. Leave `region`
at `null` for the whole preview. Use an [image region](image-region.md)
to crop it. An embedded JPEG uses the usual [JPEG color rules](jpeg-metadata.md#interpret-the-color-channels)
and decoding limits. Uncompressed previews accept `.automatic` or `.rgb`
for `color`. They use opaque alpha and multiply each eight-bit channel
by 257 for `u16` output.

- `thumbnailAlloc(Channel, allocator, thumbnail, options)` returns an
  owned `RgbaImage(Channel)` that can outlive the JPEG. Call
  `image.deinit(allocator)` after the last use.
- `thumbnailInto(Channel, scratch_allocator, thumbnail, destination, stride, options)`
  returns an `RgbaImage(Channel).View` borrowing your destination. Use
  `u8` or `u16` for `Channel` in either call. Embedded JPEGs can require
  temporary allocations.

Count `stride` in pixels between row starts. Zero packs the rows together.
For a nonzero stride, reserve at least `(height - 1) * stride + width`
pixels for the selected rectangle. `view.row(y)` skips padding. Keep
output, the parent JPEG and reusable coding tables separate. Failure
leaves the destination unchanged. Success preserves padding and spare
capacity.

## Choose limits

Pass `jpeg.Source.Thumbnail.Options` to `source.thumbnails`. The parent
picture already passed its own [inspection limits](jpeg-inspection.md#set-inspection-limits).

| Field | What it controls |
| --- | --- |
| `image` | `jpeg.Source.Limits` for each embedded JPEG. `maximum_dimension` also applies to uncompressed previews. Its default is 4,096 pixels per axis. |
| `metadata` | [Exif directory and entry limits](exif.md#bound-each-traversal) for the embedded TIFF data. |
| `raster` | [Strip limits and YCbCr color defaults](exif-thumbnails.md#check-the-layout) for uncompressed TIFF previews. |

The iterator manages `parent`, `options`, the `records` cursor and the
`jfxx_allowed` and `saw_exif` flags. After an error, `failure` holds
that error and `next` keeps returning it. Start a new search to try
different limits. To check for malformed later records, keep reading
until `null` even after finding a usable preview.

| Failure | What to check |
| --- | --- |
| `InvalidThumbnail` | A JFXX extension is misplaced, too short or has inconsistent dimensions or data length. |
| `UnsupportedThumbnail` | The JFXX storage code is unknown. Wingman reads JPEG (0x10), indexed color (0x11) and RGB (0x13). |
| `InvalidJfif`, `InvalidExif`, `UnsupportedExif` | Check the parent record and the [Exif layout](exif-thumbnails.md#check-the-layout). A second Exif declaration fails the search. |
| `InvalidImageExtent` | The uncompressed Exif preview declares a width or height of zero. |
| `DimensionBudgetExceeded` | Check the preview's own dimensions against `options.image.maximum_dimension`. |

`Thumbnail.Error` also includes embedded JPEG and Exif reader errors.
Decoding can still fail after selection. `decode.AllocError` covers
decode and allocation failures. `decode.IntoError` also includes
`DestinationTooSmall`. Check for `InvalidStride`, `OverlappingStorage`
and `UnsupportedColor` when supplying buffers or explicit color choices.
