# When can I use decoded bytes or pixels?

Suppose you receive a picture over a connection. You can draw each row as it arrives,
but what if the last read reveals that part of the picture is missing? A preview can
disappear. A permanent thumbnail should wait for the whole picture to pass its checks.

Make two decisions each time a decoder returns data.

1. **Do I need to copy it?** If the next call can overwrite the bytes, copy them or finish
   using them before you continue.
2. **Could a later check fail?** If so, treat the result as *provisional*. You can calculate
   a running total or write to a temporary file. Keep the result private until the check
   succeeds. On failure, discard the total or remove the temporary file.

Copying solves the first problem. The copy can still contain invalid data.

## Follow the input and output separately

A *fragment* is the part of the input you can supply now. A decoder can stop partway
through it because the output buffer filled or a row is ready. It can also consume
bytes without returning anything, for example while reading a header.

Suppose you offer 12 bytes and a call reports `consumed = 7` and `produced = 3`.
Save the first three bytes of the **output**. Keep the last five bytes of the **input**.
When you continue, those five come before any new input. When a stream ends, they may
belong to the next record.

For the [zlib fragment loop](zlib.md#fragmented-streams-and-readers), check the returned
status after accounting for both counts.

| Status | What to supply next |
| --- | --- |
| `.need_input` | Keep any remaining input and append more. If the source has ended, signal that with `final`. |
| `.need_output` | Make room for more output. Offer the remaining input again, even if that slice is empty. |
| `.need_dictionary` | Supply the matching [preset dictionary](zlib.md#preset-dictionaries). |
| `.complete` | Keep the restored bytes. Save any unused input for the next record. |

`final` is a statement you make about the input. `.complete` is a result the decoder
reports. Even after sending the final bytes, you may need more calls to get all the output.

## Watch a checksum fail after the last byte

A zlib stream ends with four bytes called a *trailer*. They hold a checksum calculated
from the original data. This [Zig test](../README.md#use-it-in-a-project) tries the same
three letters twice. Only the last byte of the trailer changes.

```zig
const std = @import("std");
const zlib = @import("wingman").zlib;

test "a full output buffer can still fail the checksum" {
    const allocator = std.testing.allocator;
    const workspace = try zlib.decode.Workspace.create(allocator);
    defer workspace.destroy(allocator);
    var history: [32 * 1024]u8 = undefined;
    var decoder: zlib.decode.StreamDecoder = undefined;

    // A zlib header and a single uncompressed DEFLATE block containing "abc".
    const body = [_]u8{ 0x78, 0x01, 0x01, 0x03, 0x00, 0xfc, 0xff, 'a', 'b', 'c' };
    const correct = [_]u8{ 0x02, 0x4d, 0x01, 0x27 };
    const damaged = [_]u8{ 0x02, 0x4d, 0x01, 0x26 };

    for ([_]bool{ true, false }) |valid| {
        const trailer = if (valid) correct else damaged;
        try decoder.reset(.{ .workspace = workspace, .history = &history }, .{});
        var pending: [3]u8 = undefined;
        const first = try decoder.step(.{ .bytes = &body }, &pending);
        try std.testing.expectEqual(body.len, first.consumed);
        try std.testing.expectEqual(pending.len, first.produced);
        try std.testing.expectEqualStrings("abc", &pending);
        try std.testing.expect(first.status == .need_input);

        // There is no more room for text. The decoder still needs the trailer.
        const last = decoder.step(.{ .bytes = &trailer, .final = true }, &.{});
        if (valid) {
            const done = try last;
            try std.testing.expect(done.status == .complete);
            try std.testing.expectEqual(trailer.len, done.consumed);
            try std.testing.expectEqual(0, done.produced);
        } else {
            try std.testing.expectError(error.InvalidStream, last);
            try std.testing.expectError(error.NeedReset, decoder.step(.{ .bytes = &.{} }, &.{}));
        }
    }
}
```

Both first calls return `abc` and request more input. The second call can check the
trailer with an empty output slice because this particular stream has no more text.
Only the first run gives you a verified result. In a general loop, handle `.need_output`
if more data arrives than you expected. Enforce your size limit before making more room.
After a failed zlib step, discard the unverified bytes and call `reset` before starting
another stream. Retrying the failed step without a reset returns `NeedReset`.

## Choose the right stopping point

A file can contain several compressed records. Decide whether you need one record or
the whole sequence before accepting the result.

| Decoder | What success covers |
| --- | --- |
| [Raw DEFLATE](deflate.md#decode-fragments) | `.complete` ends the last block. Check any checksum supplied by the enclosing format separately. |
| [Zlib](zlib-reference.md#streaming-decoding) | `.complete` verifies one stream's Adler-32 checksum. With the `zlib.Reader` adapter, read through `EndOfStream`. |
| [Gzip](gzip-reference.md#streaming-decoding) | In iteration mode, `.member_end` verifies one member. Call `nextMember` to continue. |
| [LZ4 frames](lz4-frame-reference.md#streaming-decoding) | In iteration mode, `.frame_end` finishes one frame, including any checksums present. Call `nextFrame` to continue. |

For gzip and LZ4 frames, `.single` reports `.complete` at the first member or frame.
`.concatenate` waits for the end of the input. If you need the entire sequence to succeed,
a valid first record is only a partial result.

## Compare image rows

When the whole file is in memory, each reader takes a different approach. Suppose you
need only the top row. Can you stop there?

| Reader | Where the pixels live | What to check before keeping the result |
| --- | --- | --- |
| [PNG](png-rows.md#use-the-result) | Your destination. A row survives as long as its buffer stays intact. | Keep calling `read` until it returns `null`. Data below a crop can still fail. |
| [JPEG](jpeg-rows.md#read-a-crop-from-memory) | The reader lends you pixels until you call `next()` again or release the reader. | `initAlloc` already checked the picture. Copy the row before calling `deinit` if you need it later. |
| [Radiance](radiance-rows.md#finish-validation) | The reader borrows your working buffers. Copy a row before advancing. | If `row.provisional` is true, keep calling `next` through `null`. Column storage requires checking the whole picture before the first row. |

One output row does not always mean one row of working memory.
[PNG](png-rows.md#prepare-the-buffers) can reconstruct an interlaced crop in advance.
[JPEG](jpeg-rows.md) keeps decoded color components for the picture.
[Radiance](radiance-rows.md#size-the-two-buffers) can assemble the whole crop from columns.

When the file **arrives in pieces**, all three stream decoders report `.complete` on
success. Use or copy each row before advancing. After a row, follow the decoder's input
rules even if you already have the last pixel you need.

- [PNG](png-stream.md#follow-the-input-position) can request storage after the header.
  Read `requirements().?` and call `setStorage`. Offer the unused suffix again
  after either a storage request or a row.
- [JPEG](jpeg-rows.md#read-a-jpeg-in-pieces) can deliver rows before it knows whether more
  bytes follow the picture. Step with empty input after a row.
- [Radiance](radiance-streaming.md#follow-a-split-header-through-two-rows) can request
  storage after reading the header. The event carries the sizes. Call `setStorage`
  and offer the unused suffix again.
