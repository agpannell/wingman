# Decode a Radiance picture as bytes arrive

A network read can end in the middle of a header line or a pixel.
`radiance.decode.StreamDecoder` remembers what it has read so you
can reuse your input buffer. It returns the same
[left-to-right rows](radiance-rows.md) as `decode.RowReader`, which
takes a complete file.

Each call to `step` takes one `StreamDecoder.Input` and returns
`StreamDecoder.Progress` on success. First remove `consumed` bytes
from the front of your input. Then handle `event`. **Only ask for
more bytes on `need_input`.** Even an empty slice can be enough to
deliver another row or confirm that the picture is complete.

## Follow a split header through two rows

This picture is one pixel wide and two pixels tall. The first read
stops halfway through the format name. The second contains the rest
of the header and both pixels. Its `final` flag tells the decoder
exactly where the file ends.

```zig
const std = @import("std");
const radiance = @import("wingman").radiance;
const StreamDecoder = radiance.decode.StreamDecoder;

test "keep unused bytes across a storage request and two rows" {
    const first = "#?RADIANCE\nFORMAT=32-bit_";
    const last = "rle_rgbe\n\n-Y 2 +X 1\n" ++ [_]u8{ 65, 0, 0, 136, 66, 0, 0, 136 };
    var line: [32]u8 = undefined;
    var decoder: StreamDecoder = undefined;
    try decoder.reset(&line, .{});

    const start = try decoder.step(.{ .bytes = first });
    try std.testing.expectEqual(first.len, start.consumed);
    try std.testing.expect(start.event == .need_input);
    try std.testing.expect(decoder.header() == null);

    var raw: [1][4]u8 = undefined;
    var pixels: [1][3]f32 = undefined;
    var input: StreamDecoder.Input = .{ .bytes = last, .final = true };
    var red: [2]f32 = undefined;
    var count: usize = 0;
    while (true) {
        const progress = try decoder.step(input);
        input.bytes = input.bytes[progress.consumed..];
        switch (progress.event) {
            .need_storage => |sizes| {
                const header = decoder.header() orelse return error.MissingHeader;
                try std.testing.expectEqual(.rgbe, header.format);
                try std.testing.expectEqual(8, input.bytes.len);
                try std.testing.expectEqual(raw.len, sizes.scanline_pixels);
                try std.testing.expectEqual(pixels.len, sizes.row_storage_pixels);
                try decoder.setStorage(.{ .scanline = &raw, .pixels = &pixels });
            },
            .row => |row| {
                red[row.y] = row.pixels[0][0];
                count += 1;
            },
            .complete => break,
            .need_input, .canceled => return error.UnexpectedEvent,
        }
    }
    try std.testing.expectEqual(2, count);
    try std.testing.expectEqual([2]f32{ 65.5, 66.5 }, red);
}
```

