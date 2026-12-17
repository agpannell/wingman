# Select a font from a Macintosh DFONT file

A `.dfont` file can hold several fonts. It stores each item as
a **resource** and uses a **resource map** to locate the items.
Wingman counts each reference to a resource of type `sfnt` as
one **face**. A face might be the regular or bold style of a
typeface. Its position in the list tells you how to select it.

There are two layers to read. `wingman.dfont.Container` finds the
bytes of a face. [`wingman.sfnt.Directory`](sfnt.md) then finds
the tables inside that font. A table is a named piece of data,
such as the mapping from characters to glyphs (the shapes drawn
for text).

## Read the first face

Use [Zig 0.17.0 and the Wingman package](../README.md#use-it-in-a-project).
If you already have a file in memory, pass the complete bytes
and a zero-based face index to `fontDirectory` below. The helper
returns a directory you can search by a four-byte table name,
called a **tag**.

The test builds a small resource file so you can run it without
installing a font. Its single `DATA` table holds four bytes. This
is enough to demonstrate selection and lookup. A renderer would
need additional tables to draw text.

```zig
const std = @import("std");
const wingman = @import("wingman");
const Container = wingman.dfont.Container;
const Directory = wingman.sfnt.Directory;

const SelectionError = Container.FaceError || Directory.OpenError;

fn fontDirectory(bytes: []const u8, index: u32) SelectionError!Directory {
    const container = try Container.open(bytes);
    const font = try container.faceBytes(index);
    return Directory.open(font);
}

fn countReadable(bytes: []const u8) !u32 {
    const container = try Container.open(bytes);
    var count: u32 = 0;
    for (0..container.faceCount()) |index| {
        const font = container.faceBytes(@intCast(index)) catch |err| switch (err) {
            error.UnsupportedFormat => continue,
            else => return err,
        };
        _ = try Directory.open(font);
        count += 1;
    }
    return count;
}

test "find the DATA table inside the first face" {
    const bytes = sampleContainer();
    try std.testing.expectEqual(1, try countReadable(&bytes));
    const directory = try fontDirectory(&bytes, 0);
    const table = (try directory.find("DATA".*)) orelse return error.MissingTable;

    try std.testing.expect(directory.source.ptr == bytes[20..].ptr);
    try std.testing.expectEqual(28, table.offset);
    try std.testing.expect(table.data.ptr == bytes[48..].ptr);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, table.data);
}

test "the wrong starting point can still give an in-bounds table" {
    const bytes = sampleContainer();
    const font = try fontDirectory(&bytes, 0);
    const correct = (try font.find("DATA".*)) orelse return error.MissingTable;
    try std.testing.expect(correct.checksumMatches());

    // The same number counts from two different starting points.
    const offset = correct.offset;
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, bytes[offset..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, font.source[offset..][0..4]);
    try std.testing.expect(correct.data.ptr == font.source[offset..].ptr);
}

test "a compressed resource still occupies a face index" {
    var bytes = sampleContainer();
    bytes[94] = 1; // Set the compression flag in the reference record.
    const container = try Container.open(&bytes);
    try std.testing.expectEqual(1, container.faceCount());
    try std.testing.expectEqual(0, try countReadable(&bytes));
    try std.testing.expectError(error.UnsupportedFormat, container.faceBytes(0));
    try std.testing.expectError(error.InvalidFace, container.faceBytes(1));
}

test "a table can point outside a well-framed resource" {
    var bytes = sampleContainer();
    std.mem.writeInt(u32, bytes[40..44], 32, .big); // Move DATA past the last usable byte.
    try std.testing.expect(Container.hasHeader(&bytes));
    const container = try Container.open(&bytes);
    const font = try container.faceBytes(0);
    try std.testing.expectError(error.InvalidFont, Directory.open(font));
}

fn sampleContainer() [102]u8 {
    var bytes: [102]u8 = @splat(0);
    // Header with the positions and lengths of the data region and resource map.
    std.mem.writeInt(u32, bytes[0..4], 16, .big);
    std.mem.writeInt(u32, bytes[4..8], 52, .big);
    std.mem.writeInt(u32, bytes[8..12], 36, .big);
    std.mem.writeInt(u32, bytes[12..16], 50, .big);

    // A four-byte length followed by a TrueType directory with one table.
    std.mem.writeInt(u32, bytes[16..20], 32, .big);
    std.mem.writeInt(u32, bytes[20..24], 0x00010000, .big);
    std.mem.writeInt(u16, bytes[24..26], 1, .big);
    @memcpy(bytes[32..36], "DATA");
    std.mem.writeInt(u32, bytes[36..40], 0x01020304, .big);
    std.mem.writeInt(u32, bytes[40..44], 28, .big);
    std.mem.writeInt(u32, bytes[44..48], 4, .big);
    @memcpy(bytes[48..52], &[_]u8{ 1, 2, 3, 4 });

    // The map lists one resource type and one unnamed font reference.
    std.mem.writeInt(u16, bytes[76..78], 28, .big);
    std.mem.writeInt(u16, bytes[78..80], 50, .big);
    @memcpy(bytes[82..86], "sfnt");
    std.mem.writeInt(u16, bytes[88..90], 10, .big);
    std.mem.writeInt(u16, bytes[92..94], 0xffff, .big);
    return bytes;
}
```

### Where does the table start?

Each number below counts from zero. Notice that two different
positions describe the same first byte of `DATA`.

| Part | Start in the DFONT file | Start in the selected font |
| --- | --- | --- |
| Resource length | 16 | Outside the font |
| Font directory | 20 | 0 |
| First table record | 32 | 12 |
| Table bytes | 48 | 28 |
| Resource map | 52 | Outside the font |

`faceBytes(0)` skips the length word. Its first byte is the
start of the font, so the table at offset 28 starts at file
byte `20 + 28 = 48`. Pass the selected slice to `Directory.open`.

The second test shows why the starting point matters. Counting
28 bytes from the start of the whole file lands on four zeros.
Those bytes are in bounds, but the table contains `1, 2, 3, 4`.
Use `table.data` to read the bytes directly. If you need to work
with `table.offset`, count from the beginning of `directory.source`.

A [TTC or OTC collection](sfnt.md#select-a-collection-face)
uses a different convention. Table offsets there count from
the beginning of the complete collection.

## Choose which faces to inspect

`Container.open(bytes)` checks the file once. Use
`container.faceCount()` to get the number of `sfnt` references.
It is at least one on success. Indices follow the reference
list, independently of the numeric resource IDs.

The `countReadable` helper above skips compressed faces and
counts the directories it can open. It propagates other failures.
For a report on each face, handle `Directory.open` errors inside
the loop and continue with the next index.

## Understand what each check covers

- `Container.hasHeader(bytes)` checks the fixed header, the
  separate ranges for data and map, and the header copy in the
  map. That copy can contain zeros or match the original.
  A true result leaves the resource lists unchecked. The first
  word is a data offset that can happen to match a font signature,
  so use the file context to choose a reader.
- `Container.open` also checks the type and reference lists. For
  each `sfnt` reference it checks any resource name, the payload
  range and, for uncompressed fonts, space for the directory
  header and records. A truncated directory can prevent opening
  the entire file.
- `container.faceBytes(index)` selects one uncompressed font.
  `Directory.open` checks its signature and table ranges. A bad
  table range in one font leaves other faces available.

| Error | When it can occur |
| --- | --- |
| `InvalidFont` | A required field or byte range is malformed or incomplete. |
| `UnsupportedFormat` | Opening found no `sfnt` references, selection found a compressed resource, or SFNT could not recognize the selected font. |
| `InvalidFace` | The index is at least `faceCount()`. |

`Container.OpenError` covers the first two errors.
`Container.FaceError` adds `InvalidFace`. A compressed face
retains its position even if every face in the file is compressed.

## Keep the bytes alive

Opening and selection allocate nothing and leave the input
unchanged. Keep the original file alive and unchanged while
using the container, a selected font, its directory or any table
bytes. The local container in `fontDirectory` can go out of scope
because the directory borrows the caller's file. Copying a view
keeps the same dependency on the file.

Leave the three `Container` fields unchanged. `source` is the
complete file. `resource_data` includes each resource's four-byte
length prefix. `font_references` holds twelve bytes per listed
face. Use the methods above to select a face.

Opening visits the resource types and font references once.
Selection uses the index directly. Set your own input size
limits. Wingman expects the resource file bytes. It leaves
compressed resources, other font types such as NFNT and POST,
AppleDouble and MacBinary wrappers, and locating filesystem
resource forks to the application.

Run `zig build dfont-example` from the checkout to inspect the
[example file](../examples/dfont.zig). See also the
[container implementation](../src/dfont/Container.zig) and
[Apple Resource Manager documentation](https://developer.apple.com/library/archive/documentation/mac/MoreToolbox/MoreToolbox-99.html).
