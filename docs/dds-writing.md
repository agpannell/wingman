# Write existing texture data to DDS

Suppose you have a small image and a thumbnail. You want one
DDS file with the image at mip level zero and the thumbnail at
level one. `dds.TextureInput` describes both images and borrows
their bytes. The writer builds a header and copies the samples.
Supply every level yourself, including complete compressed blocks
if you choose a BC format.

The examples use the [same two levels](dds.md#open-a-complete-file)
throughout. Each `l8` texel holds one byte of brightness. The
large image has two rows of three bytes each. The thumbnail has
one row of one byte.

## Choose a source

Set `texture` to a [`dds.TextureInfo`](dds-formats.md) describing
the whole texture. Choose one form of `TextureInput.Source` for
the `source` field.

| Where are the samples? | What to supply |
| --- | --- |
| Already arranged exactly as they belong in the file | `.payload` with all bytes after the header |
| Separate images or rows with gaps | `.slices` with one `TextureInput.Slice` per plane |
| Still to be generated in the final buffer | [Use `TextureOutput`](dds-output.md) |

Both source forms follow [DDS file order](dds-inspection.md#walk-the-file-in-order).
Start with array element zero. Within each element, visit the
stored cube faces in `TextureInfo.Face` order, skipping missing
faces. An ordinary image has just one chain of levels. Write each
chain from largest to smallest. For a [volume](dds-inspection.md#read-a-volume),
include every depth plane of one level before the next level.

Keep the input, slice descriptors and required bytes alive and
unchanged through each call. You still own them afterward. Supply
multi-byte samples in little-endian order.

## Copy rows with gaps into your buffer

A **row pitch** is the distance in bytes from one row start to
the next. In the source below, the first row starts at byte zero
and the second starts at byte five. Only three bytes in each row
carry samples. The two bytes marked 99 belong to the gap.

`Slice.row_pitch` describes the input. `WriteOptions.row_alignment`
controls the file. Here `.dword` rounds each output row up to a
multiple of four bytes. Wingman skips the two input gap bytes
and inserts zeros wherever the file needs padding.

```zig
const std = @import("std");
const dds = @import("wingman").dds;

test "copy two levels from separate planes" {
    const base = [_]u8{ 20, 60, 110, 99, 99, 132, 173, 220 };
    const planes = [_]dds.TextureInput.Slice{
        .{ .data = &base, .row_pitch = 5 },
        .{ .data = &.{119} },
    };
    const input: dds.TextureInput = .{
        .texture = .{ .width = 3, .height = 2, .mip_count = 2, .format = .l8 },
        .source = .{ .slices = &planes },
    };
    const options: dds.WriteOptions = .{ .row_alignment = .dword };
    const size = try input.encodedSize(options);
    try std.testing.expectEqual(140, size);

    var storage: [144]u8 = @splat(255);
    const file = try input.encodeInto(&storage, options);
    try std.testing.expectEqual(size, file.len);
    try std.testing.expectEqualSlices(u8, &.{ 20, 60, 110, 0, 132, 173, 220, 0 }, file[128..136]);
    try std.testing.expectEqualSlices(u8, &.{ 119, 0, 0, 0 }, file[136..]);
    try std.testing.expectEqual(255, storage[file.len]);
}
```

Each descriptor's position determines its dimensions. For each
`Slice.data`, use `format.rowByteCount(width)` to find the active
bytes per row. The default pitch of zero means to use that size.
An explicit pitch must be at least as large. Count stored rows
with `format.axisUnitCount(height)`. For a [block format](dds-inspection.md#count-stored-rows),
one stored row can cover four rows of texels.

The minimum source length is
`(stored_rows - 1) * pitch + active_bytes`. In the example,
`(2 - 1) * 5 + 3` gives eight bytes. The last row needs no
trailing gap. Too few bytes, too small a pitch or the wrong
number of planes gives `InvalidDds`.

`input.encodedSize(options)` validates the description and source
ranges without allocating. Use the same options to write. The
128-byte header and three four-byte rows require 140 bytes.
`input.encodeInto(destination, options)` returns the part of your
buffer that holds the file. Save that slice alone. The remaining
four bytes in this example still belong to your buffer.

## Preserve a packed payload and allocate the file

Suppose the same images already occupy twelve bytes in file order.
This time the four padding bytes have distinct values. Pass all
twelve bytes in `.payload`, including the last row's padding.
Leave out the header. The writer copies the padding exactly.

```zig
const std = @import("std");
const dds = @import("wingman").dds;

test "preserve the padding supplied in a packed payload" {
    const payload = [_]u8{ 20, 60, 110, 1, 132, 173, 220, 2, 119, 3, 4, 5 };
    const input: dds.TextureInput = .{
        .texture = .{ .width = 3, .height = 2, .mip_count = 2, .format = .l8 },
        .source = .{ .payload = &payload },
    };
    try std.testing.expectError(error.InvalidDds, input.encodedSize(.{}));

    const allocator = std.testing.allocator;
    const file = try input.encodeAlloc(allocator, .{ .row_alignment = .dword });
    defer allocator.free(file);
    const container = try dds.Container.open(file, .{});
    try std.testing.expectEqualSlices(u8, &payload, file[container.layout.header_size..]);
}
```

The default `.tight` layout expects exactly seven sample bytes.
Twelve bytes would leave five unexplained, so sizing rejects that
combination. With `.dword`, the writer expects exactly twelve.

`input.encodeAlloc(allocator, options)` checks the input and makes one
allocation for the complete file. Free it with the same allocator
after you finish using any views into it. You can reuse or release
the original samples as soon as the write succeeds.

## Choose a header and row alignment

Start with `dds.WriteOptions{}`. Its `header` field takes a
`WriteOptions.HeaderPolicy`. The choice depends on the
[storage format](dds-formats.md#find-a-storage-format), shape and
color declarations.

- `.automatic` normally uses the 128-byte legacy header when it
  can describe the texture. For tight rows it favors DX10 for
  `rgba10a2` and both signed and unsigned BC4 and BC5. Partial
  cubes always require legacy.
- `.legacy` requires a compatible mask or FourCC. Use it for a
  cube with missing faces. Legacy alpha is `.unknown` except for
  premultiplied BC2 and BC3, which use DXT2 and DXT4.
- `.dx10` requires a concrete DXGI code and uses a 148-byte header.
  Arrays, one-dimensional textures and sRGB declarations need
  this extension. A cube needs all six faces.

`WriteOptions.RowAlignment.tight` places rows next to each other.
`.dword` requires uncompressed legacy storage, even if the width
happens to need no padding. With `.automatic`, this request takes
priority over the usual preference for DX10. If no header can
carry all your choices, the writer returns `UnsupportedFormat`.

```zig
const std = @import("std");
const dds = @import("wingman").dds;

test "check header choices before reserving space" {
    const input: dds.TextureInput = .{
        .texture = .{ .width = 1, .format = .rgba10a2 },
        .source = .{ .payload = &.{ 0, 0, 0, 0 } },
    };
    try std.testing.expectEqual(152, try input.encodedSize(.{}));
    try std.testing.expectEqual(132, try input.encodedSize(.{ .header = .legacy }));
    try std.testing.expectEqual(132, try input.encodedSize(.{ .row_alignment = .dword }));
    try std.testing.expectError(
        error.UnsupportedFormat,
        input.encodedSize(.{ .header = .dx10, .row_alignment = .dword }),
    );
}
```

Both sizes include the same four sample bytes. Some legacy
producers reversed the red and blue masks for 10:10:10:2 data.
Wingman follows the literal masks and preserves the supplied
bytes. Use `WriteOptions.limits` to [bound the whole file](dds-formats.md#set-a-budget-for-the-whole-texture).

## Keep input and output separate

The writer checks only the part of the destination that will
hold the file. That range must stay clear of the `TextureInput`
record, the slice descriptors and the following source bytes.

- For `.payload`, protect the entire payload.
- For `.slices`, protect each plane from its first byte through
  its last active byte, including gaps between rows. Padding
  after the final row and unused capacity may overlap the output.

Here the source occupies the last seven bytes of a larger buffer.
A tight file fits immediately before it. A padded file would
overwrite part of the source.

```zig
const std = @import("std");
const dds = @import("wingman").dds;

test "reserve the unused end of a buffer for source planes" {
    var storage: [142]u8 = @splat(0);
    @memcpy(storage[135..], &[_]u8{ 20, 60, 110, 132, 173, 220, 119 });
    const input: dds.TextureInput = .{
        .texture = .{ .width = 3, .height = 2, .mip_count = 2, .format = .l8 },
        .source = .{ .slices = &.{
            .{ .data = storage[135..141] },
            .{ .data = storage[141..] },
        } },
    };
    const before = storage;
    try std.testing.expectError(error.DestinationTooSmall, input.encodeInto(storage[0..134], .{}));
    try std.testing.expectError(
        error.OverlappingStorage,
        input.encodeInto(&storage, .{ .row_alignment = .dword }),
    );
    try std.testing.expectEqualSlices(u8, &before, &storage);

    const file = try input.encodeInto(&storage, .{});
    try std.testing.expectEqual(135, file.len);
    try std.testing.expectEqualSlices(u8, storage[135..], file[128..]);
}
```

`encodedSize` can return [`dds.Error`](dds.md#supported-declarations-and-failures).
Both writers can return those same errors.

- `TextureInput.EncodeIntoError` also includes `dds.OutputStorageError`.
  A short buffer gives `DestinationTooSmall`. A conflict with the
  input gives `OverlappingStorage`. Any failure leaves the buffer
  unchanged.
- `TextureInput.EncodeError` also includes `OutOfMemory` and
  `OverlappingStorage`. If an allocator supplies overlapping
  storage, the writer releases the allocation before returning
  the error.

## Check the header in another reader

For a raw texture the writer records the base row pitch. For compressed textures the writer
records the base plane's byte count, following DirectXTex's use of the base width and height even
for volumes. Wingman derives these byte counts from the geometry when reading.
[DirectXTex header writer][dx-writer]

A DX10 header preserves the alpha mode. Older D3DX readers require the alpha mode word to be zero.
[DX10 header reference][dx10-header]

[Back to DDS](dds.md) · [TextureInput source](../src/dds/TextureInput.zig) ·
[Checkout example](../examples/dds.zig)

[dx10-header]: https://learn.microsoft.com/en-us/windows/win32/direct3ddds/dds-header-dxt10
[dx-writer]: https://github.com/microsoft/DirectXTex/blob/a8e5dbf42909aeeb9fcf9c2ae399ae3c06737379/DirectXTex/DirectXTexDDS.cpp#L881-L895
