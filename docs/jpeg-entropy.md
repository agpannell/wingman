# Choose how JPEG packs the data

After [block compression or prediction](jpeg-coding.md), the encoder
has a sequence of numbers to store. **Entropy coding** uses patterns in
those numbers to fit them into fewer bits. Changing this setting can
change the file size and the type of JPEG a reader must support.
It preserves the values produced by the earlier compression step.

Set `jpeg.encode.Options.entropy` once for the entire picture.
`encode.Entropy` offers two methods.

| Goal | Setting |
| --- | --- |
| Let Wingman choose Huffman codes for this picture | `.{ .huffman = .optimized }` (default) |
| Use [your own Huffman definitions](#supply-huffman-tables) | `.{ .huffman = .{ .custom = &tables } }` |
| Use [adaptive arithmetic coding](#try-arithmetic-coding) | `.{ .arithmetic = .{} }` |

Use Huffman coding when a reader requires baseline JPEG. Arithmetic
coding works with extended sequential, progressive and predictive
pictures. Confirm that the intended reader supports it.

Run each test independently with the [package setup](../README.md#use-it-in-a-project).

## Let the encoder choose Huffman codes

A Huffman code is a bit pattern standing for a **symbol**. For example,
a predictive JPEG can use a symbol to say how many bits follow for a
prediction error. A perfect prediction needs no extra bits. If that
happens often, giving its symbol a short code can save space.

The default `encode.Huffman` choice is `.optimized`. The encoder counts
the symbols it needs and builds codes up to sixteen bits long. The file
also has to carry the table definitions. For progressive pictures, Wingman weighs
that cost against the bits saved by changing tables between scans.
Detail scans can share a table, use separate tables for initial and
refinement scans, or have their own definitions. When scratch space
is tight, the encoder can share one table per slot.

## Supply Huffman tables

Use `.custom` when you already know which symbols your picture needs.
Each `encode.HuffmanTables` value has two arrays of four optional
definitions. A component's `dc_table` and `ac_table` select the slots.

- `dc` covers the size of a difference between block averages or
  between a sample and its prediction. Predictive coding uses only `dc`.
- `ac` covers detail within a block, including runs of zeros and the
  size of the next nonzero coefficient.
- Leave unused slots `null`. The encoder writes the selected definitions
  into the file. The reader can decode it without a separate copy.

This test starts with a single gray sample. The initial prediction for
an eight-bit picture is 128. When the sample is also 128 the difference
is zero. We ask Wingman to build a table for that case and read it back
using [shared JPEG tables](jpeg-tables.md#when-updates-take-effect).
Then we use the same definition to write the picture again.

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "reuse a Huffman table and detect a missing symbol" {
    const allocator = std.testing.allocator;
    var sample = [_]u8{128};
    const image: jpeg.ImageInput = .{
        .width = 1,
        .height = 1,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &sample } }},
    };
    var options: jpeg.encode.Options = .{ .coding = .{ .predictive = .{} } };
    const first = try jpeg.encode.alloc(allocator, image, options);
    defer allocator.free(first);

    var saved: jpeg.decode.Tables = .{};
    const source = try jpeg.Source.open(first, .{});
    var decoded = try jpeg.decode.nativeAlloc(u8, allocator, source, .{ .tables = &saved });
    defer decoded.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &sample, decoded.plane(0).?.samples);

    const tables: jpeg.encode.HuffmanTables = .{ .dc = saved.dc, .ac = saved.ac };
    options.entropy = .{ .huffman = .{ .custom = &tables } };
    const second = try jpeg.encode.alloc(allocator, image, options);
    defer allocator.free(second);
    try std.testing.expectEqualSlices(u8, first, second);

    sample[0] = 129;
    try std.testing.expectError(
        error.MissingHuffmanSymbol,
        jpeg.encode.alloc(allocator, image, options),
    );
}
```

The new difference of 1 needs a symbol the first picture never used.
Switch back to `.optimized` or supply a definition covering every
symbol needed by all scans that select the slot. This also matters
when borrowing definitions from a progressive picture. The decoder
retains the final definition in each slot, which can differ from
what earlier scans used.

### Check a definition

`encode.HuffmanDefinition` is the same type as `decode.Tables.Huffman`.
JPEG assigns codes in a fixed order, so you supply two arrays instead
of a list of bit patterns.

| Field | What to put there |
| --- | --- |
| `counts` | Sixteen counts, starting with the number of one-bit codes and ending with the number of sixteen-bit codes |
| `symbols` | Up to 256 distinct symbols, in code order from shortest to longest. Only the first `sum(counts)` entries are used. |

A selected table must have at least one code. Leave the all-ones code
free for padding. For example, assigning both possible one-bit codes
would use that reserved pattern. Empty or overfull definitions, repeated
symbols and symbols outside the selected process's range can give
`InvalidHuffmanTable`. A missing slot or a required symbol with no
code gives `MissingHuffmanSymbol`.

Keep the definitions alive through the encoding call.
[Prepared output](jpeg-writing.md#measure-before-writing) copies them
during `init`.

## Try arithmetic coding

Arithmetic coding tracks how often each of two possible answers occurs
for decisions such as whether a difference is zero. It adjusts these
estimates as the scan progresses. The decoder updates its estimates
in the same order. Both start fresh at each scan and restart marker.

The test below encodes the same strip of gray pixels twice. Automatic
DCT selects baseline JPEG for the first picture and extended sequential
JPEG for the arithmetic version. Both recover the same rounded values.

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "change the entropy coder and compare recovered samples" {
    const allocator = std.testing.allocator;
    const image: jpeg.ImageInput = .{
        .width = 4,
        .height = 1,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &.{ 15, 64, 128, 250 } } }},
    };
    const huffman = try jpeg.encode.alloc(allocator, image, .{});
    defer allocator.free(huffman);

    var settings: jpeg.encode.ArithmeticConditioning = .{};
    settings.dc[0] = .{ .lower = 1, .upper = 3 };
    settings.ac[0] = 8;
    const arithmetic = try jpeg.encode.alloc(allocator, image, .{
        .entropy = .{ .arithmetic = settings },
    });
    defer allocator.free(arithmetic);

    const first = try jpeg.Source.open(huffman, .{});
    const second = try jpeg.Source.open(arithmetic, .{});
    try std.testing.expectEqual(jpeg.Source.Process.baseline, first.header.first_process);
    try std.testing.expectEqual(
        jpeg.Source.Process.arithmetic_sequential,
        second.header.first_process,
    );

    var a = try jpeg.decode.nativeAlloc(u8, allocator, first, .{});
    defer a.deinit(allocator);
    var b = try jpeg.decode.nativeAlloc(u8, allocator, second, .{});
    defer b.deinit(allocator);
    try std.testing.expectEqualSlices(u8, a.plane(0).?.samples, b.plane(0).?.samples);
}
```

