# Inspect a JPEG before decoding pixels

You can find a picture's size, precision and layout without allocating
storage for the pixels. Open the encoded bytes as a `jpeg.Source` and
read its `header`. To display the picture, pass that same source to
[the pixel decoder](jpeg.md#read-your-first-picture).

| Question | Where to look |
| --- | --- |
| How many bytes belong to this picture? | [Choose where the picture ends](#choose-where-the-picture-ends) |
| How large is the stored picture? | [Read the header](#read-the-header) |
| Why are there several scans or frames? | [Follow the components through a frame](#follow-the-components-through-a-frame) |
| What should I check before accepting a file? | [Set inspection limits](#set-inspection-limits) |

## Choose where the picture ends

A **marker** is a short code that identifies a part of a JPEG. The
start-of-image marker (SOI) opens the picture and the end-of-image
marker (EOI) closes it. Some files contain more data after EOI.

- `try jpeg.Source.open(bytes, .{})` expects exactly one complete picture.
  Use it for a standalone file.
- `try jpeg.Source.openPrefix(bytes, .{})` reads the picture at the start
  of the slice. It stops at EOI. If the JPEG starts inside another file,
  first slice to the start of the JPEG.

The test joins two pictures. The first call catches the extra data.
The second finds where the next picture starts, even with a byte limit
just large enough for the first picture.

Run these tests with the [Zig 0.17.0 package setup](../README.md#use-it-in-a-project).

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "find the second JPEG in a buffer" {
    const allocator = std.testing.allocator;
    const input: jpeg.ImageInput = .{
        .width = 1,
        .height = 1,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &.{128} } }},
    };
    const picture = try jpeg.encode.alloc(allocator, input, .{});
    defer allocator.free(picture);
    const both = try std.mem.concat(allocator, u8, &.{ picture, picture });
    defer allocator.free(both);

    try std.testing.expectError(error.TrailingData, jpeg.Source.open(both, .{}));
    const limits: jpeg.Source.Limits = .{ .maximum_encoded_bytes = picture.len };
    try std.testing.expectError(error.EncodedBudgetExceeded, jpeg.Source.open(both, limits));
    const first = try jpeg.Source.openPrefix(both, limits);
    try std.testing.expectEqual(picture.len, first.bytes.len);
    const second = try jpeg.Source.open(both[first.bytes.len..], limits);
    try std.testing.expectEqualSlices(u8, picture, second.bytes);
}
```

Both calls start at byte zero. A JPEG can have extra `0xff` bytes
before a marker, called fill bytes. `source.bytes` includes any initial
fill and the final EOI. The suffix is yours to interpret. It might
contain something other than another JPEG.

For a picture split across incoming buffers, use the
[fragment decoder](jpeg-rows.md#read-a-jpeg-in-pieces). For a file with an index of
pictures, see [`MultiPicture`](jpeg-multipicture.md).

## Read the header

`const header = source.header;` copies a `jpeg.Source.Header`. You can
keep this copy after releasing the file.

| Field | Meaning |
| --- | --- |
| `width`, `height` | Dimensions of the completed picture before any rotation requested by [Exif](exif.md#read-the-stored-orientation). |
| `precision` | Bits in each stored sample. For example, a 12-bit sample can hold a value from 0 through 4095. |
| `component_count` | Number of channels in the completed picture. Grayscale has one. |
| `first_process` | [Coding method](#identify-the-coding-method) of the first frame. Later frames can use a different method. |
| `frame_count` | Number of frame descriptions that build up this picture. |
| `scan_count` | Total number of scans across all frames. |
| `hierarchical` | True when the file declares an overall layout for a hierarchy of frames. |

A **component** is one channel of the picture. For example, YCbCr stores
brightness information in Y and two color differences in Cb and Cr.
A **frame** describes the dimensions, components and coding method.
A **scan** carries compressed data for one or more components of a frame.
A progressive JPEG can have many scans in one frame. A hierarchical
JPEG can use several frames to build a single still picture.

## Follow the components through a frame

This test writes a progressive color picture. The brightness channel
has a sample at each of the four positions. Each color difference has
just one sample for the whole square. The chosen scan order puts the
coarse information for all components together, then adds detail in
one scan per component.

```zig
const std = @import("std");
const jpeg = @import("wingman").jpeg;

test "one frame with three components and four scans" {
    const allocator = std.testing.allocator;
    const input: jpeg.ImageInput = .{
        .width = 2,
        .height = 2,
        .color = .ycbcr,
        .components = &.{
            .{
                .id = 1,
                .horizontal_sampling = 2,
                .vertical_sampling = 2,
                .samples = .{ .bytes = &.{ 20, 80, 140, 200 } },
            },
            .{ .id = 2, .samples = .{ .bytes = &.{100} } },
            .{ .id = 3, .samples = .{ .bytes = &.{150} } },
        },
    };
    const bytes = try jpeg.encode.alloc(allocator, input, .{
        .coding = .{ .dct = .{ .process = .progressive, .scans = .interleaved } },
    });
    defer allocator.free(bytes);

    const source = try jpeg.Source.open(bytes, .{});
    const header = source.header;
    try std.testing.expectEqual(jpeg.Source.Process.progressive, header.first_process);
    try std.testing.expectEqual(1, header.frame_count);
    try std.testing.expectEqual(3, header.component_count);
    try std.testing.expectEqual(4, header.scan_count);

    const brightness = source.component(0) orelse return error.MissingComponent;
    try std.testing.expectEqual(1, brightness.id);
    try std.testing.expectEqual(2, brightness.horizontal_sampling);
    try std.testing.expect(source.component(3) == null);

    var frames = source.frames();
    const frame = frames.next() orelse return error.MissingFrame;
    const blue_difference = frame.component(1) orelse return error.MissingComponent;
    try std.testing.expectEqual(2, blue_difference.id);
    try std.testing.expectEqual(1, blue_difference.vertical_sampling);
    try std.testing.expect(frames.next() == null);
}
```

### Read a component

`source.component(index)` looks in the completed picture.
`frame.component(index)` looks in one frame. Both take a zero-based
position and return a copied `Source.Component` or `null` if the
position is outside the list.

| Field | How to interpret it |
| --- | --- |
| `id` | The identifier that scans use to refer to this component. The first component above has index 0 and identifier 1. |
| `horizontal_sampling`, `vertical_sampling` | Relative sample counts along each axis, from 1 through 4. |
| `quantization_table` | Index from 0 through 3 selecting the rounding steps for frequency values. Predictive frames use zero here. |

For the width of one component, multiply the picture width by its
horizontal factor and divide by the largest horizontal factor, rounding
up. Repeat for height with the vertical factors. For example, at a width
of five, a factor of one beside a maximum of two gives three samples.
The decoder can return these [native planes](jpeg-decoding.md#read-the-stored-values)
or expand them onto a common grid for display.

### Walk a hierarchy

Each `source.frames()` starts a fresh `Source.FrameIterator`. Call
`next()` until it returns `null`. Let the iterator manage `remaining_bytes`
and `remaining_frames`. Each `Source.Frame` still borrows the source bytes
after you advance.

- `width`, `precision`, `process` and `component_count` describe this
  frame. Its `component_records` hold the original component declarations.
  Use `frame.component` to read them.
- `declared_height` preserves the value in the frame header. A Define
  Number of Lines (DNL) marker just after the first scan can supply a
  height when this field is zero or revise an earlier declaration. Use
  `source.header.height` for the final picture height.
- `expansion` is an optional `Source.Frame.Expansion`. Before a frame
  adds corrections, `horizontal` and `vertical` indicate which axes
  of the earlier image to double. A missing marker gives `null`.
  An explicit marker can leave both flags false.

### Identify the coding method

`Source.Process` describes how a frame carries its samples. In a
discrete cosine transform (DCT), each 8×8 block becomes a set of
numbers describing its average and patterns of detail. Rounding those
numbers to prescribed steps is called quantization. It can lose detail.

Sequential coding carries the block's values together. Progressive
coding can split them by frequency or refine them in later scans.
Predictive coding records differences from neighboring samples.
It can recover the original values exactly when the writer keeps all
bits. See [compression settings](jpeg-coding.md) for these choices.

Huffman and arithmetic coding are two ways to pack the resulting values
into bits. A differential frame encodes corrections to an earlier
picture in a hierarchy. The table lists the exact Zig names.

| Method | Huffman | Arithmetic |
| --- | --- | --- |
| Baseline eight-bit DCT | `.baseline` | No baseline arithmetic process |
| Sequential DCT | `.extended_sequential` | `.arithmetic_sequential` |
| Progressive DCT | `.progressive` | `.arithmetic_progressive` |
| Predictive | `.lossless` | `.arithmetic_lossless` |
| Sequential corrections | `.differential_sequential` | `.arithmetic_differential_sequential` |
| Progressive corrections | `.differential_progressive` | `.arithmetic_differential_progressive` |
| Predictive corrections | `.differential_lossless` | `.arithmetic_differential_lossless` |

The enum values match the start-of-frame marker codes in the
[JPEG-1 standard](https://www.w3.org/Graphics/JPEG/itu-t81.pdf).

## Keep the original bytes available

Keep `source` unchanged and its file bytes alive and unchanged through
the last use of any frame, iterator or borrowed metadata. Inspection
needs no allocator or cleanup. You can keep copies of the header,
individual component values and counts independently.

| `Source` field | What it contains |
| --- | --- |
| `bytes` | The complete picture slice, borrowed from your input. |
| `header` | The copied final layout. |
| `component_records` | Borrowed component declarations for the completed layout. Use `source.component`. |
| `application_span` | The range from the first application marker through the last, possibly including other data between them. Empty if absent. |
| `first_application_follows_soi` | Whether the first application marker comes immediately after SOI. The JFIF reader checks this placement. |
| `marker_count` | All markers encountered, including SOI, EOI and restart markers within scans. |
| `metadata_bytes` | Combined payload sizes of application (APP) and comment (COM) records. |

Use [metadata readers](jpeg-metadata.md) to interpret individual
records. A successful open checks the structure of frames and scans,
including the selected components. Decoding still has to check tables,
scan parameters and compressed samples.

## Set inspection limits

Pass `jpeg.Source.Limits` as the second argument to either opening call.
The default `.{}` sets four independent limits. Zero allows none of the
corresponding resource.

| Field | Default | `Source.OpenError` if exceeded |
| --- | --- | --- |
| `maximum_encoded_bytes` | 160 MiB | `EncodedBudgetExceeded` |
| `maximum_dimension` | 4,096 per axis | `DimensionBudgetExceeded` |
| `maximum_markers` | 1,048,576 | `MarkerLimitExceeded` |
| `maximum_metadata_bytes` | 1 MiB | `MetadataLimitExceeded` |

`open` checks the entire slice length before inspection. `openPrefix`
only needs room through the first EOI. The dimension limit covers frame
dimensions, the hierarchy layout and any later height declaration.
Metadata counts even when you never ask to read it. Set
[decode limits](jpeg.md#supported-processes-and-limits) separately.

| Other `Source.OpenError` | What to do |
| --- | --- |
| `TrailingData` | Check for extra bytes after EOI. Use `openPrefix` when a suffix is expected. |
| `TruncatedJpeg` | The input ended before the picture or a record was complete. Supply the missing data. |
| `InvalidJpeg` | Check for broken marker order, inconsistent dimensions or invalid component selections. |
| `UnsupportedJpeg` | The reader encountered a marker or feature it cannot handle. |
