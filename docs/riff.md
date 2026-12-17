# RIFF containers

RIFF organizes a file into named byte ranges called *chunks*. A WAVE file, for example, has
a chunk that describes the sample format and a chunk that contains audio data.
`@import("wingman").riff` reads and writes the boundaries so you can find a payload, skip an
unfamiliar chunk, or pass its bytes to a format-specific decoder. Use [WAVE](wav.md) to
interpret audio samples. [RIFF format specification](https://www.mmsp.ece.mcgill.ca/Documents/AudioFormats/WAVE/Docs/riffmci.pdf#page=10).

A *form* is the outer container. It begins with a signature, a size, and a four-byte form
type such as `WAVE` or `WEBP`. A *FourCC* is a four-character code, represented by
`riff.FourCc` as four exact bytes. Case and spaces matter. The `RIFF` signature uses
little-endian sizes and `RIFX` uses big-endian sizes. Both leave ID and payload bytes in
their stored order.

Use the [named Wingman dependency](../README.md#use-it-in-a-project) with Zig 0.17.0 to run the
tests below. From the checkout, `zig build riff-example` writes a nested RIFX form and
prints its types, payload, and padding. Supply payload text with `zig build riff-example -- hello`.
[Runnable example](../examples/riff.zig).

## Inspect a container

Call `parse(source)` with a slice that includes the complete form. Its result identifies the
declared prefix as `Container.source`. Bytes after that prefix remain available to the caller.
When the source should contain exactly one form, check `form.source.len == source.len`. Use
`Container.iterator()` to check and visit the immediate children. The outer parse
checks the header and declared extent. Each call to `next()` checks the child it reaches.
The application interprets the contents and enforces the rules of its form type.

```zig
const std = @import("std");
const riff = @import("wingman").riff;

test "inspect a bounded RIFF form" {
    const bytes = &[_]u8{
        'R', 'I', 'F', 'F', 0x0e, 0x00, 0x00, 0x00, 'D', 'E',  'M', 'O',
        'n', 'o', 't', 'e', 0x01, 0x00, 0x00, 0x00, 'x', 0x00, 't', 'a',
        'i', 'l',
    };
    const form = try riff.parse(bytes);
    try std.testing.expectEqualStrings("DEMO", &form.form_type);
    try std.testing.expectEqualStrings("tail", bytes[form.source.len..]);

    var chunks = form.iterator();
    const chunk = (try chunks.next()).?;
    try std.testing.expectEqualStrings("note", chunk.id);
    try std.testing.expectEqualStrings("x", chunk.data);
    try std.testing.expectEqual(0, chunk.padding.?);
    try std.testing.expectEqual(null, try chunks.next());
}
```

On success, `next()` advances over the header, payload, and any pad byte. Even an empty payload
advances past its header. Use the returned ID to decide which payloads to inspect. The iterator
returns null at the exact end. An invalid header, invalid payload extent, or missing pad returns
an error without advancing the cursor. A returned chunk stays usable after the iterator advances.

### Read a WAVE file from a larger buffer

Suppose a message contains a WAVE file followed by another record. The
[WAVE decoder](wav.md#choose-how-to-read) expects exactly one file. Use `riff.parse`
to isolate the RIFF form and leave the next record untouched. The decoder then
checks the audio layout across all [data chunks](wav-reference.md#count-playable-frames-across-chunks).

```zig
const std = @import("std");
const wingman = @import("wingman");

test "separate a WAVE file from the next record" {
    var message: [52]u8 = undefined;
    const file = try wingman.wav.encodePcm16Into(.{
        .sample_rate = 8000,
        .channels = .mono,
        .samples = &.{ -1, 0.5 },
    }, &message);
    @memcpy(message[file.len..], "NEXT");

    try std.testing.expectError(error.InvalidWave, wingman.wav.Container.parse(&message));
    const form = try wingman.riff.parse(&message);
    try std.testing.expect(form.byte_order == .little);
    try std.testing.expectEqualStrings("WAVE", &form.form_type);
    try std.testing.expectEqualStrings("NEXT", message[form.source.len..]);

    var samples: [2]f32 = undefined;
    const audio = try wingman.wav.decodeInto(form.source, &samples, &.{});
    try std.testing.expectEqualSlices(f32, &.{ -1, 0.5 }, audio.samples);
}
```

Use this approach for ordinary RIFF/WAVE. The WAVE decoder does not accept RIFX.
For an RF64 file, go straight to [`wav.Container.parse`](wav-reference.md#resolve-rf64-sizes)
with the complete file so it can look up the larger sizes.

## Sizes, identifiers and padding

The size field is a `u32` in the enclosing form's `ByteOrder` (Zig's `.little` or `.big`).
`ByteOrder.native` follows the compilation target and `ByteOrder.foreign` is its opposite.
Use the order required by the file format when reading or writing its size fields.
A regular chunk with an odd payload length has one pad byte. This puts the next header
at an even offset from the start of the form. The iterator exposes the actual pad value so the
form decoder can check it.

| Item | Bytes counted by its size field | Bytes occupied |
| --- | --- | --- |
| Ordinary child chunk | The payload | Eight header bytes, the payload, and one pad byte if the payload length is odd |
| LIST chunk | Its four-byte list type and all encoded children, including their padding | Eight header bytes, then the LIST payload |
| Outer RIFF or RIFX form | Its four-byte form type and all encoded children, including their padding | Twelve header bytes, then the encoded children |

For example, the `note` chunk above stores a size field of 1 and occupies ten bytes.
The outer size field is 14, which counts the form type and that ten-byte child. The
returned form view is 22 bytes long. These offsets describe the wire layout. Input slices
may start at an unaligned address in memory.

## Nested chunks and borrowed views

Call `Chunk.list()` on a `LIST`, `RIFF`, or `RIFX` child to read the four-byte type at the
start of its payload. Then call `List.iterator()` to traverse the child region after the type.
Traversal visits one level at a time. All those children inherit the enclosing byte order,
including when the parent chunk ID is spelled `RIFF` or `RIFX`.

| Type | Fields and ownership |
| --- | --- |
| `Container` | `source` borrows the declared form prefix, including its twelve-byte header. `form_type` and `byte_order` are copied. `iterator()` starts at the first child using that byte order. |
| `Chunk` | `id` borrows the exact four identifier bytes. `data` borrows just the payload. `padding` is the copied pad byte for odd lengths and null for even lengths. `byte_order` is the inherited order. |
| `List` | `list_type` is copied from the first four payload bytes. `data` borrows the remainder of the payload. `byte_order` applies to the child sizes. `iterator()` starts at the first child in that region. |
| `ChunkIterator` | `source` borrows the region for this traversal. `offset` is a byte index into that region and defaults to zero. `byte_order` controls how size fields are read. |

Keep borrowed bytes alive and unchanged while using views. Iteration allocates nothing.
Each iterator copy advances independently over the same bytes. A manually constructed
`ChunkIterator` can start at a known child header by setting its `offset`, or by slicing
to that position. Manually constructed views and iterators default to little endian.
Use `parse` and `Chunk.list` to construct bounded views with the input's byte order.

## Write with caller storage

Use `chunkSize(payload_bytes)` to calculate a child's encoded extent. It adds the eight-byte
header and any pad, checking both the wire field and the address space. Sum these extents
to get `body_bytes` for `writeHeader`. The header writer adds the four-byte form type to that
sum and emits twelve bytes. The caller supplies each complete child afterward.

```zig
const std = @import("std");
const riff = @import("wingman").riff;

test "write a RIFF form into fixed storage" {
    const body_size = try riff.chunkSize(1);
    var bytes: [12 + 10]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    try riff.writeHeader("DEMO".*, body_size, &writer, .{});
    try riff.writeChunk("note".*, "x", &writer, .{});

    const expected = [_]u8{
        'R', 'I', 'F', 'F', 0x0e, 0x00, 0x00, 0x00, 'D', 'E',  'M', 'O',
        'n', 'o', 't', 'e', 0x01, 0x00, 0x00, 0x00, 'x', 0x00,
    };
    try std.testing.expectEqualSlices(u8, &expected, writer.buffered());
}
```

| Write API | Contract |
| --- | --- |
| `WriteOptions.byte_order` | Defaults to `.little`. Pass `.big` to write RIFX framing. Use the same option for every header in the same hierarchy. |
| `writeHeader(form_type, body_bytes, writer, options)` | Writes the outer signature, size, and form type. Count the encoded children in `body_bytes`. |
| `writeChunk(id, source, writer, options)` | Writes the header, payload, and a zero pad if needed. Keep the payload disjoint from the writer's storage. |
| `writeChunkHeader(id, payload_bytes, writer, options)` | Writes just the eight-byte header. Follow it with exactly `payload_bytes` bytes and append a zero pad if that length is odd. |

A valid LIST payload starts with its four-byte type and contains whole padded children.
Its length is therefore even. Use `writeChunkHeader` to start that list and write its
type and children directly to the same writer.

```zig
const std = @import("std");
const riff = @import("wingman").riff;

test "write and inspect a nested RIFX list" {
    const payload = "x";
    const options: riff.WriteOptions = .{ .byte_order = .big };
    const child_bytes = try riff.chunkSize(payload.len);
    const list_payload_bytes = 4 + child_bytes;
    const body_bytes = try riff.chunkSize(list_payload_bytes);

    var bytes: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    try riff.writeHeader("DEMO".*, body_bytes, &writer, options);
    try riff.writeChunkHeader("LIST".*, list_payload_bytes, &writer, options);
    try writer.writeAll("INFO");
    try riff.writeChunk("note".*, payload, &writer, options);

    const form = try riff.parse(writer.buffered());
    try std.testing.expectEqual(.big, form.byte_order);
    var chunks = form.iterator();
    const list = try (try chunks.next()).?.list();
    try std.testing.expectEqualStrings("INFO", &list.list_type);
    var children = list.iterator();
    try std.testing.expectEqualStrings(payload, (try children.next()).?.data);
    try std.testing.expectEqual(null, try children.next());
    try std.testing.expectEqual(null, try chunks.next());
}
```

Write functions accept a caller's `*std.Io.Writer`, including a fixed buffer or a file writer's
interface. The caller owns allocation, flushing, and publication. Size checks happen before
each write operation. A writer failure can leave a prefix buffered or sent.

## Read a header or resolve a size

`readHeader(source, byte_order)` reads the first eight bytes and returns a copied
`ChunkHeader` with a `FourCc` `id` and a `u32` `size`. The size counts payload bytes
outside the header and padding.
This lets a caller inspect a size with the header alone. Use iteration to check whether
the full chunk fits its region.

Some enclosing formats supply a replacement size from a directory. After resolving that
size, call `ChunkIterator.nextResolved(payload_bytes)` with the `u64` payload length.
The iterator still checks that the header exists, then checks the substituted payload and
its pad. It leaves the cursor at the same position on error so a corrected size can be
retried. At the exact end, it returns null without using the replacement.

```zig
const std = @import("std");
const riff = @import("wingman").riff;

test "retry a chunk with a corrected resolved size" {
    const bytes = [_]u8{ 'd', 'a', 't', 'a', 0xff, 0xff, 0xff, 0xff, 'x', 0x00 };
    const header = try riff.readHeader(bytes[0..8], .little);
    try std.testing.expectEqual(std.math.maxInt(u32), header.size);

    var chunks: riff.ChunkIterator = .{ .source = &bytes };
    try std.testing.expectError(error.InvalidRiff, chunks.nextResolved(3));
    try std.testing.expectEqual(0, chunks.offset);

    const chunk = (try chunks.nextResolved(1)).?;
    try std.testing.expectEqualStrings(&header.id, chunk.id);
    try std.testing.expectEqualStrings("x", chunk.data);
    try std.testing.expectEqual(0, chunk.padding.?);
    try std.testing.expectEqual(null, try chunks.next());
}
```

The replacement applies only to that call. The enclosing format decides when to use it.
For example, Wingman's WAVE reader resolves RF64 sizes before using RIFF chunk geometry.
`riff.parse` accepts the two outer signatures `RIFF` and `RIFX`. Use the WAVE library for
its RIFF and RF64 forms. [WAVE guide](wav.md).

## Errors

`HeaderError` contains `InvalidRiff`. `ParseError` adds `SizeOverflow`. `Chunk.list`
returns `InvalidRiff` for a chunk ID outside its accepted set or a payload shorter than
a four-byte type. `chunkSize` can return `SizeOverflow`. `WriteError` combines
`SizeOverflow` with the writer's `WriteFailed`.

| Error | Meaning |
| --- | --- |
| `InvalidRiff` | A signature, offset, or declared extent is invalid, or input ends before a required header, payload, or pad. |
| `SizeOverflow` | A declared or calculated extent exceeds the operation's wire field or address space. |
| `WriteFailed` | The supplied writer could not complete the operation. Check the backend and account for any emitted prefix. |
