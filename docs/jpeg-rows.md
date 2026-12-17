# Read JPEG rows

Suppose you want to draw one line of a picture at a time. You can
reuse a single line of red, green, blue and alpha (RGBA) pixels instead
of allocating a second full picture for display. Choose the reader
according to how you receive the JPEG.

| Input | Reader | When you can trust the pixels |
| --- | --- | --- |
| [All the bytes are available](#read-a-crop-from-memory) | `jpeg.decode.RowReader` | As soon as `initAlloc` succeeds |
| [A file or connection supplies pieces](#read-a-jpeg-in-pieces) | `jpeg.decode.StreamDecoder` | When `step` reports `.complete` |

Both readers reconstruct the entire picture before lending the first
row. They keep the [component planes](jpeg-decoding.md#read-the-stored-values)
in memory. If you need to revisit rows in any order, consider
[decoding into an image](jpeg-decoding.md) instead.

If you also read PNG or Radiance, [compare when each reader checks the
picture](streaming.md#compare-image-rows) before reusing the same loop.

Run each test independently with the [package setup](../README.md#use-it-in-a-project).

## Read a crop from memory

Use the same [letter grid](image-region.md#choose-the-pixels) as the
[buffer example](jpeg-decoding.md#reuse-a-buffer-for-a-crop). The letters
stand for shades of gray. Predictive coding preserves their values.

```text
A B C D
E F G H
I J K L
```

Selecting a two-by-two rectangle at (2, 1) gives G and H on the first
row and K and L on the second. The coordinates in each `Row` tell you
where to draw it in the **original picture**. The pixel slice starts
at index zero even though the selected columns start at 2.

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "read two cropped rows after releasing the JPEG bytes" {
    const allocator = std.testing.allocator;
    var reader = prepare: {
        const input: jpeg.ImageInput = .{
            .width = 4,
            .height = 3,
            .color = .grayscale,
            .components = &.{.{ .id = 1, .samples = .{ .bytes = "ABCDEFGHIJKL" } }},
        };
        const coding = jpeg.encode.Options{ .coding = .{ .predictive = .{} } };
        const bytes = try jpeg.encode.alloc(allocator, input, coding);
        defer allocator.free(bytes);

        const source = try jpeg.Source.open(bytes, .{});
        break :prepare try jpeg.decode.RowReader.initAlloc(allocator, source, .rgba8, .{
            .region = .{ .x = 2, .y = 1, .width = 2, .height = 2 },
        });
    };
    defer reader.deinit(allocator);

    const first = reader.next() orelse return error.MissingRow;
    try std.testing.expectEqual(2, first.x);
    try std.testing.expectEqual(1, first.y);
    var saved: [2][4]u8 = undefined;
    @memcpy(&saved, first.pixels.rgba8);

    const second = reader.next() orelse return error.MissingRow;
    try std.testing.expectEqual(2, second.x);
    try std.testing.expectEqual(2, second.y);
    for (second.pixels.rgba8, "KL") |pixel, letter| {
        try std.testing.expectEqual([4]u8{ letter, letter, letter, 255 }, pixel);
    }
    try std.testing.expect(reader.next() == null);
    for (saved, "GH") |pixel, letter| {
        try std.testing.expectEqual([4]u8{ letter, letter, letter, 255 }, pixel);
    }
}
```

`RowReader.initAlloc` takes an allocator, a [source](jpeg-inspection.md),
a `Format` and [RGBA options](jpeg-decoding.md#fill-in-missing-color-samples).
Pass `.{}` for the whole picture with the default color settings.
Initialization can return `decode.AllocError`. Once it succeeds, you can free
the encoded bytes and use any updated
[coding tables](jpeg-tables.md#when-updates-take-effect).

`next()` allocates nothing. It returns one row at a time from top to
bottom, then `null`. Each call can overwrite the previous row.
Assigning `first` to another variable would copy only the coordinates
and a reference to the pixels. The test uses `@memcpy` to keep the
pixels themselves. Call `deinit` with the original allocator even if
you stop after the first row.

### Choose the pixel type

Both readers expose the same `Format`, `Row` and `Row.Pixels` types.
`row.x` and `row.y` count from zero at the stored top left, before
Exif rotation. `row.pixels` is a tagged union. Read the field matching
your format, or switch on it when the format is chosen at runtime.

| Format | Field | One pixel | Opaque alpha |
| --- | --- | --- | --- |
| `.rgba8` | `row.pixels.rgba8` | `[4]u8` | 255 |
| `.rgba16` | `row.pixels.rgba16` | `[4]u16` | 65535 |

Each field gives a read-only slice of consecutive pixels from left to
right. For a two-pixel crop the row takes 8 or 16 bytes respectively.
Set `maximum_row_bytes` in the [decode limits](jpeg-decoding.md#set-limits-and-handle-failures)
to bound one row. A larger row gives `OutputBudgetExceeded`. The planes,
row and temporary conversion data also count toward `maximum_scratch_bytes`.

## Read a JPEG in pieces

A JPEG has a marker that says the picture has ended. A file or
connection has a separate end of input. For example, you can receive
the marker in one read and learn only on your next read that the
file has no more bytes. The decoder can lend you rows in between.
An extra byte at that point would make the input invalid for this
one-picture reader.

Start a `decode.StreamDecoder` with `.{}`. Call `reset` with an allocator
and `Options` to begin a picture. Each `step` takes the same allocator
and an `Input`. Its `bytes` need to stay valid only during the call.
Set `final` if you know there will be no more bytes. You can also
report the end later with `.{ .final = true }`.

Each successful call returns `Progress`. First drop exactly the
`consumed` bytes from the start of the offered slice. Keep any
remaining bytes for the next call. Then handle its `event`.

| `Event` | What to do |
| --- | --- |
| `.need_input` | Offer more bytes or signal the end of input. |
| `.row` | Use or copy the row now. Call `step` again with empty input to get the next event. |
| `.complete` | Accept the copied rows. The decoder has checked the end of input and updated any shared tables. |
| `.canceled` | Stop. The decoder consumes nothing until you reset it. |

This test feeds seven bytes at a time and reports the end separately.
The first pass succeeds. The second pass sends one extra byte after
both rows have arrived. The decoder rejects the picture.

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "wait for confirmation after the last row" {
    const allocator = std.testing.allocator;
    const input: jpeg.ImageInput = .{
        .width = 1,
        .height = 2,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &.{ 0, 255 } } }},
    };
    const bytes = try jpeg.encode.alloc(allocator, input, .{ .coding = .{ .predictive = .{} } });
    defer allocator.free(bytes);

    var stream: jpeg.decode.StreamDecoder = .{};
    defer stream.deinit(allocator);
    for ([_]bool{ false, true }) |extra_byte| {
        try stream.reset(allocator, .{ .format = .rgba16 });
        try std.testing.expect(stream.header() == null);
        var remaining: []const u8 = bytes;
        var saved: [2][4]u16 = undefined;
        var count: usize = 0;
        while (true) {
            const fragment = remaining[0..@min(7, remaining.len)];
            const progress = try stream.step(allocator, .{ .bytes = fragment });
            remaining = remaining[progress.consumed..];
            switch (progress.event) {
                .need_input => if (remaining.len == 0) break,
                .row => |row| {
                    try std.testing.expectEqual(count, row.y);
                    saved[count] = row.pixels.rgba16[0];
                    count += 1;
                },
                .complete, .canceled => return error.UnexpectedEvent,
            }
        }
        try std.testing.expectEqual(2, count);
        const header = stream.header() orelse return error.MissingHeader;
        try std.testing.expectEqual(2, header.height);

        if (extra_byte) {
            try std.testing.expectError(
                error.TrailingData,
                stream.step(allocator, .{ .bytes = &.{0}, .final = true }),
            );
            continue;
        }
        const end = try stream.step(allocator, .{ .final = true });
        try std.testing.expect(end.event == .complete);
        try std.testing.expectEqual([4]u16{ 0, 0, 0, 65535 }, saved[0]);
        try std.testing.expectEqual([4]u16{ 65535, 65535, 65535, 65535 }, saved[1]);
    }
}
```

When you already know which fragment is last, set `final` on that
fragment. The decoder remembers it as you drain the rows with `.{}`.
In that case expect `.complete` directly after the rows. A row can
arrive with zero bytes consumed, so use the event to decide what to do.

`header()` returns `null` until the end-of-image marker resolves the
picture dimensions. The returned `Source.Header` is a copy you can keep.
It describes the stored picture even if you selected a crop. Like the
last row, it can arrive before the decoder confirms the end of input.

### Configure and reuse the decoder

| `StreamDecoder.Options` field | How to choose it |
| --- | --- |
| `source` | Set `Source.Limits` for encoded bytes, dimensions, markers and metadata. |
| `rgba` | Pass the same `decode.RgbaOptions` as for `RowReader.initAlloc`, including `region` and `decode.limits`. |
| `format` | Keep the default `.rgba8` or select `.rgba16`. |
| `height_capacity` | Leave at zero for a known height. Reserve enough rows for a missing or revised height. |

Some JPEGs specify the number of lines later in a Define Number of
Lines (DNL) marker. If the initial height is unknown, the decoder
needs a positive reservation to start. If a later height exceeds the
available rows, you can get `HeightCapacityExceeded`. Choose a reserve
that fits your dimension, pixel and memory limits.

For diagnostics, read `phase` (a `StreamDecoder.Phase`) and `saw_eof`.
The latter records whether the decoder has consumed the final input.
It can be true while rows remain, so wait for `.complete` to accept
the picture. Let the decoder manage `options`, `decoder` and `rows`.

A new decoder is `.idle`. A successful
`reset` starts `.records`. The decoder reads JPEG markers in `.records`,
reconstructs samples in `.scanning` and lends pixels in `.rows`.
Drive the loop with events because `.rows` can still need input.

- A successful `reset` releases the previous picture. A `ResetError`
  leaves it intact. Keep [shared tables](jpeg-tables.md#when-updates-take-effect)
  exclusive and separate from
  the decoder, its working memory and the input. Invalid definitions
  or overlapping table storage can prevent a reset.
- A `StepError` includes `decode.AllocError` and `InvalidState`.
  Calling `step` before reset or sending bytes after `.complete` gives
  `InvalidState`. Empty calls after completion repeat `.complete`.
  A premature end can give `TruncatedJpeg`. A failure during active
  decoding sets `phase` to `.failed` and saves the error in `failure`.
  Subsequent steps repeat that error. Discard provisional results.
- `cancel` releases storage and drops pending table changes. The
  decoder stays `.canceled` until you reset it or call `deinit`.
  Use `deinit` with the same allocator on every exit path. It returns
  the decoder to `.idle`.

Finish using each borrowed row before the next step, successful reset,
cancellation or cleanup. Keep a single owner of the decoder throughout.

[Back to JPEG](jpeg.md) · [RowReader](../src/jpeg/RowReader.zig) ·
[StreamDecoder](../src/jpeg/StreamDecoder.zig)
