# Interpret DDS samples and set limits

Two textures can occupy the same number of bytes and look very
different. For example, the first byte of an `rgba8` texel holds
red, while the first byte of a `bgra8` texel holds blue. Start with
`container.layout.texture` after opening a file. The same
`dds.TextureInfo` describes the samples you supply when writing.

## Read the sample description

Check three fields before passing the data to a renderer.

- `format` tells you how to split the bytes into texels or
  compressed blocks. For `rgba8`, each texel contains red, green,
  blue and alpha in that order. Alpha describes opacity when the
  fourth channel is used for transparency.
- `transfer` describes how the color numbers represent light.
  With `.srgb`, halfway up the numerical scale gives less than
  half the light intensity. This curve applies to color, leaving
  alpha alone. With `.unspecified`, ask the producer how to
  interpret the values.
- `alpha_mode` tells you whether the color already accounts for
  opacity. With `.straight`, a half-transparent red can still
  have full red intensity. With `.premultiplied`, the producer
  has already multiplied color by alpha. Doing that twice darkens
  translucent edges.

The other `TextureInfo.AlphaMode` values are `.@"opaque"` for fully
opaque content, `.custom` for a producer-defined use of the fourth
channel and `.unknown` when the file leaves the decision to you.
The default `TextureInfo.Transfer` is `.unspecified` and the default
alpha mode is `.unknown`.

Here a producer supplies a straight red texel with about half
opacity. The writer chooses a DX10 header to carry the sRGB
declaration. Reading the file returns the same four bytes.

```zig
const std = @import("std");
const dds = @import("wingman").dds;

test "describe color and opacity without changing the samples" {
    const sample = [_]u8{ 255, 0, 0, 128 };
    const input: dds.TextureInput = .{
        .texture = .{ .width = 1, .format = .rgba8, .transfer = .srgb, .alpha_mode = .straight },
        .source = .{ .payload = &sample },
    };
    var storage: [152]u8 = undefined;
    const bytes = try input.encodeInto(&storage, .{});
    const layout = (try dds.Container.open(bytes, .{})).layout;
    try std.testing.expectEqual(148, layout.header_size);
    try std.testing.expectEqual(input.texture, layout.texture);
    try std.testing.expectEqualSlices(u8, &sample, bytes[layout.header_size..]);
}
```

## Find a storage format

