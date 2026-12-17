# Zlib streams

A zlib stream stores compressed bytes with enough information to check the result after
decompression. It starts with a short header, carries a [DEFLATE](deflate.md) payload, and ends
with an [Adler-32 checksum](adler32.md) of the original bytes. Some streams also identify a
preset dictionary, a set of bytes both sides already have. Use `wingman.zlib` when a file format
or protocol asks for zlib framing. Use [DEFLATE](deflate.md) for the raw payload or
[gzip](gzip.md) for gzip framing. [RFC 1950](https://www.rfc-editor.org/rfc/rfc1950.html).

Set up the [named Wingman dependency](../README.md#use-it-in-a-project) with Zig 0.17.0
to try the test below. From the checkout, run `zig build zlib-example` to compress and recover
text, or `zig build zlib-stream-example` for a fragmented stream that requests a dictionary.

## Complete buffers

When you have the entire input, the simplest path is a pair of complete calls. A workspace is
reusable scratch memory the codec borrows. Create one workspace for encoding and one for
decoding, and release each with the same allocator once you have finished using it. The codec
writes into buffers you supply.

```zig
const std = @import("std");
const zlib = @import("wingman").zlib;

test "compress and verify a zlib stream" {
    const allocator = std.testing.allocator;
    const original = "Keep the bytes. Keep the bytes. Keep the bytes.";

    const encoder = try zlib.encode.Workspace.create(allocator);
    defer encoder.destroy(allocator);
    const decoder = try zlib.decode.Workspace.create(allocator);
    defer decoder.destroy(allocator);

    const capacity = try zlib.encode.bound(original.len, .{});
    const storage = try allocator.alloc(u8, capacity);
    defer allocator.free(storage);
    const compressed = try zlib.encode.into(original, storage, encoder, .{});

    var restored: [original.len]u8 = undefined;
    const result = try zlib.decode.into(
        compressed,
        &restored,
        .{ .workspace = decoder },
        .{ .output_size = .exact, .trailing_data = .reject },
    );
    try std.testing.expectEqual(compressed.len, result.consumed);
    try std.testing.expectEqualStrings(original, restored[0..result.produced]);
}
```

`encode.bound` gives enough destination space for a complete call. The returned `compressed`
slice is the part of `storage` holding the zlib stream. Keep that storage alive while the slice is
in use. After decoding succeeds, `result.produced` tells you which bytes in `restored` were
verified. `consumed` includes the header and checksum at either end of the compressed payload.

This example knows the size of the original message and where the compressed stream ends.
If you know only how much output you can accept, use the default `.bounded` output policy
and read the returned count. If zlib is one record inside a larger
buffer, use the default `.allow` trailing-data policy and continue with `source[result.consumed..]`.
A failed decode can modify the destination. Use the restored bytes only after success.
[Runnable complete-buffer example](../examples/zlib.zig).

## Choose an API

| Task | Public entry |
| --- | --- |
| Compress a complete buffer into caller storage | `encode.into` and `encode.bound` |
| Verify and recover a complete stream | `decode.into` |
| Check the two header bytes in a format that forbids dictionaries | `decode.validateDictionaryFreeHeader` |
| Compress or decode as buffers become available | `encode.StreamEncoder` and `decode.StreamDecoder` |
| Drive a streaming decoder from a Zig reader | `decode.StreamDecoder.readInto` |
| Give another API a `std.Io.Reader` of decompressed bytes | `Reader` |
| Read a stream whose blocks are known to store bytes uncompressed | `decode.consumeStoredReader` |
| Use a smaller encoder for stored data or repeated four-byte patterns | `encode.short_stored` and `encode.four_byte_runs` |

The [API reference](zlib-reference.md) covers storage, options, state transitions, and error
recovery for each path. A history window is the maximum distance an encoded reference can look
back into the recovered bytes. Complete dictionary-free decoding uses the destination as
history. Fragmented decoding uses a separate 32 KiB history buffer, so earlier output fragments
can be reused or released.

## Preset dictionaries

A preset dictionary supplies earlier bytes the compressor can refer to even near the start of a
stream. Both sides need the same bytes. The identifier in the header is the Adler-32 of the
entire dictionary. The codec copies the suffix it can reach through the selected window. Passing
an empty dictionary still requests a dictionary identifier.

For encoding, set `encode.Options.dictionary` to those bytes and pass the same options to
`encode.bound` and `encode.into`. A streaming encoder takes the dictionary in its `reset` options.
For complete decoding, supply both `decode.Options.dictionary` and separate
`decode.Storage.history` of 32 KiB. For fragmented decoding, wait for `.need_dictionary`, use
`dictionaryId` to choose the bytes, and call `setDictionary` before continuing. A failed attachment
requires a reset before the worker can be used again.

## Fragmented streams and Readers

A fragment is the portion of input you can offer now. Initialize a `decode.StreamDecoder` with a
workspace and a separate history buffer. Each `step` reports how far it read and how much it
wrote. Advance past exactly `consumed` input bytes and keep the remainder for the next call.
Copy or stage the `produced` prefix before reusing its output buffer. Hold all recovered bytes
until the trailer has been verified. [Try a damaged trailer](streaming.md#watch-a-checksum-fail-after-the-last-byte)
to see how a decoder can return all the expected text and still reject the stream.

| Status | Next action |
| --- | --- |
| `.need_input` | Supply more encoded bytes, starting with any unconsumed remainder. |
| `.need_output` | Continue with more output space and the same unconsumed input. |
| `.need_dictionary` | Attach the requested dictionary, then continue from the reported input position. |
| `.complete` | The checksum is verified. The first unconsumed byte belongs to whatever follows the stream. |

Set `Input.final` when the offered bytes reach the end of the input. Keep that flag on a final
fragment's unconsumed suffix. Once the end has been accepted, empty input can still drain pending
output. A stream that needs more input after the final fragment reports `Truncated`.

Run `zig build zlib-stream-example` to see this loop with three input bytes and five output bytes
per fragment. It selects the known dictionary through `dictionaryId`, checks the restored text
after completion, and verifies that a following `NEXT` record remains unconsumed.
[Runnable fragmented example](../examples/zlib_stream.zig).

Encoding also has a fragment loop. Use `.process` for ordinary input and `.finish` when offering
the final source bytes. Append each produced prefix in order. On `.need_output`, repeat the same
action with the unconsumed input and fresh output space. Continue `.finish` with empty input
once all source bytes have been accepted. The stream is ready after `.complete` has emitted the
checksum. The [streaming encoder reference](zlib-reference.md#streaming-encoding) covers flush
boundaries and direct input loans.

If compressed data already comes through a `std.Io.Reader`, `StreamDecoder.readInto` can supply
the input for you while retaining explicit status and dictionary handling. If the next layer
expects a reader of decompressed bytes, initialize a `zlib.Reader` at its final address and
pass `&adapter.reader`. Read through `EndOfStream` to check the trailer even if the expected
number of bytes has already arrived. The [Reader reference](zlib-reference.md#reader-apis)
explains storage, error mapping, and the stored-block shortcut.
