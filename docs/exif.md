# Exif attributes and thumbnails

Exif records details about a picture, such as how to display it and how long the
camera exposed the sensor. It can also carry a small preview. Use
`@import("wingman").exif` to read these attributes or [inspect the thumbnail](exif-thumbnails.md)
without decoding the main image.

## Find the metadata

Exif arranges its data using the classic TIFF format. The first two bytes of the
TIFF header are `II` for little-endian numbers or `MM` for big-endian numbers.
All offsets in this guide count bytes from the start of that header.

| What you have | Where to start |
| --- | --- |
| An opened [JPEG](jpeg-metadata.md#read-camera-settings) source | `try source.exif(.{})` returns an optional `exif.Metadata`. A second Exif segment is an error. |
| An opened [PNG](png-metadata.md#embedded-profiles-and-camera-settings) source | Read `const details = try source.metadata().read(.{});`. If `details.exif_payload` is present, pass those bytes to `Metadata.open`. |
| A JPEG APP1 payload | Check for the six-byte `"Exif\x00\x00"` signature and pass the bytes after it. Exclude the JPEG marker and length. |
| A complete classic TIFF payload | Call `try exif.Metadata.open(bytes, .{})`. No alignment or padding is required. |

Use the [named Wingman dependency](../README.md#use-it-in-a-project) with Zig 0.17.0
to run these tests. From a checkout, `zig build exif-example` reads orientation,
checks a thumbnail's storage and prints two RGB pixels.
[Runnable example](../examples/exif.zig).

## Read the stored orientation

An *image file directory* (IFD) is a table of attributes. Each attribute has a
number called a *tag*. The first directory, IFD0, describes the main picture.
Its orientation tag is `0x0112`. The following TIFF payload contains just that tag.

```zig
const std = @import("std");
const exif = @import("wingman").exif;

test "read orientation from the primary directory" {
    const bytes = [_]u8{
        'I', 'I', 42, 0, 8, 0, 0, 0, // Little-endian TIFF header, IFD0 at byte 8
        1, 0, // One entry
        0x12, 0x01, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0, // Orientation, one SHORT with value 6
        0, 0, 0, 0, // No next directory
    };
    const metadata = try exif.Metadata.open(&bytes, .{});
    const orientation = (try metadata.orientation()) orelse return error.MissingOrientation;
    try std.testing.expectEqual(exif.Metadata.Orientation.right_top, orientation);
    try std.testing.expectEqual(null, try metadata.thumbnail());

    const primary = try metadata.primary();
    const entry = (try primary.find(0x0112)) orelse return error.MissingOrientation;
    try std.testing.expectEqual(6, try entry.unsignedScalar());
    try std.testing.expectEqualSlices(u8, &.{ 6, 0 }, try entry.data());
}
```

`metadata.orientation()` returns `null` when the tag is absent. The test chooses
to treat that as an error. A viewer could choose `.top_left` as its own fallback.
Duplicate tags, incompatible values and numbers outside 1 through 8 give
`InvalidExif`.

The two parts of each `Metadata.Orientation` name tell you where the first stored
row and first stored column belong on the display. For example, `.right_top`
places row zero on the right edge and column zero at the top. A viewer can
achieve that by rotating the stored picture 90 degrees clockwise.

| Stored value | Enum tag | Row zero | Column zero |
| --- | --- | --- | --- |
| 1 | `.top_left` | Top | Left |
| 2 | `.top_right` | Top | Right |
| 3 | `.bottom_right` | Bottom | Right |
| 4 | `.bottom_left` | Bottom | Left |
| 5 | `.left_top` | Left | Top |
| 6 | `.right_top` | Right | Top |
| 7 | `.right_bottom` | Right | Bottom |
| 8 | `.left_bottom` | Left | Bottom |

Wingman reports this instruction without moving pixels. For orientations 5 through
8, the displayed width and height swap. Choose an [image region](image-region.md)
on the stored grid before applying any display transform.
[TIFF 6.0 orientation definitions](https://www.itu.int/itudoc/itu-t/com16/tiff-fx/docs/tiff6.pdf).

## Follow a camera setting into a child directory

The main directories form a chain. IFD0 can point to IFD1, which describes the
thumbnail. A tag can also point sideways to a *child directory*. Camera settings
usually live in the Exif child selected by tag `0x8769`. In this example that
directory has one entry, exposure time (`0x829a`), measured in seconds.

```zig
const std = @import("std");
const exif = @import("wingman").exif;

test "read a camera exposure of one eighth of a second" {
    const bytes = [_]u8{
        'I', 'I', 42, 0, 8, 0, 0, 0, // Little-endian TIFF header, IFD0 at byte 8
        1, 0, // One entry in IFD0
        0x69, 0x87, 4, 0, 1, 0, 0, 0, 26, 0, 0, 0, // Exif child at byte 26
        0, 0, 0, 0, // No IFD1
        1, 0, // One entry in the child
        0x9a, 0x82, 5, 0, 1, 0, 0, 0, 44, 0, 0, 0, // Exposure time, one RATIONAL at byte 44
        0, 0, 0, 0, // No next directory
        1, 0, 0, 0, // Numerator
        8, 0, 0, 0, // Denominator
    };
    const metadata = try exif.Metadata.open(&bytes, .{ .records = 2 });
    const primary = try metadata.primary();
    const camera = (try primary.child(0x8769)) orelse return error.MissingDirectory;
    const entry = (try camera.find(0x829a)) orelse return error.MissingExposure;
    const time = try entry.unsignedRational(0);
    try std.testing.expectEqual(1, time.numerator);
    try std.testing.expectEqual(8, time.denominator);
    try std.testing.expectEqual(0.125, time.toFloat());

    const offset = (try primary.unsignedScalar(0x8769)).?;
    const same = try metadata.directoryAt(offset);
    try std.testing.expectEqual(camera.offset, same.offset);
    try std.testing.expectEqual(2, metadata.record_count);
}
```

The main chain used two records, one directory header and one entry. The child
gets its own allowance. Reading it leaves `record_count` unchanged.

### Select a directory or entry

`Metadata.open(source, limits)` checks the TIFF header, the bounds of the main
chain and whether that chain loops. It leaves child pointers and field values
for you to select. Keep the returned fields unchanged.

| `Metadata` field | Meaning |
| --- | --- |
| `source` | The entire borrowed TIFF payload. |
| `endian` | Byte order of numeric fields and offsets. |
| `first_directory_offset` | Position of IFD0. `primary()` opens this directory. |
| `limits` | A copy of the traversal limits supplied to `open`. |
| `record_count` | Number of main-chain directory headers plus their entries. |

`metadata.directoryAt(offset)` opens one directory at a known TIFF-relative byte
offset. A `Metadata.Directory` carries the copied `metadata`, its own `offset`,
the number of entries (`entry_count`) and the borrowed array of twelve-byte
`entry_records`. Its `next_offset` points to the next directory in the chain.
Zero ends the chain. Use `metadata.thumbnail()` for [IFD1](exif-thumbnails.md).

| Directory call | What it selects |
| --- | --- |
| `entry(index)` | A record by zero-based position, or `null` past the last entry. |
| `find(tag)` | A unique matching record in any order. Returns `null` if absent and `InvalidExif` for a duplicate match. |
| `unsignedScalar(tag)` | An optional single unsigned value. This combines lookup and reading. |
| `child(tag)` | An optional directory reached through one unsigned offset. A direct link back to this directory is invalid. |
| `strips()` | Checked byte ranges for [strips of image data](exif-thumbnails.md#read-strips-and-pixels). |

### Read a field value

A `Metadata.Directory.Entry` carries `metadata`, its `tag`, a TIFF `field_type`
and a `value_count` measured in elements. The four bytes of `value_field` hold
the complete value when it fits. Otherwise they hold an offset. In the examples,
orientation fits in the record while exposure time needs separate storage.

| Entry call | Result |
| --- | --- |
| `data()` | Borrowed encoded bytes for classic types 1 through 12. Resolves offsets and checks bounds. |
| `isUnsigned()` | Whether the type is BYTE (1), SHORT (3) or LONG (4). Checks only the type. |
| `unsigned(index)` | One element of those types as `u32`, using the TIFF byte order. An invalid index gives `InvalidExif`. |
| `unsignedScalar()` | The only unsigned element. A count other than one or an incompatible type gives `InvalidExif`. |
| `unsignedRational(index)` | One RATIONAL (5) as an `Entry.UnsignedRational`. A bad index, wrong type or zero denominator gives `InvalidExif`. |

`UnsignedRational.numerator` and `denominator` preserve the exact stored `u32`
components. Use `toFloat()` for an `f64` approximation. For text, signed numbers
or other representations, interpret the bytes from `data()` according to the
tag and field type. For example, three SHORT elements occupy six bytes.

An unfamiliar tag can still have a readable type. Even an unknown type leaves the
record visible. The difference matters when listing attributes from unfamiliar
cameras.

```zig
const std = @import("std");
const exif = @import("wingman").exif;

test "inspect a record with an unknown field type" {
    const bytes = [_]u8{
        'I', 'I', 42, 0, 8, 0, 0, 0, // Little-endian TIFF header, IFD0 at byte 8
        1, 0, // One entry
        0x12, 0x01, 129, 0, 1, 0, 0, 0, 6, 0, 0, 0, // Orientation with an unfamiliar type code
        0, 0, 0, 0, // No next directory
    };
    const metadata = try exif.Metadata.open(&bytes, .{});
    const entry = (try metadata.primary()).entry(0).?;
    try std.testing.expectEqual(129, entry.field_type);
    try std.testing.expect(!entry.isUnsigned());
    try std.testing.expectError(error.UnsupportedExif, entry.data());
    try std.testing.expectError(error.InvalidExif, metadata.orientation());
}
```

## Bound each traversal

`Metadata.Limits` controls how much structure Wingman inspects. Pass `.{}` for
the defaults. For example, a primary directory with one entry and a thumbnail
directory with nine entries use two directories, ten entries and twelve records.

| Field | Default | What counts |
| --- | --- | --- |
| `directories` | 16 | Main-chain directories, including IFD0. |
| `entries` | 4096 | Entries across the main chain. Also limits one separate directory or the number of strip pairs in one selection. |
| `records` | `std.math.maxInt(usize)` | One per directory header plus one per entry across the main chain. |

Each `directoryAt` or `child` call checks its own header and entries against the
same `records` and `entries` ceilings. It follows no further pointers. If you
recursively explore children, bound the total visits and track previously visited
offsets yourself. The main-chain cycle check uses
[Brent's algorithm](https://maths-people.anu.edu.au/~brent/pd/rpb051i.pdf)
without allocating a list of visited offsets.

Limits are checked before reading a directory's entry body. A limit error can
therefore occur before the reader discovers truncated bytes.

```zig
const std = @import("std");
const exif = @import("wingman").exif;

test "one header and one entry require two records" {
    const truncated = [_]u8{ 'I', 'I', 42, 0, 8, 0, 0, 0, 1, 0 };
    try std.testing.expectError(
        error.MetadataLimitExceeded,
        exif.Metadata.open(&truncated, .{ .records = 1 }),
    );
    try std.testing.expectError(error.InvalidExif, exif.Metadata.open(&truncated, .{}));
}
```

## Storage and errors

Keep the complete TIFF bytes alive and unchanged until you finish using all
metadata, directories, entries, strips, thumbnails and rasters derived from them.
A child view can outlive its parent descriptor. Copies still borrow the same
bytes. Integers, orientation values, fractions and returned RGB pixels are
independent copies. No operation allocates, modifies the source or needs cleanup.

| Error set | Meaning |
| --- | --- |
| `Metadata.Directory.LookupError` | `InvalidExif` for a duplicate selected tag. |
| `Metadata.Directory.OpenError` | `InvalidExif` for malformed directory storage or `MetadataLimitExceeded` for a structural limit. |
| `Metadata.Directory.Entry.Error` | `InvalidExif` for malformed selected values or `UnsupportedExif` for an unsupported representation. |
| `Metadata.Error` | Combines these three errors. An unsupported TIFF version, including BigTIFF, gives `UnsupportedExif`. |
| `ThumbnailRaster.Error` | Adds `InvalidImageExtent` and `SizeOverflow`. See [thumbnail checks](exif-thumbnails.md#check-the-layout). |

Opening a directory verifies its storage. It cannot establish that the recorded
attributes are true. Wingman leaves editing, orientation changes and color profile
conversion to the application.
