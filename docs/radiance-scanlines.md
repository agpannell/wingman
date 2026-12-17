# Write a Radiance picture one scanline at a time

A renderer can send each finished row straight to a file instead of
keeping the whole picture in memory. `radiance.encode.StreamEncoder`
takes a `std.Io.Writer` and enough temporary space for one **scanline**,
a complete row or column.

Choose the [file order](radiance-inspection.md#follow-the-file-order)
that matches the way you produce pixels. The encoder takes them in
that order. If you already have a top-left image in memory,
[write the complete picture](radiance-writing.md) and let Wingman
reorder it for you.

## Send pixels in file order

Imagine a picture with red values arranged like this.

```text
top       1  2  3
bottom    4  5  6
```

| Layout | Calls in order | Pixels per call |
| --- | --- | --- |
| Default rows, `-Y 2 +X 3` | 1 2 3, then 4 5 6 | 3 |
| Columns starting at the bottom, `+X 3 +Y 2` | 4 1, then 5 2, then 6 3 | 2 |

The example writes the columns. It compares the result with a file
made from ordinary rows using the same layout. A fixed writer keeps
the bytes in memory so the test can inspect them.

```zig
const std = @import("std");
const radiance = @import("wingman").radiance;
const encode = radiance.encode;

test "send columns from bottom to top" {
    const layout: radiance.ScanLayout = .{
        .width = 3,
        .height = 2,
        .order = .{ .scanlines = .columns, .vertical = .bottom_to_top },
    };
    const options: encode.Options = .{};
    const allocator = std.testing.allocator;
    const size = try encode.scratchBytes(layout, options.packets, options.limits);
    const scratch = try allocator.alloc(u8, size);
    defer allocator.free(scratch);

    var output: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&output);
    const basis: radiance.ColorDescription.Basis = .{ .rgb = .radiance };
    var encoder = try encode.StreamEncoder.init(&writer, layout, basis, scratch, options);
    for ([_]f32{ 1, 2, 3 }) |top| {
        try encoder.writeScanline(&.{ .{ top + 3, 0, 0 }, .{ top, 0, 0 } });
    }
    try encoder.finish();
    try writer.flush();

    const image: radiance.ImageInput = .{
        .layout = layout,
        .pixels = &.{
            .{ 1, 0, 0 }, .{ 2, 0, 0 }, .{ 3, 0, 0 },
            .{ 4, 0, 0 }, .{ 5, 0, 0 }, .{ 6, 0, 0 },
        },
    };
    const expected = try encode.alloc(allocator, image, options);
    defer allocator.free(expected);
    try std.testing.expectEqualSlices(u8, expected, writer.buffered());
}
```

Use `layout.scanlineCount()` for the number of calls and
`layout.scanlineLength()` for the number of pixels in each call.
`layout.rasterPosition` maps a scanline and pixel index back to the
original picture. A line in the wrong direction can have the right
length, so the encoder cannot detect a flipped image.

## Choose what to send

`init` writes the header immediately. Pass the same packet choice and
limits to `encode.scratchBytes` and `init`. The basis and
[metadata](radiance-writing.md#describe-adjustments-already-made)
describe all the scanlines. You can release the metadata records and
their text when `init` returns.

The encoder keeps the layout, packet mode and limits in `plan`.
Its `quantizer` determines which very dim pixels become black.
Leave both fields unchanged. To change either setting, start a new
picture with the new options.

- `writeScanline` takes `[3]f32` pixels in the declared RGB or XYZ
  basis. It applies the [quantization policy](radiance-writing.md#see-which-values-survive)
  from `encode.Options`.
- `writeStoredScanline` takes `[4]u8` pixels already in RGBE or XYZE.
  Supply the four bytes of each pixel, without packet headers or run
  counts. The encoder keeps even the first three bytes of a black
  pixel whose exponent is zero. To keep the original file header too,
  [repack the picture](radiance-repacking.md).

Keep the writer, its buffer and scratch alive and separate until you
finish or abandon the picture. Keep each input slice separate from
all three. You can reuse it as soon as the call returns. The encoder
borrows these buffers and needs no cleanup call.

## Retry a rejected row

A validation failure leaves the same scanline pending. Here the
first row has a negative value. After correcting it, the caller
checks for missing rows and supplies the second as stored bytes.

```zig
const std = @import("std");
const radiance = @import("wingman").radiance;
const StreamEncoder = radiance.encode.StreamEncoder;

test "correct a rejected row and finish a missing one" {
    var output: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&output);
    var scratch: [4]u8 = undefined;
    const layout: radiance.ScanLayout = .{ .width = 1, .height = 2 };
    var encoder = try StreamEncoder.init(&writer, layout, .xyz, &scratch, .{});
    const header_size = encoder.written;
    try std.testing.expectError(error.InvalidSample, encoder.writeScanline(&.{.{ -1, 0, 0 }}));
    try std.testing.expectEqual(header_size, writer.buffered().len);
    try encoder.writeScanline(&.{.{ 1, 0.5, 0.25 }});
    try std.testing.expectError(error.IncompletePicture, encoder.finish());
    try std.testing.expectEqual(1, encoder.remaining);
    try encoder.writeStoredScanline(&.{.{ 5, 6, 7, 0 }});
    try encoder.finish();
    try writer.flush();
    try std.testing.expectEqualSlices(u8, &.{ 5, 6, 7, 0 }, writer.buffered()[header_size + 4 ..]);
}
```

## Finish and handle writer failures

`finish` checks that every scanline reached the writer. It writes
nothing. Call `writer.flush()` yourself and handle its errors too.
Flushing a fixed writer leaves its bytes in memory. A buffered file
writer may still need to send them to the file.

A writer can fail partway through a scanline. This example gives
the writer room for the header and only two bytes of a four-byte
pixel. Retrying could duplicate bytes, so the encoder stops.

```zig
const std = @import("std");
const radiance = @import("wingman").radiance;
const StreamEncoder = radiance.encode.StreamEncoder;

test "a writer failure ends the picture" {
    const header = "#?RADIANCE\nFORMAT=32-bit_rle_xyze\n\n-Y 1 +X 1\n";
    var output: [header.len + 2]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&output);
    var scratch: [4]u8 = undefined;
    const layout: radiance.ScanLayout = .{ .width = 1, .height = 1 };
    var encoder = try StreamEncoder.init(&writer, layout, .xyz, &scratch, .{});
    const row = [_][3]f32{.{ 1, 0.5, 0.25 }};
    try std.testing.expectError(error.WriteFailed, encoder.writeScanline(&row));
    try std.testing.expect(encoder.failed);
    try std.testing.expectEqual(header.len, encoder.written);
    try std.testing.expectError(error.WriteFailed, encoder.writeScanline(&row));
    try std.testing.expectError(error.WriteFailed, encoder.finish());
}
```

`written` counts the header and complete scanlines, excluding any
part of a failed line. Discard the incomplete output or restore the
destination to its starting position before starting a new picture.
If you need a destination that stays unchanged on failure, use
[`encode.into`](radiance-writing.md#reuse-scratch-and-output-buffers).

| Error set | How to respond |
| --- | --- |
| `StreamEncoder.InitError` | Check the layout, [header and limits](radiance-writing.md#check-limits-and-errors), scratch size and overlap. `WriteFailed` can leave a partial header. |
| `StreamEncoder.ScanlineError` | For `InvalidScanlineLength` or `OverlappingStorage`, fix the input and retry. `PictureComplete` means no more lines fit. `EncodedBudgetExceeded` or `WorkBudgetExceeded` leaves the line pending. To change limits, restart. `WriteFailed` ends the session. |
| `StreamEncoder.WriteError` | Adds `InvalidSample` and `SampleOutOfRange` for floating-point pixels. Correct the values and retry. |
| `StreamEncoder.WriteStoredError` | Adds [`ReservedPacketMarker`](radiance-repacking.md#when-a-pixel-looks-like-a-packet) for stored pixels. Changing packet mode requires a new encoder. |
| `StreamEncoder.FinishError` | Supply missing lines after `IncompletePicture`. Start over after `WriteFailed`. |

[Back to Radiance HDR](radiance.md) · [StreamEncoder source](../src/radiance/StreamEncoder.zig)
