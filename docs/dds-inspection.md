# Select images from a DDS file

A **plane** is one two-dimensional image at one resolution. In a
cube map it can be one face. In a volume it can be a cross section
at a particular depth. DDS lets you borrow the stored bytes of a
single plane without copying the rest of the file.

Start with the [padded texture example](dds.md#open-a-complete-file)
if you want to see how the bytes in a row relate to its texels.

## Identify the shape

Read `container.layout.texture` to see how the images fit together.
Its `dimension` field (`dds.TextureInfo.Dimension`) counts spatial
axes. For example, an array of ten flat images has `dimension`
`.two` and `array_count` 10.

| Dimension | One texture | Axes used at the largest level |
| --- | --- | --- |
| `.one` | A line, such as a color lookup table | `width`, with `height` and `depth` set to one |
| `.two` | An image or a cube map | `width` and `height`, with `depth` set to one |
| `.three` | A volume made of depth planes | `width`, `height` and `depth` |

An array stores several independent textures of the same shape.
Its `array_count` stays fixed at every resolution. In a volume,
`depth` shrinks with each smaller level until it reaches one.
A volume has one array element. `mip_count` includes the
largest level and counts resolutions per texture or face.

A cube map stores views looking outward in different directions.
Each view is a square image. `face_mask` is zero for a texture
without faces. Otherwise one bit per direction records which
views are present. `dds.TextureInfo.Face` gives the file order
`.positive_x`, `.negative_x`, `.positive_y`, `.negative_y`,
`.positive_z`, `.negative_z`. Skip missing directions when
walking a legacy cube.

For a complete cube set `face_mask` to `dds.TextureInfo.all_faces`.
DX10 requires all six faces. For a partial legacy cube combine
individual `face.bit()` values with `|`, as in the
[two-face example](dds-layout.md#reuse-level-sizes-across-faces).

## Select a plane

Use `dds.Container.openSlice(file, selection, options)` for one lookup.
For several lookups, call `dds.Container.open(file, options)` once,
then use `container.slice(selection)`. Both opening calls check the
complete legacy or DX10 file, including its exact length, without
allocating. Pass `.{}` for the default `dds.OpenOptions`.

There are three possible outcomes for `openSlice`.

- A `dds.Container.MipView` gives you the selected plane.
- `null` means the file passed validation but the selection is absent.
- A [`dds.Error`](dds.md#supported-declarations-and-failures) means
  the file failed validation or exceeded a limit. Even a request
  for the first plane requires a complete file.

The fields of `dds.Layout.SliceSelection` are independent. Start
with `.{}` for the first stored plane and set just the coordinates
you need.

| Field | What it selects |
| --- | --- |
| `mip` | Resolution, starting at zero for the largest. |
| `layer` | Array element, starting at zero. In an array of cube maps this counts whole cubes. A volume uses zero. |
| `face` | A `dds.TextureInfo.Face` such as `.positive_x`. The default `null` picks the first present cube face or the ordinary image for a non-cube. |
| `depth_slice` | Plane within the chosen volume mip. Use zero for other textures. |

`container.data` borrows the complete file. `container.layout` holds
a copy of the checked geometry and offsets. Its `texture` field is
a `dds.TextureInfo` describing the dimensions, `format`, color
`transfer` and `alpha_mode`. See [how to interpret these fields](dds-formats.md).
Leave the container and layout fields unchanged. You can keep a
view or iterator after the container goes out of scope as long as
the original bytes stay alive and unchanged.

## Walk the file in order

A **mip chain** is the sequence of resolutions from largest to
smallest for one array element or face. DDS stores a complete
chain before starting the next one. A [KTX2 level](ktx2-inspection.md#read-a-complete-level)
groups all the layers and faces at the same resolution together.

Take the same two layers and two resolutions as the
[KTX2 array example](ktx2-writing.md#package-two-layers-at-two-resolutions).
The DDS payload puts the smaller value for layer zero directly
after its two larger values.

| File order | Layer | Mip | Bytes |
| ---: | ---: | ---: | --- |
| 1 | 0 | 0 | 10, 30 |
| 2 | 0 | 1 | 20 |
| 3 | 1 | 0 | 50, 90 |
| 4 | 1 | 1 | 70 |

```zig
const std = @import("std");
const dds = @import("wingman").dds;

test "select a layer and walk both mip chains" {
    const input: dds.TextureInput = .{
        .texture = .{ .width = 2, .array_count = 2, .mip_count = 2, .format = .r8 },
        .source = .{ .payload = &.{ 10, 30, 20, 50, 90, 70 } },
    };
    var storage: [160]u8 = undefined;
    const file = try input.encodeInto(&storage, .{});
    const selection: dds.Layout.SliceSelection = .{ .layer = 1, .mip = 1 };
    const small = try dds.Container.openSlice(file, selection, .{});
    const plane = small orelse return error.MissingImage;
    try std.testing.expectEqualSlices(u8, &.{70}, plane.data);
    try std.testing.expect(try dds.Container.openSlice(file, .{ .layer = 2 }, .{}) == null);
    try std.testing.expectError(
        error.InvalidDds,
        dds.Container.openSlice(file[0 .. file.len - 1], .{}, .{}),
    );

    const container = try dds.Container.open(file, .{});
    var mips = container.mips();
    for ([_]u8{ 10, 20, 50, 70 }, 0..) |first, index| {
        const entry = mips.next() orelse return error.MissingMip;
        try std.testing.expectEqual(index / 2, entry.layer);
        try std.testing.expectEqual(index % 2, entry.mip);
        try std.testing.expect(entry.face == null);
        try std.testing.expectEqual(first, entry.view.data[0]);
    }
    try std.testing.expect(mips.next() == null);
}
```

Each `mips()` call starts a fresh `Container.MipIterator`. Let
`next()` manage its `internal` state. Each `MipIterator.Entry` gives
the `layer`, `face`, `mip` and a `view` of the stored bytes.
Advancing leaves earlier views valid. After the last entry, `next`
returns `null`.

To [move this array into KTX2](texture-layout.md#move-a-texture-array-from-dds-to-ktx2),
group the images by mip level. Both large images go together, followed
by both previews in the writer's input.

For cube maps, the iterator visits each layer's present faces in
+X, −X, +Y, −Y, +Z, −Z order. Each face has its own mip chain.
The `face_mask` bits follow `TextureInfo.Face` order. Legacy cubes
may omit faces. DX10 cubes have all six.

## Read a volume

Imagine two 2 × 2 images stacked front to back. Together they form
a volume with depth two. At the next mip, each dimension halves,
rounding down to at least one. That leaves a single 1 × 1 plane.

Use `slice` for one plane. For the entire stack at one resolution,
use `volumeMip(mip)` or take the `view` from the mip iterator.
`volumeMip` returns `null` for non-volume textures and absent mips.

```zig
const std = @import("std");
const dds = @import("wingman").dds;

test "locate the back plane in a volume and in the file" {
    const input: dds.TextureInput = .{
        .texture = .{
            .dimension = .three,
            .width = 2,
            .height = 2,
            .depth = 2,
            .mip_count = 2,
            .format = .r8,
        },
        .source = .{ .payload = &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9 } },
    };
    var storage: [160]u8 = undefined;
    const file = try input.encodeInto(&storage, .{});
    const container = try dds.Container.open(file, .{});
    const stack = container.volumeMip(0) orelse return error.MissingVolume;
    const back = container.slice(.{ .depth_slice = 1 }) orelse return error.MissingPlane;
    try std.testing.expectEqual(2, stack.span.depth);
    try std.testing.expectEqual(1, back.span.depth);
    try std.testing.expectEqualSlices(u8, &.{ 5, 6, 7, 8 }, back.data);

    const span = stack.span.depthSlice(1) orelse return error.MissingPlane;
    const start = span.offset - stack.span.offset;
    try std.testing.expectEqual(4, start);
    try std.testing.expectEqualSlices(u8, back.data, stack.data[start..][0..span.byte_count]);
    try std.testing.expectEqualSlices(u8, back.data, file[span.offset..][0..span.byte_count]);
    try std.testing.expect(container.slice(.{ .mip = 1, .depth_slice = 1 }) == null);
}
```

A `Container.MipView` pairs a borrowed `data` slice with a copied
`Layout.MipSpan`. Its `offset` always counts bytes from the start
of the **file**. The first byte of `stack.data` is already at
`stack.span.offset`. Subtract that offset to index the stack.
`depthSlice(index)` returns another span with a file offset or
`null` if the plane is absent.

## Count stored rows

A span's `width` and `height` describe visible texels. `depth` counts
planes. `row_pitch` counts bytes between stored row starts, including
padding. `byte_count` includes all planes and padding in the view
and equals `view.data.len`.

For an uncompressed plane, the start of row `y` in `view.data` is
`y * view.span.row_pitch`. Use `format.rowByteCount(width)` for the
active bytes in that row. Do not assume that the next row starts
immediately after them.

Use `format.isBlockCompressed()` to check whether rows store blocks.
In a block-compressed (BC) format, each stored row covers up to
four rows of texels. A partial edge block still
takes a full block's worth of space. For a 5 × 6 BC1 texture,
two blocks across and two down occupy 32 bytes.

```zig
const std = @import("std");
const dds = @import("wingman").dds;

test "measure the block rows of a BC1 plane" {
    const format: dds.Format = .bc1;
    try std.testing.expect(format.isBlockCompressed());
    try std.testing.expectEqual(8, format.unitByteCount());
    try std.testing.expectEqual(2, format.axisUnitCount(6));
    try std.testing.expectEqual(16, try format.rowByteCount(5));
    try std.testing.expectEqual(32, try format.sliceByteCount(5, 6));
}
```

`axisUnitCount` converts a width or height to a number of texels or
blocks. Depth already counts planes. `unitByteCount` gives the size
of one texel or block. `sliceByteCount` counts the unpadded bytes
in one plane. `rowByteCount` and `sliceByteCount` return `Format.SizeError`
for a zero dimension (`InvalidDds`) or a result too large for the
target (`SizeOverflow`).

[Find images from the header](dds-layout.md) · [Back to DDS](dds.md) ·
[Container source](../src/dds/Container.zig) ·
[Layout source](../src/dds/Layout.zig)
