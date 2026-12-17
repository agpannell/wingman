# ETC1 and EAC blocks

A texture is an image used when drawing a surface. A texture pixel
is called a **texel**. Instead of storing each texel separately,
ETC1 and EAC describe a 4×4 square of sixteen texels with just
eight bytes. The square is a **tile** and its compressed bytes
are a **block**.

`wingman.etc` works on one block at a time. Use the texture's
format to choose a decoder. All three kinds of block have the
same size, so the byte count cannot tell you which one you have.

| Stored data | Decoder | Output for one tile |
| --- | --- | --- |
| ETC1 color | `decodeBlock` | 64 bytes, four per texel |
| EAC alpha8 opacity | `decodeAlphaBlock` | 16 bytes, one per texel |
| Unsigned EAC R11 component | `decodeR11Block` | 16 `u16` values, 32 bytes in memory |

To go in the other direction, see [encode a tile](#encode-a-tile).
The examples use [Zig 0.17.0 and the Wingman package](../README.md#use-it-in-a-project).

## Decode a tile

The first two columns of this ETC1 block are red and the last
two are nearly black. The block stores two starting colors. Each
texel selects a small adjustment to its half's color. Here the
adjustment adds two to each channel, stopping at 255.

```zig
const std = @import("std");
const etc = @import("wingman").etc;

test "read the first and third texels of the second row" {
    const block = [_]u8{ 0xf0, 0, 0, 0, 0, 0, 0, 0 };
    var rgba: [64]u8 = undefined;
    try etc.decodeBlock(&block, &rgba);

    const row = rgba[16..32];
    try std.testing.expectEqualSlices(u8, &.{ 255, 2, 2, 255 }, row[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 2, 2, 2, 255 }, row[8..12]);
}
```

Each group of four bytes holds red, green, blue and alpha (opacity)
in that order. ETC1 stores only color, so `decodeBlock` supplies
255 for fully opaque alpha.

All decoders write across each row from left to right. Start
counting columns `x` and rows `y` at zero. The texel index is
`4 * y + x`. For RGBA, multiply that index by four to get the
first byte. For alpha8 and R11, use the index directly in the
output array.

## Combine color and opacity

An ETC2 RGBA tile occupies sixteen bytes. The first eight hold
EAC alpha8 and the next eight hold color. Use this helper when
the color block uses an ETC1-compatible mode. Wingman does not
decode the ETC2 T, H or planar color modes.

```zig
const std = @import("std");
const etc = @import("wingman").etc;

fn decodeRgba(tile: *const [16]u8) etc.DecodeError![64]u8 {
    var rgba: [64]u8 = undefined;
    var alpha: [16]u8 = undefined;
    try etc.decodeBlock(tile[8..], &rgba);
    try etc.decodeAlphaBlock(tile[0..8], &alpha);
    for (alpha, 0..) |value, index| rgba[index * 4 + 3] = value;
    return rgba;
}

test "replace opaque alpha with the decoded opacity" {
    const tile = [_]u8{
        103,  0x2d, 0x6d, 0xb6, 0xdb, 0x6d, 0xb6, 0xdb,
        0xf0, 0,    0,    0,    0,    0,    0,    0,
    };
    const rgba = try decodeRgba(&tile);
    try std.testing.expectEqualSlices(u8, &.{ 255, 2, 2, 83 }, rgba[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 2, 2, 2, 83 }, rgba[60..64]);
}
```

The result owns its bytes. Only the alpha channel changed. The
helper leaves the color values alone, so you can decide whether
to scale them by opacity before drawing.

## Keep all eleven bits

R11 stores one component at higher precision than alpha8. Each
decoded value ranges from 0 to 2047. Wingman uses `u16` because
one byte can only hold values up to 255. For unsigned RG11, read
the red block first and the green block second. Signed EAC
requires a different decoder.

```zig
const std = @import("std");
const etc = @import("wingman").etc;

test "read both components of an unsigned RG11 tile" {
    const tile = [_]u8{
        103, 0x2d, 0x6d, 0xb6, 0xdb, 0x6d, 0xb6, 0xdb,
        0,   0,    0,    0,    0,    0,    0,    0,
    };
    var red: [16]u16 = undefined;
    var green: [16]u16 = undefined;
    try etc.decodeR11Block(tile[0..8], &red);
    try etc.decodeR11Block(tile[8..], &green);
    try std.testing.expectEqual(668, red[0]);
    try std.testing.expectEqual(1, green[0]);

    const fraction = @as(f32, @floatFromInt(red[0])) / 2047.0;
    try std.testing.expect(fraction > 0.32 and fraction < 0.33);
}
```

The first eight bytes are the same as in the opacity example.
They produce 83 as alpha8 and 668 as R11. EAC starts with a base
value and scales a selected adjustment by a multiplier. The two
formats expand the base differently. With a zero multiplier,
alpha8 uses the base alone and R11 still applies the adjustment.
This explains why eight zero bytes can give a nonzero sample.

Divide by 2047 in floating point for a value between zero and one.
If a destination expects the full unsigned 16-bit range, replicate
the high bits with `(value << 5) | (value >> 6)`.

## Read blocks from a larger image

Find the level and confirm its format before decoding. For
example, [inspect a KTX2 container](ktx2.md#inspect-a-container)
to locate its stored levels. [BasisLZ image slices](ktx2-basislz.md)
contain ETC1S data and shared tables. They need a separate codec
before you can use ordinary ETC blocks.

The [KTX2 to R11 example](texture-layout.md#decode-a-ktx2-level-into-pixels)
starts with a complete texture, selects a level and clips the decoded
tiles to the visible image.

Pass compressed bytes in file order. Wingman reads the first
eight bytes of each source, handles the big-endian fields and
places the results in your array without allocating. It retains
no pointers. Any extra destination space stays unchanged.

For a tightly packed 5×3 ETC1 image, two blocks cover eight
columns and four rows. Keep all four columns of the first tile
and only the first column of the second. Copy three rows from
each. This example also shows why copying a whole tile as one
continuous range would put the second row in the wrong place.

```zig
const std = @import("std");
const etc = @import("wingman").etc;

test "clip the right and bottom edges of a five by three image" {
    const blocks = [_]u8{
        0xf0, 0,    0, 0, 0, 0, 0, 0,
        0,    0xf0, 0, 0, 0, 0, 0, 0,
    };
    var image: [3][20]u8 = undefined;
    var tile: [64]u8 = undefined;
    for (0..2) |column| {
        try etc.decodeBlock(blocks[column * 8 ..], &tile);
        const start = column * 16;
        const count = @min(16, 20 - start);
        for (&image, 0..) |*row, y| {
            @memcpy(row[start..][0..count], tile[y * 16 ..][0..count]);
        }
    }
    for (image) |row| {
        try std.testing.expectEqualSlices(u8, &.{ 255, 2, 2, 255 }, row[0..4]);
        try std.testing.expectEqualSlices(u8, &.{ 2, 255, 2, 255 }, row[16..20]);
    }
}
```

## Handle a failed decode

The two EAC functions return `etc.EacDecodeError`. Every eight-byte
pattern has a reconstruction for unsigned EAC. `decodeBlock` uses
`etc.DecodeError`, which also includes `InvalidBlock`.

| Error | What to check |
| --- | --- |
| `TruncatedBlock` | At least eight source bytes must remain. |
| `DestinationTooSmall` | Reserve 64 color bytes, 16 alpha bytes or 16 R11 words. |
| `OverlappingStorage` | Keep the first eight source bytes separate from the output range in use. |
| `InvalidBlock` | Check the color format and the integrity of the block. |

In ETC1 differential mode the second starting color is stored
as a change from the first. If a component would fall outside
the five-bit range 0 through 31, the block is invalid for ETC1.

```zig
const std = @import("std");
const etc = @import("wingman").etc;

test "a rejected block leaves the previous tile intact" {
    var rgba: [64]u8 = @splat(42);
    const before = rgba;
    const invalid = [_]u8{ 4, 0, 0, 2, 0, 0, 0, 0 };
    try std.testing.expectError(error.InvalidBlock, etc.decodeBlock(&invalid, &rgba));
    try std.testing.expectEqualSlices(u8, &before, &rgba);
}
```

Every failed call preserves the entire destination. If a later
block fails, earlier successful calls have already written their
tiles. The caller decides whether to keep the partial image.

## Encode a tile

[Compress a tile](etc-encoding.md) covers the three encoders,
edge padding, precision and search budgets. From a checkout, run
`zig build etc-example` to [compare the three efforts](../examples/etc.zig)
on a color gradient, an opacity ramp and a red component.

## Reference

- [Public API](../src/etc.zig), [ETC1 color](../src/etc/etc1.zig) and
  [EAC components](../src/etc/eac.zig)
- [ETC1 extension](https://registry.khronos.org/OpenGL/extensions/OES/OES_compressed_ETC1_RGB8_texture.txt)
  and [OpenGL ES 3.0 specification](https://registry.khronos.org/OpenGL/specs/es/3.0/es_spec_3.0.pdf),
  appendix C
