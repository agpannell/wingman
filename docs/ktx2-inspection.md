# Inspect a KTX2 texture

Start with a complete file and call `ktx2.Container.open(bytes, .{})`.
The [two-level example](ktx2.md#inspect-a-container) shows how to
obtain the bytes and select a resolution.

Opening a file allocates nothing. The result is a view into the
input. You can return a level from a function after its local
`Container` goes out of scope, provided the original file stays
alive and unchanged. Copying a view shares the same bytes. Leave
the fields of the opened container unchanged.

| `Container` field | What it contains |
| --- | --- |
| `data` | The complete file, including padding. |
| `header` | A copy of the dimensions and format declarations. You can keep it after releasing the file. |
| `descriptor` | A borrowed [description of the texels](khronos-data-format-descriptor.md), including their channel layout. |
| `metadata` | A borrowed [key/value section](ktx2-metadata.md). |
| `supercompression_data` | The shared BasisLZ directory and compressed tables. Empty for other schemes. Use `basisLz()` to inspect them. |

## Read the header

`ktx2.Header` describes the largest level. To picture the smaller
levels, halve each present dimension, rounding down and stopping
at one. A 7 × 4 image can have levels of 7 × 4, 3 × 2 and 1 × 1.
A file may stop before the smallest possible level.

| Field | What to look for |
| --- | --- |
| `width` | Texels across the largest level. Always positive. |
| `height` | Rows of texels. Zero means a one-dimensional texture. A height of one still describes a second axis. |
| `depth` | Slices through a volume. Zero omits the depth axis. A volume needs a positive height. |
| `layers` | Zero means a single texture. One means an array with one element. Layers keep their count at every level. |
| `faces` | One for an ordinary texture. A cube has six square faces in +X, −X, +Y, −Y, +Z, −Z order and no depth axis. |
| `levels` | Stored level count, with a special meaning for zero. |
| `vk_format` | Numeric Vulkan format identifier. Zero leaves the format description to the descriptor. |
| `type_size` | Bytes in one component or packed word. Accepted sizes are 1, 2, 4 and 8. Block-compressed formats and a zero `vk_format` require 1. |
| `supercompression` | Extra storage coding applied to the texture data. See the table below. |

Use `header.levelCount()` to count levels you can actually read.
With `levels = 0`, the file stores level zero and requests generation
of smaller levels. Wingman returns one stored level and leaves
generation to the caller. With `levels = 1`, the file also stores
one level, without that request. Block-compressed textures require
an explicit count.

## Read a complete level

`container.level(index)` returns `null` when the index is at or
beyond `header.levelCount()`. A `ktx2.Level` gives you two quantities.

- `data` borrows the encoded bytes for that resolution. Its length
  excludes padding between levels.
- `uncompressed_size` is a `u64` declaration for the whole level
  after removing the extra compression described below.

A level includes **every image at that resolution**. For example,
an array of two cube maps has twelve faces per level. Ordinary
level data runs in order by layer, face, depth slice, row and
texel or block. Uncompressed component bytes are little-endian.

A GPU format may already store a tile of texels in one compressed
block. **Supercompression** is another way to reduce the file size.
Removing it can still leave GPU blocks to decode or upload.

| `ktx2.Supercompression` | How to use `level.data` | `uncompressed_size` |
| --- | --- | --- |
| `.none` | Read the texture format directly. | Equal to `data.len` |
| `.zstandard` | Decompress the whole level with a Zstandard decoder. | Expected output bytes |
| `.zlib` | Decompress the whole level with [zlib](zlib.md). | Expected output bytes |
| `.basis_lz` | Use [`container.basisLz()`](ktx2-basislz.md) for image slices and shared tables. It returns `null` for the other schemes. | Zero by convention |

### Verify a zlib level

The following file stores the two red values from the introductory
example in a ten-byte zlib stream. A stream this small takes more
space than the original pixels. The important distinction is which
length to use for the output buffer.

```zig
const std = @import("std");
const wingman = @import("wingman");
const ktx2 = wingman.ktx2;
const zlib = wingman.zlib;

test "verify the compressed level after opening the file" {
    const format: wingman.KhronosDataFormatDescriptor.BasicInput = .{
        .color_model = 1,
        .bytes_plane = .{ 1, 0, 0, 0, 0, 0, 0, 0 },
        .samples = &.{
            .{ .bit_offset = 0, .bit_length = 8, .channel_type = 0, .lower = 0, .upper = 255 },
        },
    };
    var descriptor: [44]u8 = undefined;
    const stream = [_]u8{ 120, 156, 19, 215, 2, 0, 0, 90, 0, 66 };
    const texture: ktx2.TextureInput = .{
        .header = .{ .vk_format = 9, .width = 2, .height = 1, .supercompression = .zlib },
        .descriptor = try format.encodeInto(&descriptor),
        .levels = &.{.{ .data = &stream, .uncompressed_size = 2 }},
    };
    var storage: [256]u8 = undefined;
    const file = try texture.encodeInto(&storage, .{});
    const container = try ktx2.Container.open(file, .{});
    try std.testing.expectEqual(.zlib, container.header.supercompression);
    const level = container.level(0) orelse return error.MissingLevel;
    try std.testing.expectEqual(10, level.data.len);

    const allocator = std.testing.allocator;
    const decoder = try zlib.decode.Workspace.create(allocator);
    defer decoder.destroy(allocator);
    const size = std.math.cast(usize, level.uncompressed_size) orelse return error.SizeOverflow;
    const pixels = try allocator.alloc(u8, size);
    defer allocator.free(pixels);
    const result = try zlib.decode.into(
        level.data,
        pixels,
        .{ .workspace = decoder },
        .{ .output_size = .exact, .trailing_data = .reject },
    );
    try std.testing.expectEqualSlices(u8, &.{ 23, 42 }, pixels[0..result.produced]);

    // The final byte belongs to the zlib checksum.
    var copy = storage;
    copy[file.len - 1] ^= 1;
    const damaged = try ktx2.Container.open(copy[0..file.len], .{});
    const bad_level = damaged.level(0) orelse return error.MissingLevel;
    try std.testing.expectError(error.InvalidStream, zlib.decode.into(
        bad_level.data,
        pixels,
        .{ .workspace = decoder },
        .{ .output_size = .exact, .trailing_data = .reject },
    ));
}
```

The damaged file still has a valid level index and unchanged sizes.
Only the zlib decoder checks the checksum. Require the decoder to
consume the whole input and produce exactly the declared number of
bytes. Keep its output private until it succeeds. A failed decode
can change the destination.

## Check a file before using it

`Container.open` checks the file signature, section boundaries,
zero padding, level order and the exact end of the file. It checks
the header against the descriptor, verifies sorted unique UTF-8
metadata keys and checks BasisLZ image ranges and animation flags.
It does not check every Vulkan format mapping or decode the levels.

Use `ktx2.Options.limits` to set independent ceilings. You can lower
one field and leave the other `ktx2.Limits` defaults in place, as in
the [two-level example](ktx2.md#inspect-a-container).

| Field | Default | What counts |
| --- | --- | --- |
| `maximum_encoded_bytes` | 256 MiB | The complete file, including headers and padding |
| `maximum_extent` | 16,384 | Each of width, height and depth before mip reduction |
| `maximum_layers` | 65,536 | The declared array layer count |
| `maximum_levels` | 32 | Stored levels, including the one stored for a zero declaration |
| `maximum_image_slices` | 1,048,576 | BasisLZ image records across all levels |
| `maximum_descriptor_bytes` | 1 MiB | The entire descriptor, including extra blocks |
| `maximum_metadata_bytes` | 1 MiB | The serialized section, including lengths, key terminators and padding |
| `maximum_metadata_entries` | 65,536 | Key/value pairs |
| `maximum_uncompressed_bytes` | 1 GiB | Sum of declared expanded level sizes. BasisLZ contributes zero. |

The expanded byte limit bounds declarations. Set a separate memory
budget for decoding or converting the texture, especially for BasisLZ.

| `ktx2.Error` | What to check |
| --- | --- |
| `InvalidKtx2` | Check the signature, dimensions, section ranges, padding, descriptor and declared sizes. Make sure the input contains exactly one file. |
| `UnsupportedFormat` | Check the compression scheme and descriptor. General multiplane layouts are unsupported. Paired ETC1S color and alpha slices are supported with BasisLZ. |
| `LimitExceeded` | Compare the file with the ceilings above. The reader also caps the number of levels at 32. |
| `SizeOverflow` | A size, offset or total cannot be represented. Raising a limit cannot fix the arithmetic. |

[Back to KTX2](ktx2.md) · [Container](../src/ktx2/Container.zig) ·
[Header](../src/ktx2/Header.zig) · [Levels and limits](../src/ktx2.zig)
