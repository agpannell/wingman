# Raw DEFLATE

DEFLATE compresses bytes in blocks. It replaces repeated bytes with a length and a distance
back into earlier output. It also uses short bit codes for common symbols. Use
`@import("wingman").deflate` when a file format or protocol asks for the raw compressed payload.

An enclosing format can wrap these raw bytes in a header and trailer for details such as a
checksum, the original size, or a dictionary identifier. Use zlib for zlib streams or gzip for
gzip members when you need their headers, trailers, and integrity checks. [Zlib guide](zlib.md) ·
[Gzip guide](gzip.md) ·
[DEFLATE format](https://www.rfc-editor.org/rfc/rfc1951.html).

Set up the [named Wingman dependency](../README.md#use-it-in-a-project) with Zig 0.17.0 to run
the tests below. From the checkout, run `zig build deflate-example` for a complete and a
fragmented round trip. Pass your own text with `zig build deflate-example -- "your text"`.
[Runnable example](../examples/deflate.zig).

## Complete buffers

Use `encode.into` and `decode.into` when the source is available in one slice. A workspace is
reusable scratch memory for the codec. Create one workspace for encoding and one for decoding.
Keep them at their allocated addresses and release each with the same allocator after its last
use. Encoding scratch can be several MiB. For caller-reserved typed memory, use the size and
alignment of the workspace type in your build. [Storage reference](deflate-reference.md#workspaces).

```zig
const std = @import("std");
const deflate = @import("wingman").deflate;

test "compress and restore one raw stream" {
    const allocator = std.testing.allocator;
    const source = "Repeat these bytes. Repeat these bytes. Repeat these bytes.";
    const encoder = try deflate.encode.Workspace.create(allocator);
    defer encoder.destroy(allocator);
    defer encoder.clear();
    const decoder = try deflate.decode.Workspace.create(allocator);
    defer decoder.destroy(allocator);

    const storage = try allocator.alloc(u8, try deflate.encode.bound(source.len));
    defer allocator.free(storage);
    const wire = try deflate.encode.into(source, storage, encoder, .{});

    var restored: [source.len]u8 = undefined;
    const result = try deflate.decode.into(wire, &restored, .{ .workspace = decoder }, .{
        .output_size = .exact,
        .trailing_data = .reject,
    });
    try std.testing.expectEqual(wire.len, result.consumed);
    try std.testing.expectEqual(source.len, result.produced);
    try std.testing.expectEqualStrings(source, restored[0..result.produced]);
}
```

The encoded slice is the used prefix of `storage`. Keep the allocation alive while using the
slice. Decode returns how many source bytes the stream used and how many output bytes it
initialized. The default `.bounded` policy accepts any restored size that fits, and
`.allow` leaves following input at `source[result.consumed..]`. Choose `.exact` when the
destination length is the expected size, and `.reject` when the supplied slice contains only
one raw stream. A failed decode can change the destination. Use restored bytes after success
and after any integrity check required by your format.
[Complete-buffer contracts](deflate-reference.md#complete-buffer-operations).

### Compression settings and limits

Encoding defaults to level 6. Use level 0 to copy bytes into stored blocks. Higher levels
change how much work the encoder spends looking for matches and selecting which to write.
Choose `.huffman_only` to code literal bytes without searching for matches. Choose
`.four_byte_runs` to search at distance four, which suits repeated four-byte patterns.
The compact `encode.four_byte_runs` family also offers a smaller streaming workspace and a
workspace-free operation for short input. [Compression settings](deflate-reference.md#compression-settings).

You can cap input bytes, output bytes, and algorithmic work independently. The limit fields
default to the largest `u64`. For decoding, one work unit is charged for each encoded byte
accepted or each output byte restored. For encoding, work units count selected operations such
as match probes and pricing. [Limits and accounting](deflate-reference.md#limits-and-accounting).

### Preset dictionaries

A preset dictionary is a byte sequence both sides already have. It supplies earlier bytes
for matches near the beginning of the stream. The raw payload has no dictionary identifier,
so arrange for the decoder to use the correct bytes. Dictionary bytes are history and are
outside the restored result.

For complete calls, set the `dictionary` field of the encoder and decoder options. A complete
decoder with a dictionary also needs a separate `[32 * 1024]u8` history buffer supplied through
`decode.Storage.history`. With streaming, pass the dictionary to reset or call
`setDictionary` after reset and before the first step. Setup copies the portion the stream's
matches can reach. The original dictionary can be released after the setup call.

## Encode fragments

Use `encode.StreamEncoder` when input arrives gradually or the destination accepts only small
writes. Reset the worker with an exclusive workspace. Each call to `step` reports how many
input bytes it accepted and how many output bytes it initialized. Advance by exactly those
counts. With `.need_output`, repeat the action with fresh output space and any unconsumed input.

| Action | When to use it |
| --- | --- |
| `.process` | Supply ordinary input. The encoder can buffer bytes for a block. |
| `.flush` | Make the output so far available at a byte-aligned boundary. Later matches can use existing history. |
| `.full_flush` | Make the same kind of boundary and clear the history for subsequent matches. |
| `.finish` | Supply the last input, emit the final block, and pad the last byte. |

Repeat a flush or finish action until it reports `.flushed` or `.complete`, respectively.
Once all the input for the action is accepted, drain it with empty input. A flush lets a
decoder read the available prefix while the stream stays open. `encode.bound` covers a stream
without explicit flushes. This example reserves enough space for its two small fragments and
passes the encoder three output bytes at a time.

```zig
const std = @import("std");
const deflate = @import("wingman").deflate;

test "flush a prefix and finish the same raw stream" {
    const allocator = std.testing.allocator;
    const first = "first repeat first repeat ";
    const second = "next repeat next repeat";
    const source = first ++ second;
    const workspace = try deflate.encode.Workspace.create(allocator);
    defer workspace.destroy(allocator);
    defer workspace.clear();

    var encoder: deflate.encode.StreamEncoder = undefined;
    try encoder.reset(workspace, .{});
    var wire: [256]u8 = undefined;
    var written: usize = 0;
    const actions = [_]deflate.encode.Action{ .flush, .finish };
    const boundaries = [_]deflate.encode.Status{ .flushed, .complete };
    for ([_][]const u8{ first, second }, actions, boundaries) |input, action, boundary| {
        var accepted: usize = 0;
        while (true) {
            const room = @min(3, wire.len - written);
            if (room == 0) return error.OutputTooSmall;
            const progress = try encoder.step(input[accepted..], wire[written..][0..room], action);
            accepted += progress.consumed;
            written += progress.produced;
            if (progress.status == .need_output) continue;
            try std.testing.expectEqual(boundary, progress.status);
            try std.testing.expectEqual(input.len, accepted);
            break;
        }
    }

    const decoder = try deflate.decode.Workspace.create(allocator);
    defer decoder.destroy(allocator);
    var restored: [source.len]u8 = undefined;
    const result = try deflate.decode.into(wire[0..written], &restored, .{ .workspace = decoder }, .{
        .output_size = .exact,
        .trailing_data = .reject,
    });
    try std.testing.expectEqualStrings(source, restored[0..result.produced]);
}
```

A full flush keeps the same raw stream open. For direct producer input or for staging an outer
header in otherwise unused encoder storage, see the [buffer loans](deflate-reference.md#encoder-buffer-loans).

## Decode fragments

Use `decode.StreamDecoder` with a workspace and a separate 32 KiB history buffer. Retire the
consumed input prefix. Use or copy the produced prefix before reusing its output buffer.
The decoder keeps its own history, so earlier output buffers can retire.

- On `.need_input`, supply more encoded bytes, starting with any unconsumed suffix.
- On `.need_output`, give the worker more output space and the same unconsumed input.
- On `.complete`, the final raw block ended. Continue the enclosing format at the first
  unconsumed byte.

Set `Input.final` when you know there are no more encoded bytes beyond the offered input.
Keep the flag with its unconsumed suffix. Once all its bytes are accepted, you can drain with
empty input. A request for more input after that boundary returns `Truncated`. The decoder
can recognize a final block without waiting for the end of the surrounding input.

```zig
const std = @import("std");
const deflate = @import("wingman").deflate;

test "read fragments and preserve the next record" {
    // Final stored block, length 5 and its complement, followed by payload and the next record.
    const wire = [_]u8{ 0x01, 0x05, 0x00, 0xfa, 0xff } ++ "helloNEXT".*;
    const allocator = std.testing.allocator;
    const workspace = try deflate.decode.Workspace.create(allocator);
    defer workspace.destroy(allocator);
    var history: [32 * 1024]u8 = undefined;
    var decoder: deflate.decode.StreamDecoder = undefined;
    try decoder.reset(.{ .workspace = workspace, .history = &history }, .{});

    var available: usize = 3;
    var consumed: usize = 0;
    var produced: usize = 0;
    var restored: [5]u8 = undefined;
    var output_piece: [2]u8 = undefined;
    while (true) {
        const progress = try decoder.step(
            .{ .bytes = wire[consumed..available], .final = available == wire.len },
            &output_piece,
        );
        consumed += progress.consumed;
        if (progress.produced > restored.len - produced) return error.OutputTooSmall;
        @memcpy(restored[produced..][0..progress.produced], output_piece[0..progress.produced]);
        produced += progress.produced;
        switch (progress.status) {
            .need_input => available += @min(3, wire.len - available),
            .need_output => {},
            .complete => break,
        }
    }

    try std.testing.expectEqualStrings("hello", restored[0..produced]);
    try std.testing.expectEqualStrings("NEXT", wire[consumed..]);
}
```

Keep each active worker's reservations exclusive until a successful reset or the end of use.
If a step fails, reset the worker and handle any output as provisional or incomplete.
[Streaming contracts and failures](deflate-reference.md#streaming-decoding).

## How raw blocks work

A *literal* is a byte carried directly as a symbol. A *match* says how many bytes to reproduce
from a specified distance back. The decoder can copy from earlier blocks as long as the bytes
are within the 32 KiB maximum distance. Stored blocks copy bytes
directly. Fixed-Huffman blocks use predefined bit codes. Dynamic-Huffman blocks carry the
code lengths that the decoder uses to build its tables. The final-block flag marks the last
block of a raw stream. [RFC 1951 block format](https://www.rfc-editor.org/rfc/rfc1951.html#section-3.2.3).

The [API reference](deflate-reference.md) covers the options, workspace fields, streaming types,
and errors for these operations.
