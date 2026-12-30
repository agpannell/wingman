# BC texture blocks

Block compression stores a texture as independent 4×4 tiles. Each texel, or texture pixel, selects
a color or component value from a small palette constructed from the block's endpoints. Use
`wingman.bc` to encode and reconstruct BC1–BC7 on the CPU.

A mip is one resolution of a texture. Run `zig build bc-example` to encode a 7×5 image and its
3×2 mip into a DDS file in memory, then decode the smaller mip. The [example](../examples/bc.zig)
supplies both resolutions. The 7×5 image needs four BC1 blocks (32 bytes). The 3×2 mip needs
one block (8 bytes), and decoding returns only its six visible texels.

## Choose a format

| `bc.Format` | Encoded bytes | Decoded texel |
| --- | ---: | --- |
| `.bc1_rgb` | 8 | RGBA8 with alpha 255 |
| `.bc1_rgba` | 8 | RGBA8 with one-bit alpha |
| `.bc2` | 16 | RGBA8 with separate four-bit alpha |
| `.bc3` | 16 | RGBA8 with a separate alpha palette |
| `.bc4_unorm` / `.bc4_snorm` | 8 | One unsigned or signed normalized red byte |
| `.bc5_unorm` / `.bc5_snorm` | 16 | Interleaved red and green with unsigned or signed normalized bytes |
| `.bc6h_ufloat` / `.bc6h_sfloat` | 16 | Interleaved RGB in native `f32` values |
| `.bc7` | 16 | RGBA8 with per-block endpoint and selector modes |

BC1 with ascending or equal endpoints uses three colors plus black. Its fourth selector yields
opaque black in `.bc1_rgb` and transparent black in `.bc1_rgba`. BC2 and BC3 use a four-color
palette for either endpoint order, with alpha reconstructed independently.
BC7 decoding returns the stored color even where alpha is zero. Its reserved mode produces
transparent black.

## Decode one block

For byte layouts, call `bc.decodeBlock(format, encoded, destination)` with the first
`format.encodedBlockByteCount()` encoded bytes and room for sixteen texels. The texels are packed
in row-major order without padding. `format.decodedTexelLayout().byteCount()` gives the byte
count per texel. The block inputs use little-endian fields and can start on any byte boundary.

The operation allocates nothing. The used prefixes must be disjoint. On error the destination is
untouched, and success leaves spare capacity untouched. Each decode function returns
`error.UnsupportedFormat` when the format requires the other output type.

BC1–BC3 expand RGB565 endpoints by repeating high bits. Across BC1–BC5, unsigned interpolation
truncates and signed interpolation rounds to the nearest code. Signed normalized components are
two's-complement bytes. Reinterpret each as `i8` and divide by 127 in floating point to obtain
a value in −1..1. A stored endpoint of −128 becomes −127 before comparison and interpolation.
These integer rules define Wingman's byte output. Other decoders can round interpolants
differently. The Khronos specification also leaves endpoint ordering implementation-dependent
for the stored pair (−127, −128). Wingman treats that pair as equal and uses the palette with
explicit extrema.

### BC6H floating-point output

Call `bc.decodeBlockF32(format, encoded, destination)` with a 16-byte block and a slice with room
for 48 `f32` samples. Each texel contributes red, green and blue in that order. Both BC6H
variants reconstruct all fourteen modes, with reserved mode prefixes returning zero RGB.
Signed reconstruction follows Direct3D 11.3. Small negative values that scale to zero produce
positive zero. Binary16 subnormals widen exactly, and the signed format can produce negative
infinity. The output preserves these values for the caller's HDR processing.

## Decode a raster

`bc.EncodedImage` borrows the encoded data. Supply the logical width and height in texels and
the stored format. Each encoded row contains `ceil(width / 4)` complete blocks. Set
`block_row_pitch` to the byte distance between these rows, or leave it at zero for tightly
packed blocks. Keep the used source bytes immutable through the call. The decoder reconstructs
each complete block and copies only texels inside the logical image.

- Use `decodeInto` for caller-owned storage and `decodeAlloc` for a tightly packed raster.
  Release the latter with `deinit` and the original allocator.
- Pass `u8` for byte formats and `f32` for BC6H. The destination row pitch is in component
  samples, with zero selecting `width * format.decodedTexelLayout().componentCount()`. For example,
  padded RGBA8 rows may use a pitch greater than `4 * width` bytes.
- Use `encodedByteCount` and `decodedSampleCount` to size buffers from geometry. Both include
  padding between rows and end at the last block or texel of the final row. The decode checks
  backing storage and the configured limits on extent, bytes and blocks before work begins.
  The used input and output spans must be disjoint. Success preserves destination row padding
  and spare capacity.

Pass `null` for synchronous decoding or supply an existing `std.Io` provider for bounded jobs.
Keep the provider valid and the destination exclusive to the decoder until return.
`decodeInto` leaves the entire destination untouched on error. It checks cancellation before
publishing and finishes reconstruction if a request arrives during publication.
On cancellation, `decodeIntoPartial` can leave any set of completed blocks visible.
It preserves row padding and spare capacity. Retry the entire image if you need a complete result.
`decodeAlloc` can also stop between batches, releasing its unpublished output.
Every submitted job retires before the call returns.

## Encode one block

Pass sixteen row-major texels to `bc.encodeBlock`, using the selected format's decoded byte
layout from the table above. BC4 uses one byte per texel and BC5 uses two. Both accept
signed codes in the same two's-complement representation returned by decoding. The writer
treats −128 and −127 as the same signed component value.

