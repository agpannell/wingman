# Read one Radiance row at a time

Use `radiance.decode.RowReader` when you have the file in memory and
can process a row before asking for the next one. For example, you
can find the brightest red value in a picture by keeping a running
maximum. If the file stores rows, you only need space for one raw row
and one converted row, even for a very tall picture.

If you need to keep every pixel, [decode an image or crop](radiance-decoding.md).
If the file itself arrives in pieces, use
[`decode.StreamDecoder`](radiance-streaming.md).

## Place rows in a crop

Take the same [four-by-three picture](radiance-decoding.md#decode-a-crop-with-padding)
and select the bottom right square. Each letter labels one pixel.

```text
       x = 0  1  2  3
y = 0      A  B  C  D
y = 1      E  F  G  H
y = 2      I  J  K  L
```

A file can describe this picture in several
[scan orders](radiance-inspection.md#follow-the-file-order).
Each `RowReader.Row` always runs left to right, even if the file
stores the rightmost pixel first.

| Resolution line | File order | First row returned | Second row returned |
| --- | --- | --- | --- |
| `+Y 3 +X 4` | Rows from the bottom | KL at (2, 2) | GH at (2, 1) |
| `+X 4 +Y 3` | Columns from the left, each starting at the bottom | GH at (2, 1) | KL at (2, 2) |

`row.x` and `row.y` locate the first pixel in the original picture,
counting from the top left. Subtract the crop's top edge from `row.y`
to find the destination row. Using the order of arrival would flip
the first example upside down.

```zig
const std = @import("std");
const wingman = @import("wingman");
const radiance = wingman.radiance;
const RowReader = radiance.decode.RowReader;

test "place the same crop from rows and columns" {
    const region: wingman.ImageRegion = .{ .x = 2, .y = 1, .width = 2, .height = 2 };
    const options: RowReader.Options = .{ .region = region };
    const signature = "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n";
    inline for (.{
        .{ "+Y 3 +X 4\n", "IJKLEFGHABCD", true },
        .{ "+X 4 +Y 3\n", "IEAJFBKGCLHD", false },
    }) |picture| {
        const order, const letters, const provisional = picture;
        const header = signature ++ order;
        var file: [header.len + letters.len * 4]u8 = undefined;
        @memcpy(file[0..header.len], header);
        for (letters, 0..) |letter, i| {
            file[header.len + i * 4 ..][0..4].* = .{ letter, 0, 0, 136 };
        }
        const source = try radiance.Source.open(&file, .{});
        const sizes = try RowReader.requirements(source, options);
        const allocator = std.testing.allocator;
        const raw = try allocator.alloc([4]u8, sizes.scanline_pixels);
        defer allocator.free(raw);
        const pixels = try allocator.alloc([3]f32, sizes.row_storage_pixels);
        defer allocator.free(pixels);

        const storage: RowReader.Storage = .{ .scanline = raw, .pixels = pixels };
        var reader = try RowReader.init(source, storage, options);
        var crop: [2][2][3]f32 = undefined;
        var count: usize = 0;
        while (try reader.next()) |row| {
            try std.testing.expectEqual(region.x, row.x);
            try std.testing.expect(row.color.basis == .rgb);
            try std.testing.expectEqual(provisional, row.provisional);
            @memcpy(&crop[row.y - region.y], row.pixels);
            count += 1;
        }
        try std.testing.expectEqual(2, count);
        for (crop, [_][]const u8{ "GH", "KL" }) |row, expected| {
            for (row, expected) |pixel, letter| {
                const red: f32 = @floatFromInt(letter);
                try std.testing.expectEqual(red + 0.5, pixel[0]);
            }
        }
    }
}
```

Each letter supplies the red byte. The exponent 136 makes the red
value equal to the letter's code plus
[half a step](radiance.md#why-four-bytes-become-three-numbers).
The test copies `row.pixels` because the next call to `next` ends
your access to that slice, even if the call fails. Saving a copy of
the `Row` alone would still point to the reader's buffers.

## Size the two buffers

Set `RowReader.Options.region` to a rectangle or leave it `null` for
the whole picture. Use `interpretation` to choose
[how to convert the selected pixels](radiance-color.md).
`row.color` describes the resulting three numbers in each pixel.

Pass the same options to `requirements` and `init`. The fields of
`RowReader.Requirements` count elements in `RowReader.Storage`.

| Size field | Storage field | File stored by rows | File stored by columns |
| --- | --- | --- | --- |
| `scanline_pixels` | `scanline` of `[4]u8` | Full width (4) | Full height (3) |
| `row_storage_pixels` | `pixels` of `[3]f32` | Selected width (2) | Selected area (4) |

A column contributes one pixel to each selected row it crosses.
The reader assembles the entire crop before returning rows. That
takes 3 × 4 + 4 × 12 = **60 bytes** of scratch in the column example.
The row example reuses a single converted row for a total of
4 × 4 + 2 × 12 = **40 bytes**.

`init` allocates nothing. Keep the source bytes unchanged and reserve
both buffers for the reader until you finish. Even unused parts of
the slices must be separate from the input and from each other.
The reader writes only the required prefixes.

## Finish validation

`row.provisional` means that a later read can still invalidate the
picture. In the first example the reader can return both selected
rows before it reaches ABCD. Even the last row of the picture can
arrive before the reader checks for extra bytes.

```zig
const std = @import("std");
const radiance = @import("wingman").radiance;
const RowReader = radiance.decode.RowReader;

test "an extra byte after the only pixel fails the next read" {
    const header = "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 1\n";
    const bytes = header ++ [_]u8{ 65, 0, 0, 136, 99 };
    const source = try radiance.Source.open(bytes, .{});
    var raw: [1][4]u8 = undefined;
    var pixels: [1][3]f32 = undefined;
    var reader = try RowReader.init(source, .{ .scanline = &raw, .pixels = &pixels }, .{});
    const row = (try reader.next()) orelse return error.MissingRow;
    try std.testing.expect(row.provisional);
    try std.testing.expectEqual(@as(f32, 65.5), row.pixels[0][0]);
    try std.testing.expectError(error.TrailingData, reader.next());
    try std.testing.expectError(error.TrailingData, reader.next());
}
```

Keep calling `next` until it returns `null` before publishing results.
For column storage, `provisional` is false because the reader already
verified the end of the file before returning the first row. In both
orders, `null` also tells you that you have received every selected row.

[Compare PNG and JPEG rows](streaming.md#compare-image-rows) if your application
also reads those formats. Each reader checks the file at a different point.

## Diagnose a failure

- `RowReader.PlanError` comes from `requirements`. Check the region,
  [color options](radiance-color.md#diagnose-a-conversion-failure)
  and [limits](radiance-decoding.md#check-memory-and-work-limits).
  Pixel and decoded byte limits count the full selection. The scratch
  limit covers both buffers together. The fixed work is one unit per
  header byte, one per source pixel and one more per selected pixel.
- `RowReader.InitError` includes those checks. `init` also checks that
  the remaining work allowance covers every byte after the header.
  Its `StorageError` cases are `ScratchTooSmall` for `scanline`,
  `PixelStorageTooSmall` for `pixels` and `OverlappingStorage`.
- `RowReader.Error` from `next` covers
  [packet and file boundary failures](radiance-inspection.md#read-stored-scanlines)
  and conversion errors such as `SampleOutOfRange`. Either buffer
  may have changed. The reader repeats the error on later calls.
  Start a new reader after correcting the cause.

[Back to Radiance HDR](radiance.md) · [RowReader source](../src/radiance/RowReader.zig)
