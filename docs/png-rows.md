# Read PNG pixels one row at a time

If your program can process a picture from top to bottom, you can reuse
one output row instead of keeping a second copy of the whole picture.
Use `png.decode.RowReader(Sample)` with a complete PNG in memory. When the
file itself arrives in pieces, use the [fragment decoder](png-stream.md).

The row reader takes a [rectangle](image-region.md). Select the whole image
with `x = 0`, `y = 0` and the source width and height. For a smaller rectangle
the reader still checks the entire image. **Read until you get `null`**.
A bad row below your selection or an invalid checksum can still cause an error.
[Compare row lifetimes and validation](streaming.md#compare-image-rows) with JPEG and Radiance.

## Read a crop

The [PNG crop example](png.md#decode-a-crop) stores a letter in each pixel's
red sample. This test reads the same bottom right corner, first G and H,
then K and L. Source row 1 becomes row 0 of the crop.

Run it with the [Zig 0.17.0 package setup](../README.md#use-it-in-a-project).
It tries both sequential storage and Adam7, which spreads the pixels over
seven passes.

```zig
const std = @import("std");
const wingman = @import("wingman");
const png = wingman.png;

test "read the bottom right corner one row at a time" {
    const allocator = std.testing.allocator;
    var pixels: [12 * 4]u8 = undefined;
    for ("ABCDEFGHIJKL", 0..) |letter, i| {
        pixels[i * 4 ..][0..4].* = .{ letter, 0, 0, 255 };
    }
    const input = try png.ImageInput.rgba8(&pixels, 4, 3);
    const crop: wingman.ImageRegion = .{ .x = 2, .y = 1, .width = 2, .height = 2 };

    for ([_]png.Interlace{ .none, .adam7 }) |method| {
        const encoded = try png.encode.alloc(allocator, input, .{ .interlace = method });
        defer allocator.free(encoded);
        const source = try png.Source.open(encoded, .{});
        const sizes = try source.regionRequirements(u8, crop, .{});
        var workspace = try png.decode.Workspace(u8).initAlloc(allocator, source.header());
        defer workspace.deinit(allocator);
        const reconstruction = try allocator.alloc(u8, sizes.reconstruction_samples);
        defer allocator.free(reconstruction);

        var reader = try source.rowReader(u8, crop, workspace.storage, reconstruction, .{});
        var output: [8]u8 = undefined;
        try std.testing.expectError(error.DestinationTooSmall, reader.read(output[0..7]));
        try std.testing.expectEqual(0, reader.produced_rows);

        var letters: [4]u8 = undefined;
        while (try reader.read(&output)) |row| {
            try std.testing.expectEqual(crop.x, row.x);
            const start = (row.y - crop.y) * crop.width;
            letters[start] = row.image.texels[0];
            letters[start + 1] = row.image.texels[4];
        }
        try std.testing.expectEqual(2, reader.produced_rows);
        try std.testing.expectEqualStrings("GHKL", &letters);
        try std.testing.expect(reader.workUnits() >= sizes.minimum_row_work_units);
    }
}
```

Each selected row has two pixels, so `read` needs eight RGBA samples.
It copies the row into `output`. The test saves the two red values before the
next read overwrites them. Keep provisional results private until the loop
finishes successfully. To preserve an existing destination on any error,
use [complete crop decoding](png-buffers.md#plan-a-crop).

## Prepare the buffers

Choose `u8` or `u16` per channel. Use the same type for planning, temporary
storage, reconstruction and output. There are two ways to start.

- `source.rowReader(Sample, rectangle, storage, reconstruction, options)`
  reuses an open `Source`. For a local APNG frame, select coordinates
  relative to that frame.
- `png.decode.RowReader(Sample).init(encoded, rectangle, storage, reconstruction, options)`
  opens complete file bytes and reads the default picture.

Both take `png.decode.RegionOptions`. See [buffer planning](png-buffers.md)
for the limits, palette policy and workspace setup. No reader method allocates.
Keep the encoded bytes unchanged and give the reader exclusive use of its
working buffers. Keep all buffers separate from one another and from the file.

| Buffer | Capacity |
| --- | --- |
| `storage` | A `decode.Storage(Sample)` sized for the full source width. |
| `reconstruction` | `sizes.reconstruction_samples` elements. Use `&.{}` for sequential rows. |
| Destination passed to `read` | At least `sizes.row_samples` elements, even on the final read. |

For Adam7, the first read reconstructs the selected rectangle before delivering
a row. In this example that requires 16 samples, while each output row still
needs eight. Sequential input can deliver the first row before checking the
rest of the picture.

## Use the result

`try reader.read(destination)` gives an optional `RowReader(Sample).Row`.
The first pixel is at `(row.x, row.y)` measured from the top left of the
source. In the example, G is at (2, 1). Subtracting `crop.y` gives output
row 0. For a frame opened through `frame.image`, these coordinates start
at the frame's top left. Add `frame.control.x` and `frame.control.y` to
place that pixel on the animation canvas.

`row.image` is a `decode.View(Sample)` of height one. `image.source_header` describes the
uncropped picture and `image.texels` borrows the used destination prefix.
You can keep that row after the reader goes out of scope if you keep its
destination. Unused capacity stays unchanged.

| Result | Next action |
| --- | --- |
| A row | Use or copy it, then call `read` again. |
| `null` | The traversal succeeded. Further reads give `null`. |
| `DestinationTooSmall` | Retry the same row with a larger destination. |
| `RowReaderCanceled` | Call `reset` to start again. |
| Another read error | Discard provisional results. The failure persists until reset. |

A failed read leaves that call's destination unchanged. Earlier successful
writes remain in their destinations. `RowReader(Sample).Error` includes the
[buffer and format errors](png-buffers.md#diagnose-a-buffer-failure).
With `.palette_index_policy = .reject`, an invalid palette index outside the
rectangle can fail the traversal. The
[bad second row example](png-buffers.md#decide-what-happens-on-failure)
shows how the final read catches that error.

## Stop and restart

Use `cancel()` to stop without checking the remaining pixels. `reset()`
restarts at the beginning with the same source, selection, options and
buffers. It resets the counters and failure state without erasing your
output. For different input or larger working buffers, create a new reader.

```zig
const std = @import("std");
const png = @import("wingman").png;

test "cancel and restart a row reader built from file bytes" {
    const allocator = std.testing.allocator;
    const pixel = [_]u8{ 10, 20, 30, 255 };
    const input = try png.ImageInput.rgba8(&pixel, 1, 1);
    const bytes = try png.encode.alloc(allocator, input, .{});
    defer allocator.free(bytes);

    const source = try png.Source.open(bytes, .{});
    var workspace = try png.decode.Workspace(u8).initAlloc(allocator, source.header());
    defer workspace.deinit(allocator);
    var reader = try png.decode.RowReader(u8).init(
        bytes,
        .{ .x = 0, .y = 0, .width = 1, .height = 1 },
        workspace.storage,
        &.{},
        .{},
    );
    var output: [4]u8 = undefined;
    reader.cancel();
    try std.testing.expectError(error.RowReaderCanceled, reader.read(&output));
    reader.reset();
    const row = (try reader.read(&output)) orelse return error.MissingRow;
    try std.testing.expectEqualSlices(u8, &pixel, row.image.texels);
    try std.testing.expectEqual(null, try reader.read(&output));
}
```

`reader.requirements` holds the [selection sizes and estimates](png-buffers.md#estimate-work).
`produced_rows` counts the rows delivered since initialization or reset.
`workUnits()` includes the fixed cost plus decompression work so far.
Read it after `null` for the total.

Leave all reader fields unchanged. Wingman manages `region_plan`, `raster_reader`,
`reconstruction` and `reconstructed`. The `phase` starts at `.active` and can
become `.done`, `.failed` or `.canceled`. `failure` records a persistent read
error. No cleanup call is needed. Release your buffers when you finish.
