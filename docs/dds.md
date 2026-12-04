# DDS texture containers

DirectDraw Surface (DDS) stores textures for Direct3D. It can carry individual texture samples
called texels, or compressed blocks such as BC1 and BC7. A file can hold multiple resolutions of
the same texture, called mip levels, as well as array elements, cube faces, or volume depth
planes. A depth plane is one 2D layer of samples within a volume mip.

`wingman.dds` reads and writes the container and preserves the stored sample bytes. Use its
format and row layout to pass those bytes to a GPU upload path or a separate codec. Color
interpretation, block reconstruction, and conversion between formats belong to those consumers.

## Open a complete file

`Container.open(bytes, options)` checks the header, dimensions, format, and exact payload size
without allocating. The container and its selected `MipView.data` slices borrow the immutable
file. Each view includes a span with the selected dimensions and row pitch in bytes. A BC row
contains blocks four texels high. Logical mip dimensions exclude the padding inside edge blocks.

Use `Container.openSlice` to validate the file and borrow just one plane. It returns null when
the requested coordinates are absent from a valid file. Open a container when you need its
metadata or plan several selections.

```zig
const dds = @import("wingman").dds;

pub fn basePlane(bytes: []const u8) dds.Error!?dds.Container.MipView {
    return dds.Container.openSlice(bytes, .{}, .{});
}
```

`container.layout.texture` holds a copied `TextureInfo`. Its `format` describes the stored
bytes, and `transfer` and `alpha_mode` record color and alpha declarations. An array of cubes
counts each cube as one element. The `face_mask` uses `TextureInfo.Face` bit order. Legacy
cubes may omit faces, and DX10 cubes use all six.

`container.slice(selection)` selects one plane. Coordinates default to mip zero, layer zero,
the first present cube face or the sole chain of a non-cube, and depth zero. For volumes,
`container.volumeMip(mip)` borrows the whole mip, including its consecutive depth planes.
Each axis halves between levels, rounding down and clamping to one.

Use `container.mips()` to visit mips in file order. Each entry gives its `layer`, `face`, and
`mip` coordinates and a `view` of that mip's bytes and span. A volume entry covers all planes of
the mip. The iterator carries its file position forward and returns null after the last mip.
To locate a plane within a borrowed volume mip, use `view.span.depthSlice(index)` and subtract
`view.span.offset` from the resulting file offset before indexing `view.data`.

## Read only the header

Read the first 128 bytes and call `Layout.headerSize`. If it reports 148, read the next 20 bytes
to complete the DX10 header. `Layout.inspect(header, file_size, options)` reads only the header
and retains no borrow. Pass the exact size including the header to check the expected length.
With a null size, inspection derives the expected length without checking for payload bytes.

Use `layout.slice(selection)` or `layout.volumeMip(mip)` for an individual range and
`layout.mips()` for a sequential walk. For repeated lookups, `dds.MipTable.init(layout)` measures
each mip of one chain. The table has fixed capacity and shares that geometry across every array
element and cube face. Use `table.slice(selection)` for independent queries, or select a layer and
face once with `table.chain(layer, face)`. `table.chains()` visits chains in file order. Keep the
table's state intact for every query. Chains and iterators borrow the table at its address, and
each returned `MipSpan` is a copy.

The following helper reads the header of a seekable file and returns two ranges from one chain.
The positional reads, reported length, and later reads at those offsets must refer to the same
file contents.

