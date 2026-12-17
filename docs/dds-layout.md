# Find DDS images without reading the whole file

Suppose you need a thumbnail from the second image in a texture
array. Each image can have several resolutions, called mip levels.
If the file includes a small enough level, you can read just its
bytes. A `dds.Layout` tells you where they start and how many
to read. You still need to interpret them in the stored format.

## Read a selected level from disk

Read the first 128 bytes. `Layout.headerSize` checks the signature
and header size fields and tells you whether to read another 20
bytes for the DX10 extension. A short or malformed prefix gives
`InvalidDds`, the only member of `Layout.HeaderSizeError`.

Pass the complete header and the file length in bytes to
`Layout.inspect`. It checks the texture description and compares
the predicted size with the length you supply. Keep the file
unchanged between reading the header, measuring the file and
using the offsets.

This test writes the [two-element array](dds-inspection.md#walk-the-file-in-order)
to disk. Each element has two samples at full size and one at half
width. After the 148-byte header and the first three samples, the
second element starts at byte 151. Its smaller level starts at 153.

```zig
const std = @import("std");
const dds = @import("wingman").dds;

fn firstTwoMips(file: std.Io.File, io: std.Io, layer: u32) !?[2]dds.Layout.MipSpan {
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
    const file_size = std.math.cast(usize, try file.length(io)) orelse return error.SizeOverflow;

    const layout = try dds.Layout.inspect(header[0..header_size], file_size, .{});
    const table = dds.MipTable.init(layout);
    const chain = table.chain(layer, null) orelse return null;
    return .{ chain.mip(0) orelse return null, chain.mip(1) orelse return null };
}

test "read one sample from the second array element" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const input: dds.TextureInput = .{
        .texture = .{ .width = 2, .array_count = 2, .mip_count = 2, .format = .r8 },
        .source = .{ .payload = &.{ 10, 30, 20, 50, 90, 70 } },
    };
    var storage: [160]u8 = undefined;
    const bytes = try input.encodeInto(&storage, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "sample.dds", .data = bytes });
    const file = try tmp.dir.openFile(io, "sample.dds", .{});
    defer file.close(io);

    const spans = (try firstTwoMips(file, io, 1)) orelse return error.MissingMip;
    try std.testing.expectEqual(151, spans[0].offset);
    const small = spans[1];
    try std.testing.expectEqual(153, small.offset);
    var pixel: [1]u8 = undefined;
    try std.testing.expectEqual(pixel.len, small.byte_count);
    try std.testing.expectEqual(pixel.len, try file.readPositionalAll(io, &pixel, small.offset));
    try std.testing.expectEqual(70, pixel[0]);
}
```

The helper needs a seekable file. It returns `null` for an absent
layer or level and propagates read and inspection errors. Check the
number of bytes read even after a successful lookup. A file can end
before the requested range is complete.

## Resolve row padding

Some older writers round each row up to a multiple of four bytes
(a DWORD). The header's reported distance between rows can be
unreliable. Wingman compares the sizes of the entire layouts.

Consider a 3×2 image with one byte per sample and a second level
of 1×1. The legacy header occupies 128 bytes.

| Rows | First level | Second level starts at | Total bytes |
| --- | --- | --- | --- |
| Tight | 2 × 3 bytes | 134 | 134 + 1 = 135 |
| DWORD | 2 × 4 bytes | 136 | 136 + 4 = 140 |

```zig
const std = @import("std");
const dds = @import("wingman").dds;

test "resolve padding from the length of the whole DDS file" {
    const input: dds.TextureInput = .{
        .texture = .{ .width = 3, .height = 2, .mip_count = 2, .format = .l8 },
        .source = .{ .slices = &.{
            .{ .data = &.{ 20, 60, 110, 132, 173, 220 } },
            .{ .data = &.{119} },
        } },
    };
    var storage: [160]u8 = undefined;
    const file = try input.encodeInto(&storage, .{ .row_alignment = .dword });
    const header = file[0..128];
    try std.testing.expectError(error.AmbiguousRowAlignment, dds.Layout.inspect(header, null, .{}));
    const tight = try dds.Layout.inspect(header, null, .{ .row_alignment = 1 });
    try std.testing.expectEqual(135, tight.file_size);
    try std.testing.expectEqual(134, tight.slice(.{ .mip = 1 }).?.offset);

    const padded = try dds.Layout.inspect(header, file.len, .{});
    try std.testing.expectEqual(140, padded.file_size);
    try std.testing.expectEqual(136, padded.slice(.{ .mip = 1 }).?.offset);
    try std.testing.expectError(error.InvalidDds, dds.Layout.inspect(header, 139, .{}));
}
```

With a `null` length, `file_size` is a prediction. The tight
calculation above succeeds even though those offsets would read
the wrong bytes. Supply `OpenOptions.row_alignment` only when
you know the writer's convention. `Layout.InspectError` includes
[`dds.Error`](dds.md#supported-declarations-and-failures) and
`AmbiguousRowAlignment` for the case where both sizes are possible.

Automatic detection prefers tight rows (alignment one) if both
sizes match. It infers DWORD padding only for uncompressed legacy
files. For raw legacy or DX10 rows you can specify any nonzero
power of two in bytes. Other values give `InvalidDds`. Compressed
blocks require alignment one and reject larger powers of two with
`UnsupportedFormat`.

## Choose how to look up ranges

You can also copy `Container.layout` or `TextureOutput.layout`.
The layout retains no file bytes. Leave its fields and the
`internal` state of tables and iterators intact.

- `texture` describes the dimensions and concrete sample format.
  If you supplied a format for an ambiguous identifier,
  `interpretation` preserves the original number as
  `Layout.Interpretation.typeless_dxgi` or `.numeric_four_cc`.
  Otherwise it is `null`.
- `header_size` is the offset of the first sample or block.
  `chain_bytes` counts all levels of one array element or one
  stored cube face, including depth planes and padding.
- `row_alignment` is the multiple used to round up a row.
  Read the actual distance between rows from `Layout.MipSpan.row_pitch`.
  Each span's `offset` counts from the start of the file and
  `byte_count` includes padding.

For one [plane](dds-inspection.md#select-a-plane), pass a
`Layout.SliceSelection` to `layout.slice`. For a whole
[volume level](dds-inspection.md#read-a-volume), use
`layout.volumeMip(mip)`. It returns `null` for a non-volume.
Both lookups return `null` for missing coordinates.

For one pass, `layout.mips()` returns an independent
`Layout.MipIterator`. Each `next()` gives a `Layout.MipIterator.Entry`
with `layer`, `face`, `mip` and `span`. A volume entry includes all
planes at that resolution. Iteration ends at `null`.

## Reuse level sizes across faces

A cube can store the same set of resolutions for several viewing
directions. `dds.MipTable.init(layout)` measures one chain and
reuses those sizes across faces and array elements. The table has
fixed capacity and needs no allocator. `table.layout()` returns a
copy of the original layout. `table.slice` and `table.volumeMip`
take the same arguments as the layout methods.

This legacy cube stores just two faces. Each occupies five bytes.
The second face follows the first immediately, with no space
reserved for missing directions.

```zig
const std = @import("std");
const dds = @import("wingman").dds;

test "visit just the stored cube faces" {
    const Face = dds.TextureInfo.Face;
    const input: dds.TextureInput = .{
        .texture = .{
            .width = 2,
            .height = 2,
            .mip_count = 2,
            .format = .l8,
            .face_mask = Face.positive_y.bit() | Face.negative_z.bit(),
        },
        .source = .{ .payload = &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 } },
    };
    var storage: [160]u8 = undefined;
    const file = try input.encodeInto(&storage, .{});
    const layout = (try dds.Container.open(file, .{})).layout;
    const table = dds.MipTable.init(layout);
    try std.testing.expectEqual(5, table.layout().chain_bytes);
    try std.testing.expect(table.chain(0, .positive_x) == null);
    try std.testing.expectEqual(Face.positive_y, table.chain(0, null).?.face().?);

    var chains = table.chains();
    var levels = layout.mips();
    for ([_]Face{ .positive_y, .negative_z }) |face| {
        const chain = chains.next().?;
        try std.testing.expectEqual(face, chain.face().?);
        try std.testing.expectEqual(0, chain.layer());
        for (0..2) |index| {
            const mip: u32 = @intCast(index);
            const entry = levels.next().?;
            try std.testing.expectEqual(entry.span, chain.mip(mip).?);
            try std.testing.expectEqual(entry.span, chain.slice(mip, 0).?);
        }
    }
    try std.testing.expect(chains.next() == null);
    try std.testing.expect(levels.next() == null);
    const last = table.slice(.{ .face = .negative_z, .mip = 1 }).?;
    try std.testing.expectEqual(10, file[last.offset]);
}
```

Use `table.chain(layer, face)` for one `MipTable.Chain` or
`table.chains()` for a `MipTable.ChainIterator`. Its `next()`
visits each layer's stored faces in file order, then returns
`null` when all layers are exhausted. A `null` face selects the
first stored face. For a non-cube use `null` and expect `face()`
to return `null`. `layer()` gives the zero-based array index.

`chain.mip(level)` covers the whole level. `chain.slice(level, depth_slice)`
selects one plane. Missing chains, levels or planes give `null`.
Keep the table alive at the same address while using its chains or
iterators. The spans are copies, so `firstTwoMips` can return them
after its local table goes out of scope.

[Back to DDS](dds.md) · [Layout source](../src/dds/Layout.zig) ·
[MipTable source](../src/dds/MipTable.zig)
