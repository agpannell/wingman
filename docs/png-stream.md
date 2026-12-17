# Decode a PNG as bytes arrive

Use `png.decode.StreamDecoder(Sample)` when the next part of a file arrives
from a socket, a file reader or another producer. You can reuse the input
buffer as you go. The decoder returns one event per call and never keeps a
pointer to an input fragment.

This decoder reads the default picture, including the default picture of
an APNG. For individual animation frames, use the [APNG reader](png-playback.md#inspect-the-animation).
For complete file bytes already in memory, the [row reader](png-rows.md)
manages the input position for you.

## Follow the input position

A *fragment* is the slice you offer in one call. It can end anywhere, even
inside a chunk header or a compressed row. The decoder can also pause before
the end of a fragment to give you a row.

1. Call `decoder.step(.{ .bytes = fragment, .final = last })`.
2. Advance by `progress.consumed` bytes. Keep any remaining bytes in order.
3. Handle `progress.event`. Copy a row you want to keep before the next call.
4. After a row, offer the unused suffix. If all final bytes were consumed,
   keep stepping with `.{}` until you get a terminal event.

**Only `.complete` confirms success.** The last requested row can arrive
before the checksum or end chunk. Even after IEND the decoder waits for
confirmation that no more bytes follow.

## Try a fragmented picture

This [Zig 0.17.0 test](../README.md#use-it-in-a-project) writes a one-column
picture with red above blue. It feeds the decoder seven bytes at a time.
The same loop handles sequential PNG and Adam7. Sequential rows arrive as
they are decoded. Adam7 spreads each picture over several passes, so the
decoder reconstructs the selection before delivering rows.

The test uses the header of a picture it just wrote to size the buffers.
For an incoming file, see [planning before the first call](#plan-before-the-first-call).

```zig
const std = @import("std");
const png = @import("wingman").png;
const Decoder = png.decode.StreamDecoder(u8);

fn readPair(decoder: *Decoder, bytes: []const u8) ![8]u8 {
    var pixels: [8]u8 = undefined;
    var start: usize = 0;
    var end: usize = 0;
    var final_sent = false;
    while (true) {
        if (start == end) end += @min(7, bytes.len - end);
        const last = end == bytes.len and !final_sent;
        const progress = decoder.step(.{ .bytes = bytes[start..end], .final = last });
        if (last) final_sent = true;
        start += progress.consumed;
        switch (progress.event) {
            .need_input => continue,
            .row => |row| {
                if (row.x != 0 or row.y >= 2 or row.image.width != 1) return error.WrongSize;
                const offset = row.y * 4;
                @memcpy(pixels[offset..][0..4], row.image.texels);
            },
            .complete => {
                if (decoder.produced_rows != 2) return error.WrongSize;
                return pixels;
            },
            .failed => |failure| return failure,
            .canceled => return error.Canceled,
        }
    }
}

test "decode seven bytes at a time and recover from truncation" {
    const allocator = std.testing.allocator;
    const pixels = [_]u8{ 255, 0, 0, 255, 0, 0, 255, 255 };
    const input = try png.ImageInput.rgba8(&pixels, 1, 2);
    for ([_]png.Interlace{ .none, .adam7 }) |method| {
        const bytes = try png.encode.alloc(allocator, input, .{ .interlace = method });
        defer allocator.free(bytes);

        const header = try png.Header.fromIhdr(bytes[16..29], 4096);
        const options: Decoder.Options = .{};
        const sizes = try Decoder.plan(header, options);
        var workspace = try png.decode.Workspace(u8).initAlloc(allocator, header);
        defer workspace.deinit(allocator);
        const selected = try allocator.alloc(u8, sizes.selected.reconstruction_samples);
        defer allocator.free(selected);
        var output: [4]u8 = undefined;
        try std.testing.expectEqual(output.len, sizes.output_row_samples);
        var decoder = try Decoder.init(.{
            .raster = workspace.storage,
            .reconstruction = selected,
            .output_row = &output,
        }, options);

        decoder.cancel();
        try std.testing.expect(decoder.step(.{}).event == .canceled);
        decoder.reset();

        // Leave out IEND. Never return the provisional pixels to the caller.
        const truncated = bytes[0 .. bytes.len - 12];
        try std.testing.expectError(error.InvalidPng, readPair(&decoder, truncated));
        const early_rows: u32 = if (method == .none) 2 else 0;
        try std.testing.expectEqual(early_rows, decoder.produced_rows);
        try std.testing.expect(decoder.step(.{}).event == .failed);

        decoder.reset();
        try std.testing.expectEqual(null, decoder.header());
        try std.testing.expectEqual(null, decoder.requirements());
        const restored = try readPair(&decoder, bytes);
        try std.testing.expectEqualSlices(u8, &pixels, &restored);
        try std.testing.expectEqual(bytes.len, decoder.input_bytes);
        try std.testing.expectEqual(2, decoder.header().?.height);
        try std.testing.expectEqual(4, decoder.requirements().?.output_row_samples);
        try std.testing.expect(decoder.workUnits() >= bytes.len);
    }
}
```

IEND takes 12 bytes including its framing. Without it the sequential decoder
has already delivered both rows when the failure arrives. The Adam7 decoder
has delivered none. `readPair` keeps its copy private until completion, so
neither failure returns a partial picture.

## Plan before the first call

Choose `u8` or `u16` per channel. Below, `Decoder` means
`png.decode.StreamDecoder(Sample)` with that choice.

If you do not know the geometry, collect the first 33 bytes. They contain
the eight-byte signature and the complete IHDR chunk. Check the signature,
chunk name, length and checksum with [`Chunk.Iterator`](png-chunks.md#read-a-record)
by reading the first chunk and confirming its name is `"IHDR"`. Pass the
13-byte payload to [`Header.fromIhdr`](png-inspection.md#check-the-file-structure).
The example uses the known payload position in its own encoded fixture.
**Feed the prefix again from byte zero** when starting the decoder.

`try Decoder.plan(header, options)` reports `Decoder.Requirements` without
allocating. `try Decoder.init(storage, options)` takes the buffers up front.
It checks history and initial limits immediately. It checks row capacities
after reading IHDR and indexed tables as their chunks arrive. The decoder
does not pause to request a larger buffer.

### Choose the selection and limits

| `Decoder.Options` field | Default and use |
| --- | --- |
| `region` | `null` selects the entire picture. Supply an [ImageRegion](image-region.md) to crop. |
| `maximum_selected_extent` | `std.math.maxInt(u32)`. Bounds each selected axis separately. |
| `total_bytes` | `null` for an unknown length. Otherwise supply the exact file size. |
| `policy` | Default [`decode.RegionOptions`](png-buffers.md#set-limits-and-interpret-errors). |

`policy.maximum_source_extent` bounds the full stored width and height,
default 4096 pixels. The pixel and output byte limits cover the selected
picture even when you reuse a single row. Use `policy.maximum_encoded_bytes`
for a ceiling. A known `total_bytes` must match exactly and still requires
the final input signal.

### Match storage to the plan

`Decoder.Storage` holds the following independent buffers. Keep them at
stable addresses and separate from one another and every input fragment.
The decoder needs no allocator or cleanup. Release the buffers yourself
after the last use of the decoder and its rows.

| Field | Capacity from `Decoder.Requirements` |
| --- | --- |
| `raster` | [Workspace storage](png-buffers.md) for `selected.raster`, the full source width. |
| `output_row` | `output_row_samples` elements, or `output_row_bytes` bytes. |
| `reconstruction` | `selected.reconstruction_samples` elements for Adam7. Otherwise empty. |
| `palette` | `palette_bytes / 3` RGB triples for the largest possible indexed palette. |
| `alpha` | `alpha_bytes` opacity bytes for the largest possible indexed transparency table. |

Only `raster` and `output_row` are required fields. The others default to
empty slices. For indexed pictures the plan gives the maximum table sizes
allowed by the bit depth. Smaller buffers work if the actual PLTE and tRNS
tables fit. A suggested truecolor palette needs no storage.

`state_bytes` measures the decoder value alone. `selected` is a
[`decode.RegionRequirements`](png-buffers.md#plan-a-crop) value. When length
is unknown, `selected.encoded_bytes` stays zero. `workUnits()` counts fixed
row work, file bytes and decompression work so far. A known length counts
up front. Otherwise the decoder reserves the cost of each declared chunk
before reading its payload. The count can exceed the bytes received so far.

## Interpret a step

`Decoder.Input.bytes` defaults to an empty slice. `final` defaults to false.
Set it on the fragment that ends the file or send `.{ .final = true }`
with no bytes when the producer reaches the end. The decoder remembers
where the final fragment ends. You can resubmit its unused suffix without
repeating the flag. If you repeat it, include all remaining final bytes.

`step(input)` returns `Decoder.Progress`. Its `consumed` count applies to
this call only. You can release that prefix immediately. Its `event` is
a `Progress.Event` with one of these cases.

| Event | Meaning |
| --- | --- |
| `.need_input` | Supply the next bytes or signal the end of input. |
| `.row` | Use the attached `Decoder.Row` before the next mutating call. |
| `.complete` | The file ended successfully and all selected rows were delivered. |
| `.failed` | Handle the attached `Decoder.Error` and discard provisional results. |
| `.canceled` | Processing stopped at the caller's request. |

A row can arrive with `consumed == 0`. Its `x` and `y` locate the first
pixel in the original picture. The example starts at (0, 0), so `row.y`
also gives the output row. For a crop, use `row.y - region.y` instead.

`row.image` is a one-row `decode.View(Sample)` over `output_row`.
Copy its `texels` if you need them later. Spare output capacity stays unchanged.
A failed step preserves the output row for that call.

`row.metadata_presence_complete` describes the flags in `row.image.source_header`.
It is false for sequential rows because later chunks may add metadata. It is
true for Adam7 rows delivered after the file ends. A flag says a declaration
was present. It does not verify the contents or apply a color transform.

## Inspect progress and recover

- `header()` gives `null` until the header is available, then a copy with the
  flags seen so far. Read it after `.complete` for the final flags.
- `requirements()` gives `null` until the geometry and row buffers have passed
  their checks, then a copy of the plan.
- `input_bytes` and `produced_rows` count accepted bytes and delivered rows
  since initialization or reset. `failure` records a persistent error.
- `cancel()` stops processing. `reset()` restarts at the signature with the
  same options and storage. It clears progress without erasing the buffers.
  Use a new decoder if the options or storage must change.

After completion, failure or cancellation, further steps return the same
event and consume nothing until reset. Leave all decoder fields unchanged.
Wingman manages the copied options, buffer views, cached requirements,
chunk parser, checksum, decompression and end-of-input state.

Planning and initialization return errors directly. `step` reports failures
through `.failed`. Alongside the [shared errors](png-buffers.md#diagnose-a-buffer-failure),
`Decoder.Error` includes `PaletteTooSmall`, `AlphaTooSmall` and `OutputRowTooSmall`.
Check the corresponding storage field. An invalid final boundary, trailing
bytes or a mismatched declared length gives `InvalidPng`.
