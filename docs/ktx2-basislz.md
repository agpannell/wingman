# Inspect a BasisLZ texture

Imagine a texture with several images that reuse the same colors
and patterns. Instead of repeating all that information in each
image, an encoder can store shared tables called **codebooks**.
Each image then contains references to entries in those tables.

In KTX2, **ETC1S** is the texture format that uses these shared
patterns. **BasisLZ** is the compression scheme that packages the
image data and tables. Wingman locates the bytes a decoder needs.
You still need a BasisLZ decoder to reconstruct texture blocks.
Passing these bytes directly to [`etc.decodeBlock`](etc.md) would
treat compressed references as complete ETC1 blocks.

## Find the first image

If you have a complete KTX2 file in memory, pass its bytes to this
helper. It returns the first image at full resolution together with
the shared tables. Keep the file bytes alive and unchanged while
using the result.

```zig
const ktx2 = @import("wingman").ktx2;

pub const FirstImage = struct {
    image: ktx2.BasisLz.Image,
    codebooks: ktx2.BasisLz.Codebooks,
};

pub fn firstBasisImage(bytes: []const u8) ktx2.Error!?FirstImage {
    const container = try ktx2.Container.open(bytes, .{});
    const basis = container.basisLz() orelse return null;
    const image = basis.image(0, 0, 0, 0) orelse return null;
    return .{ .image = image, .codebooks = basis.codebooks() };
}
```

