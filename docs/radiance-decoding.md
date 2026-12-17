# Decode a Radiance picture or crop

Each decoded pixel contains three floating-point numbers, stored as
`[3]f32`. You need memory for the result and a temporary buffer called
**scratch**. The decoder uses scratch to unpack one row or column at
a time. Choose a call based on which buffers you already have.

| Call | Part of the picture | What you supply | Result |
| --- | --- | --- | --- |
| [`decode.alloc`](radiance.md#read-your-first-picture) | All | Allocator | Owned image |
| [`decode.allocWithScratch`](#keep-an-image-and-reuse-scratch) | All | Allocator and scratch | Owned image |
| [`decode.into`](#decode-into-your-own-memory) | All | Destination and scratch | View of your destination |
| [`decode.regionInto`](#decode-a-crop-with-padding) | Rectangle | Destination and scratch | View of your destination |

First [open the source](radiance-inspection.md). Keep the file bytes
alive and unchanged through the call. The output can outlive both
the file bytes and scratch. All four calls return pixels in rows,
left to right and top to bottom, even if the file stores columns.

Run each test independently with the [package setup](../README.md#use-it-in-a-project).

## Keep an image and reuse scratch

`decode.alloc` allocates both buffers and releases scratch before it
returns. Use `decode.allocWithScratch` if you already have space for
one full [stored scanline](radiance-inspection.md#read-stored-scanlines).
Only the image needs an allocation in that case.

This test reuses the same scratch for two files. The second call
can overwrite the temporary bytes without changing the first image.

```zig
const std = @import("std");
const radiance = @import("wingman").radiance;

test "keep two images with one scanline buffer" {
    const allocator = std.testing.allocator;
    const header = "FORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 2\n";
    const a = try radiance.Source.open(header ++ [_]u8{ 8, 4, 2, 136, 0, 0, 0, 0 }, .{});
    const b = try radiance.Source.open(header ++ [_]u8{ 0, 0, 0, 0, 8, 4, 2, 136 }, .{});

    var scratch: [2][4]u8 = undefined;
    var first = try radiance.decode.allocWithScratch(allocator, a, &scratch, .{});
    defer first.deinit(allocator);
    var second = try radiance.decode.allocWithScratch(allocator, b, &scratch, .{});
    defer second.deinit(allocator);

    const bright = [3]f32{ 8.5, 4.5, 2.5 };
    const row = first.view().row(0) orelse return error.MissingRow;
    try std.testing.expectEqual(bright, row[0]);
    try std.testing.expectEqual(bright, second.pixels[1]);
    try std.testing.expectEqual([3]f32{ 0, 0, 0 }, second.pixels[0]);
}
```

A `radiance.DecodedImage` owns `width × height` consecutive `pixels`.
Use `image.pixels[y * image.width + x]` to read or edit one pixel.
`image.color` tells you [what the three values mean](radiance-color.md).
Pass `decode.Options` as the last argument to either allocating call
to choose how to interpret the values.

`image.view()` gives you read-only access to the same pixels.
Its `stride` equals `image.width`. Finish reading the view and any
borrowed rows before editing or freeing the image. Copying the image
structure shares the allocation. Call `deinit` once with the original
allocator.

## Decode into your own memory

Call `decode.requirements(source, region, stride)` before choosing
buffers. Pass `null` for the whole picture and 0 for tightly packed
rows. The returned `decode.Requirements` gives two **element counts**.

| Field | Element type | Space per element |
| --- | --- | --- |
| `destination_pixels` | `[3]f32` for one decoded pixel | 12 bytes |
| `scanline_pixels` | `[4]u8` for one stored pixel | 4 bytes |

Use these counts as slice lengths. The example allocates both
buffers so it can handle a picture whose dimensions become known
only at runtime. You can also reuse existing arrays of these lengths
or larger. The call to `decode.into` itself needs no allocator.

```zig
const std = @import("std");
const radiance = @import("wingman").radiance;

test "size a destination and read a whole picture" {
    const allocator = std.testing.allocator;
    const header = "FORMAT=32-bit_rle_rgbe\nEXPOSURE=2\n\n-Y 2 +X 1\n";
    const bytes = header ++ [_]u8{ 8, 4, 2, 136, 0, 0, 0, 0 };
    const source = try radiance.Source.open(bytes, .{});
    const sizes = try radiance.decode.requirements(source, null, 0);
    const pixels = try allocator.alloc([3]f32, sizes.destination_pixels);
    defer allocator.free(pixels);
    const scratch = try allocator.alloc([4]u8, sizes.scanline_pixels);
    defer allocator.free(scratch);

    const view = try radiance.decode.into(source, pixels, scratch, .{
        .interpretation = .{ .corrections = .original },
    });
    try std.testing.expectEqual(1, view.width);
    try std.testing.expectEqual(2, view.height);
    try std.testing.expectEqual(.radiometric, view.color.units);
    try std.testing.expectEqual([3]f32{ 4.25, 2.25, 1.25 }, view.pixels[0]);
}
```

For `into` and `regionInto`, pass a `decode.IntoOptions` value.
`interpretation` holds the same color options as the allocating calls.
Here it [undoes exposure](radiance-color.md#undo-exposure-and-color-correction)
by dividing each component by two. `stride` controls the distance in
pixels between consecutive row starts. Use the same stride you gave
to `requirements`. Zero selects the width of the output.

Both calls return a `DecodedImage.View`. It borrows only the destination.
You can reuse scratch immediately. Finish reading the view before
reusing the destination. Keep the complete slices you pass for input,
output and scratch separate, including any unused capacity.

## Decode a crop with padding

Take the [four-by-three letter grid](image-region.md#choose-the-pixels).
The resolution line `+X 4 +Y 3` means the file stores four columns
from left to right, each running bottom to top. The first column
therefore contains I, E, A. Choose the rectangle using coordinates
in the picture on the left.

```text
Picture       File order           Destination with stride 3
A B C D       IEA JFB KGC LHD      G H ·
E F G H                            K L ·
I J K L
```

Start at (2, 1) and select two columns and two rows. A stride of
three leaves a gap between H and K. Count full strides up to the
last row, then just its visible pixels.

- The destination needs `(height - 1) × stride + width` elements.
  Here that is 1 × 3 + 2 = **5 pixels**, or 60 bytes. The slot after
  L is spare capacity.
- Scratch needs **3 stored pixels**, or 12 bytes, because the file
  stores full columns of three. The crop height does not change this.

Each letter supplies the stored red byte. The exponent 136 makes
the [decoded midpoint](radiance.md#why-four-bytes-become-three-numbers)
equal to the letter's character code plus 0.5.

```zig
const std = @import("std");
const wingman = @import("wingman");
const radiance = wingman.radiance;
const decode = radiance.decode;

test "crop bottom-to-top columns into padded rows" {
    const header = "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n+X 4 +Y 3\n";
    var file: [header.len + 12 * 4]u8 = undefined;
    @memcpy(file[0..header.len], header);
    for ("IEAJFBKGCLHD", 0..) |letter, i| {
        file[header.len + i * 4 ..][0..4].* = .{ letter, 0, 0, 136 };
    }
    const source = try radiance.Source.open(&file, .{});
    const region: wingman.ImageRegion = .{ .x = 2, .y = 1, .width = 2, .height = 2 };
    const options: decode.IntoOptions = .{ .stride = 3 };
    const sizes = try decode.requirements(source, region, options.stride);
    try std.testing.expectEqual(5, sizes.destination_pixels);
    try std.testing.expectEqual(3, sizes.scanline_pixels);

    const empty = [3]f32{ -1, -1, -1 };
    var pixels: [6][3]f32 = @splat(empty);
    var scratch: [3][4]u8 = undefined;
    const crop = try decode.regionInto(source, region, &pixels, &scratch, options);
    try std.testing.expectEqual(5, crop.pixels.len);
    for ([_][]const u8{ "GH", "KL" }, 0..) |letters, y| {
        const row = crop.row(@intCast(y)) orelse return error.MissingRow;
        for (row, letters) |pixel, letter| {
            const red: f32 = @floatFromInt(letter);
            try std.testing.expectEqual(red + 0.5, pixel[0]);
        }
    }
    try std.testing.expect(crop.row(2) == null);
    try std.testing.expectEqual(empty, pixels[2]);
    try std.testing.expectEqual(empty, pixels[5]);

    // Remove the last byte of D, outside the selection.
    const incomplete = try radiance.Source.open(file[0 .. file.len - 1], .{});
    const before = pixels;
    try std.testing.expectError(
        error.TruncatedPixels,
        decode.regionInto(incomplete, region, &pixels, &scratch, options),
    );
    try std.testing.expectEqual(before, pixels);
}
```

The view's `width` and `height` describe the crop. Its `pixels` slice
includes the gap between rows and ends at L. `row(0)` borrows G and
H, `row(1)` borrows K and L, and any larger index returns `null`.
To find the original position of a pixel, add the crop's `x` and `y`
to its coordinates in the view.

### What happens on failure

A crop saves output space and converts only the selected pixels.
The decoder still checks every packet. In the test the last stored
pixel is D, outside the crop. Its missing exponent prevents the entire
write even though all four requested pixels are present.

`into` and `regionInto` check the file and any requested conversion
before writing to your destination. They then read the same file again
to fill it. This keeps the destination unchanged on failure without
allocating a second image. Scratch can change even when the call fails.
The allocating calls need only one pass because they can free an
incomplete image on error.

## Check memory and work limits

`requirements` checks the geometry and storage limits in effect when
you [opened the source](radiance-inspection.md#check-inspection-limits-and-errors).
You can use it before committing memory. It does not read the packets,
prepare color conversion or check the full decode work allowance.

| `radiance.Limits` field | Default | What counts in the crop example |
| --- | --- | --- |
| `maximum_pixels` | 32 × 1024 × 1024 | 4 selected pixels |
| `maximum_decoded_bytes` | 384 MiB | 60 bytes including the gap |
| `maximum_scratch_bytes` | 192 MiB | 12 bytes for one whole column |
| `maximum_work_units` | 1,073,741,824 | Header bytes plus the work described below |

The work limit counts the header bytes once. Each pass over the file
counts every packet byte and every reconstructed pixel. The example
has 48 packet bytes and 12 pixels, so two passes cost 120 units.
Add four units to expand the selected pixels. If a color transform
is needed, the decoder also checks it on the first pass, adding four
more units.

### Identify the failing check

`decode.RequirementsError` covers the checks you can make in advance.

| Error | What to check |
| --- | --- |
| `InvalidRegion` | Select a nonempty rectangle entirely inside the picture. |
| `InvalidStride` | Use zero or at least the width of the selected output. |
| `SizeOverflow` | The dimensions, stride or resulting byte count exceed what this platform can address. |
| `PixelBudgetExceeded` | Compare the selected area with `maximum_pixels`. |
| `OutputBudgetExceeded` | Include gaps between rows when checking `maximum_decoded_bytes`. |
| `ScratchBudgetExceeded` | Check the length of a full stored row or column against `maximum_scratch_bytes` in bytes. |

`decode.Error` also covers [packet errors](radiance-inspection.md#read-stored-scanlines),
[color conversion failures](radiance-color.md#diagnose-a-conversion-failure)
and `WorkBudgetExceeded`. For `ScratchTooSmall`, supply more `[4]u8`
elements. For `OverlappingStorage`, check the full lengths of the
slices you passed.

`decode.IntoError` adds `DestinationTooSmall` when your output slice
has fewer than `destination_pixels` elements. `decode.AllocError`
adds `OutOfMemory` for the allocating calls.

[Back to Radiance HDR](radiance.md) · [Decoder](../src/radiance/decode.zig) ·
[Decoded image](../src/radiance/DecodedImage.zig)
