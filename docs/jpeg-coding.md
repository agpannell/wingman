# Choose JPEG compression settings

Once you have [described your samples](jpeg-writing.md), decide which
values the reader must recover and how you want to deliver them.
Pass these choices in `jpeg.encode.Options` to `alloc`, `into` or
`Prepared.initAlloc`.

| Goal | Where to start |
| --- | --- |
| Write an ordinary photograph | Pass `.{}` for sequential [block compression](#control-how-much-detail-survives) |
| Let a viewer build up the picture in stages | Set `coding.dct.process` to `.progressive` and [choose the scans](#send-the-same-picture-in-stages) |
| Recover the exact input samples | Select [predictive coding](#preserve-samples-with-predictive-coding) and leave `point_transform` at zero |
| Reset the coding state periodically | Set a [restart interval](#count-restart-intervals) |

[Huffman and arithmetic coding](jpeg-entropy.md) control how the
encoder packs the resulting values into bits.

`Options.Coding` is a tagged union. Choose `.dct` or `.predictive`
when building the options. Run each test below independently with the
[package setup](../README.md#use-it-in-a-project).

## Control how much detail survives

The **discrete cosine transform** (DCT) describes an eight-by-eight
block of samples with 64 numbers called coefficients. The first, DC,
represents the block average. The other 63, AC, describe changes
within the block, from broad shading to fine detail.

The encoder rounds each coefficient in steps. This is **quantization**.
For example, a coefficient of 9 rounded to the nearest multiple of 4
becomes 8. With a step of 20 it becomes zero. Larger steps can shrink
the file by leaving less detail to store. A decoder cannot recover what
the rounding removed.

### Choose the steps

`encode.Quantization` is an array of 64 positive `u16` steps. Supply
one to four arrays in `encode.Dct.quantization_tables`. Each component
selects an array with its `quantization_table` index, starting at zero.
Arrange each eight-by-eight table in row order with the DC step first.
For eight-bit samples, each step must fit in 1 through 255.

`Dct.default_quantizers` provides two tables, one for brightness and
one for color differences. They use the JPEG Annex K examples with
each step halved and rounded up. All components select slot 0 by
default. To use the second table for both color differences, set
`quantization_table = 1` on Cb and Cr.

For [eight-bit 4:2:0 YCbCr](jpeg-writing.md#give-each-component-its-own-grid),
`Dct.ycbcr420Quantizers` can generate a different table for each
component. The arguments set the initial steps for brightness (Y)
and blue difference (Cb). Red difference (Cr) starts 10% above Cb.
Steps increase toward finer detail, round to the nearest integer
and stay within 1 through 255.

This test reads back the [tables stored in the JPEG](jpeg-tables.md).
The three DC steps are 8, 10 and 11.

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "give each component its own rounding steps" {
    const allocator = std.testing.allocator;
    const image: jpeg.ImageInput = .{
        .width = 2,
        .height = 2,
        .color = .ycbcr,
        .components = &.{
            .{
                .id = 1,
                .horizontal_sampling = 2,
                .vertical_sampling = 2,
                .samples = .{ .bytes = &.{ 30, 80, 150, 200 } },
            },
            .{ .id = 2, .quantization_table = 1, .samples = .{ .bytes = &.{110} } },
            .{ .id = 3, .quantization_table = 2, .samples = .{ .bytes = &.{140} } },
        },
    };
    const steps = jpeg.encode.Dct.ycbcr420Quantizers(8, 10);
    const bytes = try jpeg.encode.alloc(allocator, image, .{
        .coding = .{ .dct = .{
            .quantization_tables = &steps,
            .ac_rounding = .wider_zero_bin,
        } },
    });
    defer allocator.free(bytes);

    const source = try jpeg.Source.open(bytes, .{});
    var tables: jpeg.decode.Tables = .{};
    var decoded = try jpeg.decode.nativeAlloc(u8, allocator, source, .{ .tables = &tables });
    defer decoded.deinit(allocator);
    for ([_]u16{ 8, 10, 11 }, 0..) |expected, slot| {
        const table = tables.quantizers[slot] orelse return error.MissingTable;
        try std.testing.expectEqual(expected, table.values[0]);
    }
}
```

### Round small details

`Dct.ac_rounding` chooses a `Dct.AcRounding` rule. The default
`.nearest` rounds to the closest step, with ties away from zero.
`.wider_zero_bin` treats more small AC values as zero. Its cutoff is
five eighths of a step, rounded up to the next half unit. With a step
of 8, a detail of 4 rounds to 8 under `.nearest` and to 0 under
`.wider_zero_bin`. DC always uses nearest rounding.

## Send the same picture in stages

A **scan** carries part or all of the picture's compressed data.
Sequential JPEG delivers complete blocks. Progressive JPEG can send
the block averages first and fill in detail in later scans. A viewer
can use those stages to show an early preview. Wingman's
[decoder](jpeg-decoding.md) returns the completed picture.

The following test changes the scan order while keeping the rounding
settings fixed. The sequential file uses one scan. The progressive
file uses four. Both recover the same samples.

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "split a grayscale picture into four progressive scans" {
    const allocator = std.testing.allocator;
    const image: jpeg.ImageInput = .{
        .width = 4,
        .height = 1,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &.{ 0, 64, 128, 255 } } }},
    };
    const sequential = try jpeg.encode.alloc(allocator, image, .{});
    defer allocator.free(sequential);
    const progressive = try jpeg.encode.alloc(allocator, image, .{
        .coding = .{ .dct = .{
            .process = .progressive,
            .scans = .successive_approximation,
        } },
    });
    defer allocator.free(progressive);

    const first = try jpeg.Source.open(sequential, .{});
    const second = try jpeg.Source.open(progressive, .{});
    try std.testing.expectEqual(1, first.header.scan_count);
    try std.testing.expectEqual(4, second.header.scan_count);
    var a = try jpeg.decode.nativeAlloc(u8, allocator, first, .{});
    defer a.deinit(allocator);
    var b = try jpeg.decode.nativeAlloc(u8, allocator, second, .{});
    defer b.deinit(allocator);
    try std.testing.expectEqualSlices(u8, a.plane(0).?.samples, b.plane(0).?.samples);
}
```

### Choose a process and scan grouping

`Dct.process` selects the picture organization. `Dct.scans` chooses
how to group the components within that organization. Selecting
`.automatic` for both produces a sequential picture.

| `Dct.Process` | What the encoder writes |
| --- | --- |
| `.automatic` | Baseline when the input meets the requirements below, otherwise extended sequential |
| `.baseline` | Eight-bit sequential JPEG with Huffman coding and DC and AC table indices 0 or 1 |
| `.extended_sequential` | Eight- or twelve-bit sequential JPEG with Huffman or arithmetic coding |
| `.progressive` | Eight- or twelve-bit progressive JPEG with Huffman or arithmetic coding |

| `Dct.Scans` | Sequential | Progressive |
| --- | --- | --- |
| `.automatic` | One scan | One DC scan, then AC scans the encoder can split to save space |
| `.interleaved` | One scan | One DC scan, then one AC scan per component |
| `.separate` | One scan per component | One DC and one AC scan per component |
| `.successive_approximation` | Invalid | Send DC and AC down to bit 1, then refine both through bit 0 |
| `.custom` | Your list of complete component scans | Your list of bands and refinements |

With automatic progressive scans and optimized Huffman coding, the
encoder looks for a useful boundary between coefficients. It can split
a component's AC scan there if the scan and work limits allow.
Choose `.interleaved` for a predictable count, as in the
[three-component example](jpeg-inspection.md#follow-the-components-through-a-frame).

### Write a custom scan list

A custom script is a slice of `Dct.Scan` values in file order.
`components` holds increasing, zero-based indices into the input
array. For example, `&.{0}` selects the first component even if its
`id` is 1. Every scan needs at least one component.

Sequential scans use the default range 0 through 63 and both bit
fields at zero. Include each component exactly once. Progressive
scans use two different ways to divide the work.

- **Bands** select which coefficients to send. `spectral_start` and
  `spectral_end` are inclusive positions in JPEG zigzag order, which
  visits lower frequencies first. Use 0 through 0 for DC. Send a
  component's DC before its AC. An AC scan selects just one component
  and a range within 1 through 63.
- **Refinements** add precision. Set `previous_bit` to 0 on the first
  pass over a band. `current_bit` is the lowest bit sent. A later pass
  sets `previous_bit` to that earlier position and `current_bit` one
  lower. Bit positions range from 0 through 13. Finish every coefficient
  through bit 0.

For example, these four `Dct.Scan` entries reproduce the grayscale
scan grouping above. Every row selects component index 0.

| Pass | `spectral_start` | `spectral_end` | `previous_bit` | `current_bit` |
| --- | --- | --- | --- | --- |
| First DC | 0 | 0 | 0 | 1 |
| First AC | 1 | 63 | 0 | 1 |
| Refine DC | 0 | 0 | 1 | 0 |
| Refine AC | 1 | 63 | 1 | 0 |

## Preserve samples with predictive coding

`encode.Predictive` guesses each sample from its neighbors and stores
the difference between the guess and the actual value. The decoder
can recover every sample when `point_transform` is zero, the default.
This works with 2 through 16 bits of precision.

A nonzero point transform drops that many low bits **before** prediction.
The count must be smaller than the sample precision. Dropping two bits
rounds each value down to a multiple of four. The following test also
places a restart at the beginning of the second row.

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "drop two low bits and restart on a row boundary" {
    const allocator = std.testing.allocator;
    const image: jpeg.ImageInput = .{
        .width = 3,
        .height = 2,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &.{ 1, 6, 11, 13, 18, 255 } } }},
    };
    var options: jpeg.encode.Options = .{
        .coding = .{ .predictive = .{ .predictor = 4, .point_transform = 2 } },
        .restart_interval = 2,
    };
    try std.testing.expectError(
        error.InvalidScanScript,
        jpeg.encode.alloc(allocator, image, options),
    );
    options.restart_interval = 3;
    const bytes = try jpeg.encode.alloc(allocator, image, options);
    defer allocator.free(bytes);

    const source = try jpeg.Source.open(bytes, .{});
    var decoded = try jpeg.decode.nativeAlloc(u8, allocator, source, .{});
    defer decoded.deinit(allocator);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0, 4, 8, 12, 16, 252 },
        decoded.plane(0).?.samples,
    );
}
```

### Choose a predictor

Changing `predictor` can change the size of the differences without
changing the recovered samples. In the table, L is the sample to the
left, A is above and D is diagonally above left. Halves round down.

| `predictor` | Guess for an interior sample |
| --- | --- |
| 1 (default) | L |
| 2 | A |
| 3 | D |
| 4 | L + A − D |
| 5 | L + half of (A − D) |
| 6 | A + half of (L − D) |
| 7 | Half of (L + A) |

The first sample after a start or restart uses the midpoint of the
remaining range. The rest of that first row uses the left neighbor.
The first column of later rows uses the sample above.

`Predictive.scans` defaults to `.interleaved`, which puts all components
in one scan. Use `.separate` for one scan per component. With
`.custom`, supply a slice of `Predictive.Scan` entries. List each
component exactly once across the scans, using increasing indices
within each scan. Each entry has its own `predictor` and `point_transform`
with defaults 1 and 0. The outer settings apply to generated scans only.

## Count restart intervals

A restart marker lets a decoder start predicting again without relying
on the preceding samples or blocks. `Options.restart_interval` counts
**minimum coded units** (MCUs) between restarts. A single-component
scan uses one block per MCU for DCT or one sample for predictive coding.
In the three-column example a row has three MCUs. An interval of two
would break the row, so the encoder rejects it. Predictive intervals
must cover whole scan rows.

When a scan combines components, each contributes its horizontal
sampling factor times its vertical factor in blocks or samples per MCU.
The total may be at most ten. In an interleaved 4:2:0 DCT scan, one MCU
holds four Y blocks, one Cb block and one Cr block.

Both custom scan types have a `restart_interval` field. Leave it `null`
to inherit the picture interval, use 0 to disable restarts or supply a
positive interval for that scan. The picture default is 0.

If you see `InvalidScanScript`, check the component indices, coverage,
refinement order and restart alignment. For `InvalidQuantization`, check
that every selected table exists and its steps fit the sample precision.
For `WorkBudgetExceeded`, check the number of scans and how many blocks
or samples they visit against the limits in `encode.Options`.

[Back to JPEG](jpeg.md) · [Write a JPEG](jpeg-writing.md) ·
[Encoder settings](../src/jpeg/encode.zig)
