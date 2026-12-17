# Decode a JPEG

A JPEG may store brightness at every pixel but share color information
among several pixels. A **plane** holds the values for one component,
such as brightness. Each value is a **sample**. For image analysis you
might want just the brightness plane. To draw the picture you usually
want all the colors together at every pixel.

| What you want | Call | Who frees the result |
| --- | --- | --- |
| [Separate planes](#read-the-stored-values) | `jpeg.decode.nativeAlloc` | You call `image.deinit(allocator)` once for all planes |
| [Packed RGBA pixels](#read-the-stored-values) | `jpeg.decode.rgbaAlloc` | You call `image.deinit(allocator)` |
| [Pixels in your own buffer](#reuse-a-buffer-for-a-crop) | `jpeg.decode.rgbaInto` | You manage the buffer as before |

Each call takes a [JPEG source](jpeg-inspection.md). Keep its bytes alive
and unchanged through the call. The result can outlive those bytes.
Run each test independently with the [package setup](../README.md#use-it-in-a-project).

## Read the stored values

The **precision** tells you how many bits describe each sample. Twelve
bits can represent 0 through 4095. Storing that range in a sixteen-bit
integer leaves room to spare. Converting it to sixteen-bit RGBA instead
spreads the values across 0 through 65535.

This test writes three shades of gray using predictive coding so the
samples survive exactly. It decodes the same bytes two ways.

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "compare twelve-bit samples with sixteen-bit pixels" {
    const allocator = std.testing.allocator;
    const shades = [_]u16{ 0, 2048, 4095 };
    const input: jpeg.ImageInput = .{
        .width = 3,
        .height = 1,
        .precision = 12,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .words = &shades } }},
    };
    const bytes = try jpeg.encode.alloc(allocator, input, .{ .coding = .{ .predictive = .{} } });
    defer allocator.free(bytes);
    const source = try jpeg.Source.open(bytes, .{});

    try std.testing.expectError(
        error.SamplePrecisionTooWide,
        jpeg.decode.nativeAlloc(u8, allocator, source, .{}),
    );
    var native = try jpeg.decode.nativeAlloc(u16, allocator, source, .{});
    defer native.deinit(allocator);
    const gray = native.plane(0) orelse return error.MissingPlane;
    try std.testing.expectEqual(12, native.precision);
    try std.testing.expectEqualSlices(u16, &shades, gray.row(0).?);
    try std.testing.expect(native.plane(1) == null);

    var image = try jpeg.decode.rgbaAlloc(u16, allocator, source, .{});
    defer image.deinit(allocator);
    const view = image.view();
    const row = view.row(0) orelse return error.MissingRow;
    try std.testing.expectEqual([4]u16{ 0, 0, 0, 65535 }, row[0]);
    try std.testing.expectEqual([4]u16{ 65535, 65535, 65535, 65535 }, row[2]);
}
```

For `decode.NativeImage(Sample)`, choose `u8` through eight bits or
`u16` for any supported precision. `SamplePrecisionTooWide` means
the chosen type cannot hold the original values. In the test, the
largest shade is 4095 and a `u8` holds at most 255. Retry `nativeAlloc`
with `u16` to keep all twelve bits.

Native values retain their scale and polarity, including which end
of the range means white. Lossy compression can change the samples.
A predictive encoder that discards low bits leaves zeros in those
positions.

- The image's `width` and `height` count stored pixels. Its `storage`
  owns the samples for all components. The four entries in `planes`
  follow frame order, with `null` in unused slots.
- `plane(0)` borrows the first `Plane` even if its `component.id` is 1.
  Its `component` describes the [sampling factors](jpeg-inspection.md).
  Use the plane's own `width` and `height` to index `samples`.
  `plane.row(y)` reads one tightly packed row, starting at row zero.
  Missing planes and out-of-range rows return `null`.
- Finish reading the planes and their rows before freeing the image
  with the allocator you passed to `nativeAlloc`.

For `decode.RgbaImage(Channel)`, choose `u8` or `u16` for the **output**
range, whatever the source precision. Each element of `pixels` holds
red, green, blue and alpha. Alpha is always fully opaque. The selected
`width` and `height` count pixels. `image.row(y)` lets you edit a row.
`image.view()` gives read-only access to the same memory with `stride`
equal to `width`. Edits show up in that view. Finish using both rows
and views before `deinit`.

## Fill in missing color samples

`decode.RgbaOptions.color` defaults to `.automatic`. It tells the decoder
[what the components mean](jpeg-metadata.md#interpret-the-color-channels).
Use native planes for two-component pictures. Apply Exif orientation
and color profile conversion separately.

The `upsampling` field answers a different question. Where should each
sample sit relative to the pixels? Suppose five pixels share three
color samples because the file asks for one sample per pair of pixels.
The last pair has only one pixel. The two linear methods blend nearby
samples but disagree on the distance between their centers.

| `decode.Upsampling` | Distance between centers in this example | How to get a pixel's value |
| --- | --- | --- |
| `.linear_extent` (default) | 5/3 pixels | Blend using the actual widths |
| `.linear_sampling` | 2 pixels | Blend using the declared ratio |
| `.nearest` | 2 pixels | Copy the closest sample |

The same rule applies vertically. Beyond the first and last centers,
the decoder repeats the edge value. A crop keeps the centers in their
original positions, so it gives the same colors as cutting out the
corresponding pixels after decoding the full picture.

Try this with a strip of constant brightness and three increasing
blue-difference values. At the middle pixel the default method lands
on the middle sample. The declared spacing places that same pixel
between the first two samples. Compare the blue channel at index 2.

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "place three color samples across five pixels" {
    const allocator = std.testing.allocator;
    const input: jpeg.ImageInput = .{
        .width = 5,
        .height = 1,
        .color = .ycbcr,
        .components = &.{
            .{
                .id = 1,
                .horizontal_sampling = 2,
                .samples = .{ .bytes = &.{ 128, 128, 128, 128, 128 } },
            },
            .{ .id = 2, .samples = .{ .bytes = &.{ 80, 128, 176 } } },
            .{ .id = 3, .samples = .{ .bytes = &.{ 128, 128, 128 } } },
        },
    };
    const bytes = try jpeg.encode.alloc(allocator, input, .{ .coding = .{ .predictive = .{} } });
    defer allocator.free(bytes);
    const source = try jpeg.Source.open(bytes, .{});
    var native = try jpeg.decode.nativeAlloc(u8, allocator, source, .{});
    defer native.deinit(allocator);
    try std.testing.expectEqual(5, native.plane(0).?.width);
    try std.testing.expectEqual(3, native.plane(1).?.width);

    var blue: [3]u8 = undefined;
    const methods = [_]jpeg.decode.Upsampling{ .linear_extent, .linear_sampling, .nearest };
    for (methods, &blue) |method, *value| {
        var image = try jpeg.decode.rgbaAlloc(u8, allocator, source, .{ .upsampling = method });
        defer image.deinit(allocator);
        value.* = image.pixels[2][2];
    }
    try std.testing.expect(blue[1] < blue[0]);
    try std.testing.expectEqual(blue[0], blue[2]);
}
```

## Reuse a buffer for a crop

Set `decode.RgbaOptions.region` to an [image region](image-region.md)
in stored pixels before rotation. Leave it `null` for the full picture.
Both RGBA calls use this grid even for components with fewer samples.
For a thumbnail, use the thumbnail's own dimensions.

Take the [letter grid](image-region.md#choose-the-pixels) and select
two columns starting at x = 2 and two rows starting at y = 1. Each
letter stands for a gray value. **Stride** is the distance in pixels
between row starts. With a stride of three, the result fits in five
pixels. The sixth slot below is spare capacity.

```text
Source       Destination
A B C D      G H ·
E F G H      K L ·
I J K L
```

```zig
const std = @import("std");
const wingman = @import("wingman");
const jpeg = wingman.jpeg;

test "decode two rows with a gap between them" {
    const allocator = std.testing.allocator;
    const input: jpeg.ImageInput = .{
        .width = 4,
        .height = 3,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = "ABCDEFGHIJKL" } }},
    };
    const bytes = try jpeg.encode.alloc(allocator, input, .{ .coding = .{ .predictive = .{} } });
    defer allocator.free(bytes);
    const source = try jpeg.Source.open(bytes, .{});
    const options: jpeg.decode.RgbaOptions = .{
        .region = .{ .x = 2, .y = 1, .width = 2, .height = 2 },
        .decode = .{ .limits = .{ .maximum_output_bytes = 20 } },
    };
    const empty = [4]u8{ 0, 0, 0, 0 };
    var pixels: [6][4]u8 = @splat(empty);
    try std.testing.expectError(
        error.DestinationTooSmall,
        jpeg.decode.rgbaInto(u8, allocator, source, pixels[0..4], 3, options),
    );
    var limited = options;
    limited.decode.limits.maximum_output_bytes = 19;
    try std.testing.expectError(
        error.OutputBudgetExceeded,
        jpeg.decode.rgbaInto(u8, allocator, source, &pixels, 3, limited),
    );
    for (pixels) |pixel| try std.testing.expectEqual(empty, pixel);

    const crop = try jpeg.decode.rgbaInto(u8, allocator, source, &pixels, 3, options);
    try std.testing.expectEqual(5, crop.pixels.len);
    for (0..2, [_][]const u8{ "GH", "KL" }) |y, letters| {
        for (crop.row(y).?, letters) |pixel, letter| {
            try std.testing.expectEqual([4]u8{ letter, letter, letter, 255 }, pixel);
        }
    }
    try std.testing.expectEqual(empty, pixels[2]);
    try std.testing.expectEqual(empty, pixels[5]);
}
```

Pass zero for tightly packed rows. Any other stride must be at least
the selected width or you get `InvalidStride`. Count the complete steps
to the last row, then just the visible pixels in that row. Here
`(height - 1) * stride + width` gives `1 * 3 + 2 = 5` pixels, or 20
bytes for RGBA8 and 40 bytes for RGBA16.

The returned `RgbaImage(Channel).View` reports the selected `width`,
`height` and actual `stride`. Its `pixels` slice includes the gap after
H but ends at L. `row(0)` starts at G, `row(1)` starts at K and
`row(2)` returns `null`. Read the view before reusing or freeing your
buffer. Keep its addressed span separate from the source bytes and
reusable tables to avoid `OverlappingStorage`.

## Set limits and handle failures

Pass `decode.Options` directly to `nativeAlloc` or in the `decode`
field of `RgbaOptions`. Its `limits` apply after
[source inspection](jpeg-inspection.md). A crop can reduce output
storage while still requiring work across the entire picture.

| `decode.Limits` field | Default | What counts |
| --- | --- | --- |
| `maximum_source_pixels` | 64 × 1024 × 1024 | All stored pixels, 12 in the crop example |
| `maximum_output_bytes` | 512 MiB | All native sample bytes or the RGBA span including gaps |
| `maximum_row_bytes` | 512 KiB | One borrowed row from a [row reader](jpeg-rows.md) |
| `maximum_scratch_bytes` | 192 MiB | Temporary memory in use at once, excluding fixed stack space |
| `maximum_unit_visits` | 16 × 1024 × 1024 | Each visit to a coded block or predictive sample, including padding, refinements and repeated passes |

Hierarchical pictures also count each sample when building or updating
a reference image. Even `rgbaInto` needs a scratch allocator. To keep
your destination unchanged on failure, the decoder can hold intermediate
samples or blocks until verification finishes. With less scratch space
it may read part of a scan again, spending more of the work allowance.

`MissingJpegTable` means the picture refers to a numbered table the
decoder could not find. For an abbreviated picture, pass the matching
[shared tables](jpeg-tables.md) through `Options.tables`. To collect
definitions from a complete picture, start with an empty set.
Give the decoder exclusive access during the call. Failure
leaves the tables and any caller destination unchanged.

`decode.Error` covers invalid data, unsupported choices and limits.
`InvalidRegion` means the crop is empty or extends outside the stored
picture. `OutputBudgetExceeded` means the selected layout exceeds
your byte limit. The second attempt above needs 20 bytes but allows only 19.
`AllocError` adds `OutOfMemory` for both allocating calls. `IntoError`
includes those errors and adds `DestinationTooSmall` for a short buffer.

[Back to JPEG](jpeg.md) · [Decode API](../src/jpeg/decode.zig)
