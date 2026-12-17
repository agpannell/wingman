# Compress a tile with ETC1 or EAC

The [decoders](etc.md) turn one eight-byte block into a 4×4
tile. Going the other way requires a choice. Most tiles have
more detail than eight bytes can describe exactly. The encoder
tries several approximations and keeps the one with the smallest
numerical error. This search is called **fitting**.

Choose a function for the component you want to store. Each
writes one block into the first eight bytes of your destination.

| Function | Input for sixteen texels | What survives decoding |
| --- | --- | --- |
| `encodeBlock` | `[16][4]u8` in red, green, blue, alpha order | RGB color with alpha set to 255 |
| `encodeAlphaBlock` | `[16]u8` opacity | One unsigned byte per texel |
| `encodeR11Block` | `[16]u8` fractions of full scale | One unsigned eleven-bit value per texel |

Pass a pointer to the input array, a writable byte slice and
`etc.EncodeOptions`. Use `.{}` to start with the defaults.
The calls allocate nothing and keep no references to the arrays.

## Save color and opacity together

Arrange the input across rows, starting at the top left. The
example uses black on the left and white on the right. The first
row is transparent and the last is opaque. `encodeBlock` ignores
the fourth byte of each texel, so save those bytes separately
with `encodeAlphaBlock`.

```zig
const std = @import("std");
const etc = @import("wingman").etc;

test "store opacity before ETC1-compatible color" {
    var pixels: [16][4]u8 = undefined;
    var alpha: [16]u8 = undefined;
    for (&pixels, &alpha, 0..) |*pixel, *opacity, i| {
        const color: u8 = if (i % 4 < 2) 0 else 255;
        opacity.* = @intCast((i / 4) * 85);
        pixel.* = .{ color, color, color, opacity.* };
    }

    var tile: [16]u8 = undefined;
    try etc.encodeAlphaBlock(&alpha, tile[0..8], .{});
    try etc.encodeBlock(&pixels, tile[8..], .{});

    var rgba: [64]u8 = undefined;
    var opacity: [16]u8 = undefined;
    try etc.decodeBlock(tile[8..], &rgba);
    try etc.decodeAlphaBlock(tile[0..8], &opacity);
    try std.testing.expectEqual(255, rgba[3]);
    try std.testing.expect(opacity[0] < opacity[12]);
    for (opacity, 0..) |value, i| rgba[4 * i + 3] = value;
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255 }, rgba[8..11]);
}
```

The two calls write the [ETC2 RGBA block order](etc.md#combine-color-and-opacity).
Each call succeeds or fails independently. If the second one
fails, the first eight bytes already contain the alpha block.

At the edge of an image, supply all sixteen texels even if
only some belong to the image. For example, the rightmost
tile of a five-texel-wide image has one visible column. You
can repeat that column into the remaining three. Filling them
with black instead can change the visible result because the
encoder scores every texel.

## Choose between alpha8 and R11

Use alpha8 for opacity. Use unsigned R11 for a component that
the receiving program expects on a scale of 0 through 2047.
The input to both encoders is a byte per texel. For R11, a
byte represents a fraction of 255. Wingman rounds that fraction
times 2047 to the nearest integer before fitting.

```zig
const std = @import("std");
const etc = @import("wingman").etc;

test "compare the same constant at two precisions" {
    const samples: [16]u8 = @splat(103);
    var block: [8]u8 = undefined;

    try etc.encodeAlphaBlock(&samples, &block, .{});
    var alpha: [16]u8 = undefined;
    try etc.decodeAlphaBlock(&block, &alpha);
    try std.testing.expectEqualSlices(u8, &samples, &alpha);

    try etc.encodeR11Block(&samples, &block, .{});
    var red: [16]u16 = undefined;
    try etc.decodeR11Block(&block, &red);
    try std.testing.expect(std.mem.allEqual(u16, &red, 827));
}
```

Uniform alpha8 tiles reconstruct exactly. Uniform R11 tiles
reconstruct the rounded target exactly. Here `103 × 2047 / 255`
rounds to 827. Varying tiles may lose detail. If you start with
[decoded eleven-bit samples](etc.md#keep-all-eleven-bits), reducing
them to bytes for another encode can itself lose precision.

For unsigned RG11, encode red into the first eight bytes and
green into the next eight. The alpha8 encoder always writes
a nonzero multiplier. R11 can use zero for fine adjustments.

## Decide how much searching to allow

Each block stores starting values and a small table of possible
adjustments. A **selector** tells the decoder which adjustment
to use for a texel. `EncodeOptions.effort` chooses how thoroughly
the encoder searches for a combination that fits the tile.

| `etc.Effort` | ETC1 color | EAC alpha8 or R11 |
| --- | --- | --- |
| `.fast` (default) | Start with the average color of each half | Try four adjustment tables |
| `.balanced` | Recalculate starting colors after choosing selectors | Try all sixteen tables |
| `.refined` | Also try nearby color codes | Also try nearby bases and multipliers |

ETC1 tries left and right halves as well as top and bottom
halves. It can store two independent colors or one color and
the difference to the second.

A wider search keeps earlier candidates. For the same tile, the
sum of squared component differences can stay the same or fall.
That score measures numerical changes. Two results with similar
scores can look different.

Run `zig build etc-example` from the checkout to compare all
three efforts on a [gradient and opacity ramp](../examples/etc.zig).
Compare each column down the rows. RGB sums 48 byte differences
after squaring, alpha8 sums 16 and R11 uses 16 eleven-bit values.
The scales differ across columns.

## Set a per-call work limit

`colorWorkUnits(effort)` reports the budget required for one
`encodeBlock` call. `scalarWorkUnits(effort)` does the same for
one alpha8 or R11 call. The units describe a conservative bound
on search work. They do not measure time.

The default `maximum_work_units` of 1,048,576 admits every effort.
A smaller limit is inclusive. Even a uniform tile must meet the
budget for the requested effort. Wingman refuses an over-budget
call and leaves the choice of a cheaper effort to you.

```zig
const std = @import("std");
const etc = @import("wingman").etc;

test "budget each call and retry a refused color block" {
    const pixels: [16][4]u8 = @splat(.{ 0, 0, 0, 255 });
    const alpha: [16]u8 = @splat(255);
    var tile: [16]u8 = @splat(42);
    const before = tile;
    var options: etc.EncodeOptions = .{
        .effort = .refined,
        .maximum_work_units = etc.colorWorkUnits(.fast),
    };
    try std.testing.expectError(
        error.WorkBudgetExceeded,
        etc.encodeBlock(&pixels, tile[8..], options),
    );
    try std.testing.expectEqualSlices(u8, &before, &tile);

    options.effort = .fast;
    try etc.encodeBlock(&pixels, tile[8..], options);
    options.maximum_work_units = etc.scalarWorkUnits(.fast);
    try etc.encodeAlphaBlock(&alpha, tile[0..8], options);
}
```

For a whole-image budget, track the remaining units in your
program. Count each block separately, including both components
of RG11 or both calls for color and opacity.

All three encoders return `etc.EncodeError`. On success, any
destination bytes after the first eight stay unchanged. On
failure the entire destination stays unchanged.

| Error | What to do |
| --- | --- |
| `WorkBudgetExceeded` | Choose a lower effort or reserve enough units for the current one. |
| `DestinationTooSmall` | Supply at least eight writable bytes. |
| `OverlappingStorage` | Keep the first eight output bytes separate from the input tile. |

[Back to ETC1 and EAC](etc.md) · [Public API](../src/etc.zig)
