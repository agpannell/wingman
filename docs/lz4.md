# LZ4

Use `@import("wingman").lz4` to compress bytes that you want to recover quickly. LZ4 writes some
bytes directly as *literals* and represents repetitions with a length and a distance back into
previously restored bytes.

A raw *block* is a sequence of those instructions. Its enclosing record supplies the encoded
boundary, the expected decoded size or capacity, and any integrity check. A *frame* packages
blocks with a header, block boundaries, and optional checksums. Use frames for standard `.lz4`
files and choose raw blocks when another format calls for them.
[LZ4 block format](https://github.com/lz4/lz4/blob/v1.10.0/doc/lz4_Block_format.md) ·
[LZ4 frame format](https://github.com/lz4/lz4/blob/v1.10.0/doc/lz4_Frame_format.md).

Use the [named Wingman dependency](../README.md#use-it-in-a-project) with Zig 0.17.0 to run the
tests below. From the checkout, `zig build lz4-example` compares greedy and high-compression
blocks with a checksummed frame. Pass your own input with `zig build lz4-example -- "your text"`.
[Runnable example](../examples/lz4.zig).

| Task | Operation | Caller storage |
| --- | --- | --- |
| Write or restore one raw block | `block.encode.into`, `block.decode.into` | Encoding needs scratch. Decoding uses the destination for history. |
| Write a raw block with deeper search | `block.encode.hc.into` | Separate HC scratch. Use the same decoder. |
| Restore a raw block in fragments | `block.decode.StreamDecoder` | A separate 64 KiB history ring. |
| Write or restore standard frames | `frame.encode.into`, `frame.decode.into` | Encoding needs block buffers and scratch. Complete decoding uses the destination. |
| Write or restore frames in fragments | `frame.encode.StreamEncoder`, `frame.decode.StreamDecoder` | Encoding uses the frame scratch. Decoding uses 128 KiB of history and dictionary scratch. |

A workspace is reusable scratch memory. Release an allocated workspace with its original
allocator. Codec calls use caller storage and leave allocation and file or network I/O to
the caller. The API references cover the full options, storage, progress and errors.
[Raw block reference](lz4-block-reference.md) · [Frame reference](lz4-frame-reference.md).

## Complete raw blocks

Reserve `block.encode.bound(source.len)` bytes for output. The returned slice is the used
prefix of that reservation. Keep the full allocation for cleanup. Decode into a destination
whose length is the expected restored size.

```zig
const std = @import("std");
const lz4 = @import("wingman").lz4;

test "write and restore a raw LZ4 block" {
    const allocator = std.testing.allocator;
    const source = "same bytes, same bytes, same bytes";
    const workspace = try lz4.block.encode.Workspace.create(allocator);
    defer workspace.destroy(allocator);
    const storage = try allocator.alloc(u8, try lz4.block.encode.bound(source.len));
    defer allocator.free(storage);
    const encoded = try lz4.block.encode.into(source, storage, workspace, .{});

    var restored: [source.len]u8 = undefined;
    const result = try lz4.block.decode.into(encoded, &restored, .{});
    try std.testing.expectEqual(encoded.len, result.consumed);
    try std.testing.expectEqualStrings(source, restored[0..result.produced]);
}
```

Set `.output_size = .bounded` to allow spare destination capacity. Both modes parse the full
encoded block. With bounded output, use `result.produced` to find the initialized prefix.
Use the output after a successful call and any check required by the enclosing record.

A dictionary is a byte sequence both sides can use as earlier history. The encoder's
`dictionary` option and decoder's `history.newer` can supply the same bytes. When a container
also has earlier restored blocks, put the dictionary in `history.older` and those blocks
in `history.newer`. Only the final 65,535 bytes of the combined history can be referenced.
[Raw operations and history](lz4-block-reference.md#complete-buffer-operations).

For high compression (HC), allocate `block.encode.hc.Workspace` and call
`block.encode.hc.into`. The deeper search uses the same wire format. Choose a search profile,
pricing goal, and work limit through `hc.Options.policy`.
[High-compression options](lz4-block-reference.md#high-compression).

## Decode raw fragments

A streaming decoder copies reachable bytes into a caller-owned history ring. Advance by the
returned input and output counts. On `.need_input`, offer more bytes starting with any
unconsumed suffix. On `.need_output`, offer fresh output with that suffix.
Set `.final = true` if the offered bytes reach the actual block end and keep it on the
unconsumed suffix. `.complete` verifies the block's syntax and boundary.

```zig
const std = @import("std");
const lz4 = @import("wingman").lz4;

test "restore a raw block from short fragments" {
    // A final sequence with five literal bytes.
    const wire = [_]u8{0x50} ++ "hello".*;
    const allocator = std.testing.allocator;
    const history = try allocator.create([65536]u8);
    defer allocator.destroy(history);
    var decoder: lz4.block.decode.StreamDecoder = undefined;
    try decoder.reset(history, .{ .limits = .{ .output_bytes = 5 } });

    var available: usize = 2;
    var consumed: usize = 0;
    var written: usize = 0;
    var restored: [5]u8 = undefined;
    while (true) {
        const progress = try decoder.step(
            .{ .bytes = wire[consumed..available], .final = available == wire.len },
            restored[written..][0..@min(2, restored.len - written)],
        );
        consumed += progress.consumed;
        written += progress.produced;
        switch (progress.status) {
            .need_input => available += @min(2, wire.len - available),
            .need_output => {},
            .complete => break,
        }
    }
    try std.testing.expectEqual(wire.len, consumed);
    try std.testing.expectEqualStrings("hello", restored[0..written]);
}
```

A container can start the next block with `nextBlock`, carrying history forward for linked
blocks or discarding it for independent blocks. Use `appendHistory` to add bytes from an
uncompressed block to the ring. These calls let the container control where blocks begin
and how work is counted. [Raw streaming reference](lz4-block-reference.md#streaming-decoding).

## Standard frames

A frame's header describes its largest block, whether blocks share earlier history, which
checksums are present, and any declared content size or dictionary ID. Wingman writes independent
64 KiB blocks with a content checksum by default. A block checksum covers the encoded block
bytes. A content checksum covers all restored bytes in the frame.

`frame.decode.into` defaults to a single frame and accepts spare output capacity. A *skippable
frame* carries application bytes and produces zero decoded bytes. The example writes one before
a data frame. `.concatenate` reads the whole sequence, and `.exact` verifies the expected total
decoded size.

```zig
const std = @import("std");
const lz4 = @import("wingman").lz4;

test "restore a checksummed frame after a skippable record" {
    const allocator = std.testing.allocator;
    const source = "frame payload frame payload";
    const metadata = "label";
    const options: lz4.frame.encode.Options = .{
        .block_checksum = true,
        .content_size = source.len,
    };
    const workspace = try lz4.frame.encode.Workspace.create(allocator, options.block_size);
    defer workspace.destroy(allocator);
    const capacity = try lz4.frame.encode.bound(source.len, options);
    const wire = try allocator.alloc(u8, 8 + metadata.len + capacity);
    defer allocator.free(wire);
    const skip = try lz4.frame.encode.skippable.into(metadata, wire, 0);
    const frame = try lz4.frame.encode.into(
        source,
        wire[skip.len..],
        .{ .workspace = workspace },
        options,
    );
    const encoded = wire[0 .. skip.len + frame.len];

    var restored: [source.len]u8 = undefined;
    const result = try lz4.frame.decode.into(encoded, &restored, .{
        .frames = .concatenate,
        .output_size = .exact,
    });
    try std.testing.expectEqual(encoded.len, result.consumed);
    try std.testing.expectEqual(2, result.frames);
    try std.testing.expectEqual(1, result.skippable_frames);
    try std.testing.expectEqualStrings(source, restored[0..result.produced]);
}
```

Use `result.consumed` to locate the bytes after a single frame, or choose
`.trailing_data = .reject` when the supplied slice should contain that frame alone.
[Complete-frame options](lz4-frame-reference.md#complete-buffer-operations).

## Write frame fragments

Reset the encoder where it will stay for the life of the active frame. The encoder holds a
view into its own pending header or footer, so its address matters. Call `step` with `.process`
while more input is expected, `.flush` to emit a short block, or `.finish` to end the frame.
On `.need_output`, keep the action and resubmit any unconsumed input with fresh output space.
Drain with empty input after the action's input is accepted. `.flushed` leaves the frame open.
`.complete` means the final marker and any content checksum have been emitted.

```zig
const std = @import("std");
const lz4 = @import("wingman").lz4;

test "flush a short block and finish the same LZ4 frame" {
    const first = "north ";
    const last = "south";
    const options: lz4.frame.encode.Options = .{
        .content_size = first.len + last.len,
    };
    const allocator = std.testing.allocator;
    const workspace = try lz4.frame.encode.Workspace.create(allocator, options.block_size);
    defer workspace.destroy(allocator);
    var encoder: lz4.frame.encode.StreamEncoder = undefined;
    try encoder.reset(.{ .workspace = workspace }, options);

    var wire: [128]u8 = undefined;
    var written: usize = 0;
    const Encoder = lz4.frame.encode.StreamEncoder;
    const actions = [_]Encoder.Action{ .flush, .finish };
    const boundaries = [_]Encoder.Status{ .flushed, .complete };
    for ([_][]const u8{ first, last }, actions, boundaries) |input, action, boundary| {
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

    var restored: [first.len + last.len]u8 = undefined;
    const result = try lz4.frame.decode.into(wire[0..written], &restored, .{
        .output_size = .exact,
        .trailing_data = .reject,
    });
    try std.testing.expectEqualStrings("north south", restored[0..result.produced]);
}
```

Explicit flushes can add blocks beyond the capacity calculated for complete encoding. Stream
the produced prefixes to the destination as they arrive.
[Streaming encoder reference](lz4-frame-reference.md#streaming-encoding).

## Read frame fragments

Offer input and output slices and advance by the returned progress, as with a raw block.
Frame decoding can stop before the end of the enclosing input. Choose `.single` for the first
frame, `.iterate` to stop at every verified `.frame_end`, or `.concatenate` to verify through
end of input. Buffer each frame's output until the corresponding verification boundary.

A frame may carry an application-chosen dictionary ID. Supply matching bytes at reset or
look up the ID when the decoder returns `.need_dictionary`. This test uses the dictionary
with ID 0, decodes in fragments, and verifies the frame before releasing its output.

```zig
const std = @import("std");
const lz4 = @import("wingman").lz4;

test "resolve a dictionary request while restoring a frame" {
    const dictionary: lz4.frame.Dictionary = .{ .bytes = "repeated phrase ", .id = 0 };
    const source = "repeated phrase repeated phrase and a tail";
    const allocator = std.testing.allocator;
    const writer = try lz4.frame.encode.Workspace.create(allocator, .k64);
    defer writer.destroy(allocator);
    var encoded: [128]u8 = undefined;
    const wire = try lz4.frame.encode.into(source, &encoded, .{ .workspace = writer }, .{
        .dictionary = dictionary,
        .block_checksum = true,
    });

    const workspace = try lz4.frame.decode.Workspace.create(allocator);
    defer workspace.destroy(allocator);
    var decoder: lz4.frame.decode.StreamDecoder = undefined;
    try decoder.reset(workspace, .{ .frames = .iterate });

    var available: usize = 4;
    var consumed: usize = 0;
    var written: usize = 0;
    var restored: [source.len]u8 = undefined;
    while (true) {
        const progress = try decoder.step(
            .{ .bytes = wire[consumed..available], .final = available == wire.len },
            restored[written..][0..@min(5, restored.len - written)],
        );
        consumed += progress.consumed;
        written += progress.produced;
        switch (progress.status) {
            .need_input => available += @min(4, wire.len - available),
            .need_output => {},
            .need_dictionary => {
                const id = decoder.descriptor.?.dictionary_id.?;
                try std.testing.expectEqual(dictionary.id.?, id);
                try decoder.setDictionary(id, dictionary.bytes);
            },
            .frame_end => break,
            .complete => return error.ExpectedFrameEnd,
        }
    }
    try std.testing.expectEqual(wire.len, consumed);
    try std.testing.expectEqualStrings(source, restored[0..written]);

    try decoder.nextFrame();
    const done = try decoder.step(.{ .bytes = &.{}, .final = true }, &.{});
    try std.testing.expectEqual(.complete, done.status);
}
```

Dictionary IDs select bytes from the application's own registry. The decoder copies the reachable
suffix of the supplied dictionary. A refused ID can be retried at the same request.
[Streaming decoder and dictionaries](lz4-frame-reference.md#streaming-decoding).