`Container.open` reports [file and limit errors](ktx2-inspection.md#check-a-file-before-using-it).
Once it succeeds, `container.basisLz()` returns a `ktx2.BasisLz`
view for ETC1S with BasisLZ. For ordinary levels, zlib or Zstandard,
it returns `null`. Use [`container.level`](ktx2-inspection.md#read-a-complete-level)
to get a whole level in any of these formats.

The helper's local `Container` can go out of scope. The view and
its results borrow the file directly. Copying a result shares the
same bytes. These queries allocate nothing.

## Select an image

A level can contain many images. Call `basis.image(mip, layer, face, depth)`
with four zero-based indices. The result is `null` if any index is
out of range. Use zero for an axis your texture does not have.

| Argument | What it selects |
| --- | --- |
| `mip` | Resolution. Zero is the largest, even though its bytes come last in the file. Use `basis.header.levelCount()` for the count. |
| `layer` | Array element, or frame for an animation. Use zero for a texture outside an array. |
| `face` | Cube side in +X, −X, +Y, −Y, +Z, −Z order. Use zero for an ordinary image. |
| `depth` | Plane through a volume. Halve the depth for each smaller mip, rounding down to a minimum of one. |

For example, `image(0, 1, 0, 0)` selects the second layer at full
resolution. `image(1, 0, 0, 0)` selects the first layer at the next
smaller resolution.

A `BasisLz.Image` has a `color` slice and an `alpha` slice. Alpha
describes opacity. When the texture has no separate alpha data,
`alpha.len` is zero. Both slices refer to compressed bytes inside
the selected level. The third field, `flags`, describes a possible
dependency on the previous frame.

## Locate the shared tables

Call `basis.codebooks()` once for the texture. All its images share
the resulting `BasisLz.Codebooks`.

| Field | What it describes |
| --- | --- |
| `endpoints` | Compressed color and intensity information. |
| `endpoint_count` | Number of endpoint entries expected after decoding. |
| `selectors` | Compressed patterns that choose values for individual texture pixels. |
| `selector_count` | Number of selector entries expected after decoding. |
| `tables` | Compressed Huffman tables that tell the decoder how to read variable-length codes. |

Use `endpoints.len` and `selectors.len` for byte counts. The entry
counts describe the tables after decoding. Likewise, a BasisLZ
level declares `uncompressed_size = 0` even when it contains images.
Choose a memory budget based on the dimensions and the output format
you intend to decode.

### Where the bytes live

- `basis.header` is a copy of the [texture header](ktx2-inspection.md#read-the-header).
- `basis.container_data` spans the entire file. The level index
  gives each level's offset from the start of this file.
- `basis.data` spans just `container.supercompression_data`. This
  section holds a directory of images followed by the shared tables.
  Each image record gives offsets from the start of **its level**.

The directory lists images by mip, layer, face and depth. The
`maximum_image_slices` limit counts these records across all levels.
One image with both color and alpha still uses one record.

## Read animation flags

`image.flags` is zero for an image with no declared prior-frame
reference. A value of 2 (bit 1) tells the decoder to use the
previous animation layer. If you seek directly to such a frame,
you may need to decode earlier frames first.

Wingman rejects other flag bits. It also rejects a previous-frame
reference on layer zero, on a texture without layers or without a
[recognized animation header](ktx2-metadata.md#recognize-an-animation-header).
The decoder must still check whether the references in the compressed
data work with the earlier frame.

## Trace two layers through a file

This runnable test uses small stand-in bytes for the compressed
data so you can follow the offsets by eye. It tests the container
layout only. The payloads cannot be decoded into a picture.

| Layer | Flags | Color offset and byte | Alpha offset and byte |
| --- | --- | --- | --- |
| 0 | 0 | Offset 0 holds 10 | Offset 1 holds 20 |
| 1 | 2 | Offset 2 holds 30 | Offset 3 holds 40 |

The shared section begins with a 20-byte header. Each of the two
image records takes another 20 bytes. The last three bytes stand
in for the endpoint, selector and Huffman tables.

```zig
const std = @import("std");
const wingman = @import("wingman");
const ktx2 = wingman.ktx2;

test "find the second frame and the tables it shares with the first" {
    const upper = 0xffffffff;
    const format: wingman.KhronosDataFormatDescriptor.BasicInput = .{
        .color_model = 163,
        .block_extent = .{ 4, 4, 1, 1 },
        .bytes_plane = .{ 8, 8, 0, 0, 0, 0, 0, 0 },
        .samples = &.{
            .{ .bit_offset = 0, .bit_length = 64, .channel_type = 0, .lower = 0, .upper = upper },
            .{ .bit_offset = 64, .bit_length = 64, .channel_type = 15, .lower = 0, .upper = upper },
        },
    };
    var descriptor: [60]u8 = undefined;

    // One endpoint, one selector, three one-byte tables and no extra data.
    const header = [_]u8{ 1, 0, 1, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0 };
    // Each record holds flags, color offset and size, then alpha offset and size.
    const first = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0 };
    const second = [_]u8{ 2, 0, 0, 0, 2, 0, 0, 0, 1, 0, 0, 0, 3, 0, 0, 0, 1, 0, 0, 0 };
    const shared = header ++ first ++ second ++ [_]u8{ 51, 52, 53 };
    const timing = [_]u8{ 1, 0, 0, 0, 30, 0, 0, 0, 0, 0, 0, 0 };
    var input: ktx2.TextureInput = .{
        .header = .{
            .vk_format = 0,
            .width = 4,
            .height = 4,
            .layers = 2,
            .supercompression = .basis_lz,
        },
        .descriptor = try format.encodeInto(&descriptor),
        .metadata = &.{.{ .key = "KTXanimData", .value = &timing }},
        .levels = &.{.{ .data = &.{ 10, 20, 30, 40 }, .uncompressed_size = 0 }},
        .supercompression_data = &shared,
    };
    var storage: [512]u8 = undefined;
    const file = try input.encodeInto(&storage, .{});
    const container = try ktx2.Container.open(file, .{});
    const basis = container.basisLz() orelse return error.MissingDirectory;
    const frame = basis.image(0, 1, 0, 0) orelse return error.MissingFrame;
    try std.testing.expectEqualSlices(u8, &.{30}, frame.color);
    try std.testing.expectEqualSlices(u8, &.{40}, frame.alpha);
    try std.testing.expectEqual(2, frame.flags);
    try std.testing.expect(basis.image(0, 2, 0, 0) == null);

    const books = basis.codebooks();
    try std.testing.expectEqualSlices(u8, &.{51}, books.endpoints);
    try std.testing.expectEqualSlices(u8, &.{52}, books.selectors);
    try std.testing.expectEqualSlices(u8, &.{53}, books.tables);
    try std.testing.expectError(error.LimitExceeded, ktx2.Container.open(file, .{
        .limits = .{ .maximum_image_slices = 1 },
    }));

    // The second frame still refers to the first, but the animation header is gone.
    input.metadata = &.{};
    try std.testing.expectError(error.InvalidKtx2, input.encodedSize(.{}));
}
```

For a real texture, obtain the encoded levels and the matching
global section from your encoder. Wingman checks directory sizes,
nonempty table ranges, image bounds and flags. It leaves the table
contents and compressed image data to the codec.

[Back to KTX2](ktx2.md) · [BasisLz source](../src/ktx2/BasisLz.zig)
