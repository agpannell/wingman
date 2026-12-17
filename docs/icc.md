# Inspect an ICC color profile

The same red, green and blue numbers can produce different colors on different
displays. An ICC profile describes how to relate those numbers to reference
colors. A color management system can use that description to convert pixels
for a particular display or printer.

Use `@import("wingman").icc` to read the profile's header and locate its
*tags*, the named pieces of data inside it. Wingman checks where the data
lives. Your application decides whether to use the profile and which color
management system to use for conversion.

| Starting point | First step |
| --- | --- |
| Uncompressed ICC v2 or v4 bytes | [Open the profile](#open-a-profile-and-find-a-tag) directly. |
| A JPEG picture | [Join the numbered fragments](#assemble-a-profile-from-jpeg). |
| A PNG picture | [Expand the compressed profile](#expand-a-profile-from-png). |

Use the [Zig 0.17.0 package setup](../README.md#use-it-in-a-project) to run
each test independently. The examples build small pieces of profile storage
to illustrate the reader. They omit data needed for real color conversion.

## Open a profile and find a tag

A profile starts with a 128-byte header, a four-byte tag count and a table
of records. Each record gives the tag's name, the offset of its data
from the start of the profile and the length, both in bytes. ICC uses four-byte
names called *signatures*.
Spaces count. For example, `"RGB "` ends with a space.

This example locates the red channel's tone curve, which describes how red
sample values relate to intensity. The tag signature `rTRC` identifies its
purpose. The first four bytes of the body, `curv`, identify the format of
the data. You can read those bytes without interpreting the curve.

```zig
const std = @import("std");
const Profile = @import("wingman").icc.Profile;

test "find the red tone curve and exclude alignment padding" {
    var bytes: [160]u8 = @splat(0);
    std.mem.writeInt(u32, bytes[0..4], bytes.len, .big);
    bytes[8] = 4;
    @memcpy(bytes[12..24], "mntrRGB XYZ ");
    @memcpy(bytes[36..40], "acsp");
    std.mem.writeInt(u32, bytes[128..132], 1, .big);

    @memcpy(bytes[132..136], "rTRC");
    std.mem.writeInt(u32, bytes[136..140], 144, .big);
    std.mem.writeInt(u32, bytes[140..144], 14, .big);
    @memcpy(bytes[144..148], "curv");
    std.mem.writeInt(u32, bytes[152..156], 1, .big);
    bytes[156..158].* = .{ 1, 0 };

    try std.testing.expectError(error.MetadataLimitExceeded, Profile.open(&bytes, .{ .tags = 0 }));
    const profile = try Profile.open(&bytes, .{ .tags = 1 });
    try std.testing.expectEqualStrings("RGB ", &profile.color_space);
    const red = (try profile.find("rTRC".*)) orelse return error.MissingCurve;
    try std.testing.expectEqualStrings("curv", red.data[0..4]);
    try std.testing.expectEqualSlices(u8, bytes[144..158], red.data);
    try std.testing.expectEqual(red.signature, profile.tag(0).?.signature);
    try std.testing.expectEqual(null, profile.tag(1));
    try std.testing.expectEqual(null, try profile.find("gTRC".*));
}
```

`Profile.open(source, limits)` takes the exact profile slice. Here the one
record ends at byte 144. The body occupies 14 bytes and two zero bytes bring
the profile length to 160. Include both padding bytes in `source`. Leave out
any extra buffer capacity and any enclosing file or chunk headers.

`Profile.Limits.tags` is a required `usize` with no default. Choose how many
table records you're willing to inspect. Zero accepts an empty table only.
Bound the profile's byte size separately, before allocating or expanding it.

## Read the header

| `Profile` field | What you get |
| --- | --- |
| `source` | Borrowed bytes of the complete profile. |
| `version` | Four raw version bytes. `version[0]` gives the major version, 2 or 4. |
| `device_class` | Profile class signature, such as `"mntr"` for a display. |
| `color_space` | Input color space signature, such as `"RGB "`, `"GRAY"` or `"CMYK"`. |
| `connection_space` | The profile's reference space, often `"XYZ "` or `"Lab "`. |
| `rendering_intent` | Preferred treatment of colors during conversion, numbered 0 through 3. |
| `tag_count` | Number of checked records, including any duplicates. |

Keep the returned fields unchanged. All fields except `source` are copied
values. You can keep the signatures or numbers after releasing the source.

## Choose between enumeration and lookup

| Call | Result |
| --- | --- |
| `profile.tag(index)` | A `Profile.Tag` by zero-based position, or `null` past the table. |
| `try profile.find(signature)` | One tag, `null` if absent or `InvalidIcc` for duplicates. |

Use `for (0..profile.tag_count)` with `tag` to list records in their original
order, including duplicates. Each indexed read takes constant time. Use
`find` for one known signature. In Zig, `"rTRC".*` copies the four characters
into a `[4]u8` array. Lookup scans the table to detect a second match.
Duplicate names elsewhere do not affect the lookup.

`Profile.Tag.signature` copies the record's name. `Profile.Tag.data` borrows
the body, including its four type bytes and four reserved bytes, excluding
alignment padding. A body can outlive the `Tag` and `Profile` values. Keep the
complete source alive and unchanged until the last use of any view or slice.
Copying a view still shares the original bytes. Inspection allocates nothing
and needs no cleanup.

Different tags can share a body. Run `zig build icc-example` from a checkout
to see [three channel curves](../examples/icc.zig) in blue, red, green order.
All three records point to the same 14 bytes at offset 168. If two records
also had the same signature, looking up that name would still fail.

## Assemble a profile from JPEG

A [JPEG picture](jpeg-metadata.md#assemble-a-color-profile) can split one profile across
numbered APP2 records. `try source.icc(maximum_profile_bytes)` returns `null`
when absent. Otherwise it checks the numbering and total byte limit. This
test writes a profile large enough to require two fragments, then joins
them in sequence order.

```zig
const std = @import("std");
const wingman = @import("wingman");
const jpeg = wingman.jpeg;

test "join a JPEG profile before inspecting its header" {
    const allocator = std.testing.allocator;
    const bytes = try allocator.alloc(u8, 65536);
    defer allocator.free(bytes);
    @memset(bytes, 0);
    std.mem.writeInt(u32, bytes[0..4], 65536, .big);
    bytes[8] = 4;
    @memcpy(bytes[12..24], "mntrGRAYXYZ ");
    @memcpy(bytes[36..40], "acsp");

    const picture = try jpeg.encode.alloc(allocator, .{
        .width = 1,
        .height = 1,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &.{128} } }},
    }, .{ .metadata = .{ .icc_profile = bytes } });
    defer allocator.free(picture);

    const source = try jpeg.Source.open(picture, .{});
    const chunks = (try source.icc(65536)) orelse return error.MissingProfile;
    try std.testing.expectEqual(2, chunks.chunk_count);
    const assembled = try chunks.assembleAlloc(allocator);
    defer allocator.free(assembled);
    const profile = try wingman.icc.Profile.open(assembled, .{ .tags = 64 });
    try std.testing.expectEqualStrings("GRAY", &profile.color_space);
    try std.testing.expectEqualSlices(u8, bytes, profile.source);
}
```

Keep the JPEG bytes unchanged through assembly. For caller-owned storage,
reserve `chunks.byte_count` bytes separate from the picture and pass the
slice returned by `try chunks.assembleInto(destination)` to `Profile.open`.
Either way, the profile borrows the assembled bytes. The zero-filled space
after the empty table in this example demonstrates that opening can succeed
even when the profile has no useful color data.

## Expand a profile from PNG

A [PNG picture](png-metadata.md#embedded-profiles-and-camera-settings) stores a profile name and compressed
bytes in an iCCP chunk. Read `details.icc_profile` to get the optional record.
Its `name` identifies the profile and its `data` holds a zlib stream. Use
`expandInto` to get the uncompressed bytes.

```zig
const std = @import("std");
const wingman = @import("wingman");
const png = wingman.png;

test "open only the bytes expanded from PNG" {
    const allocator = std.testing.allocator;
    var bytes: [132]u8 = @splat(0);
    std.mem.writeInt(u32, bytes[0..4], bytes.len, .big);
    bytes[8] = 4;
    @memcpy(bytes[12..24], "mntrRGB XYZ ");
    @memcpy(bytes[36..40], "acsp");

    const image = try png.ImageInput.rgba8(&.{ 255, 0, 0, 255 }, 1, 1);
    const picture = try png.encode.alloc(allocator, image, .{
        .metadata = .{ .icc_profile = .{ .name = "Display", .bytes = &bytes } },
    });
    defer allocator.free(picture);

    const source = try png.Source.open(picture, .{});
    const details = try source.metadata().read(.{});
    const compressed = details.icc_profile orelse return error.MissingProfile;
    const workspace = try wingman.deflate.decode.Workspace.create(allocator);
    defer workspace.destroy(allocator);
    var destination: [1024]u8 = undefined;
    const expanded = try compressed.expandInto(&destination, workspace);
    const profile = try wingman.icc.Profile.open(expanded, .{ .tags = 64 });
    try std.testing.expectEqual(132, profile.source.len);
    try std.testing.expectEqualStrings("RGB ", &profile.color_space);
}
```

Keep the PNG alive through expansion. Use separate storage for the input,
[DEFLATE workspace](deflate.md) and destination. The destination capacity
limits the expanded size. An error can leave partial output, so only use the
slice returned on success. Here the profile borrows 132 bytes of the 1024-byte
destination. You can release the workspace after expansion.

## Understand errors and validation limits

`Profile.Error` covers opening failures. `Profile.LookupError` contains only
`InvalidIcc` and applies to `find`. A failed open leaves the source unchanged.

| Error | What to check |
| --- | --- |
| `InvalidIcc` | Check the storage rules below. For `find`, list tags to locate duplicates. |
| `UnsupportedIcc` | Use a reader that supports the declared major version. |
| `MetadataLimitExceeded` | The tag count exceeds `limits.tags`. Reconsider your scan limit. |

Opening first checks for at least 132 bytes, an exact size match and the
`acsp` signature at byte 36. It then checks the major version, v4 length
alignment and rendering intent. The tag limit comes before table size
arithmetic. An excessive count can therefore stop the read before Wingman
detects a truncated table.

Each 12-byte record must point at or beyond the end of the table, at an
offset divisible by four. At least eight body bytes must fit, and the entire
declared body must lie within the profile.

- **Version 4** requires a profile length divisible by four and zero bytes
  for any padding up to the next four-byte boundary after each body.
- **Version 2** allows an unpadded final body and leaves padding unchecked.

The [reader](../src/icc/Profile.zig) checks each range independently in one
pass. It accepts gaps, unused suffixes, partial overlaps and bodies with the
same start and different lengths. It leaves dates, reserved fields, minor
version bytes, profile IDs, class and color signatures, required tags and
body contents unchecked. Check compatibility with the image's channels and
validate the profile for your intended transform before converting pixels.

For the full format rules see [ICC v2](https://www.color.org/specification/ICC.1-2001-04.pdf),
[ICC v4](https://www.color.org/specification/ICC.1-2022-05.pdf) and the
[ICC guidance on added bytes](https://www.color.org/security/malformed/added-bytes/).
