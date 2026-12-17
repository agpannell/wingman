# Inspect and write PNG chunks

A PNG starts with an eight-byte signature. The rest of the file consists
of named records called *chunks*. Each one holds a piece of the picture
or some information about it. For example, IHDR describes the image,
IDAT carries compressed pixels and IEND marks the end of the file.

For ordinary image loading, [open the PNG or decode its pixels](png-inspection.md).
Use `png.Chunk` when you need to see the original records, add data for your
application or check a sequence of chunks yourself.

| Task | Where to start |
| --- | --- |
| List records in an open image | `source.chunks()` |
| Inspect records without first checking the image layout | `try png.Chunk.Iterator.init(bytes)` |
| Write one record with a checksum | `try chunk.writeInto(destination)` |
| Check the order and layout of records as they arrive | `png.Chunk.Validator.init(.{})` |

## Add and find an application record

Suppose your application labels a picture with a short catalog code.
Use a private chunk when the data has meaning only to your application.
For an ordinary caption or color profile, use [PNG metadata](png.md#metadata-and-apng)
so other readers can understand it.

This [Zig 0.17.0 test](../README.md#use-it-in-a-project) writes a blue pixel,
inserts a private record named `vpAg` and reads the label back. The new
record adds 15 bytes to the file. The decoded pixel stays blue.

```zig
const std = @import("std");
const png = @import("wingman").png;

test "insert a private label before IEND" {
    const allocator = std.testing.allocator;
    const blue = [_]u8{ 0, 0, 255, 255 };
    const input = try png.ImageInput.rgba8(&blue, 1, 1);
    const original = try png.encode.alloc(allocator, input, .{});
    defer allocator.free(original);

    const label: png.Chunk = .{ .name = "vpAg".*, .data = "A17" };
    const size = try label.byteCount();
    try std.testing.expectEqual(15, size);
    const edited = try allocator.alloc(u8, original.len + size);
    defer allocator.free(edited);

    // The encoder ends the file with an empty IEND record, exactly 12 bytes.
    const end = original.len - 12;
    @memcpy(edited[0..end], original[0..end]);
    const written = try label.writeInto(edited[end..]);
    @memcpy(edited[end + written.len ..], original[end..]);

    const source = try png.Source.open(edited, .{});
    var records = source.chunks();
    var code: ?[]const u8 = null;
    while (try records.next()) |chunk| {
        if (std.mem.eql(u8, &chunk.name, "vpAg")) {
            try std.testing.expect(chunk.isAncillary());
            try std.testing.expect(chunk.isPrivate());
            try std.testing.expect(chunk.isSafeToCopy());
            code = chunk.data;
        }
    }
    try std.testing.expectEqualStrings("A17", code orelse return error.MissingLabel);

    var image = try png.decode.rgbaAlloc(u8, allocator, edited, .{});
    defer image.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &blue, image.texels);
}
```

The test knows where IEND starts because it just encoded the file. When
editing someone else's file, check it first. A reader looking for the label
should search by name because another editor can add more records after it.

## Read a record

A `Chunk` has two fields. `name` is a copy of four case-sensitive ASCII
letters (`[4]u8`). In Zig, `"vpAg".*` copies the letters into an array.
`data` is a borrowed `[]const u8` containing only the payload. It can be
empty. Keep the original bytes alive and unchanged until the last use of
any payload, even after the iterator goes out of scope.

`source.chunks()` starts a fresh `Chunk.Iterator` at the first record. For an
APNG frame it visits the whole containing file. Each traversal rechecks the
records. To inspect a file whose layout may be unsupported, start directly
with `Chunk.Iterator.init(bytes)`. Initialization checks only the signature.

Each `try records.next()` checks the next length, name, byte range and
[CRC checksum](crc.md#format-coverage-and-byte-order). It returns a chunk,
including unknown types and IEND itself. A successful IEND must end the
file. Later calls return `null`. If you stop early, you haven't checked the
remaining records.

`Chunk.Iterator.Error` contains `InvalidPng`. A bad signature fails at
initialization. Truncation, a bad checksum, an invalid name or length,
missing IEND or bytes after IEND fail during iteration. A failed iterator
keeps returning the error. Earlier payloads remain available. Start a new
iterator to try again.

The iterator's `source` borrows the complete file. `offset` is the byte
position of the next record, initially 8. `state` starts at `.active` and
changes to `.done` or `.failed`. Leave these fields unchanged.

## Write one chunk

`try chunk.byteCount()` gives the payload length plus 12 bytes. It checks
the length only. `try chunk.writeInto(destination)` writes the following
fields and returns the used prefix of your buffer.

| Field | Bytes | Meaning |
| --- | --- | --- |
| Length | 4 | Payload size, most significant byte first. |
| Name | 4 | The four letters in `chunk.name`. |
| Data | `chunk.data.len` | The payload exactly as supplied. |
| CRC | 4 | Checksum of the name followed by the data, most significant byte first. |

Keep the payload separate from the destination. Errors leave the destination
unchanged. Success leaves spare capacity untouched. You supply the file
signature and arrange the records. Use [`png.encode`](png.md#encode) to
create a complete image from pixels.

| Error | What to check |
| --- | --- |
| `ChunkTooLarge` | The payload exceeds 2,147,483,647 bytes or the total cannot fit in `usize`. |
| `InvalidChunkType` | Use four ASCII letters with an uppercase third letter. |
| `OutputTooSmall` | Reserve at least the number of bytes returned by `byteCount`. |

### Understand the four letters

The case of each letter describes how readers and editors should treat
a chunk. The example's catalog code remains meaningful if someone changes
the pixels, so the application chose a lowercase final letter.

| Position in `vpAg` | Meaning | Method |
| --- | --- | --- |
| `v` | Lowercase means ancillary. A decoder can ignore it if unfamiliar. | `isAncillary()` |
| `p` | Lowercase means the application defines the format. | `isPrivate()` |
| `A` | Reserved. Writers require uppercase. Readers tolerate lowercase. | Check `name[2]`. |
| `g` | Lowercase on an ancillary chunk permits copying after critical edits. | `isSafeToCopy()` |

Private data is visible to anyone who reads the file. A private name gives
no confidentiality. Choose the last letter based on whether the payload
would still be meaningful after a change to the image. For example, a
checksum of the pixels would need an uppercase last letter.

For an **unrecognized** chunk, follow the editing rules in
[section 14.2 of the PNG specification](https://www.w3.org/TR/2025/REC-png-3-20250624/).

- If the first letter is uppercase, the chunk is critical. Stop editing.
  `isSafeToCopy()` always returns false for critical chunks.
- If an ancillary chunk is safe to copy, keep it on the same side of the
  IDAT sequence. Never insert a record between consecutive IDAT chunks.
- Otherwise, drop the unknown ancillary chunk if you change, add, remove
  or reorder critical chunks. If you retain it, keep its position relative
  to every critical chunk.

For a type you understand, follow its own placement and update rules.

## Validate the sequence

A valid checksum says nothing about where a record belongs. This example
contains a correct signature and just one record, IEND. The iterator accepts
the record. The validator rejects its position because IHDR must come first.

```zig
const std = @import("std");
const Chunk = @import("wingman").png.Chunk;

test "a well-formed record can be in the wrong place" {
    var bytes: [20]u8 = undefined;
    const signature = [_]u8{ 137, 80, 78, 71, 13, 10, 26, 10 };
    @memcpy(bytes[0..8], &signature);
    const end: Chunk = .{ .name = "IEND".*, .data = &.{} };
    _ = try end.writeInto(bytes[8..]);

    var records = try Chunk.Iterator.init(&bytes);
    const chunk = (try records.next()) orelse return error.MissingRecord;
    try std.testing.expectEqual(null, try records.next());

    var validator = Chunk.Validator.init(.{});
    const kind = try validator.start(&chunk.name, chunk.data.len);
    try std.testing.expectEqual(Chunk.Validator.Kind.iend, kind);
    try std.testing.expectError(error.InvalidPng, validator.validateChunkHeader());
}
```

Use `Chunk.Validator` when your application handles the record bytes itself.
For a complete file, `Source.open` already combines framing and structural
checks. The example below pairs the iterator with the validator so you can
see which part supplies each check.

```zig
const std = @import("std");
const png = @import("wingman").png;

test "check a PNG sequence and keep a copy of its header" {
    const allocator = std.testing.allocator;
    const input = try png.ImageInput.rgba8(&.{ 0, 255, 0, 255 }, 1, 1);
    const bytes = try png.encode.alloc(allocator, input, .{});
    defer allocator.free(bytes);

    var records = try png.Chunk.Iterator.init(bytes);
    var validator = png.Chunk.Validator.init(.{ .maximum_source_extent = 1 });
    try std.testing.expectError(error.InvalidPng, validator.finish());

    while (try records.next()) |chunk| {
        const kind = try validator.start(&chunk.name, chunk.data.len);
        const captured: []const u8 = switch (kind) {
            .ihdr, .trns => chunk.data,
            else => &.{},
        };
        try validator.complete(captured);
    }
    const header = try validator.finish();
    try std.testing.expectEqual(1, header.width);
    try std.testing.expectEqual(1, header.height);
    try std.testing.expect(validator.saw_image_data);
}
```

### Check each chunk in order

`Validator.init(options)` copies its options. It allocates nothing, retains
no input slices and needs no cleanup. For a custom reader, first check the
PNG signature and enforce your limit on total file bytes.

1. Call `try validator.start(&name, length)` with the four letters and the
   payload length alone. It checks the name, length and structural limits.
   Its `Validator.Kind` tells you which payload bytes to keep.
2. Optionally call `try validator.validateChunkHeader()` to check position
   and length before processing a payload. Calling it again on the same
   pending record is harmless. `complete` performs this check if you skip it.
3. Verify that the entire record fits and check its CRC. In the example,
   `records.next()` has already done this before `start`. A custom reader can
   call `start` before reading a large payload to apply limits sooner.
4. Call `try validator.complete(captured)` after the CRC passes. Supply
   the entire IHDR or tRNS payload. For all other kinds `&.{}` suffices.
5. After IEND, check for trailing bytes and call `try validator.finish()`
   for a copied [Header](png-inspection.md#read-the-stored-layout).

`finish` is a query. Calling it early gives `InvalidPng` and leaves the
validator usable. If `start`, `validateChunkHeader` or `complete` fails,
discard the validator. Never continue a sequence after a failed checksum.

### What the validator checks

| `Validator.Kind` | Rules |
| --- | --- |
| `.ihdr` | IHDR comes first, once. Its 13 bytes must describe a supported layout. |
| `.plte` | PLTE supplies a palette of RGB triples. It precedes tRNS and IDAT. |
| `.trns` | tRNS supplies a transparency key or palette opacity values before IDAT. |
| `.idat` | At least one IDAT must occur. All IDAT chunks must be consecutive. |
| `.iend` | IEND has an empty payload and ends the sequence after image data. |
| `.other` | Unknown critical types fail. Other ancillary records can set metadata flags. |

PLTE can occur once for RGB, RGBA or indexed color. It must have 1 through
256 entries. Indexed images require it and cannot exceed the number of
indices their bit depth can represent. Keep the actual palette yourself
if you need its colors.

A single tRNS can specify a grayscale key (two bytes), an RGB key (six bytes)
or, after an indexed palette, at most one opacity byte per entry. Missing
opacity values mean fully opaque. Images with their own alpha channel cannot
also use tRNS.

The validator leaves optional metadata interpretation, animation rules and
[compressed pixel checks](png-inspection.md#check-the-file-structure) to
their respective readers.

### Limits and state

| `Validator.Options` field | Default | What counts |
| --- | --- | --- |
| `maximum_source_extent` | 4096 | Each stored axis in pixels. |
| `maximum_records` | 1,048,576 | All chunks, including IDAT and IEND. |
| `maximum_metadata_bytes` | 1,048,576 | Ancillary payload bytes, including unknown types. |

For APNG frame data (fdAT), only the first four payload bytes count toward
metadata. They hold the frame data sequence number. The validator checks
the record and metadata limits at `start`.

`Validator.Error` shares the [PNG format and resource errors](png-inspection.md#handle-a-failure).
Expect `InvalidPng` for malformed structure, an axis beyond the configured
limit or an invalid call order. `UnsupportedPng` covers an unsupported layout
or unknown critical type. `MetadataLimitExceeded` covers either counting limit.

Read the fields below without changing them. Use the methods to advance.

| Fields | Meaning |
| --- | --- |
| `options`, `record_count`, `metadata_bytes` | Copied limits and totals through `start`. |
| `kind`, `name`, `length` | Role, copied name and payload size after a successful `start`. |
| `pending`, `chunk_header_validated` | A chunk is open and whether its header checks passed. |
| `header`, `metadata_presence` | Layout after IHDR and flags seen in completed records. |
| `palette_entries`, `alpha_entries` | RGB and indexed opacity counts. |
| `transparent_gray`, `transparent_rgb` | Optional keys at the original bit depth. |
| `saw_palette`, `saw_transparency` | Whether PLTE and tRNS have completed. |
| `saw_image_data`, `image_data_ended` | IDAT has appeared and whether its run has closed. |
| `ended` | IEND has completed. |
