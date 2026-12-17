# Select a JPEG from a multi-picture file

A Multi-Picture Format (MPF) file holds complete JPEG pictures and
an index that tells you where each one starts and ends. You may see
the extension `.mpo`. A stereo camera, for example, can store a view
from each of two lenses in one file.

Pass the whole file to `jpeg.MultiPicture.open`. You can inspect the
index without allocating pixel buffers, then decode just the picture
you want. For a small preview inside a single JPEG, use the
[thumbnail reader](jpeg-thumbnails.md).

## Read the second picture

`entry(index)` copies the details of an index record. `picture(index)`
returns a borrowed `jpeg.Source` ready for the [ordinary decoder](jpeg.md#decode-samples-or-pixels).
Both start at index zero and return `null` for an out-of-range position.

This test builds two small JPEGs with different gray values. It checks
that the index points to the second picture and decodes that picture
alone. With an existing file, start at `MultiPicture.open`. The helper
below the test creates the example's index by hand.

Run the test with the [Zig 0.17.0 package setup](../README.md#use-it-in-a-project).

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "read the second picture in index order" {
    const allocator = std.testing.allocator;
    const bytes = try twoPictures(allocator);
    defer allocator.free(bytes);

    try std.testing.expectError(error.TrailingData, jpeg.Source.open(bytes, .{}));
    const collection = try jpeg.MultiPicture.open(bytes, .{});
    try std.testing.expectEqual(2, collection.picture_count);
    const entry = collection.entry(1) orelse return error.MissingEntry;
    const second = collection.picture(1) orelse return error.MissingPicture;
    try std.testing.expectEqual(entry.size, second.bytes.len);
    try std.testing.expectEqual(collection.first.bytes.len, entry.offset);
    try std.testing.expect(collection.picture(2) == null);

    var image = try jpeg.decode.rgbaAlloc(u8, allocator, second, .{});
    defer image.deinit(allocator);
    try std.testing.expectEqual([4]u8{ 200, 200, 200, 255 }, image.pixels[0]);

    // Two entries need two checks each when stored in order.
    try std.testing.expectError(error.WorkBudgetExceeded, jpeg.MultiPicture.open(bytes, .{
        .maximum_index_work = 3,
    }));
}

fn grayPixel(allocator: std.mem.Allocator, gray: u8) ![]u8 {
    return jpeg.encode.alloc(allocator, .{
        .width = 1,
        .height = 1,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &.{gray} } }},
    }, .{ .coding = .{ .predictive = .{} } });
}