The two red bytes expand to 65.5 and 66.5 because the exponent is
[136](radiance.md#why-four-bytes-become-three-numbers). The test
copies each value before the next call can reuse its row.

| Call | `StreamDecoder.Event` | Bytes to offer again |
| --- | --- | --- |
| First fragment | `need_input` | None. Read the next fragment. |
| Final fragment | `need_storage` | All eight pixel bytes |
| After `setStorage` | `row` at y = 0 | Four bytes for the second pixel |
| Second pixel | `row` at y = 1 | None. Call `step` with empty input. |
| Empty input | `complete` | Finished |

For a longer file, replace the test's unexpected `need_input` case
with a read into your input buffer. Set `input.bytes` to the bytes
you read. Set `input.final` when you know there are no more bytes.
If you only learn this on the next read, pass `.{ .final = true }`
with no bytes. An empty `.{}` by itself leaves the end undecided
unless you already declared it.

The decoder tracks that promise in `final_bytes_left`. It starts
as `null`. If you offer eight final bytes and `step` consumes three,
the decoder still expects five. Pass the unconsumed bytes back on
the next call. Let `step` update the count and the decoder's `state`.

## Choose options and supply storage

Start each picture with `reset`. It copies `StreamDecoder.Options`.
Use `source` for [header rules and resource limits](radiance-inspection.md#check-inspection-limits-and-errors).
Use `rows.region` to select a crop and `rows.interpretation` to
[choose the output color](radiance-color.md). Passing `.{}` selects
the whole picture with the default interpretation.

1. Give `reset` enough space for the longest header line that might
   cross a read boundary, including its final newline. Lines that
   arrive whole are read directly. The example's 32 bytes suit this
   file. For arbitrary splits, a buffer as large as your
   `maximum_header_bytes` covers every permitted line if your scratch
   limit allows it.
2. At `need_storage`, call `header()` to read the `Source.Header`
   the decoder saved in `source_header`.
   You can now reuse the line buffer. The header remains available
   until the next successful reset, even if a later pixel fails.
   To keep the original text records, retain the file and
   [open a complete source](radiance-inspection.md#read-the-header-and-original-records).
3. Use the event's `RowReader.Requirements` to
   [size both slices](radiance-rows.md#size-the-two-buffers) in
   `RowReader.Storage`. Call `setStorage` before resuming. Keep both
   buffers live until completion, cancellation, failure or a new
   successful reset. The scratch limit counts the header buffer and
   the pair of row buffers at different times.

Keep the decoder, current input and active buffers separate in memory.
The decoder retains no pointer to input bytes. You can overwrite the
consumed prefix immediately. Keep the rest or copy it elsewhere before
refilling that space. Call one method at a time. If you move the
decoder, use only the new copy.

## Finish, stop or retry

A `row` event borrows a `RowReader.Row`. Use or copy its pixels before
advancing, canceling or resetting the decoder. For files stored by rows,
[provisional results](radiance-rows.md#finish-validation) can still
fail validation. For files stored by columns, the decoder checks the
end first and can deliver several rows with `consumed` equal to zero.
In either case, wait for `complete` before accepting the picture.

If you already know you want to stop, call `cancel` to release the
buffers. Further calls to `step` repeat `canceled` and consume nothing.
A completed or failed decode keeps its original result.

A buffer sizing mistake at `setStorage` is recoverable. A failed
`step` ends the attempt. This example retries a short buffer, then
declares the end before the promised pixel arrives.

```zig
const std = @import("std");
const StreamDecoder = @import("wingman").radiance.decode.StreamDecoder;

test "retry storage and detect a missing pixel at end of input" {
    const header = "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 1\n";
    var line: [32]u8 = undefined;
    var decoder: StreamDecoder = undefined;
    try decoder.reset(&line, .{});
    const request = try decoder.step(.{ .bytes = header });
    try std.testing.expect(request.event == .need_storage);

    var raw: [1][4]u8 = undefined;
    var pixels: [1][3]f32 = undefined;
    try std.testing.expectError(
        error.PixelStorageTooSmall,
        decoder.setStorage(.{ .scanline = &raw, .pixels = &.{} }),
    );
    try decoder.setStorage(.{ .scanline = &raw, .pixels = &pixels });
    try std.testing.expect((try decoder.step(.{})).event == .need_input);
    try std.testing.expectError(error.TruncatedPixels, decoder.step(.{ .final = true }));
    try std.testing.expectError(error.TruncatedPixels, decoder.step(.{}));

    try decoder.reset(&line, .{});
    decoder.cancel();
    try std.testing.expect((try decoder.step(.{})).event == .canceled);
}
```

| Error set | What to do |
| --- | --- |
| `StreamDecoder.ResetError` | For `ScratchBudgetExceeded`, check the full line buffer length. For `OverlappingStorage`, separate it from the decoder. The previous state survives. |
| `StreamDecoder.StorageError` | Wait for `need_storage` if you get `StorageNotRequested`. For a [row buffer error](radiance-rows.md#diagnose-a-failure), fix the slices and retry the pending request. |
| `StreamDecoder.Error` | A failed `step` returns no byte count and can change the buffers. It repeats the error until reset. Start again from the beginning after fixing the cause. |

For `HeaderStorageTooSmall`, enlarge the split-line buffer.
`TruncatedHeader` and `TruncatedPixels` mean the file ended early.
`TrailingData` means bytes followed the last pixel. Check the
[header limits](radiance-inspection.md#check-inspection-limits-and-errors)
and [row checks](radiance-rows.md#diagnose-a-failure) for format,
conversion and budget errors.

`InvalidFinalInput` means a later call went past the declared end or
tried to move it. For example, if eight bytes remain in the final
fragment, you can offer four now and four later. Leave `final` false
on the first four. Marking those four as final would shorten the file.
The decoder remembers the remaining length, so repeating the flag on
the last four is optional.

[Back to Radiance HDR](radiance.md) · [StreamDecoder source](../src/radiance/StreamDecoder.zig)
