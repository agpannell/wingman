# Write a KTX2 texture

Use `ktx2.TextureInput` to gather the parts of a texture into one
file. You supply the images at each resolution. Wingman writes the
header, the index that locates each level, the format description
and the image data. It also adds the padding needed to align them.

Choose where the file will live.

| You need | Call |
| --- | --- |
| A new allocation you can keep | `input.encodeAlloc(allocator, options)` |
| The exact file size in bytes | `input.encodedSize(options)` |
| A file in a buffer you already have | `input.encodeInto(output, options)` |

Both writers check the input themselves. You can skip the sizing
call if you already have a large enough buffer or want `encodeAlloc` to
allocate the file.

## Package two layers at two resolutions

Imagine two images of the same size that you want to use as a
texture array. Each image is a **layer**. Each resolution is a
**mip level**. Supply one `ktx2.Level` per resolution, with all
layers of that resolution together.

This example uses [one red byte per texel](khronos-data-format-descriptor.md#describe-one-red-byte).
Each layer starts at two texels wide and one high. For the smaller
level we supply one value per layer, the average of its two original
values.

| Index | Resolution | Layer 0 | Layer 1 | Complete level |
| --- | --- | --- | --- | --- |
| 0 | 2 × 1 | 10, 30 | 50, 90 | 10, 30, 50, 90 |
| 1 | 1 × 1 | 20 | 70 | 20, 70 |

```zig
const std = @import("std");
const wingman = @import("wingman");
const ktx2 = wingman.ktx2;

test "write two array layers at each resolution" {
    const format: wingman.KhronosDataFormatDescriptor.BasicInput = .{
        .color_model = 1,
        .bytes_plane = .{ 1, 0, 0, 0, 0, 0, 0, 0 },
        .samples = &.{
            .{ .bit_offset = 0, .bit_length = 8, .channel_type = 0, .lower = 0, .upper = 255 },
        },
    };
    var descriptor: [44]u8 = undefined;
    const input: ktx2.TextureInput = .{
        .header = .{ .vk_format = 9, .width = 2, .height = 1, .layers = 2, .levels = 2 },
        .descriptor = try format.encodeInto(&descriptor),
        .levels = &.{
            .{ .data = &.{ 10, 30, 50, 90 }, .uncompressed_size = 4 },
            .{ .data = &.{ 20, 70 }, .uncompressed_size = 2 },
        },
    };

    const allocator = std.testing.allocator;
    const file = try input.encodeAlloc(allocator, .{});
    defer allocator.free(file);

    const texture = try ktx2.Container.open(file, .{});
    try std.testing.expectEqual(2, texture.header.layers);
    try std.testing.expectEqual(2, texture.header.levelCount());
    const large = texture.level(0) orelse return error.MissingLevel;
    const small = texture.level(1) orelse return error.MissingLevel;
    try std.testing.expectEqualSlices(u8, &.{ 50, 90 }, large.data[2..]);
    try std.testing.expectEqualSlices(u8, &.{70}, small.data[1..]);
}
```

The second layer starts at byte two in the large level and byte one
in the small level. These offsets work for this uncompressed R8
texture. A compressed level may need to be
[decompressed as a whole](ktx2-inspection.md#read-a-complete-level)
before you can select a layer.

If you have the same images in a DDS file,
[regroup its layers by level](texture-layout.md#move-a-texture-array-from-dds-to-ktx2)
before passing them to the writer.

`encodeAlloc` checks the input before allocating the exact file size.
The returned bytes are independent of the input. Free them with
the same allocator once you have finished using the file and any
views that borrow it.

## Prepare the input

Keep the `TextureInput`, its arrays and the bytes they reference
alive and unchanged during each call.

| Field | What to supply |
| --- | --- |
| `header` | The [dimensions and format](ktx2-inspection.md#read-the-header) of the largest level, with counts for the whole texture. |
| `descriptor` | Complete [Khronos descriptor bytes](khronos-data-format-descriptor.md), including the size field. To preserve extra blocks, use `container.descriptor.data` from an open file. |
| `levels` | Exactly `header.levelCount()` entries, largest first. Include every layer, face and depth slice for each resolution. Leave out padding between levels. |
| `metadata` | Optional [key/value entries](ktx2-metadata.md#supply-keys-in-order) sorted by key. Supply each key once. |
| `supercompression_data` | For BasisLZ, the matching [image directory and shared tables](ktx2-basislz.md#where-the-bytes-live). Leave this empty for every other scheme. |

A header with `levels = 0` still needs one supplied level. It asks
the application reading the file to generate smaller levels. Wingman
does not generate them. The file stores the smallest supplied level
first, as the [inspection example](ktx2.md#inspect-a-container) shows.

Choose `header.supercompression` to match the bytes you have.
Setting the field does not compress the data.

- With `.none`, set each level's `uncompressed_size` to its `data.len`.
  The data can already consist of GPU blocks.
- With `.zlib` or `.zstandard`, supply a separate compressed stream
  for each level. Set `uncompressed_size` to the length before that
  compression step. The writer checks the declaration without
  decoding the stream.
- With `.basis_lz`, supply ETC1S image slices and set
  `uncompressed_size` to zero. Use `vk_format = 0` and the ETC1S
  descriptor. The [two-layer example](ktx2-basislz.md#trace-two-layers-through-a-file)
  shows how the directory refers to those slices.

## Write into a reusable buffer

`encodedSize` checks the input and counts every byte of the file,
including padding. It allocates nothing. Here one two-byte level
needs 150 bytes in total.

| Part | Bytes |
| --- | ---: |
| File header and section locations | 80 |
| One level index entry | 24 |
| R8 descriptor | 44 |
| Two texels | 2 |

The example reserves 160 bytes. The first 150 will hold the file.
The last ten remain available, so the two source pixels can live
there during the write.

```zig
const std = @import("std");
const wingman = @import("wingman");
const ktx2 = wingman.ktx2;

test "keep source pixels beyond the end of the output file" {
    const format: wingman.KhronosDataFormatDescriptor.BasicInput = .{
        .color_model = 1,
        .bytes_plane = .{ 1, 0, 0, 0, 0, 0, 0, 0 },
        .samples = &.{
            .{ .bit_offset = 0, .bit_length = 8, .channel_type = 0, .lower = 0, .upper = 255 },
        },
    };
    var descriptor: [44]u8 = undefined;
    var output: [160]u8 = @splat(0xaa);
    output[158..160].* = .{ 23, 42 };
    var levels = [_]ktx2.Level{.{ .data = output[158..], .uncompressed_size = 2 }};
    const input: ktx2.TextureInput = .{
        .header = .{ .vk_format = 9, .width = 2, .height = 1 },
        .descriptor = try format.encodeInto(&descriptor),
        .levels = &levels,
    };
    const options: ktx2.Options = .{};
    const size = try input.encodedSize(options);
    try std.testing.expectEqual(150, size);
    const before = output;
    try std.testing.expectError(
        error.DestinationTooSmall,
        input.encodeInto(output[0 .. size - 1], options),
    );
    try std.testing.expectEqualSlices(u8, &before, &output);

    // The same two-byte span would overlap the file at the start of the buffer.
    levels[0].data = output[0..2];
    try std.testing.expectError(error.OverlappingStorage, input.encodeInto(&output, options));
    try std.testing.expectEqualSlices(u8, &before, &output);

    levels[0].data = output[158..];
    const file = try input.encodeInto(&output, options);
    try std.testing.expectEqual(size, file.len);
    try std.testing.expectEqualSlices(u8, before[size..], output[size..]);
    const texture = try ktx2.Container.open(file, options);
    const level = texture.level(0) orelse return error.MissingLevel;
    try std.testing.expectEqualSlices(u8, &.{ 23, 42 }, level.data);
}
```

`encodeInto` returns the written part of `output`. Save or pass on
that slice. The unused tail is outside the file. If you allocated
the buffer yourself, keep the original allocation to free it.

The writer checks the part it will overwrite against the
`TextureInput` itself, its descriptor, both record arrays, every
level's data, every key and value, and the BasisLZ global section.
**Any error leaves the entire destination unchanged.** You can
correct the input or choose another buffer and retry.

## Diagnose a failure

All three calls take `ktx2.Options`. Use the same input and
[limits](ktx2-inspection.md#check-a-file-before-using-it) when
sizing and writing. The writer checks the input again on each call.

| Error set | What to check |
| --- | --- |
| `TextureInput.SizeError` | The same errors as `ktx2.Error`. For `InvalidKtx2`, start with the level count, byte lengths and metadata order. `UnsupportedFormat` concerns the scheme or layout. `LimitExceeded` means a ceiling was exceeded. `SizeOverflow` means a size or offset cannot be represented. |
| `TextureInput.EncodeIntoError` | Adds `DestinationTooSmall` and `OverlappingStorage`. Compare the buffer length with `encodedSize` and check the written range against all inputs. |
| `TextureInput.EncodeError` | Adds `OutOfMemory` and `OverlappingStorage`. The allocation must be separate from the inputs. If writing fails after allocation, the writer frees the allocation. |

[Back to KTX2](ktx2.md) · [TextureInput source](../src/ktx2/TextureInput.zig)
