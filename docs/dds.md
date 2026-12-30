# DDS texture containers

DirectDraw Surface (DDS) stores textures for Direct3D. A texture
can include several resolutions of an image. Each resolution is
a **mip level**, with the largest at index zero. A texture pixel
is called a **texel**.

`wingman.dds` locates and writes the stored bytes. Some files hold
individual texels. Others hold compressed blocks that need a
separate decoder or a graphics device that understands the format.

For BC1–BC7, see [how to decode a compressed mip](bc.md#decode-a-mip-from-dds-or-ktx2).

## Open a complete file

This example writes a small texture so you can run it with the
[package setup](../README.md#use-it-in-a-project). If you already
have a complete file, start at `dds.Container.open`.

The largest image is three texels wide and two high. Each texel
uses one byte of brightness (`.l8`). The writer rounds each row
up to four bytes because we requested `.dword` alignment. That
distance between row starts is called **row pitch**.

```zig
const std = @import("std");
const dds = @import("wingman").dds;

test "read two padded rows and a smaller mip" {
    const input: dds.TextureInput = .{
        .texture = .{ .width = 3, .height = 2, .mip_count = 2, .format = .l8 },
        .source = .{ .slices = &.{
            .{ .data = &.{ 20, 60, 110, 132, 173, 220 } },
            .{ .data = &.{119} },
        } },
    };
    var storage: [160]u8 = undefined;
    const file = try input.encodeInto(&storage, .{ .row_alignment = .dword });

    const container = try dds.Container.open(file, .{});
    const texture = container.layout.texture;
    try std.testing.expectEqual(.l8, texture.format);
    try std.testing.expectEqual(2, texture.mip_count);
    const base = container.slice(.{}) orelse return error.MissingBase;
    const pitch = base.span.row_pitch;
    try std.testing.expectEqual(4, pitch);
    const active = try texture.format.rowByteCount(base.span.width);
    try std.testing.expectEqualSlices(u8, &.{ 132, 173, 220 }, base.data[pitch..][0..active]);

    const small = container.slice(.{ .mip = 1 }) orelse return error.MissingMip;
    try std.testing.expectEqualSlices(u8, &.{ 119, 0, 0, 0 }, small.data);
    try std.testing.expect(container.slice(.{ .mip = 2 }) == null);
}
```

The writer adds zero bytes to fill each row. In a file from another
producer the padding may hold other values. Skip it using the pitch.

| Image | Start in the file | Visible bytes | Padding |
| --- | ---: | --- | --- |
| Mip 0, first row | 128 | 20, 60, 110 | 0 |
| Mip 0, second row | 132 | 132, 173, 220 | 0 |
| Mip 1 | 136 | 119 | 0, 0, 0 |

The first 128 bytes are the legacy header. Use the exact file
slice returned by the writer. Passing all 160 bytes of `storage`
would include 20 bytes beyond the end of this texture.

From a checkout, run `zig build dds-example` to
[inspect the same texture in file order](../examples/dds.zig).

## Choose a workflow

| What you need | Where to start |
| --- | --- |
| A single image or repeated selections | [Select a plane](dds-inspection.md#select-a-plane) |
| Every resolution of each array element or cube face | [Walk the file in order](dds-inspection.md#walk-the-file-in-order) |
| A volume or a cross section through it | [Read a volume](dds-inspection.md#read-a-volume) |
| Row sizes for texels or compressed blocks | [Count stored rows](dds-inspection.md#count-stored-rows) |
| Byte ranges without loading the whole file | [Read only the header](#read-only-the-header) |
| A file from existing texels or blocks | [Write supplied texture data](#write-supplied-texture-data) |
| Space to generate pixels directly | [Produce samples in the final buffer](#produce-samples-in-the-final-buffer) |
| Format choices, limits and errors | [Supported declarations and failures](#supported-declarations-and-failures) |

## Read only the header

Use `Layout.headerSize` to find out how many bytes to read, then
`Layout.inspect` to calculate the file offsets. Pass the exact file
length when available. Some older files need it to distinguish
tightly packed rows from padded rows.

[Find DDS images without reading the whole file](dds-layout.md)
shows how to read a thumbnail from disk, resolve row padding and
reuse a `MipTable` across cube faces.

## Write supplied texture data

Use `dds.TextureInput` when you already have the texels or
compressed blocks for every level. Supply one packed payload
or a list of planes. The writer can use your buffer or allocate
the complete file.

[Write existing texture data to DDS](dds-writing.md) walks through
row spacing, header choices, sizing and ownership.

Run `zig build dds-example` to serialize and inspect a two-mip luminance texture in memory.
[Example source](../examples/dds.zig)

## Produce samples in the final buffer

Use `dds.TextureOutput` when you generate the samples yourself.
Prepare the layout once, fill the sample bytes and padding, then
write the header into the same buffer.

[Generate a DDS file in place](dds-output.md) shows how to use
file offsets, work within the payload and reuse a plan.

## Supported declarations and failures

[Interpret DDS samples and set limits](dds-formats.md) covers
[storage formats](dds-formats.md#find-a-storage-format),
[ambiguous identifiers](dds-formats.md#resolve-an-ambiguous-format)
and [resource limits](dds-formats.md#set-a-budget-for-the-whole-texture).

`dds.Error` covers the first four failures below. Header-only
inspection can also report ambiguous padding. Writers can report
storage errors (`dds.OutputStorageError`) or allocation failure,
depending on who supplies the buffer.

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