- `.bc1_rgb` ignores input alpha. `.bc1_rgba` makes alpha below `alpha_threshold` transparent
  and excludes those texels from color fitting. The cutoff defaults to 128. A cutoff of zero
  keeps every texel opaque.
- BC2 rounds alpha to the nearest multiple of 17. BC3 fits a separate alpha palette. Both fit
  RGB independently of alpha and preserve the caller's choice of alpha association.
- BC7 fits RGBA8 with equal weights for all four components, including RGB where alpha is zero.
  A uniform BC7 tile reconstructs each RGBA byte exactly. On other tiles, fitting can change
  alpha even when every input texel is opaque.

For BC6H, pass 48 native `f32` RGB samples to `bc.encodeBlockF32`. Unsigned BC6H accepts
finite samples from 0 through 65504. Signed BC6H accepts finite samples from −65504 through
65504. Either zero sign is valid. BC6H scores candidates by squared error in the supplied numeric
RGB values, with equal weights for the three channels. The encoded blocks reconstruct finite
values. When every texel has the same RGB bit patterns, the encoder selects the nearest finite
half-float value for each channel.

Both block functions require disjoint used prefixes. They allocate nothing, preserve the
destination on error and leave spare capacity untouched on success.

## Encode a raster

Fill a `bc.TexelImage` with the logical dimensions and the matching `samples` variant, such as
`.rgba8` for BC7 or `.rgb_f32` for BC6H. The source row pitch is in component samples, with
zero selecting tight rows. For example, tight BC6H rows have a pitch of `3 * width` samples.
`encodedByteCount` sizes the output from geometry. Give `encodeInto` a byte pitch between
block rows, or zero for tight output. The result zeroes padding between block rows and ends after the
final block. `encodeAlloc` returns tight block rows. Free that slice through its original
allocator.

For example, a 3×5 BC6H image needs nine `f32` samples per texel row and two 16-byte blocks.
With a source pitch of ten samples, the required span is 49 samples (`4 * 10 + 9`).
With a block row pitch of 20 bytes, `image.encodedByteCount(.bc6h_ufloat, 20)` returns 36.
Encoding clears the four bytes between blocks. Decoding back into padded rows leaves the
unused sample in each row untouched.

Only logical texels count toward fitting, even when the last block is partial. The encoder
replicates outermost texels to fill the unused selector positions. Raster admission validates
all logical BC6H samples before allocation or output publication. It also checks layout,
disjoint storage and the configured resource and work limits.

`encodeInto` and `encodeIntoPartial` use the same publication rules as their decode counterparts.
If `encodeIntoPartial` returns `Canceled`, completed blocks can appear in any order. The encoder
clears gaps between block rows only on success. Spare capacity remains untouched in either case.
`encodeAlloc` can cancel between batches and releases unpublished storage once jobs retire.

### Search effort and work limits

The default `.balanced` search adds endpoint refits and tries ranked partitions for BC6H and
BC7. Use `.fast` for less work or `.refined` for a wider search. Each tier retains the
lower-effort candidates under the sum of squared component errors and writes the same number of
bytes.

`blockEncodeWorkUnits` gives the conservative reservation for one stored block. The reservation
stays the same if fitting finishes early.

| Format | `.fast` | `.balanced` | `.refined` |
| --- | ---: | ---: | ---: |
| BC6H | 8,192 | 1,048,576 | 16,777,216 |
| BC7 | 8,192 | 524,288 | 4,194,304 |

Use `image.encodeWorkUnits(format, effort)` to calculate the total for a `bc.TexelImage`.
It counts clipped edge blocks in full and ignores row padding. The calculation uses only
the dimensions, format and effort. Encoding still checks the samples and storage limits.

The default budget of 1,073,741,824 units admits 1,024 balanced or 64 refined BC6H blocks.
At refined effort, a 32×32 image fits that budget. Increasing the width to 33 adds a ninth
block column, bringing the total to 72.
For a larger offline encode, compare the required work with your application's limit before
raising `fitting.maximum_work_units` in `bc.TexelImage.EncodeOptions`. For a single block, set
`maximum_work_units` directly in `bc.EncodeOptions`. Both paths return `WorkBudgetExceeded`
before writing output if the reservation exceeds that setting.

## Decode a mip from DDS or KTX2

For DDS, use `dds.Container.slice` to select one mip, array element, cube face or depth plane. Use
the selected span's logical dimensions and row pitch with its borrowed `data`. Choose the BC
format from the DDS declarations and the application's alpha policy. [DDS guide](dds.md)

For a 2D KTX2 texture with one face, no array layers and no supercompression,
`ktx2.Container.level` provides one tightly packed mip. Mip zero has the header's dimensions.
For later mips, halve each axis at each level, with a minimum of one texel. Choose the BC
interpretation from the Vulkan format or descriptor. For example, `VK_FORMAT_BC1_RGBA_UNORM_BLOCK`
uses `.bc1_rgba`. For arrays, cubes and volumes, first locate the intended plane within the
level. Apply transfer functions and any additional interpretation to the reconstructed samples.
[KTX2 guide](ktx2.md) · [Vulkan formats](https://docs.vulkan.org/refpages/latest/refpages/source/VkFormat.html)

[Block API](../src/bc.zig) · [Raster input](../src/bc/TexelImage.zig) · [Raster decode](../src/bc/EncodedImage.zig)

The wire formats are defined in
[Khronos Data Format chapters 18–20](https://registry.khronos.org/DataFormat/specs/1.3/dataformat.1.3.html#S3TC)
and [Direct3D 11.3 section 19.5](https://microsoft.github.io/DirectX-Specs/d3d/archive/D3D11_3_FunctionalSpec.htm).