fn twoPictures(allocator: std.mem.Allocator) ![]u8 {
    const first = try grayPixel(allocator, 50);
    defer allocator.free(first);
    const second = try grayPixel(allocator, 200);
    defer allocator.free(second);

    // APP2 contains an MPF signature, a TIFF directory and two 16-byte entries.
    const header = [_]u8{
        0xff, 0xe2, 0, 88, 'M', 'P', 'F', 0,
        'M', 'M', 0, 42, 0, 0, 0, 8, // Big-endian TIFF
        0, 3, // Three tags
        0xb0, 0, 0, 7, 0, 0, 0, 4, '0', '1', '0', '0', // Version
        0xb0, 1, 0, 4, 0, 0, 0, 1, 0, 0, 0, 2, // Picture count
        0xb0, 2, 0, 7, 0, 0, 0, 32, 0, 0, 0, 50, // Entry table
        0, 0, 0, 0, // End of directories
    };
    var entries: [32]u8 = @splat(0);
    const first_size = first.len + header.len + entries.len;
    std.mem.writeInt(u32, entries[0..4], 0x20030000, .big);
    std.mem.writeInt(u32, entries[4..8], @intCast(first_size), .big);
    std.mem.writeInt(u32, entries[20..24], @intCast(second.len), .big);
    // TIFF starts 10 bytes into the file. The second JPEG follows the first.
    std.mem.writeInt(u32, entries[24..28], @intCast(first_size - 10), .big);
    return std.mem.concat(allocator, u8, &.{
        first[0..2], &header, &entries, first[2..], second,
    });
}
```

[`Source.open`](jpeg-inspection.md#choose-where-the-picture-ends) expects
one picture. `Source.openPrefix` can read just the first JPEG here, but
leaves the rest of the file unchecked. `MultiPicture.open` reads the MPF
index in the first picture's APP2 record and checks the structure of
every listed JPEG. The compressed pixels are checked when you decode.

The example puts the pictures next to each other. Real files can have
gaps between pictures, and index order can differ from file order.
Always use `picture(index)` to locate a picture. The indexed ranges
must be separate and the last one in file order must end at the end of
the buffer. A file can have just one indexed picture.

## Understand the index

Keep the collection and the original file unchanged while using any
selected source. No cleanup is needed for the index or its sources.
You can retain a copied `MultiPicture.Entry` after releasing the file.

| `MultiPicture` field | Meaning |
| --- | --- |
| `bytes` | The entire borrowed file, including any gaps. |
| `first` | The first JPEG, also available as `picture(0)`. |
| `picture_count` | Number of entries in the index. |
| `entry_records` | The original 16-byte records. Use `entry(index)` to read their fields. |
| `endian` | Byte order used by the TIFF index. |
| `offset_base` | Position of the TIFF byte-order field, measured from the beginning of the file. |
| `limits` | Settings retained for checking selected JPEGs. |

`Entry.offset` counts bytes from the beginning of the file to the JPEG
start marker. `size` includes both the start and end markers. The first
entry has `offset` and `relative_offset` equal to zero. For later entries,
`offset` equals `offset_base + relative_offset`.

### Follow picture relationships

A picture can name up to two related pictures in `dependent_image_1`
and `dependent_image_2`. **Dependency numbers start at one.** Zero
means absent. If the first entry names picture number 2, call
`collection.picture(1)`. A picture cannot name itself or name the same
picture twice. The second number requires a first.

`Entry.attributes` is a `MultiPicture.Attributes` value.

| Field | Meaning |
| --- | --- |
| `type_code` | The producer's 24-bit picture type, preserved as supplied. |
| `data_format`, `reserved` | Both must be zero for the supported JPEG layout. |
| `representative` | Marks a preferred picture to show. At most one entry can set this flag. |
| `dependent_parent` | This entry names at least one dependent picture. |
| `dependent_child` | At least one other entry names this picture. |

## Set limits and handle errors

`MultiPicture.Limits` applies when opening the collection. Later pixel
decoding has [separate limits](jpeg.md#supported-processes-and-limits).

| Field | What it limits |
| --- | --- |
| `jpeg` | [Source limits](jpeg-inspection.md#set-inspection-limits). The byte limit covers the whole file. Marker and metadata totals span all pictures. The dimension limit applies to each picture. |
| `index` | [TIFF directory and entry limits](exif.md#bound-each-traversal) for the MPF index. |
| `maximum_pictures` | Number of indexed JPEGs, default 1,024. Exceeding it gives `MetadataLimitExceeded`. |
| `maximum_index_work` | Entry, dependency and overlap checks, default 1,048,576. |

The reader counts two checks per picture. When an entry starts before
the furthest end seen so far, the reader also checks it against each
earlier entry after the first. This can cost more for files whose
pictures appear out of order.

`MultiPicture.OpenError` includes [JPEG inspection failures](jpeg-inspection.md#set-inspection-limits)
and [TIFF errors](exif.md#storage-and-errors) as well as these cases.

| Error | What to check |
| --- | --- |
| `MissingMultiPicture` | The first JPEG has no MPF index. Use the single-picture reader if appropriate. |
| `InvalidMultiPicture` | Check for duplicate indexes, missing fields, incorrect entry sizes, inconsistent relationships, overlapping pictures or trailing data. |
| `UnsupportedMultiPicture` | The reader accepts MPF version `0100` with JPEG entries and zero reserved bits. |
| `WorkBudgetExceeded` | The index checks exceed `maximum_index_work`. |
