# JPEG

JPEG-1 compresses image components such as grayscale, RGB and YCbCr. The common
discrete cosine transform (DCT) processes store quantized frequencies from 8×8
blocks. A sequential scan carries a block's coefficients together. Progressive
scans can carry different frequency bands or refine coefficients over several
passes. Predictive JPEG stores differences from neighboring samples and can
recover every sample code. [JPEG-1 standard](https://www.w3.org/Graphics/JPEG/itu-t81.pdf).

Run `zig build jpeg-example` from the checkout root to read a two-pixel
crop of a grayscale picture. [Executable example](../examples/jpeg.zig).

| Task | Public API |
| --- | --- |
| Inspect one picture or the first picture in a larger span | `Source.open`, `Source.openPrefix` |
| Select metadata, thumbnails and indexed pictures | `Source.jfif`, `Source.adobe`, `Source.exif`, `Source.icc`, `Source.thumbnails`, `MultiPicture` |
| Recover native codes and sampling geometry | `decode.nativeAlloc` |
| Get a full or cropped RGBA image | `decode.rgbaAlloc`, `decode.rgbaInto` |
| Consume borrowed rows | `decode.RowReader`, `decode.StreamDecoder` |

## Inspect pictures

`Source.open` checks marker framing, dimensions, frame declarations and
scan component selectors without allocating. It requires the end-of-image
marker to end the input. Use `Source.openPrefix` when a container supplies
a suffix. The returned `source.bytes.len` includes the complete first picture.
Keep the bytes live and unchanged through every use of the source and its
derived views. Header dimensions, precision and counts are copied.
`Source.Limits.maximum_dimension` defaults to 4,096 samples per axis.
Raise it when opening larger pictures. Decode limits apply separately. A decode
checks tables, entropy and reconstruction.

Use `source.frames()` to inspect the individual frame declarations in a
hierarchy. Read display density with `source.jfif()` and the declared color
transform with `source.adobe()`. `source.exif()` opens a borrowed TIFF
directory for attributes such as orientation. Join the ICC color profile
fragments with `assembleAlloc` or `assembleInto` before passing the profile
to `wingman.icc.Profile.open`. [Source API](../src/jpeg/Source.zig).

`source.thumbnails()` visits JFIF, JFXX and Exif previews in application
order. Use `rgbAt` for a pixel in packed, palette or supported TIFF strip
storage. Use `decode.thumbnailAlloc` or `decode.thumbnailInto` for RGBA from
any supported preview, including embedded JPEG. Multi-Picture Format (MPF)
stores several JPEGs with an index, commonly in files with the MPO extension.
`MultiPicture.open` checks the index and its exact JPEG spans. `picture(index)`
borrows a selected picture for the ordinary decoder.
[Thumbnail API](../src/jpeg/Thumbnail.zig), [MPF API](../src/jpeg/MultiPicture.zig).

## Decode samples or pixels

`decode.nativeAlloc` returns unscaled component codes in frame order, with
their stored polarity and logical plane dimensions. Use `u8` for at most
eight-bit input or `u16` for any supported precision. The image owns the
sample allocation. Retire the borrowed plane views before calling
`deinit` with the original allocator.

Use `decode.rgbaAlloc` for owned, tightly packed pixels. `decode.rgbaInto`
fills the caller's disjoint buffer and preserves it on failure.
The returned view has the selected dimensions and pixel stride. Use
`view.row(y)` to borrow just the visible pixels in that row. A region is
a rectangle on the stored picture grid. Use a stride of zero for tightly
packed rows. Padding and spare capacity retain their contents.

A single-scan sequential Huffman picture can produce RGBA8 from a few
buffered rows of native samples. For caller storage, the decoder can
hold native sample planes, selected pixels or compact DCT blocks until
it accepts the whole picture. With a smaller scratch allowance it can
retain coefficients or samples for part of the scan and reconstruct
the rest by reading the validated scan again from a saved position.

`RgbaOptions.decode.limits` applies `maximum_source_pixels` to the entire
stored grid, including for a crop. `maximum_output_bytes` bounds the
addressed span of a native image or RGBA raster. `maximum_scratch_bytes`
bounds live temporary allocations. Caller pixels and fixed-size stack
state occupy separate storage. Each pass over a coded block,
including replay, uses the `maximum_unit_visits` work allowance.

```zig
const std = @import("std");
const wingman = @import("wingman");
const jpeg = wingman.jpeg;

pub fn decodeCrop(
    scratch_allocator: std.mem.Allocator,
    bytes: []const u8,
    region: wingman.ImageRegion,
    pixels: [][4]u8,
) !jpeg.decode.RgbaImage(u8).View {
    const source = try jpeg.Source.open(bytes, .{});
    return jpeg.decode.rgbaInto(u8, scratch_allocator, source, pixels, 0, .{ .region = region });
}
```

RGBA8 and RGBA16 normalize each channel to its full integer range and use
opaque alpha. Automatic color uses JFIF, Adobe or conventional component
identifiers. An explicit `color` choice interprets the declared component
order. The default `linear_extent` interpolates from sample centers
based on each plane's logical width and height. `linear_sampling` and
`nearest` use the declared sampling ratios to place those centers.
Apply Exif orientation and color profile conversion
separately when displaying the image. [Decode API](../src/jpeg/decode.zig).

## Consume rows

`decode.RowReader.open` validates and reconstructs the complete source before
it returns. The reader owns the native planes and reuses an RGBA row buffer.
Each row reports its first column and line on the stored grid. Use that view
before the next call to `next`, and release the reader with the same allocator.
`maximum_row_bytes` bounds each borrowed row from either row API.

For disposable input, initialize a `decode.StreamDecoder` with `.{}` and
call `reset`. Offer a slice to `step` and retire the reported `consumed` prefix
after each successful call. Resubmit any suffix. Set `final` when the offered
bytes reach physical EOF, including for an empty final fragment. The decoder
reconstructs scans as bytes arrive and lends rows after the end-of-image
marker. Copy each row before advancing if you need to keep it. Continue
with empty input when draining rows. Use the copies as verified output
after the `.complete` event confirms EOF. A failed `reset` preserves active
progress and backing. After `cancel`, steps return `.canceled` with zero
bytes consumed until reset. Set `height_capacity` to reserve more rows
for an unknown or revised height.
[Fragment API](../src/jpeg/StreamDecoder.zig).

## Supported processes and limits

| Process | Supported input |
| --- | --- |
| Baseline DCT | Eight-bit Huffman |
| Extended sequential and progressive DCT | 8 or 12 bits, Huffman or arithmetic |
| Predictive JPEG | 2–16 bits, Huffman or arithmetic |
| Hierarchical JPEG | Initial frames and DCT or predictive corrections |

Pixel decoding supports up to four components. Two-component pictures use
native output. RGBA supports grayscale, RGB, YCbCr, CMYK and Adobe YCCK.
Progressive pixel output represents the completed image.

For abbreviated JPEG, use `decode.Tables.open` to copy quantizers and
Huffman definitions from a tables-only stream. Supply that set through
`decode.Options`. Complete decoding publishes replacements on success,
and fragmented decoding publishes them at verified EOF. Keep that storage
exclusive and disjoint during the operation. Restart intervals and
arithmetic conditioning start fresh at the beginning of each picture.

`Source.Limits` bounds encoded bytes, dimensions, markers and metadata.
Decode limits bound stored pixels, raster bytes, row bytes, temporary
allocations and coded unit visits. Use the copied header geometry to
choose application limits before allocating output.
