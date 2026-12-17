# Decode PNG pixels into your own buffers

When reading several pictures, you can reuse memory between decodes. You need
two separate areas. The **destination** holds the pixels you want to keep.
The **workspace** holds temporary data while the decoder restores the rows.
You can reuse the workspace as soon as the call returns, even while you're
still using the destination.

For an image that owns its pixels, see [allocating a picture](png-inspection.md).
For a smaller destination, see [decoding a crop](png.md#decode-a-crop).
The tests here use the [named Wingman package](../README.md#use-it-in-a-project).

## Prepare once and decode twice

Choose `u8` or `u16` for each of the four RGBA samples in a pixel. Use the
same type for the workspace, destination and decode call. This test expands
two eight-bit pixels into eight 16-bit samples. It leaves a ninth sample
untouched and reuses the workspace for another decode.

```zig
const std = @import("std");
const png = @import("wingman").png;

test "reuse PNG working memory with a separate destination" {
    const allocator = std.testing.allocator;
    const pixels = [_]u8{ 255, 0, 0, 128, 0, 0, 255, 255 };
    const input = try png.ImageInput.rgba8(&pixels, 2, 1);
    const encoded = try png.encode.alloc(allocator, input, .{});
    defer allocator.free(encoded);

    const source = try png.Source.open(encoded, .{});
    const header = source.header();
    const Workspace = png.decode.Workspace(u16);
    const capacity = try Workspace.byteCount(header);
    const backing = try allocator.alloc(u8, capacity);
    defer allocator.free(backing);
    const workspace = try Workspace.initBuffer(backing, header);

    var output: [9]u16 = @splat(42);
    const first = try source.decodeRgbaInto(u16, &output, workspace.storage, .{});
    try std.testing.expectEqual(8, first.texels.len);
    try std.testing.expectEqual(128 * 257, first.texels[3]);
    try std.testing.expectEqual(42, output[8]);

    var other: [8]u16 = undefined;
    const second = try png.decode.rgbaInto(u16, encoded, &other, workspace.storage, .{});
    try std.testing.expectEqualSlices(u16, first.texels, second.texels);
}
```

Use `source.decodeRgbaInto(Sample, destination, storage, options)` when you
already have a `Source`. It reuses the file checks and can also read a local
APNG frame. Use `decode.rgbaInto(Sample, encoded, destination, storage, options)`
for complete file bytes. It opens the file and reads the default picture.

Both calls return a `decode.View(Sample)`. Its `width` and `height` describe
the result. `source_header` copies the original layout before cropping.
`texels` borrows exactly the first `width * height * 4` elements of the
destination, in RGBA order from the top left. Treat it as valid until you
overwrite or release the destination. There is no view cleanup.

### Choose who owns the workspace

| You have | How to prepare `decode.Workspace(Sample)` | How to release it |
| --- | --- | --- |
| An allocator | `try Workspace.initAlloc(allocator, header)` | `workspace.deinit(allocator)` |
| A byte buffer | `try Workspace.initBuffer(backing, header)` | Release the buffer yourself. |

`Workspace.byteCount(header)` includes space to align the internal parts.
`initBuffer` needs that many bytes even when the buffer already starts on a
suitable boundary. It leaves the buffer contents unchanged. In the example
the test allocates that buffer, so the test frees it. With `initAlloc`,
the workspace owns one allocation and you call `deinit` exactly once.

`workspace.allocation` covers the reserved bytes. `workspace.storage` holds
views into those bytes. Leave their addresses and lengths unchanged. Copies
share one reservation. Finish each operation before using it again. For a
different image, check that **each part** fits its new role. For example, a
wider row can require a larger conversion buffer even if the new file is
smaller. You can bind a caller buffer again with the new header if it fits.

### Supply the parts separately

If you already manage separate buffers, `try png.decode.requirements(Sample, header)`
returns `decode.Requirements`. Use a [full header](png-inspection.md#read-the-stored-layout)
even when selecting a single pixel. Build `decode.Storage(Sample)` from these
four parts.

| `Storage` field | What to supply |
| --- | --- |
| `workspace` | A pointer to a [DEFLATE workspace](deflate.md) at its final address. |
| `history` | `history_bytes` bytes (32 KiB) for references to earlier decompressed data. |
| `packed_rows` | `packed_rows_bytes` bytes for two full rows, each with a filter byte. |
| `conversion_row` | `conversion_row_samples` elements for one full-width RGBA row. |

`workspace_bytes` is the size of the DEFLATE state alone. `conversion_row_bytes`
is the size of the conversion row in bytes. Use `Workspace.byteCount` for a
single allocation so alignment is included. The remaining fields describe
the complete picture. `source_pixels` counts pixels, `filtered_bytes` counts
decompressed bytes including filter bytes, and `reconstruction_work_units`
adds four sample conversions per pixel to that byte count.

Keep the encoded bytes unchanged. Keep all four parts stable, mutually
disjoint and separate from input, destination and any row reconstruction
buffer. The decoder can change temporary data even on error.

## Decide what happens on failure

`decode.IntoOptions.publication` takes a `decode.IntoOptions.Publication`.
The choice matters when the first rows look fine and a later row is invalid.

| Choice | Behavior |
| --- | --- |
| `.transactional` (default) | Validate the entire image, then read it again to write pixels. |
| `.partial` | Write as rows arrive in one pass. Discard the output if any error occurs. |

The default preserves the **entire destination** on error. In partial mode
there is no reliable count of valid pixels after an error. Adam7 can place
early pixels far apart. Neither mode uses spare destination capacity.

This test constructs two rows with one palette index each. Only index zero
exists. The second row asks for index one. The [chunk writer](png-chunks.md#write-one-chunk)
and [zlib encoder](zlib.md) give both rows correct checksums so that the
failure comes from the palette lookup.

```zig
const std = @import("std");
const wingman = @import("wingman");
const png = wingman.png;
const zlib = wingman.zlib;

test "a bad second row leaves transactional output untouched" {
    const allocator = std.testing.allocator;
    const encoder = try zlib.encode.Workspace.create(allocator);
    defer encoder.destroy(allocator);
    const rows = [_]u8{ 0, 0, 0, 1 }; // Each row starts with filter zero.
    var compressed: [128]u8 = undefined;
    const data = try zlib.encode.into(&rows, &compressed, encoder, .{});
    const chunks = [_]png.Chunk{
        .{
            .name = "IHDR".*,
            .data = &.{
                0, 0, 0, 1, // Width
                0, 0, 0, 2, // Height
                8, 3, 0, 0, 0, // Eight-bit palette indices, sequential rows
            },
        },
        .{ .name = "PLTE".*, .data = &.{ 255, 0, 0 } },
        .{ .name = "IDAT".*, .data = data },
        .{ .name = "IEND".*, .data = &.{} },
    };
    var bytes: [256]u8 = undefined;
    const signature = [_]u8{ 137, 80, 78, 71, 13, 10, 26, 10 };
    @memcpy(bytes[0..8], &signature);
    var used: usize = signature.len;
    for (chunks) |chunk| {
        const written = try chunk.writeInto(bytes[used..]);
        used += written.len;
    }

    const source = try png.Source.open(bytes[0..used], .{});
    var workspace = try png.decode.Workspace(u8).initAlloc(allocator, source.header());
    defer workspace.deinit(allocator);
    const original: [8]u8 = @splat(42);
    var output = original;
    var options: png.decode.IntoOptions = .{ .palette_index_policy = .reject };
    try std.testing.expectError(
        error.InvalidPng,
        source.decodeRgbaInto(u8, &output, workspace.storage, options),
    );
    try std.testing.expectEqualSlices(u8, &original, &output);

    const top: wingman.ImageRegion = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
    try std.testing.expectError(
        error.InvalidPng,
        source.decodeRegionInto(u8, top, &output, workspace.storage, .{
            .palette_index_policy = .reject,
        }),
    );
    try std.testing.expectEqualSlices(u8, &original, &output);

    // The first row is valid. Reading again checks the unselected second row.
    var reader = try source.rowReader(u8, top, workspace.storage, &.{}, .{
        .palette_index_policy = .reject,
    });
    var row: [4]u8 = undefined;
    try std.testing.expect((try reader.read(&row)) != null);
    try std.testing.expectError(error.InvalidPng, reader.read(&row));
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, &row);
    try std.testing.expectError(error.InvalidPng, reader.read(&row));

    options.publication = .partial;
    try std.testing.expectError(
        error.InvalidPng,
        source.decodeRgbaInto(u8, &output, workspace.storage, options),
    );
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, output[0..4]);
}
```

Even selecting only the good first row fails because the second row contains
an invalid index. The [row reader](png-rows.md) returns red on its first call
and discovers the error on its second. The failed read leaves the previous
row untouched. The partial image decode also writes red before failing.
Keep the default when you need to preserve a previous picture.

## Plan a crop

A crop changes how many pixels you keep. Wingman still checks every source
row, including palette indices outside the selected [rectangle](image-region.md).
All three planning calls return `decode.RegionRequirements` without writing
pixels or reserving storage.

| Starting point | Call |
| --- | --- |
| Complete bytes | `decode.regionRequirements(Sample, encoded, rectangle, options)` |
| An open source | `source.regionRequirements(Sample, rectangle, options)` |
| A copied header | `header.regionRequirements(Sample, rectangle, header_options)` |

The first call opens the file. The second uses its stored structure and
checks the current limits. The third uses `Header.RegionOptions`. Supply
`encoded_bytes` for the full file and optional `limits` (default `.{}`).
The header can check the rectangle and output sizes, but lacks file records
and metadata counts. A size query cannot validate compressed pixels or
guarantee enough work units for a decode.

For the [four-by-three crop example](png.md#decode-a-crop), the source has
12 pixels. The bottom right two-by-two crop needs four pixels, or 16 samples.
The full conversion row still needs 16 samples. Selecting just one column
would halve the output size and leave that row unchanged.

| `RegionRequirements` field | What to reserve or count |
| --- | --- |
| `encoded_bytes` | Complete encoded file length, or the byte count supplied to the header. |
| `raster` | Full-source `decode.Requirements` for temporary storage. |
| `pixels`, `samples`, `output_bytes` | Selected pixels, four samples each and their byte size. |
| `row_samples` | Four times the selected width, in samples. |
| `reconstruction_samples`, `reconstruction_bytes` | Extra storage for Adam7 row delivery. |

For [sequential rows](png-rows.md) no reconstruction buffer is needed.
Adam7 row delivery needs
space for the entire selection. Complete crop decoding needs no extra
reconstruction buffer in either case.

Pass the destination and workspace to
`source.decodeRegionInto(Sample, rectangle, destination, storage, options)`
or `decode.regionInto(Sample, encoded, rectangle, destination, storage, options)`.
Both always validate before writing. Errors preserve the whole destination.
Success returns a `View` over the tightly packed crop.

## Set limits and interpret errors

`decode.RegionOptions` and `decode.IntoOptions` share four settings. Only
`IntoOptions` adds `publication`. The defaults are the same as for
[owned output](png-inspection.md#set-resource-limits).

- `maximum_source_extent` bounds each full canvas axis, default 4096 pixels.
- `maximum_encoded_bytes` bounds the file, default `std.math.maxInt(usize)`.
- `palette_index_policy` defaults to `.opaque_black`. Use `.reject` to treat
  a missing entry as an error.
- `limits` defaults to `.{}`. Pixel and output limits apply to the selection.
  Record and metadata limits apply to the whole file, even on a previously
  opened source. Caller-provided buffers do not consume `maximum_scratch_bytes`.

### Estimate work

The last four fields of `RegionRequirements` describe processing costs.
The fixed counts include file bytes, row reconstruction and copying selected
samples. The minimum counts also include the decompressed bytes. Actual
work adds the compressed stream bytes consumed on each pass.

| Path | Fixed count | Minimum count |
| --- | --- | --- |
| Crop or transactional image (twice) | `region_fixed_work_units` | `minimum_region_work_units` |
| Row reader or partial image, one pass | `row_fixed_work_units` | `minimum_row_work_units` |

A null two-pass count means the total cannot fit in `usize`. Use these
estimates to rule out a budget that is too small. Setting `maximum_work_units`
to the minimum leaves no room for compressed input.

### Diagnose a buffer failure

`decode.RequirementsError` names the shared raster errors. `decode.IntoError`
also includes `RowReaderCanceled` for the row reader. `Workspace(Sample).Error`
adds reservation and allocation errors to the raster set. Alongside the
[format and budget errors](png-inspection.md#handle-a-failure), check the
following conditions.

| Error | What to change |
| --- | --- |
| `InvalidRegion` | Select a nonempty rectangle entirely inside the image or local frame. |
| `DestinationTooSmall` | Supply at least `samples` elements for the selected output. |
| `HistoryTooSmall` | Supply at least `history_bytes` bytes of decompression history. |
| `RowsTooSmall` | Increase `packed_rows` to `packed_rows_bytes` bytes. |
| `ConversionRowTooSmall` | Reserve `conversion_row_samples` elements for the full width. |
| `ReconstructionTooSmall` | Supply `reconstruction_samples` elements for Adam7 row delivery. |
| `WorkspaceTooSmall` | Pass the full `byteCount` capacity to `initBuffer`. |
| `SizeOverflow` | The contiguous workspace size cannot fit in `usize`. |
| `OutOfMemory` | The allocator could not reserve the workspace. |
