# SFNT font tables and collections

A font stores different kinds of information in separate
**tables**. For example, `cmap` maps character codes to glyphs
(the shapes used to draw text), and `name` holds names such as
the font family. A **directory** lists each table's four-byte
name, or **tag**, along with its location, length and checksum.

SFNT is the directory format used by TrueType and OpenType fonts.
`wingman.sfnt` locates the bytes of each table. You can then
pass those bytes to a reader that understands that table.

| What you have | Where to start |
| --- | --- |
| One standalone font | [`Directory.open`](#open-and-inspect-a-directory) on the file |
| A Macintosh DFONT file | [Select a resource](dfont.md) and pass its bytes to `Directory.open` |
| Several fonts in a TTC or OTC file | [`Collection.open`](#select-a-collection-face) on the file, then `face` |
| A known directory position in a collection | `Collection.open` on the file, then `faceAtOffset` |

Use the [Zig 0.17.0 package setup](../README.md#use-it-in-a-project).
The examples build small directories with invented table data.
They demonstrate file layout without requiring installed fonts.

## Open and inspect a directory

Start with the complete font bytes. `Directory.open` checks the
signature, the directory records and every table range. Ask
`directory.find` for a tag if you want exactly one matching
table. Ask `directory.table` for a zero-based record number to
see the tables in file order.

The example puts a table called `DATA` immediately after the
directory. The header occupies twelve bytes and one record adds
sixteen, so the table begins at byte 28.

```zig
const std = @import("std");
const Directory = @import("wingman").sfnt.Directory;

const SelectionError = Directory.OpenError || Directory.LookupError;

fn selectedTable(bytes: []const u8, tag: Directory.Tag) SelectionError!?Directory.Table {
    const directory = try Directory.open(bytes);
    return directory.find(tag);
}

test "find a table and keep its bytes after the helper returns" {
    var bytes: [32]u8 = @splat(0);
    std.mem.writeInt(u32, bytes[0..4], 0x00010000, .big);
    std.mem.writeInt(u16, bytes[4..6], 1, .big);
    @memcpy(bytes[12..16], "DATA");
    std.mem.writeInt(u32, bytes[16..20], 0x01020304, .big);
    std.mem.writeInt(u32, bytes[20..24], 28, .big);
    std.mem.writeInt(u32, bytes[24..28], 4, .big);
    @memcpy(bytes[28..32], &[_]u8{ 1, 2, 3, 4 });

    const table = (try selectedTable(&bytes, "DATA".*)) orelse return error.MissingTable;
    try std.testing.expectEqual(28, table.offset);
    try std.testing.expect(table.data.ptr == bytes[28..].ptr);
    try std.testing.expect(table.checksumMatches());
    try std.testing.expectEqual(null, try selectedTable(&bytes, "name".*));
}
```

`Directory.Tag` is a `[4]u8`. The Zig expression `"DATA".*` gives
the four bytes by value. Case and spaces matter. For example,
`"CFF "` ends in a space and differs from `"CFF2"`. You can also
inspect tags containing nonprintable bytes.

`Directory.Table` copies the `tag`, the declared `checksum` and
the byte `offset`. Its `data` slice borrows exactly the table
bytes, excluding any padding after the table. Use `data.len`
for the size. The directory in the helper can go out of scope
because the caller still owns `bytes`.

### Read the directory fields

| Field | Meaning |
| --- | --- |
| `source` | All bytes used as the starting point for table offsets |
| `offset` | Position of the directory itself in `source` |
| `flavor` | The font technology declared by the first four bytes of the directory |
| `table_count` | Number of records, including repeated tags |
| `table_records` | The borrowed sixteen-byte records in file order |
| `tags_ordered` | Whether each tag is greater than or equal to the previous one |

`Directory.Flavor` recognizes `.truetype` (0x00010000),
`.apple_truetype` (`true`), `.opentype_cff` (`OTTO`) and
`.apple_type1` (`typ1`). A recognized signature alone says
nothing about which glyph outlines are actually present.

## Handle a missing or repeated tag

`find` returns `null` for a missing tag. Two matches give
`AmbiguousTag` even if both point to the same bytes. Use
`table(index)` to examine each record in that case. It returns
`null` after the last record.

```zig
const std = @import("std");
const Directory = @import("wingman").sfnt.Directory;

test "enumerate duplicate records that share one byte" {
    var bytes: [45]u8 = @splat(0);
    @memcpy(bytes[0..4], "OTTO");
    std.mem.writeInt(u16, bytes[4..6], 2, .big);
    for ([_]usize{ 12, 28 }) |start| {
        const record = bytes[start..][0..16];
        @memcpy(record[0..4], "DATA");
        std.mem.writeInt(u32, record[8..12], 44, .big);
        std.mem.writeInt(u32, record[12..16], 1, .big);
    }
    bytes[44] = 7;

    const directory = try Directory.open(&bytes);
    try std.testing.expectError(error.AmbiguousTag, directory.find("DATA".*));
    for (0..directory.table_count) |index| {
        const entry = directory.table(index) orelse return error.MissingTable;
        try std.testing.expectEqualSlices(u8, "DATA", &entry.tag);
        try std.testing.expectEqualSlices(u8, &.{7}, entry.data);
    }
    try std.testing.expectEqual(null, directory.table(directory.table_count));
}
```

Opening checks the actual order of the records and ignores the
file's search hints. With ordered tags, `find` uses binary search
to narrow the range of possible matches. With unordered tags it
scans the records. Indexing a record takes constant time.

## Select a collection face

A TrueType collection (TTC) or OpenType collection (OTC) stores
several fonts in one file. Each **face** is an entry pointing to
a directory. Faces can use the same table bytes or even point
to the same directory.

Pass the entire file to `Collection.open` once. There are two ways
to select a face. Both keep table offsets relative to the beginning
of the complete file.

- Use `collection.face(index)` to select by position in the face
  list. Index 0 gives the first face. This is the fastest way to
  visit each face in order.
- Use `collection.faceAtOffset(offset)` if you already have the byte
  position of a directory in this file. It searches the list for
  that position. If no face starts there, you get `InvalidFace`
  even if the position falls inside the file.

This version-two collection has two directories at bytes 32 and
60. Both records say 96. Both refer to the same five bytes at
position 96 in the file.

```zig
const std = @import("std");
const sfnt = @import("wingman").sfnt;

test "two faces share one table in the collection" {
    const bytes = sampleCollection();
    const collection = try sfnt.Collection.open(&bytes);
    const first = try collection.face(0);
    const second = try collection.face(1);
    const at_offset = try collection.faceAtOffset(60);
    try std.testing.expectEqual(32, first.offset);
    try std.testing.expectEqual(at_offset.offset, second.offset);

    const a = first.table(0).?;
    const b = second.table(0).?;
    try std.testing.expectEqual(96, a.offset);
    try std.testing.expectEqual(96, b.offset);
    try std.testing.expect(a.data.ptr == bytes[96..].ptr);
    try std.testing.expect(a.data.ptr == b.data.ptr);
    try std.testing.expectError(error.InvalidFace, collection.face(2));
    // Byte 96 starts a table. Neither directory starts there.
    try std.testing.expectError(error.InvalidFace, collection.faceAtOffset(96));

    // The second directory fits in this slice, but its shared table does not.
    try std.testing.expectError(error.InvalidFont, sfnt.Directory.open(bytes[60..]));
}

test "keep a table after reusing the collection buffer" {
    var bytes = sampleCollection();
    const collection = try sfnt.Collection.open(&bytes);
    const directory = try collection.face(1);
    const table = (try directory.find("DATA".*)) orelse return error.MissingTable;
    if (!table.checksumMatches()) return error.BadChecksum;

    const allocator = std.testing.allocator;
    const saved = try allocator.dupe(u8, table.data);
    defer allocator.free(saved);
    @memset(&bytes, 0);

    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5 }, saved);
}

test "a bad table in the second face leaves the first face available" {
    var bytes = sampleCollection();
    std.mem.writeInt(u32, bytes[80..84], 104, .big);
    const collection = try sfnt.Collection.open(&bytes);
    try std.testing.expectEqual(2, collection.face_count);
    try std.testing.expectEqual(null, collection.signature);
    try std.testing.expectError(error.InvalidFont, collection.face(1));
    const first = try collection.face(0);
    try std.testing.expect(first.table(0).?.checksumMatches());
}

fn sampleCollection() [104]u8 {
    var bytes: [104]u8 = @splat(0);
    @memcpy(bytes[0..4], "ttcf");
    std.mem.writeInt(u32, bytes[4..8], 0x00020000, .big);
    std.mem.writeInt(u32, bytes[8..12], 2, .big);
    std.mem.writeInt(u32, bytes[12..16], 32, .big);
    std.mem.writeInt(u32, bytes[16..20], 60, .big);
    for ([_]usize{ 32, 60 }, [_]u32{ 0x00010000, 0x4f54544f }) |directory_offset, signature| {
        std.mem.writeInt(u32, bytes[directory_offset..][0..4], signature, .big);
        std.mem.writeInt(u16, bytes[directory_offset + 4 ..][0..2], 1, .big);
        @memcpy(bytes[directory_offset + 12 ..][0..4], "DATA");
        std.mem.writeInt(u32, bytes[directory_offset + 16 ..][0..4], 0x06020304, .big);
        std.mem.writeInt(u32, bytes[directory_offset + 20 ..][0..4], 96, .big);
        std.mem.writeInt(u32, bytes[directory_offset + 24 ..][0..4], 5, .big);
    }
    @memcpy(bytes[96..101], &[_]u8{ 1, 2, 3, 4, 5 });
    return bytes;
}
```

### Where does the table start?

An offset tells you how far to count from a starting point. In both
examples, `table.offset` counts from the start of `directory.source`.
The file format tells you which bytes to use as that source.

| Example | First byte of `directory.source` in the file | `directory.offset` | `table.offset` | First table byte in the file |
| --- | ---: | ---: | ---: | ---: |
| [DFONT resource](dfont.md#where-does-the-table-start) | 20 | 0 | 28 | 20 + 28 = 48 |
| First collection face | 0 | 32 | 96 | 0 + 96 = 96 |
| Second collection face | 0 | 60 | 96 | 0 + 96 = 96 |

The collection is 104 bytes long. Starting a slice at byte 60 leaves
44 bytes. The directory fits, but its table at offset 96 is out of
reach. Pass the whole collection to `Collection.open`. Once you have
the table, `table.data` already selects the right bytes.

If you need the bytes beyond the lifetime of the file buffer, copy
`table.data` before reusing the buffer. The second test keeps just
five bytes. Copying the `Table` record alone would leave its data
slice pointing into the original collection.

### What does opening a collection check?

`Collection.open` checks the `ttcf` signature, `version`, a
positive `face_count` and the complete `face_offsets` array.
That array borrows four bytes per entry from `source`, the
complete collection. Each entry gives a directory position
in big-endian order. Repeated positions count separately.

Every directory header and record array must fit. The reader
checks the flavor and table ranges only when you select a face.
A bad table range in one face still lets you read the other face.

`Collection.Version` determines what follows the offset array.

- `.v1` has no digital signature descriptor. `signature` is `null`.
- `.v2` includes twelve bytes describing a possible digital
  signature. Three zero fields mean no signature. Otherwise,
  Wingman checks the `DSIG` tag, a positive length and the byte
  range. `signature` borrows those bytes. The reader does not
  authenticate the signature.

Run `zig build sfnt-example` from the checkout for a
[complete collection example](../examples/sfnt.zig).

## Verify checksums explicitly

A checksum is a number calculated from the bytes. Compare it
with the stored number to detect accidental changes. Opening a
directory leaves this work to you.

`sfnt.checksum(bytes)` adds four-byte words, reading the most
significant byte first. It keeps the low 32 bits of the sum.
A short final word gets zeros on the right for the calculation.
The input may be unaligned and stays unchanged.

```zig
const std = @import("std");
const sfnt = @import("wingman").sfnt;

test "check a short final word and the special head adjustment" {
    // The fifth byte contributes 0x05000000 to the sum.
    try std.testing.expectEqual(0x06020304, sfnt.checksum(&.{ 1, 2, 3, 4, 5 }));
    try std.testing.expectEqual(0, sfnt.checksum(&.{}));

    var bytes: [40]u8 = @splat(0);
    std.mem.writeInt(u32, bytes[0..4], 0x00010000, .big);
    std.mem.writeInt(u16, bytes[4..6], 1, .big);
    @memcpy(bytes[12..16], "head");
    std.mem.writeInt(u32, bytes[20..24], 28, .big);
    std.mem.writeInt(u32, bytes[24..28], 12, .big);
    std.mem.writeInt(u32, bytes[36..40], 7, .big);

    const directory = try sfnt.Directory.open(&bytes);
    const head = (try directory.find("head".*)) orelse return error.MissingTable;
    try std.testing.expectEqual(7, sfnt.checksum(head.data));
    try std.testing.expectEqual(0, head.computedChecksum());
    try std.testing.expect(head.checksumMatches());
}
```

For a table, prefer `table.computedChecksum()`. In the exact
`head` table, bytes 8 through 11 hold `checkSumAdjustment`, a
correction for the whole file. The table calculation treats
those bytes as zero. The short example isolates this rule.
A usable font header would contain more fields.

`table.checksumMatches()` compares the calculated value with
`table.checksum`. For a complete standalone font, include the
stored adjustment when comparing `sfnt.checksum(bytes)` with
`sfnt.checksum_target` (`0xb1b0afba`). This whole-file check
does not apply to collections. A match cannot establish who
created the font or whether it will render correctly.

## Borrowing, failures and work

Keep the original bytes alive and unchanged through the last
use of a directory, collection, table or signature. Copying a
view shares its bytes. A table can outlive the directory that
found it. Leave the fields of opened views unchanged. No
operation needs an allocator or cleanup.

| Error set | Possible failures |
| --- | --- |
| `Directory.OpenError` | `InvalidFont` for malformed ranges or `UnsupportedFormat` for an unknown flavor |
| `Directory.LookupError` | `AmbiguousTag` when a tag occurs more than once |
| `Collection.OpenError` | `InvalidFont` for malformed framing or `UnsupportedFormat` for an unknown collection signature or version |
| `Collection.FaceError` | Directory failures or `InvalidFace` for an unknown index or offset |

Opening a directory visits each record once, up to 65,535
records. Opening a collection visits every entry in its 32-bit
face count, including aliases. `face` looks up an index directly.
`faceAtOffset` may visit every face offset. Both then check the
selected directory's records. Only explicit checksum calls scan table
contents. Set your own input size and work limits.

## Raw inspection and format policy

Wingman accepts empty directories, zero-length tables at the end
of the file, unaligned offsets, overlapping tables, duplicate
tags and unsorted records. It checks byte ranges without requiring
the tables a renderer would need. A missing character map, invalid
glyph data, bad padding or inconsistent metrics can still prevent
a font from working. Use a suitable font reader for interpreting
tables, shaping text and rendering.

[Directory source](../src/sfnt/Directory.zig) ·
[Collection source](../src/sfnt/Collection.zig) ·
[Checksum source](../src/sfnt/checksums.zig)

See [OpenType file organization](https://learn.microsoft.com/en-us/typography/opentype/spec/otff),
[font-header checksum adjustment](https://learn.microsoft.com/en-us/typography/opentype/spec/head)
and [Apple font tables](https://developer.apple.com/fonts/TrueType-Reference-Manual/RM06/Chap6.html).