```zig
const std = @import("std");
const dds = @import("wingman").dds;

pub fn firstTwoMips(file: std.Io.File, io: std.Io, layer: u32)
    !?[2]dds.Layout.MipSpan
{
    var header: [148]u8 = undefined;
    const prefix = header[0..128];
    if (try file.readPositionalAll(io, prefix, 0) != prefix.len)
        return error.InvalidDds;

    const header_size = try dds.Layout.headerSize(prefix);
    if (header_size > prefix.len) {
        const extension = header[prefix.len..header_size];
        if (try file.readPositionalAll(io, extension, prefix.len) != extension.len)
            return error.InvalidDds;
    }
    const file_size = std.math.cast(usize, try file.length(io))
        orelse return error.SizeOverflow;

    const layout = try dds.Layout.inspect(header[0..header_size], file_size, .{});
    const table = dds.MipTable.init(layout);
    const chain = table.chain(layer, null) orelse return null;
    return .{ chain.mip(0).?, chain.mip(1) orelse return null };
}
```

A null `OpenOptions.row_alignment` prefers tight rows, including when tight and DWORD-aligned
rows have the same size. The reader infers DWORD padding only for an uncompressed legacy file
whose exact length matches that layout. It uses the whole footprint because the header's
pitch word can be unreliable. If only the header is available and the two footprints differ,
pass the exact length or the row alignment. An explicit power-of-two alignment can describe
raw rows in either legacy or DX10 files. Compressed rows require alignment one.

## Write supplied texture data

Build a `TextureInput` with concrete `TextureInfo` and a `source`. Supply the data in layer,
present face, mip, and depth order. Store every declared mip for each element or face, starting
with the largest. For a volume, supply every depth plane of a mip before the next mip.

Use `source.payload` when the samples already occupy one file-order byte range, starting just
after the header. Supply the exact byte count for the selected alignment, including padding.
The writer copies those bytes as supplied.

Use `source.slices` for individual planes or strided input. Each `TextureInput.Slice` borrows
little-endian texels or complete BC blocks. A row pitch of zero means tight input. The copier
reads the active bytes of each row. The overlap check protects the interval through the final
active byte, including gaps between rows. Final-row padding and trailing capacity may be omitted
or overlap the destination. A packed payload protects its entire range.
`Format.rowByteCount` and `Format.sliceByteCount` compute unpadded sizes for positive dimensions.

- `input.encodedSize(options)` validates the declarations and supplied storage and returns the
  complete file size.
- `input.encodeInto(storage, options)` writes the file prefix within the caller's buffer.
  The prefix must be disjoint from the input record, slice descriptors, and protected source
  bytes. On failure the destination is untouched.
- `input.encode(allocator, options)` returns an independent file. Free it with the same allocator.
  The caller retains ownership of the input. The writer releases any overlapping allocation
  before writing bytes.

Automatic header selection uses a legacy declaration where it can carry the requested texture.
It prefers DX10 for tight RGBA10A2 and signed and unsigned BC4 and BC5. Some legacy producers
reversed the 10:10:10:2 masks. Wingman reads the literal masks and writes the requested order
without changing the samples. Arrays, 1D textures, and sRGB require DX10. DWORD rows require a
raw legacy header, so `.row_alignment = .dword` makes automatic selection choose legacy. The slice
writer fills output row padding with zeros.

For a raw texture the writer records the base row pitch. For compressed textures the writer
records the base plane's byte count, following DirectXTex's use of the base width and height even
for volumes. Wingman derives these byte counts from the geometry when reading.
[DirectXTex header writer][dx-writer]

A DX10 header preserves the alpha mode. Older D3DX readers require the alpha mode word to be zero.
[DX10 header reference][dx10-header]

Run `zig build dds-example` to serialize and inspect a two-mip luminance texture in memory.
[Example source](../examples/dds.zig)

## Produce samples in the final buffer

`TextureOutput.init(texture, options)` prepares a reusable header and file layout. Reserve
`output.layout.file_size` bytes. Keep the plan's layout and serialization state intact. You can
write to the complete buffer using the layout's file-relative offsets.
`output.payload(storage)` gives you a slice of the bytes after the header.

Initialize every payload byte, including any row padding, then call `output.finish(storage)` on
the same buffer. It checks capacity and overlap with the plan, writes the header, and returns
the file prefix. A producer error can leave partially written samples in the buffer.

