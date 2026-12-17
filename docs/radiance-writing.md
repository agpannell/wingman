# Write a Radiance picture

Use `radiance.encode.alloc` when you have all the pixels and want
a complete file in memory. This example writes the bright pixel
and black pixel from [Read your first picture](radiance.md#read-your-first-picture).
It opens the result to check what went into the file.

```zig
const std = @import("std");
const radiance = @import("wingman").radiance;

test "write a bright pixel and a black pixel" {
    const image: radiance.ImageInput = .{
        .layout = .{ .width = 2, .height = 1 },
        .pixels = &.{ .{ 2, 0.5, 0.25 }, .{ 0, 0, 0 } },
    };
    const allocator = std.testing.allocator;
    const bytes = try radiance.encode.alloc(allocator, image, .{});
    defer allocator.free(bytes);

    const source = try radiance.Source.open(bytes, .{});
    try std.testing.expectEqual(.rgbe, source.header.format);
    const body = bytes[source.header.pixel_data_offset..];
    try std.testing.expectEqualSlices(u8, &.{ 128, 32, 16, 130, 0, 0, 0, 0 }, body);
}
```

Write all of `bytes` to your file, including the text header. The
slice belongs to you. Free it with the same allocator once you have
finished with any readers that borrow it. The encoder releases its
temporary storage before returning.

## Describe your pixels

`radiance.ImageInput` borrows your pixels for the duration of the call.
Start with the top left pixel and work across each row, then down.

| Field | What to supply |
| --- | --- |
| `layout` | A `radiance.ScanLayout` with positive width and height. Its `order` controls [how the file is read](radiance-inspection.md#follow-the-file-order). The default writes rows from top to bottom and pixels from left to right. |
| `pixels` | One `[3]f32` triple per pixel. Each visible component must be finite, nonnegative and less than 2¹²⁷. |
| `stride` | Distance in pixels between starts of consecutive rows. Zero uses the width. A larger value skips padding after each row. |
| `basis` | The meaning of the three numbers. The default is Radiance RGB. Use `.{ .rgb = primaries }` for your own RGB primaries or `.xyz` for CIE XYZ. |

Even if you choose columns for the file, supply rows in memory.
A two-by-two picture with `stride = 3` needs five slots. The encoder
skips the third slot and reads the last two pixels from slots four
and five. The final row needs no padding.

The last argument to the writing functions is `encode.Options`.
Use `quantization` for very dark pixels, `packets` for compression,
`metadata` for header declarations and `limits` to bound resources.

## See which values survive

**Quantization** means choosing among the values the file can store.
Each RGBE or XYZE pixel has only four bytes. Its brightest component
sets the step size for all three components. The encoder rounds each
component down to a whole number of steps.

For the first pixel above the step is 1/64. Both 2 and 2.001 fit in
step 128, so they produce the same red byte. Decoding returns the
[midpoint of that step](radiance.md#why-four-bytes-become-three-numbers).
You can use `encode.quantize` to check one pixel without writing a file.

```zig
const std = @import("std");
const encode = @import("wingman").radiance.encode;

test "inspect precision and choose a black cutoff" {
    const word = try encode.quantize(.{ 2.001, 0.5, 0.25 }, .radiance);
    try std.testing.expectEqual([4]u8{ 128, 32, 16, 130 }, word);

    const dim = [3]f32{ 0x1p-128, 0, 0 };
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, try encode.quantize(dim, .radiance));
    try std.testing.expectEqual([4]u8{ 128, 0, 0, 1 }, try encode.quantize(dim, .full_range));
}
```

`encode.Quantization.radiance` is the default. It writes black when
the largest component is at most 10⁻³². With `.full_range`, only
values below 2⁻¹²⁸ for the largest component become black.
Both policies use the same precision above the cutoff.

`encode.QuantizeError` distinguishes `InvalidSample` for negative or
nonfinite components from `SampleOutOfRange` for finite values at
or above 2¹²⁷. Negative zero counts as zero.

## Choose how to store the bytes

A scanline is one row or column in the file. Run-length encoding
(RLE) saves space by recording a repeated value and a count.
`encode.PacketMode` applies to every scanline. All four modes
preserve the same quantized bytes.

| `packets` | What the encoder writes |
| --- | --- |
| `.automatic` | The default chooses component RLE for scanlines of 17 through 32,767 pixels and flat storage otherwise. |
| `.flat` | Four consecutive bytes per pixel, as in the first example. |
| `.legacy_rle` | Runs of identical four-byte pixels. |
| `.component_rle` | Separate runs for each component and the exponent. Requires 8 through 32,767 pixels per scanline. |

Use width for rows and height for columns. A 32-by-4 picture uses
component RLE by default when written as rows and flat storage when
written as columns. The `FORMAT` line identifies RGBE or XYZE and
stays the same when you change compression.

## Describe adjustments already made

`encode.Metadata` describes the numbers you supply. Setting `exposure`
to 2 tells a reader that the pixels already include that multiplier.
The encoder leaves the brightness alone. See
[how a reader can undo the adjustment](radiance-color.md#undo-exposure-and-color-correction).

| Field | Meaning |
| --- | --- |
| `exposure` | Multiplier applied to all components. |
| `color_correction` | Three multipliers, one per component. |
| `gamma` | The producer's declaration about the relationship between stored values and light. [Choose how to read gamma](radiance-color.md#decide-what-gamma-means). |
| `pixel_aspect_ratio` | Height of one pixel divided by its width. Square pixels have a ratio of 1. |
| `records` | Extra `radiance.Source.Record` lines such as `SOFTWARE` or `VIEW`, in the order supplied. |

Leave numeric fields `null` to omit them. Supplied factors must be
positive and finite. Each extra record needs nonempty text without
line endings. Tabs are allowed. Other ASCII control characters are
rejected. Keep the records and their text unchanged during encoding.

The encoder writes `FORMAT` from `basis` and adds `PRIMARIES` for
custom RGB primaries. Supply finite coordinates. Use the fields
above for `EXPOSURE`, `COLORCORR`, `GAMMA` and `PIXASPECT`. Putting
any of these six assignments in `records` causes `InvalidMetadata`.

## Reuse scratch and output buffers

**Scratch** is temporary space for the current scanline and its packets.
`encode.scratchBytes` returns its size in bytes. `encode.encodedSize`
checks the actual pixels and header and counts the entire file.
Use it when you need the exact size before writing. If you already
have enough room, call `encode.into` directly.

```zig
const std = @import("std");
const radiance = @import("wingman").radiance;
const encode = radiance.encode;

test "reuse scratch and preserve the destination on failure" {
    const image: radiance.ImageInput = .{
        .layout = .{ .width = 2, .height = 2 },
        .stride = 3,
        .pixels = &.{
            .{ 2, 0.5, 0.25 }, .{ 0, 0, 0 }, .{ -1, -1, -1 },
            .{ 0, 1, 0 },      .{ 0, 0, 1 },
        },
    };
    const options: encode.Options = .{
        .metadata = .{ .exposure = 2, .records = &.{.{ .text = "SOFTWARE=Example" }} },
    };
    const allocator = std.testing.allocator;
    const needed = try encode.scratchBytes(image.layout, options.packets, options.limits);
    const scratch = try allocator.alloc(u8, needed);
    defer allocator.free(scratch);

    const size = try encode.encodedSize(image, scratch, options);
    const output = try allocator.alloc(u8, size + 1);
    defer allocator.free(output);
    @memset(output, 0xaa);
    try std.testing.expectError(
        error.DestinationTooSmall,
        encode.into(image, output[0 .. size - 1], scratch, options),
    );
    for (output) |byte| try std.testing.expectEqual(0xaa, byte);

    const file = try encode.into(image, output, scratch, options);
    try std.testing.expectEqual(size, file.len);
    try std.testing.expectEqual(0xaa, output[size]);
    const source = try radiance.Source.open(file, .{});
    try std.testing.expectEqual(2.0, source.header.metadata.exposure);
    try std.testing.expectEqual(128, file[source.header.pixel_data_offset]);

    const owned = try encode.allocWithScratch(allocator, image, scratch, options);
    defer allocator.free(owned);
    try std.testing.expectEqualSlices(u8, file, owned);
}
```

The negative triple occupies the padding slot. Only visible pixels
are checked. The first red byte is still 128 with exposure declared.

- `into` returns the written part of `output`. Keep the original
  allocation to free it. Every error leaves the destination unchanged.
  On success the unused tail stays untouched.
- `allocWithScratch` borrows the same scratch and allocates a separate
  file. Free that result just as you would the result of `alloc`.

Scratch can change on failure. Keep the full scratch and destination
slices separate from each other, the pixels, the record array and
the record text, even when you only expect to use a prefix.

## Check limits and errors

`encode.PlanError` covers `scratchBytes`. Check for `InvalidExtent`,
`UnsupportedScanlineLength` or arithmetic that would cause `SizeOverflow`.
The [resource limits](radiance.md#resource-limits) can also reject the
dimensions, pixel count, scratch space, encoded bytes or work.

`encode.Error` adds checks for the full picture. For `InvalidStride`
or `TooFewPixels`, allow at least the width for each row and count
`(height - 1) × stride + width` pixels using the effective stride.
For `ScratchTooSmall` or `OverlappingStorage`, check the supplied
slices. Check the sample and metadata rules above. `MetadataLimitExceeded`
can mean too many records, including generated ones, or too many
header bytes through the resolution line.

`encode.IntoError` adds `DestinationTooSmall`. `encode.AllocError`
adds `OutOfMemory`. An allocating call can temporarily reserve more
space than the final file occupies.

If `encodedSize` succeeds but `into` reports `WorkBudgetExceeded`,
check `maximum_work_units`. Each pass counts the file bytes plus one
visit per pixel for flat storage, two for legacy RLE or five for
component RLE. The sizing and allocating calls each budget one pass.
`into` budgets two so it can check the picture before changing your
destination. Each call checks its own allowance.

[Back to Radiance HDR](radiance.md) · [Image input](../src/radiance/ImageInput.zig) ·
[Encoder](../src/radiance/encode.zig)