A legacy header uses a FourCC (a four-character code) or masks
that mark which bits belong to each channel. A DX10 extension
uses a format number from the DirectX Graphics Infrastructure
(DXGI) list. The table groups the `dds.Format` tags by the
headers that can represent them. Shape and color declarations
can further restrict [the writer's choices](dds-writing.md#choose-a-header-and-row-alignment).

| Header declaration | `dds.Format` tags |
| --- | --- |
| Legacy FourCC and DX10 | `bc1`, `bc2`, `bc3`, `bc4`, `bc4_snorm`, `bc5`, `bc5_snorm` |
| Masks or DX10, RGB | `rgba8`, `rgba10a2`, `bgra8`, `bgrx8`, `rgb565`, `argb1555`, `argb4444` |
| Legacy masks and DX10, alpha | `a8` |
| Legacy masks only, RGB | `rgbx8`, `bgr8`, `bgra10a2`, `xrgb1555`, `xrgb4444` |
| Legacy masks only, luminance | `l8`, `l16`, `a8l8`, `a4l4` |
| DX10 only, blocks | `bc6_unsigned`, `bc6_signed`, `bc7` |
| DX10 only, normalized integers | `r8`, `rg8`, `r16`, `rg16`, `rgba16` |
| DX10 only, 16-bit floats | `r16_float`, `rg16_float`, `rgba16_float` |
| DX10 only, 32-bit floats | `r32_float`, `rg32_float`, `rgb32_float`, `rgba32_float` |
| DX10 only, packed floats | `r11g11b10_float`, `rgb9e5` |

DXT2 and DXT4 declare premultiplied BC2 and BC3. DX10 supports sRGB for `rgba8`, `bgra8`,
`bgrx8`, `bc1`, `bc2`, `bc3`, and `bc7`.

For unpacked channels, the number is the bit count per channel.
`r` and `rg` hold one or two channels, `l` is luminance (brightness),
`a` is alpha and `x` marks unused bits. Integer samples use a
normalized scale, usually zero through one. The `_snorm` suffix
allows negative values down to minus one. `_float` indicates
floating-point storage. `rgb9e5` shares one exponent among three
color values. Multi-byte values use little-endian order.

For packed formats, read the bit positions in the
[Format declarations](../src/dds.zig). For example, `rgb565`
stores red in the high five bits and blue in the low five.
BC formats group texels into 4×4 blocks. Use the
[row and block sizing methods](dds-inspection.md#count-stored-rows)
to count bytes even when an edge cuts through a block.

## Resolve an ambiguous format

Start with the default `dds.OpenOptions`. When an identifier
leaves the sample format open, Wingman returns `UnsupportedFormat`.
Use `interpretation` only if you know the producer's convention.
It supplies a storage format without adding a color transfer
declaration. A concrete format in the header takes precedence.

A **typeless** DXGI number identifies a family. For example, code
79 specifies BC4 blocks but leaves the choice of signed or
unsigned values open. Both choices take eight bytes per block.
Wingman can check the family, but the file length cannot tell you
which values the producer intended.

This test makes a typeless example by replacing the first four
bytes of a DX10 extension. In an application, pass the original
file unchanged to `Container.open`.

```zig
const std = @import("std");
const dds = @import("wingman").dds;

test "choose signed BC4 for a known producer" {
    const block: [8]u8 = @splat(0);
    const input: dds.TextureInput = .{
        .texture = .{ .width = 4, .height = 4, .format = .bc4_snorm },
        .source = .{ .payload = &block },
    };
    var storage: [156]u8 = undefined;
    const file = try input.encodeInto(&storage, .{ .header = .dx10 });
    const original = try dds.Container.open(file, .{ .interpretation = .bc5 });
    try std.testing.expectEqual(dds.Format.bc4_snorm, original.layout.texture.format);
    try std.testing.expect(original.layout.interpretation == null);

    std.mem.writeInt(u32, file[128..132], 79, .little);
    try std.testing.expectError(error.UnsupportedFormat, dds.Container.open(file, .{}));
    try std.testing.expectError(
        error.UnsupportedFormat,
        dds.Container.open(file, .{ .interpretation = .bc5 }),
    );
    const signed = try dds.Container.open(file, .{ .interpretation = .bc4_snorm });
    try std.testing.expectEqual(79, signed.layout.interpretation.?.typeless_dxgi);
    try std.testing.expectEqual(dds.Format.bc4_snorm, signed.layout.texture.format);
}
```

These are the typeless codes Wingman accepts.

| DXGI code | Allowed `interpretation` |
| --- | --- |
| 1 | `rgba32_float` |
| 5 | `rgb32_float` |
| 9 | `rgba16` or `rgba16_float` |
| 15 | `rg32_float` |
| 23 | `rgba10a2` |
| 27 | `rgba8` |
| 33 | `rg16` or `rg16_float` |
| 39 | `r32_float` |
| 48 | `rg8` |
| 53 | `r16` or `r16_float` |
| 60 | `r8` |
| 70 | `bc1` |
| 73 | `bc2` |
| 76 | `bc3` |
| 79 | `bc4` or `bc4_snorm` |
| 82 | `bc5` or `bc5_snorm` |
| 90 | `bgra8` |
| 92 | `bgrx8` |
| 94 | `bc6_unsigned` or `bc6_signed` |
| 97 | `bc7` |

A **numeric FourCC** is a legacy value from 1 through 255 in the
field normally used for four characters. Here you are responsible
for the entire mapping. For example, if an exporter documents code
114 as one 32-bit float, pass `.{ .interpretation = .r32_float }`.
The test below simulates that exporter by placing 114 in the
FourCC field of a legacy header. The original file has two
four-byte texels, the same space as two 32-bit floats. Only
the exporter can establish what those eight bytes mean.

```zig
const std = @import("std");
const dds = @import("wingman").dds;

test "read a numeric FourCC from a known exporter" {
    const samples = [_]u8{ 0, 0, 0, 0, 0, 0, 128, 63 };
    const input: dds.TextureInput = .{
        .texture = .{ .width = 2, .format = .rgba8 },
        .source = .{ .payload = &samples },
    };
    var storage: [136]u8 = undefined;
    const file = try input.encodeInto(&storage, .{ .header = .legacy });
    // Replace the mask declaration with a FourCC and clear the obsolete mask fields.
    std.mem.writeInt(u32, file[80..84], 4, .little);
    std.mem.writeInt(u32, file[84..88], 114, .little);
    @memset(file[88..108], 0);
    try std.testing.expectError(error.UnsupportedFormat, dds.Container.open(file, .{}));
    const layout = (try dds.Container.open(file, .{ .interpretation = .r32_float })).layout;
    try std.testing.expectEqual(114, layout.interpretation.?.numeric_four_cc);
    try std.testing.expectEqual(dds.Format.r32_float, layout.texture.format);
}
```

For mixed input, check the optional `layout.interpretation` and
switch on its tag before reading the original number. The writer
always emits a concrete declaration, so writing the texture again
can change the header.

## Set a budget for the whole texture

Use `dds.Limits` in `OpenOptions.limits` and `WriteOptions.limits`.
Each maximum is inclusive. Setting one field leaves the others at
their defaults.

| Field | Default | What counts |
| --- | --- | --- |
| `maximum_encoded_bytes` | 256 MiB | Header, samples or blocks, and row padding |
| `maximum_extent` | 4,096 | Width and height in texels and depth in planes, each separately |
| `maximum_mip_count` | 32 | Levels per element or face, including the largest |
| `maximum_slices` | 1,048,576 | All stored planes across all elements, faces and levels |

Halve each axis down to a minimum of one at each step. Starting
at 4,096 gives at most 13 levels including the original. Increasing
the mip limit alone cannot make a longer chain valid. A volume
with depths 4, 2 and 1 uses three levels and seven planes.

The [two-element array](dds-layout.md#read-a-selected-level-from-disk)
uses two levels per element. Even a request for just one plane
checks all four planes. The six sample bytes plus the 148-byte
header fit a budget of exactly 154 bytes.

```zig
const std = @import("std");
const dds = @import("wingman").dds;

test "apply one budget to reading and writing" {
    const input: dds.TextureInput = .{
        .texture = .{ .width = 2, .array_count = 2, .mip_count = 2, .format = .r8 },
        .source = .{ .payload = &.{ 10, 30, 20, 50, 90, 70 } },
    };
    var limits: dds.Limits = .{
        .maximum_encoded_bytes = 154,
        .maximum_extent = 2,
        .maximum_mip_count = 2,
        .maximum_slices = 4,
    };
    var storage: [154]u8 = undefined;
    const file = try input.encodeInto(&storage, .{ .limits = limits });
    _ = try dds.Container.open(file, .{ .limits = limits });

    limits.maximum_slices = 3;
    try std.testing.expectError(error.LimitExceeded, input.encodedSize(.{ .limits = limits }));
    try std.testing.expectError(
        error.LimitExceeded,
        dds.Container.openSlice(file, .{}, .{ .limits = limits }),
    );
}
```

For `LimitExceeded`, check the file against each bound before
raising a limit. Budget separately for decoding blocks or
uploading to a graphics device. A compressed file can expand
substantially. See [DDS errors](dds.md#supported-declarations-and-failures)
for other failures.

## Check header details

The reader treats a zero mip count as one and normalizes unused spatial axes to one. In a
DX10 header, the extension declares the topology. A 1D declaration uses height one, and a
height flagged with `DDSD_HEIGHT` must agree. A 3D declaration uses the positive depth word
even if the legacy `DDSD_DEPTH` flag is omitted. The writer emits the applicable base flags.
The DX10 resource flag word accepts only the cube bit. The alpha word accepts values zero
through four and requires all reserved bits to be zero. [DX10 header reference](https://learn.microsoft.com/en-us/windows/win32/direct3ddds/dds-header-dxt10)

In legacy headers the cube flag must agree with the face mask. Masked formats, including A8,
compare the recognized storage and alpha flags and ignore unrelated bits. Conflicting storage
flags, such as RGB and YUV, are rejected. Writers require positive base extents and at least
one mip, with unused axes set to one. Each mip chain ends at or before 1×1×1. Admission checks
stored geometry and framing. GPU support and sample validity depend on the consumer.

[Back to DDS](dds.md) · [TextureInfo source](../src/dds/TextureInfo.zig) ·
[Format mapping](../src/dds/pixel_format.zig)