```zig
const dds = @import("wingman").dds;

pub fn produceL8(storage: []u8, samples: [7]u8) ![]u8 {
    const output = try dds.TextureOutput.init(
        .{ .width = 3, .height = 2, .mip_count = 2, .format = .l8 },
        .{ .row_alignment = .dword },
    );
    @memset(try output.payload(storage), 0);
    const base = output.layout.slice(.{}).?;
    const tail = output.layout.slice(.{ .mip = 1 }).?;
    @memcpy(storage[base.offset..][0..3], samples[0..3]);
    @memcpy(storage[base.offset + base.row_pitch ..][0..3], samples[3..6]);
    storage[tail.offset] = samples[6];
    return output.finish(storage);
}
```

The output plan reports the requested alignment. If the stored rows fit both alignments,
reopening with default options reports tight alignment even though all byte spans agree.
The [package consumer](../examples/consumer/src/main.zig) prepares a 1D array and selects one
of its mips.

## Supported declarations and failures

`dds.Format` names the stored layouts. The legacy header declares storage with a FourCC
(four-character code) or channel masks. The DX10 extension uses DXGI codes.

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

A typeless DXGI code needs a compatible concrete format from its family. A legacy numeric
FourCC from 1 to 255 needs a caller-selected format whose compatibility the caller determines.
Both overrides describe storage alone and preserve the original identifier in
`Layout.interpretation`. Writers emit concrete DXGI codes, FourCC tags, or masks.

The reader treats a zero mip count as one and normalizes unused spatial axes to one. In a
DX10 header, the extension declares the topology. A 1D declaration uses height one, and a
height flagged with `DDSD_HEIGHT` must agree. A 3D declaration uses the positive depth word
even if the legacy `DDSD_DEPTH` flag is omitted. The writer emits the applicable base flags.
The DX10 resource flag word accepts only the cube bit. The alpha word accepts values zero
through four and requires all reserved bits to be zero. [DX10 header reference][dx10-header]

In legacy headers the cube flag must agree with the face mask. Masked formats, including A8,
compare the recognized storage and alpha flags and ignore unrelated bits. Conflicting storage
flags, such as RGB and YUV, are rejected. Writers require positive base extents and at least
one mip, with unused axes set to one. Each mip chain ends at or before 1×1×1. Admission checks
stored geometry and framing. GPU support and sample validity depend on the consumer.

Default limits allow 256 MiB including the header, 4,096 texels along each planar axis or
4,096 planes in depth, and 1,048,576 stored planes across all layers, faces, mips, and depths.
The per-chain cap is 32 mips. The default extent allows at most 13 geometric levels.
Increase `dds.Limits` for larger known inputs.

| Error | Meaning |
| --- | --- |
| `InvalidDds` | Invalid framing, geometry, file length, source layout, or read alignment. |
| `UnsupportedFormat` | Unsupported declaration or writer policy. BC rows require alignment one. |
| `LimitExceeded` | A caller-selected limit is exceeded. |
| `SizeOverflow` | A required size exceeds the target's integer range or its wire field. |
| `AmbiguousRowAlignment` | Supply the file length or an explicit alignment for legacy raw rows. |
| `DestinationTooSmall` | A caller's output buffer cannot hold the complete file |
| `OverlappingStorage` | The file prefix overlaps protected input, descriptors, or the plan. |
| `OutOfMemory` | The allocating writer cannot reserve the complete file |

[Microsoft DDS format guide][dds-guide]

[dds-guide]: https://learn.microsoft.com/en-us/windows/win32/direct3ddds/dx-graphics-dds-pguide
[dx10-header]: https://learn.microsoft.com/en-us/windows/win32/direct3ddds/dds-header-dxt10
[dx-writer]: https://github.com/microsoft/DirectXTex/blob/a8e5dbf42909aeeb9fcf9c2ae399ae3c06737379/DirectXTex/DirectXTexDDS.cpp#L881-L895
