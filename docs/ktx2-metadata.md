# Read KTX2 metadata

A texture can carry extra information, such as the name of the tool
that wrote it. Each record pairs a **key**, the name of a field, with
a **value**, the bytes stored under that name. The key is text.
Check what the key means before treating its value as text.

There are two ways to get a `ktx2.Metadata` view.

- For a [complete file](ktx2.md#inspect-a-container), use
  `container.metadata`. Opening the container already checked the
  metadata.
- For just the bytes of the metadata section, call
  `ktx2.Metadata.open(bytes, .{})`. An empty slice is a valid
  section with zero entries.

## Find a value by key

The example adds two application-defined fields to a one-pixel
texture. The `author` field contains text. The `mask` field contains
three bytes, including two zeros. The same lookup works on both views.

```zig
const std = @import("std");
const wingman = @import("wingman");
const ktx2 = wingman.ktx2;

fn findValue(metadata: ktx2.Metadata, key: []const u8) ?[]const u8 {
    var entries = metadata.iterator();
    while (entries.next()) |entry| {
        if (std.mem.eql(u8, entry.key, key)) return entry.value;
    }
    return null;
}

test "look up text and binary values in a texture" {
    const format: wingman.KhronosDataFormatDescriptor.BasicInput = .{
        .color_model = 1,
        .bytes_plane = .{ 1, 0, 0, 0, 0, 0, 0, 0 },
        .samples = &.{
            .{ .bit_offset = 0, .bit_length = 8, .channel_type = 0, .lower = 0, .upper = 255 },
        },
    };
    var descriptor: [44]u8 = undefined;
    const entries = [_]ktx2.Metadata.Entry{
        .{ .key = "author", .value = "Jo" },
        .{ .key = "mask", .value = &.{ 0, 255, 0 } },
    };
    const input: ktx2.TextureInput = .{
        .header = .{ .vk_format = 9, .width = 1, .height = 1 },
        .descriptor = try format.encodeInto(&descriptor),
        .levels = &.{.{ .data = &.{23}, .uncompressed_size = 1 }},
        .metadata = &entries,
    };
    var storage: [256]u8 = undefined;
    const file = try input.encodeInto(&storage, .{});
    const container = try ktx2.Container.open(file, .{});
    const metadata = container.metadata;
    try std.testing.expectEqual(2, metadata.entry_count);
    const author = findValue(metadata, "author") orelse return error.MissingAuthor;
    try std.testing.expectEqualStrings("Jo", author);
    try std.testing.expect(findValue(metadata, "date") == null);

    const section = try ktx2.Metadata.open(metadata.data, .{});
    const mask = findValue(section, "mask") orelse return error.MissingMask;
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0 }, mask);
}
```

`findValue` is a helper in the example. It returns `null` for a
missing key. A present key can have a value of length zero, so an
empty slice and a missing key have different meanings.

`entry_count` counts the pairs. Each call to `iterator()` creates
an independent `Metadata.Iterator` starting at the first record.
`next()` returns a `Metadata.Entry` or `null` at the end. Leave the
iterator's `remaining` slice to `next()`.

The view, iterator and each entry's `key` and `value` borrow the
original bytes. Advancing the iterator leaves earlier entries valid.
The helper can return a value after its local iterator goes away
because the file still holds the bytes. Keep the file or standalone
section alive and unchanged, or copy the bytes you need to keep.
Neither reading path allocates.

## Tell value bytes from padding

`metadata.data` contains the entire encoded section. Each record
begins with a four-byte little-endian length. It counts the key,
a zero byte that ends the key and the value. The length field itself
and any padding are outside that count.

Here is a record with the key `a` and the same three-byte mask as
above. The numbers are decimal byte values.

| Part | Bytes | What the iterator returns |
| --- | --- | --- |
| Length | `5 0 0 0` | Used to locate the end of the value |
| Key and terminator | `97 0` | `key` contains just `a` |
| Value | `0 255 0` | `value` contains all three bytes |
| Padding | `0 0 0` | Skipped so the next record starts on a four-byte boundary |

Change just the length from five to six. The first padding byte
becomes part of the value. Both records still occupy twelve bytes.

```zig
const std = @import("std");
const Metadata = @import("wingman").ktx2.Metadata;

test "the declared length separates a trailing zero from padding" {
    const bytes = [_]u8{ 5, 0, 0, 0, 'a', 0, 0, 255, 0, 0, 0, 0 };
    const first = try Metadata.open(&bytes, .{});
    var entries = first.iterator();
    const entry = entries.next() orelse return error.MissingEntry;
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0 }, entry.value);
    try std.testing.expect(entries.next() == null);

    var longer = bytes;
    longer[0] = 6;
    const second = try Metadata.open(&longer, .{});
    var other = second.iterator();
    const extended = other.next() orelse return error.MissingEntry;
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 0 }, extended.value);
}
```

## Supply keys in order

When [writing a texture](ktx2-writing.md), supply
`TextureInput.metadata` as a slice of `Metadata.Entry`. The writer
adds each length, key terminator and padding. Supply all bytes that
belong to the value, including a final zero if the field requires one.

- Use nonempty UTF-8 keys without zero bytes or a leading byte order
  mark (the UTF-8 prefix `EF BB BF`).
- Sort by increasing UTF-8 byte sequence. For example, `A` comes
  before `a`, and `a` comes before `aa`. Keys must be unique.
- Keep the entries and both slices of each entry unchanged during
  writing. The resulting file contains its own copy.

The reader and writer both reject duplicate or out-of-order keys.
Here each record has a one-letter key and an empty value.

```zig
const std = @import("std");
const Metadata = @import("wingman").ktx2.Metadata;

test "distinguish an empty value from a duplicate or unsorted key" {
    const a = [_]u8{ 2, 0, 0, 0, 'a', 0, 0, 0 };
    const b = [_]u8{ 2, 0, 0, 0, 'b', 0, 0, 0 };
    const sorted = try Metadata.open(&(a ++ b), .{});
    var entries = sorted.iterator();
    const first = entries.next() orelse return error.MissingEntry;
    try std.testing.expectEqual(0, first.value.len);
    try std.testing.expectError(error.InvalidKtx2, Metadata.open(&(b ++ a), .{}));
    try std.testing.expectError(error.InvalidKtx2, Metadata.open(&(a ++ a), .{}));
}
```

## Recognize an animation header

`has_animation_header` is true when the key is exactly `KTXanimData`
and its value has twelve bytes. Wingman uses this information when
checking [BasisLZ image flags](ktx2-basislz.md#read-animation-flags).
Your application still needs to interpret the timing fields.

```zig
const std = @import("std");
const Metadata = @import("wingman").ktx2.Metadata;

test "check the animation value length and metadata limits" {
    const timing = [_]u8{ 1, 0, 0, 0, 30, 0, 0, 0, 0, 0, 0, 0 };
    const record = [_]u8{ 24, 0, 0, 0 } ++ "KTXanimData\x00".* ++ timing;
    const metadata = try Metadata.open(&record, .{});
    try std.testing.expect(metadata.has_animation_header);

    var short = record;
    short[0] = 23;
    const other = try Metadata.open(&short, .{});
    try std.testing.expect(!other.has_animation_header);
    try std.testing.expectEqual(1, other.entry_count);

    try std.testing.expectError(error.LimitExceeded, Metadata.open(&record, .{
        .limits = .{ .maximum_metadata_bytes = 27 },
    }));
}
```

The eleven-byte value is still a valid byte sequence for the
metadata reader. The last zero now counts as padding. The entry
remains available even though it no longer qualifies as an
animation header.

## Diagnose a failure

`Metadata.open` returns two errors in `Metadata.OpenError`.

| Error | What to check |
| --- | --- |
| `InvalidKtx2` | Check record lengths, key terminators, UTF-8, key order and uniqueness. Every required padding byte must be present and zero. |
| `LimitExceeded` | Check `maximum_metadata_entries` and `maximum_metadata_bytes` in `ktx2.Options.limits`. The example's 24-byte body plus four-byte length needs 28 bytes. |

The standalone reader applies only those two limits. Use
[`Container.open`](ktx2-inspection.md#check-a-file-before-using-it)
to check the rest of the file.

[Back to KTX2](ktx2.md) · [Metadata source](../src/ktx2/Metadata.zig)
