# Interpret Radiance color

Two pictures of the same scene can give you different numbers for the
same light. One producer might double every value to brighten a preview.
Another might store red, green and blue using a different definition
of white. Before combining pictures, check what the numbers mean.

The default decoder expands each [four-byte pixel](radiance.md#why-four-bytes-become-three-numbers)
and keeps the file's color components and brightness adjustments.
Use `radiance.decode.Options` to change that interpretation.

| What you need | Setting |
| --- | --- |
| The values as stored, expanded to floating point | Pass `.{}` |
| The brightness before exposure and channel adjustments | [Set `corrections` to `.original`](#undo-exposure-and-color-correction) |
| Values proportional to light when the file declares gamma | [Choose `gamma` using the producer's convention](#decide-what-gamma-means) |
| RGB or XYZ values in a different color space | [Choose a `target` and a white point policy](#convert-between-rgb-and-xyz) |

When you request several changes, Wingman first converts the samples
to linear light, then removes the adjustments in the original channels,
then converts to the requested color space.

Run each test independently with the [package setup](../README.md#use-it-in-a-project).

## Undo exposure and color correction

`EXPOSURE` multiplies all three components by the same factor.
`COLORCORR` gives each component its own multiplier. These adjustments
are already in the stored values. The [header](radiance-inspection.md#use-the-copied-values)
combines repeated records by multiplying their factors.

This picture has an exposure of 2 and a color correction of 1, 2, 0.5.
The combined factors are 2 for red, 4 for green and 1 for blue.
With `corrections = .original`, the decoder divides each component
by its factor, so blue stays unchanged.

```zig
const std = @import("std");
const radiance = @import("wingman").radiance;

test "compare stored and exposure-corrected RGB" {
    const allocator = std.testing.allocator;
    const header = "FORMAT=32-bit_rle_rgbe\nEXPOSURE=2\nCOLORCORR=1 2 0.5\n\n-Y 1 +X 1\n";
    const picture = header ++ [_]u8{ 2, 4, 8, 136 };
    const source = try radiance.Source.open(picture, .{});

    var stored = try radiance.decode.alloc(allocator, source, .{});
    defer stored.deinit(allocator);
    try std.testing.expectEqual([3]f32{ 2.5, 4.5, 8.5 }, stored.pixels[0]);
    try std.testing.expectEqual(.stored, stored.color.units);

    var original = try radiance.decode.alloc(allocator, source, .{ .corrections = .original });
    defer original.deinit(allocator);
    try std.testing.expectEqual([3]f32{ 1.25, 1.125, 8.5 }, original.pixels[0]);
    try std.testing.expectEqual(.radiometric, original.color.units);
    try std.testing.expect(original.color.transfer == .linear);
    try std.testing.expectEqual(
        radiance.ColorDescription.Primaries.radiance,
        original.color.basis.rgb,
    );
}
```

`decode.Options.Corrections.stored` keeps both adjustments.
`.original` reverses the declared multipliers. Each stored component
represents an interval of intensities. Dividing the midpoint by a
factor cannot recover any precision lost when the picture was written.

## Decide what gamma means

In **linear light**, doubling a value means twice as much light.
This matters when adding two light sources or averaging pixels.
A producer can apply a power to the values before storing them.
A `GAMMA` record alone leaves open which direction to apply the power.

If the record is missing or equals 1, Wingman treats the values as
linear. Otherwise choose a `decode.Options.Gamma` policy. Here is what
each does to a stored value of 0.25 with `GAMMA=2`.

| `gamma` | When to choose it | Result | `color.transfer` |
| --- | --- | --- | --- |
| `.preserve` (default) | Keep the producer's values until you know the convention | 0.25 | `.producer_gamma` with value 2 |
| `.assume_linear` | The producer stored linear values despite the declaration | 0.25 | `.linear` |
| `.header_power` | Raising the stored value to the declared power restores linear light | 0.0625 | `.linear` |
| `.reciprocal_header_power` | Restoring linear light requires the reciprocal power | 0.5 | `.linear` |

With `.preserve` and a non-unit gamma, removing corrections or
changing the color basis gives `NonlinearSamples`. This test assumes
the producer documented that squaring each value restores linear
light. The decoder squares the red value 1.5 first, then divides
by the exposure of 2.

```zig
const std = @import("std");
const radiance = @import("wingman").radiance;

test "interpret gamma before removing exposure" {
    const allocator = std.testing.allocator;
    const header = "FORMAT=32-bit_rle_rgbe\nGAMMA=2\nEXPOSURE=2\n\n-Y 1 +X 1\n";
    const picture = header ++ [_]u8{ 1, 2, 3, 136 };
    const source = try radiance.Source.open(picture, .{});

    var stored = try radiance.decode.alloc(allocator, source, .{});
    defer stored.deinit(allocator);
    try std.testing.expectEqual(2.0, stored.color.transfer.producer_gamma);
    try std.testing.expectEqual(1.5, stored.pixels[0][0]);

    var options: radiance.decode.Options = .{ .corrections = .original };
    try std.testing.expectError(
        error.NonlinearSamples,
        radiance.decode.alloc(allocator, source, options),
    );
    options.gamma = .header_power;
    var linear = try radiance.decode.alloc(allocator, source, options);
    defer linear.deinit(allocator);
    try std.testing.expect(linear.color.transfer == .linear);
    try std.testing.expectEqual(1.125, linear.pixels[0][0]);
}
```

## Convert between RGB and XYZ

A **basis** tells you what the three components represent. RGB describes
a mixture of red, green and blue. CIE XYZ uses three standard coordinates
for color. Its second component, Y, measures luminance when the output
uses photometric units.

| `decode.Options.Target` | What you get |
| --- | --- |
| `.stored` (default) | RGB for RGBE or XYZ for XYZE |
| `.xyz` | CIE 1931 X, Y and Z |
| `.{ .rgb = .radiance }` | RGB using the default Radiance primaries |
| `.{ .rgb = primaries }` | RGB using your own `ColorDescription.Primaries` value |

The **primaries** specify the colors of the three RGB channels.
The **white point** specifies the color that equal amounts of all
three represent. Each field in `ColorDescription.Primaries` is a pair
of `f64` coordinates in x, y order. These coordinates describe color
independently of brightness.

| Field | `Primaries.radiance` coordinates |
| --- | --- |
| `red` | (0.640, 0.330) |
| `green` | (0.290, 0.600) |
| `blue` | (0.150, 0.060) |
| `white` | (1/3, 1/3) |

RGBE files without a `PRIMARIES` record use these defaults. For XYZ,
Wingman uses equal-energy white for adaptation, meaning X, Y and Z
are equal at white.

### Choose what happens to white

When the source and target white points differ, `white_adaptation`
controls which color the source white becomes.

- `.none` preserves the source white's XYZ proportions. Use this
  default to keep the original color of the light.
- `.sharp` uses the Sharp chromatic adaptation transform to map the
  source white to the target white. Use this when a neutral reference
  in the source should remain neutral in the target.

In this example the producer chose white coordinates (0.3127, 0.329).
The pixel has equal red, green and blue values. Without adaptation
its X and Y differ. With adaptation all three XYZ values agree to
within floating-point rounding.

```zig
const std = @import("std");
const radiance = @import("wingman").radiance;

test "map an RGB white to equal-energy XYZ white" {
    const allocator = std.testing.allocator;
    const header = "FORMAT=32-bit_rle_rgbe\n" ++
        "PRIMARIES=.64 .33 .30 .60 .15 .06 .3127 .329\n\n-Y 1 +X 1\n";
    const picture = header ++ [_]u8{ 128, 128, 128, 129 };
    const source = try radiance.Source.open(picture, .{});
    var options: radiance.decode.Options = .{ .target = .xyz, .corrections = .original };
    var direct = try radiance.decode.alloc(allocator, source, options);
    defer direct.deinit(allocator);
    try std.testing.expect(direct.color.basis == .xyz);
    try std.testing.expectEqual(.photometric, direct.color.units);
    try std.testing.expect(direct.pixels[0][0] < direct.pixels[0][1]);

    options.white_adaptation = .sharp;
    var adapted = try radiance.decode.alloc(allocator, source, options);
    defer adapted.deinit(allocator);
    const expected: f32 = 179.0 * (128.5 / 128.0);
    for (adapted.pixels[0]) |component| {
        try std.testing.expectApproxEqAbs(expected, component, 0.0001);
    }
}
```

The stored RGB value in each channel is 128.5/128. Wingman uses the
[Radiance conversion factor](https://radsite.lbl.gov/radiance/man_html/ra_xyze.1.html)
of 179 when converting from RGB to XYZ and its reciprocal for XYZ to
RGB. The conversion also mixes the channels according to the primaries.
Multiplying each channel by 179 alone would give incorrect results
for most colors.

A color outside the range of a particular set of RGB primaries can
require a negative component. Wingman keeps signed results. Decide
how to map those values to a display after conversion.

## Read the result

An image, a view and a decoded row each carry a `color` value.
You can copy this `radiance.ColorDescription` and keep it after
releasing the pixels.

| Field | What to check |
| --- | --- |
| `basis` (`Basis`) | Read `.rgb` for the actual primaries or `.xyz` for XYZ coordinates. |
| `transfer` (`Transfer`) | `.linear` indicates values proportional to light. `.producer_gamma` carries the uninterpreted gamma. |
| `units` (`Units`) | `.stored` keeps file adjustments. With `.original`, RGB is `.radiometric` (W/m²/sr) and XYZ is `.photometric` (Y in cd/m²). |

Choosing a new target alone leaves `units` at `.stored`. To compare
brightness in the original units, also request `corrections = .original`.
For example, to compare luminance across RGBE and XYZE pictures,
decode both with `.target = .xyz` and `.corrections = .original`.
Check each producer's gamma convention first. Read Y at index 1 of
each resulting pixel.

### Pass the options to other readers

| Reader | Where `decode.Options` goes |
| --- | --- |
| `decode.alloc`, `decode.allocWithScratch` | Final argument |
| `decode.into`, `decode.regionInto` | `decode.IntoOptions.interpretation` |
| `decode.RowReader` | `RowReader.Options.interpretation` |
| `decode.StreamDecoder` | `StreamDecoder.Options.rows.interpretation` |

### Diagnose a conversion failure

A successful [header inspection](radiance-inspection.md) checks the
record syntax. Whether those numbers can support a particular conversion
depends on your settings and the pixels you select.

| Error | What to check |
| --- | --- |
| `NonlinearSamples` | Choose a gamma policy that produces linear light before changing basis or removing corrections. |
| `InvalidGamma` | Check whether the requested power is finite and positive. A very small gamma can overflow when inverted. |
| `InvalidCorrectionScale` | For each channel, `1 / (exposure × channel_factor)` must be finite and positive. |
| `InvalidPrimaries` | Check for duplicate primaries, an unusable white point or a conversion that cannot be inverted. |
| `SampleOutOfRange` | A calculation produced a nonfinite value or a result beyond the range of `f32`. Check the power and scale factors. |

[Back to Radiance HDR](radiance.md) · [Color description](../src/radiance/ColorDescription.zig) ·
[Decode options](../src/radiance/decode.zig)
