# Write a JPEG

Start with the values that describe your picture. For grayscale you
need one brightness value per pixel. For RGB you need red, green and
blue. Each of these channels is a **component**, and one value in a
component is a **sample**.

`jpeg.ImageInput` tells Wingman where those samples live. You can
[read several components from the same array](#use-packed-rgb-pixels)
or [supply separate arrays](#give-each-component-its-own-grid).
Choose the output method independently of the input layout.

| What you need | Call | Who owns the JPEG |
| --- | --- | --- |
| One file of unknown size | `jpeg.encode.alloc` | You free the returned bytes with the same allocator |
| A file in [an existing buffer](#write-into-a-buffer) | `jpeg.encode.into` | You keep the buffer and use just the returned slice |
| [An exact size or repeated writes](#measure-before-writing) | `jpeg.encode.Prepared.initAlloc` followed by `writeInto` | You supply a buffer for each write |

Run each test independently with the [package setup](../README.md#use-it-in-a-project).

## Use packed RGB pixels

Suppose you have a two-by-two picture. Each pixel occupies three
consecutive bytes, and two unused bytes follow each row. The dots
below show the unused bytes.

```text
Byte offset     0  1  2   3  4  5   6  7
First row       R  G  B   R  G  B   ·  ·
Second row      R  G  B   R  G  B   ·  ·
```

The first red sample starts at offset 0, green at 1 and blue at 2.
From any red sample, move three elements to the right to reach the
next red in that row. Move eight from the start of one row to the
same position in the next. These distances are the **pixel stride**
and **row stride**. All three components can share the same array.

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "write packed RGB with two padding bytes per row" {
    const allocator = std.testing.allocator;
    const rgb = [_]u8{
        255, 0, 0,   0,   255, 0,   99, 99,
        0,   0, 255, 255, 255, 255, 99, 99,
    };
    var channels: [3]jpeg.ImageInput.Component = undefined;
    for (&channels, "RGB", 0..) |*channel, id, offset| {
        channel.* = .{
            .id = id,
            .samples = .{ .bytes = rgb[offset..] },
            .pixel_stride = 3,
            .row_stride = 8,
        };
    }
    const image: jpeg.ImageInput = .{
        .width = 2,
        .height = 2,
        .color = .rgb,
        .components = &channels,
    };
    const bytes = try jpeg.encode.alloc(allocator, image, .{});
    defer allocator.free(bytes);

    const source = try jpeg.Source.open(bytes, .{});
    try std.testing.expectEqual(2, source.header.width);
    try std.testing.expectEqual(2, source.header.height);
    try std.testing.expectEqual(3, source.header.component_count);

    var decoded = try jpeg.decode.rgbaAlloc(u8, allocator, source, .{});
    defer decoded.deinit(allocator);
    const blue = decoded.pixels[2];
    try std.testing.expect(blue[2] > blue[0] and blue[2] > blue[1]);
}
```

The result is a complete JPEG. You can write `bytes` directly to a
file. The default options use sequential DCT, which describes the
picture in blocks and rounds some detail away. To check that we
skipped the padding, the test decodes the first pixel of the second
row. Blue should still be its strongest channel, even if the exact
values changed. For an exact comparison, see the predictive example
below.

### Describe the layout

- `width` and `height` are the full picture dimensions in pixels.
  Both must be positive. Put one to four entries in `components` in
  the order expected by `color`. Give each `Component` a distinct `id`.
  The identifier travels in the JPEG. The offset into your array comes
  from where you start the `samples` slice.
- `pixel_stride` defaults to 1 and must be positive. `row_stride`
  defaults to 0, which means the component's column count times its
  pixel stride. In the RGB example that would give 6 and read the
  padding as part of the next row.
- Count strides in elements of `ImageInput.Samples`. Use `.bytes` for
  a slice of `u8` or `.words` for native `u16` values. A stride of 3
  in a word slice advances six bytes. Each slice must reach the last
  sample of the last row. You can omit padding after that sample.
- Keep the samples and component records alive and unchanged until
  the call finishes. The encoder reads the supplied values directly.
  Apply any color conversion, rotation or resizing before encoding.

For packed RGBA you can start the RGB slices at the same offsets and
use `pixel_stride = 4` to skip alpha. JPEG will lose the transparency.
If transparent pixels should appear against a particular background,
blend them with that background first.

### Choose the color meaning

`ImageInput.Color` describes the supplied channels. For example,
selecting `.ycbcr` tells Wingman that you already converted your data.

| `color` | Components in order |
| --- | --- |
| `.unspecified` (default) | One to four components without a color declaration |
| `.grayscale` | Brightness |
| `.rgb` | Red, green, blue |
| `.ycbcr` | Brightness (Y), blue difference (Cb), red difference (Cr) |
| `.cmyk` | Cyan, magenta, yellow, black with zero meaning no ink |
| `.adobe_cmyk` | The same four inks with the scale reversed |
| `.ycck` | Y, Cb, Cr and inverted black |

The writer adds an Adobe marker for RGB, inverted CMYK and YCCK.
For YCbCr it adds one unless you supply JFIF metadata. See
[how readers interpret these markers](jpeg-metadata.md#interpret-the-color-channels).

## Give each component its own grid

A picture can store more brightness samples than color samples. For
a three-by-two picture, give Y a horizontal and vertical sampling
factor of 2 and leave both factors at 1 for Cb and Cr. This layout is
often called 4:2:0. Each color component has two columns and one row.
The odd last column still needs a color sample.

```text
Y          Cb       Cr
a b c      g h      i j
d e f
```

For each axis, multiply the picture dimension by the component's
factor, divide by the largest factor on that axis and round up.
Here the color width is 3 × 1 / 2 rounded up to 2.
`horizontal_sampling` and `vertical_sampling` each range from 1 to 4.
Equal factors across components give full resolution. Supply the
reduced arrays yourself when you choose different resolutions.

The next example uses twelve-bit samples and predictive coding. This
method stores differences from neighboring samples. With the default
predictive settings, every sample survives exactly.

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "preserve twelve-bit samples on different grids" {
    const allocator = std.testing.allocator;
    const y = [_]u16{ 0, 512, 1024, 2048, 3072, 4095 };
    const cb = [_]u16{ 1900, 2100 };
    const cr = [_]u16{ 2100, 1900 };
    const image: jpeg.ImageInput = .{
        .width = 3,
        .height = 2,
        .precision = 12,
        .color = .ycbcr,
        .components = &.{
            .{
                .id = 1,
                .horizontal_sampling = 2,
                .vertical_sampling = 2,
                .samples = .{ .words = &y },
            },
            .{ .id = 2, .samples = .{ .words = &cb } },
            .{ .id = 3, .samples = .{ .words = &cr } },
        },
    };
    const bytes = try jpeg.encode.alloc(allocator, image, .{ .coding = .{ .predictive = .{} } });
    defer allocator.free(bytes);

    const source = try jpeg.Source.open(bytes, .{});
    var decoded = try jpeg.decode.nativeAlloc(u16, allocator, source, .{});
    defer decoded.deinit(allocator);
    try std.testing.expectEqualSlices(u16, &y, decoded.plane(0).?.samples);
    try std.testing.expectEqualSlices(u16, &cb, decoded.plane(1).?.samples);
    try std.testing.expectEqualSlices(u16, &cr, decoded.plane(2).?.samples);
}
```

`precision` tells the encoder how many bits each sample uses. It
defaults to 8. DCT accepts 8 or 12 bits and predictive coding accepts
2 through 16. Above eight bits use `.words`. A twelve-bit sample
ranges from 0 to 4095 even in a sixteen-bit element. Compare
[native samples](jpeg-decoding.md#read-the-stored-values) when you
need to check those values before display scaling.

Each component also selects numbered [coding tables](jpeg-tables.md#read-the-slots).
`dc_table` selects the table for block averages or prediction errors.
`ac_table` selects the table for detail in a block. `quantization_table`
selects the rounding steps for DCT. Each defaults to slot 0.
See [JPEG coding choices](jpeg-coding.md) for custom settings.

## Write into a buffer

`encode.into` takes a scratch allocator for temporary work. The returned
slice borrows the beginning of your buffer. Send only that slice to a
file or connection. Keep the buffer alive until you finish using it.

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "reuse storage after a short JPEG destination" {
    const allocator = std.testing.allocator;
    const image: jpeg.ImageInput = .{
        .width = 2,
        .height = 1,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &.{ 0, 255 } } }},
    };
    var buffer: [1024]u8 = @splat(0xaa);
    try std.testing.expectError(
        error.DestinationTooSmall,
        jpeg.encode.into(allocator, image, buffer[0..1], .{}),
    );
    const limited: jpeg.encode.Options = .{ .limits = .{ .maximum_output_bytes = 1 } };
    try std.testing.expectError(
        error.OutputBudgetExceeded,
        jpeg.encode.into(allocator, image, &buffer, limited),
    );
    for (buffer) |byte| try std.testing.expectEqual(0xaa, byte);

    const bytes = try jpeg.encode.into(allocator, image, &buffer, .{});
    const source = try jpeg.Source.open(bytes, .{});
    try std.testing.expectEqual(2, source.header.width);
    for (buffer[bytes.len..]) |byte| try std.testing.expectEqual(0xaa, byte);
}
```

The first attempt offers only one byte of storage. The second offers
the whole buffer but permits a file of only one byte. Both fail and
leave the buffer unchanged. The third uses the default limits.

This particular picture fits in 1024 bytes. The size of a JPEG depends
on the image content, compression settings and metadata. To reserve
exactly enough space, measure the picture first.

## Measure before writing

`encode.Prepared.initAlloc` validates the inputs and counts the bytes the
writer will produce. You can then ask for `encodedSize()` and call
`writeInto` repeatedly without any further allocation by the encoder.

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "measure once and write two identical JPEGs" {
    const allocator = std.testing.allocator;
    const image: jpeg.ImageInput = .{
        .width = 1,
        .height = 1,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &.{128} } }},
    };
    var prepared = try jpeg.encode.Prepared.initAlloc(allocator, image, .{});
    defer prepared.deinit(allocator);

    const size = prepared.encodedSize();
    const first = try allocator.alloc(u8, size);
    defer allocator.free(first);
    const second = try allocator.alloc(u8, size);
    defer allocator.free(second);

    try std.testing.expectError(error.DestinationTooSmall, prepared.writeInto(first[0 .. size - 1]));
    const a = try prepared.writeInto(first);
    const b = try prepared.writeInto(second);
    try std.testing.expectEqual(size, a.len);
    try std.testing.expectEqualSlices(u8, a, b);
}
```

Preparation copies the quantizers and entropy tables. It borrows the
samples, component records, custom scan scripts and metadata. Keep
those unchanged until `deinit`. Give the prepared value one owner and
release it with the original allocator. Each completed file can outlive
the prepared value as long as its destination stays alive.

## Set encoder limits

Set `jpeg.encode.Options.limits` to an `encode.Limits` value. You can
override a single field and leave the others at their defaults.
For example, raising the dimension limit for a wide panorama still
leaves a separate limit on the total number of pixels.

| Field | Default | What counts | Error if exceeded |
| --- | --- | --- | --- |
| `maximum_dimension` | 4096 | Width or height in pixels | `DimensionBudgetExceeded` |
| `maximum_pixels` | 64 × 1024 × 1024 | Width times height before subsampling | `PixelBudgetExceeded` |
| `maximum_output_bytes` | 160 MiB | The complete JPEG, including headers and metadata | `OutputBudgetExceeded` |
| `maximum_scratch_bytes` | 192 MiB | Heap storage in use at once for coefficients and progressive table preparation | `ScratchBudgetExceeded` |
| `maximum_metadata_bytes` | 1 MiB | Application and comment records including framing and automatic Adobe markers | `MetadataLimitExceeded` |
| `maximum_scans` | 1024 | Generated or custom scans | `WorkBudgetExceeded` |
| `maximum_unit_visits` | 64 × 1024 × 1024 | Blocks or predictive samples visited in one traversal of the scans | `WorkBudgetExceeded` |

A traversal counts padding and repeated visits during refinement. For
example, a grayscale block sent in four progressive passes costs four
visits. Reducing the scan count can bring a picture within both work
limits. A shorter destination buffer only changes how many output
bytes you can receive.

## Diagnose a failed write

`encode.alloc` and `Prepared.initAlloc` return `encode.AllocError`, which
includes `encode.Error` and `OutOfMemory`. `Prepared.writeInto` returns
`encode.WriteError`. `encode.into` can encounter either set of errors
and combines them in `encode.IntoError`. Both caller-buffer methods
leave the entire destination unchanged on failure.

| Error | What to check |
| --- | --- |
| `InvalidImage` | Check dimensions, channel count, unique IDs, sample storage, precision and strides. |
| `InvalidSample` | Check that each value fits the selected precision. |
| `InvalidQuantization`, `InvalidScanScript` | Check the [rounding tables and scan order](jpeg-coding.md). |
| `InvalidHuffmanTable`, `MissingHuffmanSymbol`, `InvalidConditioning` | Check the [entropy settings](jpeg-entropy.md). |
| `InvalidMetadata` | Check the [metadata fields and record sizes](jpeg-metadata.md#write-metadata). |
| `SizeOverflow` | Check that size calculations, including sample offsets and strides, fit on this platform. |
| `DestinationTooSmall` | Give the writer more space. With a prepared picture, retry the write directly. |
| `OverlappingStorage` | Keep the output separate from retained inputs, scratch storage and the prepared value. |

[Back to JPEG](jpeg.md) · [Input types](../src/jpeg/ImageInput.zig) ·
[Encoder](../src/jpeg/encode.zig) · [Prepared output](../src/jpeg/PreparedEncoding.zig)