If you explicitly select `.baseline` with arithmetic coding, the encoder
returns `InvalidImage`. Leave the DCT process at `.automatic` to allow
the change shown here.

### Group similar decisions

**Conditioning** determines which observations share a probability
estimate. Start with `encode.ArithmeticConditioning{}`. The example
changes slot 0 in both arrays because the component selects that slot
for both `dc_table` and `ac_table`.

Each `dc` entry is an `ArithmeticConditioning.Difference`. Its
`lower` and `upper` fields are exponents from 0 through 15.
The encoder groups differences by magnitude, keeping separate positive
and negative groups for small and large differences.

| Settings | Zero group | Small magnitudes | Large magnitudes |
| --- | --- | --- | --- |
| Default `lower = 0`, `upper = 1` | 0 | 1–2 | 3 and above |
| Example `lower = 1`, `upper = 3` | 0–1 | 2–8 | 9 and above |

For a positive `lower`, the zero group includes magnitudes through
`2^(lower - 1)`. With `lower = 0` it contains only zero. The small
groups extend through `2^upper`. Grouping a difference of 1 with zero
still preserves that difference.

Each `ac` entry selects the last [zigzag position](jpeg-coding.md#write-a-custom-scan-list)
in the low-frequency group for detail magnitudes. The default is 5.
The example groups positions 1 through 8 together and the rest separately.
Predictive pictures have no AC coefficients.

`InvalidConditioning` means at least one slot has `lower` greater
than `upper` or an AC cutoff outside 1 through 63. All four slots
must be valid. Only selected slots with nondefault settings need a
Define Arithmetic Conditioning (DAC) record in the JPEG. Each new
picture starts with the standard defaults.

[Back to JPEG](jpeg.md) · [Compression settings](jpeg-coding.md) ·
[Encoder](../src/jpeg/encode.zig) · [Conditioning](../src/jpeg/ArithmeticConditioning.zig)
