# Share JPEG tables

Most JPEG files include all the instructions needed to decode their
pixels. For those files, leave `jpeg.decode.Options.tables` at `null`.

A sequence of pictures can save space by giving the decoder the same
instructions just once. These instructions are called **tables**.
An **abbreviated JPEG** asks for a table by number and expects you to
supply its contents. The number only makes sense within that sequence.
If a required slot is empty, decoding can fail with `MissingJpegTable`.
Check that the definitions arrived before the picture and that you passed
the populated tables to the decoder. Using a table from an unrelated
picture can give you the wrong pixels even if decoding succeeds.

| What you received | Where to start |
| --- | --- |
| A separate set of definitions followed by pictures | [Open a tables-only stream](#open-a-tables-only-stream) |
| A complete first picture followed by abbreviated ones | [Collect definitions as you decode](#when-updates-take-effect) |

Run each test independently with the [package setup](../README.md#use-it-in-a-project).

## Open a tables-only stream

A tables-only stream has JPEG start and end markers but no pixels.
Pass its bytes to `jpeg.decode.Tables.open`. Pass each picture's bytes
to [`jpeg.Source.open`](jpeg-inspection.md). Opening the picture tells
you how it is organized. You may only discover that a table is missing
when you try to recover the pixels.

This test reads one gray pixel. The first decode fails because the
picture refers to tables it omits. The second uses the same picture
and the definitions supplied alongside it. A second picture then
replaces one table. The arrays at the end stand in for bytes from a
file or connection.

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "decode a picture with separate tables" {
    const allocator = std.testing.allocator;
    const source = try jpeg.Source.open(&picture, .{});
    var pixels: [1][4]u8 = undefined;
    try std.testing.expectError(
        error.MissingJpegTable,
        jpeg.decode.rgbaInto(u8, allocator, source, &pixels, 0, .{}),
    );

    var tables = try jpeg.decode.Tables.open(&definitions, .{});
    const options: jpeg.decode.RgbaOptions = .{ .decode = .{ .tables = &tables } };
    _ = try jpeg.decode.rgbaInto(u8, allocator, source, &pixels, 0, options);
    try std.testing.expectEqual([4]u8{ 129, 129, 129, 255 }, pixels[0]);

    try std.testing.expectEqual(1, tables.quantizers[0].?.values[0]);
    try std.testing.expectEqual(4, tables.dc[0].?.symbols[0]);
    try std.testing.expectEqual(0, tables.ac[0].?.symbols[0]);
    try std.testing.expect(tables.quantizers[1] == null);

    // The next picture replaces just the quantizer and inherits both Huffman tables.
    const next = try jpeg.Source.open(&replacement, .{});
    _ = try jpeg.decode.rgbaInto(u8, allocator, next, &pixels, 0, options);
    try std.testing.expectEqual(2, tables.quantizers[0].?.values[0]);
    try std.testing.expectEqual([4]u8{ 130, 130, 130, 255 }, pixels[0]);
}

const start = [_]u8{ 0xff, 0xd8 };
const end = [_]u8{ 0xff, 0xd9 };

// One quantizer with 64 equal steps and two Huffman tables with one code each.
const steps = [_]u8{ 0xff, 0xdb, 0, 67, 0 } ++ @as([64]u8, @splat(1));
const counts = [_]u8{1} ++ @as([15]u8, @splat(0));
const dc = [_]u8{0} ++ counts ++ [_]u8{4};
const ac = [_]u8{0x10} ++ counts ++ [_]u8{0};
const definitions = start ++ steps ++ [_]u8{ 0xff, 0xc4, 0, 38 } ++ dc ++ ac ++ end;

// The frame selects quantizer 0. The scan selects DC and AC tables 0.
const frame = [_]u8{ 0xff, 0xc0, 0, 11, 8, 0, 1, 0, 1, 1, 1, 0x11, 0 };
const scan = [_]u8{ 0xff, 0xda, 0, 8, 1, 1, 0, 0, 63, 0 };
const block = frame ++ scan ++ [_]u8{0x43} ++ end;
const picture = start ++ block;
const larger_steps = [_]u8{ 0xff, 0xdb, 0, 67, 0 } ++ @as([64]u8, @splat(2));
const replacement = start ++ larger_steps ++ block;
```

`Tables.open` copies the definitions without allocating. You can release
the original bytes immediately. The returned value needs no cleanup.
Keep it in a `var` because a picture can replace a definition.

### Read the slots

An ordinary JPEG photograph represents each eight-by-eight block by
an average and varying amounts of detail. A **quantizer** sets the
step size for each of those 64 numbers. A larger step means coarser
rounding. A **Huffman table** assigns short or long bit patterns to
symbols so common values can take fewer bits.

`decode.Tables` has three arrays of four optional entries each.
Each array has its own slots numbered 0 through 3. A `null` entry
means the decoder has no definition for that slot.

| Array | Entry type | What it describes |
| --- | --- | --- |
| `quantizers` | `Tables.Quantizer` | Step sizes for the average and detail |
| `dc` | `Tables.Huffman` | Differences between block averages, or prediction errors in predictive JPEG |
| `ac` | `Tables.Huffman` | Detail within a block, including where the remaining values are all zero |

`Quantizer.values` holds 64 nonzero steps in row order, starting with
the average at index zero. Wingman has already undone the zigzag order
used in the file. `wide` records whether the stream used sixteen-bit
steps. An eight-bit picture requires one-byte steps.

`Huffman.counts[0]` gives the number of one-bit codes, through
`counts[15]` for sixteen-bit codes. Add these counts to find how many
of the 256 entries in `symbols` are meaningful. The symbols follow
code order, shortest codes first. Each example table uses a single
one-bit code. The DC symbol 4 says to read four more bits for the
difference. The AC symbol 0 ends the block. Doubling the step for
the average doubles the offset from middle gray (128), so the second
picture gives 130 instead of 129.

### Check the stream boundaries

`Tables.Limits` defaults to `maximum_encoded_bytes` of 1 MiB and
`maximum_markers` of 1024. Both include the opening and closing
markers. The example stream has four markers because the two Huffman tables
share a single marker. A later definition of the same kind and number
replaces the earlier one. Comments and application data are ignored.
Restart intervals and arithmetic coding settings start fresh with
each picture.

| `Tables.OpenError` | What to check |
| --- | --- |
| `EncodedBudgetExceeded`, `MarkerLimitExceeded` | Check the byte length and marker count against your limits. |
| `TruncatedJpeg` | Check for an incomplete record or missing end marker. |
| `TrailingData` | Stop the slice immediately after the end marker. |
| `InvalidJpeg` | Check the opening marker, record lengths and table contents. |
| `UnsupportedJpeg` | Check whether the stream contains picture data or another unsupported marker. |

To try these definitions when writing another picture, see
[Supply Huffman tables](jpeg-entropy.md#supply-huffman-tables).

## When updates take effect

If your first picture includes the definitions, start with
`var tables: jpeg.decode.Tables = .{};` and pass `&tables` to the
decoder for every picture in sequence. Each picture inherits the
previous definitions and can replace individual slots. A successful
decode saves the resulting set. Failure or cancellation leaves the
previous set intact.

| Call | Where to pass the pointer | When you can use the updated set |
| --- | --- | --- |
| `decode.nativeAlloc` | `Options.tables` | On success |
| `decode.rgbaAlloc`, `decode.rgbaInto` | `RgbaOptions.decode.tables` | On success |
| `decode.RowReader.initAlloc` | `RgbaOptions.decode.tables` | When `initAlloc` succeeds |
| `decode.StreamDecoder.reset` | `StreamDecoder.Options.rgba.decode.tables` | After `step` reports `.complete` |

The [fragment decoder](jpeg-rows.md#read-a-jpeg-in-pieces) can lend
a row before it knows whether more bytes will arrive. The test below
stops after that row, then restarts and confirms the end of input.
Only the second pass saves the picture's Huffman definition.

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "save coding tables only after the picture is complete" {
    const allocator = std.testing.allocator;
    const input: jpeg.ImageInput = .{
        .width = 1,
        .height = 1,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &.{42} } }},
    };
    const bytes = try jpeg.encode.alloc(allocator, input, .{ .coding = .{ .predictive = .{} } });
    defer allocator.free(bytes);

    var tables: jpeg.decode.Tables = .{};
    const options: jpeg.decode.StreamDecoder.Options = .{
        .rgba = .{ .decode = .{ .tables = &tables } },
    };
    var decoder: jpeg.decode.StreamDecoder = .{};
    defer decoder.deinit(allocator);

    try decoder.reset(allocator, options);
    const first = try decoder.step(allocator, .{ .bytes = bytes });
    try std.testing.expect(first.event == .row);
    decoder.cancel(allocator);
    try std.testing.expect(tables.dc[0] == null);

    try decoder.reset(allocator, options);
    const second = try decoder.step(allocator, .{ .bytes = bytes });
    try std.testing.expect(second.event == .row);
    const finish = try decoder.step(allocator, .{ .final = true });
    try std.testing.expect(finish.event == .complete);
    try std.testing.expect(tables.dc[0] != null);
}
```

Keep the set alive and give the decoder exclusive access while it
works. Use separate memory for the input, destination and decoder.
If two independent sequences start with the same definitions, copy
the `Tables` value before decoding either one. Each copy can then
change without affecting the other.

[Back to JPEG](jpeg.md) · [Table definitions](../src/jpeg/CodingTables.zig)
