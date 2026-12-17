# Inspect a PNG and read its pixels

A PNG consists of a signature followed by named records called *chunks*.
The header chunk (IHDR) describes the picture. Image data chunks (IDAT)
carry compressed rows. The end chunk (IEND) marks the end of the file.

Start with the [two-pixel round trip](png.md#inspect-and-decode) for a complete
example. Choose how much of the file to read based on what you need to know.

| Question | Call |
| --- | --- |
| What layout does IHDR describe? | `try png.Header.fromIhdr(data, maximum_source_extent)` |
| Does the file have a supported structure? | `try png.Source.open(encoded, .{})` |
| Can I reconstruct the default picture? | `try png.decode.rgbaAlloc(u8, allocator, encoded, .{})` |

## Check the file structure

`Source.open` checks the PNG signature, chunk boundaries, checksums, ordering
and supported sample layout. Pass the complete file ending at IEND, with no
extra bytes. A chunk checksum (CRC) covers its name and payload. Even a
correct checksum can describe unusable data.

This test builds a one-pixel file using [the chunk writer](png-chunks.md#write-one-chunk).
The writer computes a valid CRC for every chunk. The two zero bytes in IDAT
cannot start a valid [zlib stream](zlib.md), so opening succeeds and decoding
fails.

Run the examples with the [Zig 0.17.0 package setup](../README.md#use-it-in-a-project).

```zig
const std = @import("std");
const png = @import("wingman").png;

test "valid chunk checksums can enclose unreadable pixels" {
    const ihdr = [_]u8{
        0, 0, 0, 1, // Width
        0, 0, 0, 1, // Height
        8, 6, 0, 0, 0, // Eight-bit RGBA, sequential rows
    };
    const header = try png.Header.fromIhdr(&ihdr, 4096);
    try std.testing.expectEqual(4, header.channel_count);

    const chunks = [_]png.Chunk{
        .{ .name = "IHDR".*, .data = &ihdr },
        .{ .name = "IDAT".*, .data = &.{ 0, 0 } },
        .{ .name = "IEND".*, .data = &.{} },
    };
    var bytes: [64]u8 = undefined;
    const signature = [_]u8{ 137, 80, 78, 71, 13, 10, 26, 10 };
    @memcpy(bytes[0..8], &signature);
    var used: usize = signature.len;
    for (chunks) |chunk| {
        const written = try chunk.writeInto(bytes[used..]);
        used += written.len;
    }

    const encoded = bytes[0..used];
    const source = try png.Source.open(encoded, .{});
    try std.testing.expectEqual(3, source.record_count);
    try std.testing.expectEqual(header.width, source.width);
    try std.testing.expectError(
        error.InvalidPng,
        png.decode.rgbaAlloc(u8, std.testing.allocator, encoded, .{}),
    );
}
```

`Header.fromIhdr` takes only the payload. Omit the length, name and checksum.
It checks dimensions and the combination of depth, color type, compression,
filter and interlace methods. It cannot check the surrounding file.

## Read the stored layout

`source.header()` copies the following fields into a `png.Header`. Both the
header and `png.Source` expose them. Keep the fields unchanged when using
them to plan a decode.

| Field | Meaning |
| --- | --- |
| `width`, `height` | Stored dimensions in pixels, before any display rotation. |
| `bit_depth` | Bits per channel, or per palette index. |
| `color_type` | The numeric layout code in the table below. |
| `channel_count` | Stored samples per pixel. An index counts as one sample. |
| `interlace_method` | 0 for rows in order, 1 for Adam7. |
| `bits_per_pixel` | `bit_depth` times `channel_count`. |
| `packed_row_bytes` | Bytes in a full-width row, rounded up, excluding its filter byte. |
| `filtered_byte_count` | Total decompressed bytes, including a filter byte for each pass row. |
| `metadata_presence` | Copied `Metadata.Presence` flags. All are false for IHDR alone. |

| Code | Stored pixel | Channels | Allowed bit depths |
| --- | --- | --- | --- |
| 0 | Grayscale | 1 | 1, 2, 4, 8, 16 |
| 2 | Red, green, blue | 3 | 8, 16 |
| 3 | Palette index | 1 | 1, 2, 4, 8 |
| 4 | Grayscale and alpha | 2 | 8, 16 |
| 6 | Red, green, blue and alpha | 4 | 8, 16 |

A filter uses nearby samples to make a row easier to compress. In sequential
images, `filtered_byte_count` equals `(packed_row_bytes + 1) * height`.
Adam7 distributes pixels over seven passes. Each pass packs its own rows,
so use the reported total. Neither count gives the size of the RGBA output.

### What stays in the source

`Source` borrows the original file. Keep it alive and unchanged through the
last use of any source copy, iterator, reader or borrowed payload. No cleanup
is required. A copied `Header` retains no reference to the file.

| Additional `Source` fields | Meaning |
| --- | --- |
| `canvas_width`, `canvas_height` | Full picture dimensions even for a smaller APNG frame. |
| `palette` | Borrowed RGB triples for indexed color. Suggested RGB palettes are ignored. |
| `palette_alpha` | Borrowed opacity values. Palette entries without one are opaque. |
| `transparent_gray`, `transparent_rgb` | Optional grayscale or RGB value to make transparent. |
| `record_count` | Chunks in the complete file, including IEND. |
| `metadata_bytes` | Ancillary payload bytes. Only the sequence number counts for each fdAT. |
| `image_data` | Internal locations of compressed data. Leave these to Wingman. |

An *ancillary* chunk carries extra information beyond the basic picture.
Use [`source.metadata()`](png-metadata.md) to read selected values.
A presence flag alone says only that a declaration was seen.
[`source.chunks()`](png-chunks.md#read-a-record) visits the entire file,
even on a frame view. Each iterator rechecks boundaries and checksums.

For reusable buffers, call [`source.decodeRgbaInto`](png-buffers.md#prepare-once-and-decode-twice).
For a crop, use [`source.regionRequirements` and `source.decodeRegionInto`](png.md#decode-a-crop)
or [`source.rowReader`](png-rows.md). The copied header also
supports [crop planning](png-buffers.md#plan-a-crop) with
`header.regionRequirements(Sample, rectangle, options)`. Its
`Header.RegionOptions` requires `encoded_bytes` for the complete file and
accepts `limits` (default `.{}`). Use zero for the byte count only if you
account for input separately. The header cannot recheck chunk and metadata
counts. A source retains those counts for later limits.

## Choose the output precision

Both allocating calls take the **encoded bytes** and `decode.Options`.
They check the default picture's compressed stream, checksum, expanded length,
filters and palette policy. They release partial allocations on failure.

- `decode.rgbaAlloc(Sample, allocator, encoded, options)` can turn temporary
  storage into the result when the scratch budget allows, avoiding another pass.
- `decode.rgbaAllocWithScratch(Sample, output_allocator, scratch_allocator, encoded, options)`
  reads the rows again into separate output. It releases temporary storage
  before returning, even when you supply the same allocator twice.

Use `u8` for channels from 0 through 255. This keeps only the high byte of
a 16-bit value. Use `u16` to keep all 16 bits or scale smaller samples to
0 through 65535. The test below shows why two different reds can look
identical in byte output. It also checks the exact output and work limits.

```zig
const std = @import("std");
const png = @import("wingman").png;

test "keep the low bits of red and budget the result" {
    const allocator = std.testing.allocator;
    const pixels = [_]u16{ 0x1200, 0, 0, 65535, 0x12ff, 0, 0, 65535 };
    const input = try png.ImageInput.rgba16(&pixels, 2, 1);
    const encoded = try png.encode.alloc(allocator, input, .{});
    defer allocator.free(encoded);

    var bytes = try png.decode.rgbaAlloc(u8, allocator, encoded, .{});
    defer bytes.deinit(allocator);
    try std.testing.expectEqual(16, bytes.encoded_bit_depth);
    try std.testing.expectEqual(0x12, bytes.texels[0]);
    try std.testing.expectEqual(0x12, bytes.texels[4]);

    const source = try png.Source.open(encoded, .{});
    const work = encoded.len + 4 * source.filtered_byte_count;
    var options: png.decode.Options = .{
        .limits = .{ .maximum_output_bytes = 15, .maximum_work_units = work },
    };
    try std.testing.expectError(
        error.OutputBudgetExceeded,
        png.decode.rgbaAlloc(u16, allocator, encoded, options),
    );
    options.limits.maximum_output_bytes = 16;
    var words = try png.decode.rgbaAllocWithScratch(u16, allocator, allocator, encoded, options);
    defer words.deinit(allocator);
    try std.testing.expectEqualSlices(u16, &pixels, words.texels);
}
```

### Read and release the result

`png.DecodedImage(Sample)` owns its pixels independently of the input. It
retains no allocator. Call `image.deinit(output_allocator)` once, using the
allocator that produced the output. Copies share that allocation. All copies
and pixel slices become invalid together.

| Field | Meaning |
| --- | --- |
| `width`, `height` | Dimensions in pixels on the stored grid. |
| `texels` | Tightly packed RGBA samples, four per pixel, in top-to-bottom row order. |
| `encoded_bit_depth`, `encoded_color_type` | Original layout before expansion to RGBA. |
| `metadata_presence` | Flags only. Read payloads from the original `Source`. |
| `allocation` (`u16` only) | Backing bytes including alignment padding. Release via `deinit`. |

For in-bounds coordinates of type `usize`, the red sample starts at
`4 * (y * width + x)` with the width converted to `usize`. Grayscale expands
to equal red, green and blue. Transparency keys are compared at the original
precision before scaling. Alpha stays separate, so the decoder never multiplies
the color values by opacity. It applies no gamma, color profile or orientation
transform.

`decode.Options.palette_index_policy` takes a `decode.PaletteIndexPolicy`.
For an index outside the palette, `.opaque_black` (default) gives black at
full opacity. Choose `.reject` to return `InvalidPng` instead.

## Set resource limits

`Source.Options` and `decode.Options` both take `maximum_encoded_bytes`
(default `std.math.maxInt(usize)`) for the entire file and `maximum_source_extent`
(default `Source.default_maximum_source_extent`, 4096 pixels) for **each**
axis. Dimensions must also fit 1 through 2,147,483,647. Zero rejects every
image. Opening with a higher limit does not change later decode defaults.

`Source.Options` takes `maximum_records` and `maximum_metadata_bytes` directly.
For allocating decodes, set these under `decode.Options.limits`, a `png.Limits`
value. Use `.{}` for defaults. Each limit is independent. Zero allows no use
of that resource.

| `Limits` field | Default | What counts for an owned picture |
| --- | --- | --- |
| `maximum_pixels` | 67,108,864 | Width times height. |
| `maximum_output_bytes` | 512 MiB | Four bytes per pixel for `u8`, eight for `u16`. |
| `maximum_scratch_bytes` | 192 MiB | Temporary bytes needed at the same time. |
| `maximum_work_units` | 1,073,741,824 | Encoded bytes plus four times `filtered_byte_count`. |
| `maximum_records` | 1,048,576 | All chunks, including IEND. |
| `maximum_metadata_bytes` | 1 MiB | Ancillary bytes as described under `metadata_bytes`. |

One MiB is 1,048,576 bytes. Output excludes alignment padding and allocator
overhead. Scratch excludes allocator overhead. Work units estimate processing
cost and vary by operation. The allocating decoder checks the encoded length
against the work limit before inspecting the file. Other operations such as
cropping and animation use their own work estimates.

### Handle a failure

`Header.Error` and `Source.Error` share the format errors and `Limits.Error`.
The allocating calls can also return `OutOfMemory`. The broader `decode.Error`
and `png.Error` include failures from other workflows.

| Error | What to check |
| --- | --- |
| `InvalidPng` | Check the axis limit, file boundaries, checksums and pixel data. |
| `UnsupportedPng` | Check the sample layout, header methods or an unknown critical chunk. |
| `EncodedBudgetExceeded` | The complete file exceeds `maximum_encoded_bytes`. |
| `PixelBudgetExceeded` | The result contains too many pixels. |
| `OutputBudgetExceeded` | The decoded samples exceed the output byte limit. |
| `ScratchBudgetExceeded` | The temporary storage limit is too low. |
| `WorkBudgetExceeded` | The estimated work exceeds the limit or cannot be represented. |
| `MetadataLimitExceeded` | Check both the chunk count and ancillary byte limits. |
| `OutOfMemory` | An allocator could not supply the requested memory. |
