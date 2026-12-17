# Write an animated PNG

To make an animated PNG (APNG), choose the size of the picture and
describe what changes at each step. The whole picture is the **canvas**.
Each **frame** supplies a rectangle of pixels, its position on the canvas
and how long the viewer should display it.

Start with whole pictures if you have them. Set each frame to the size
of the canvas and leave its position at zero. If only a small area
changes, you can supply just that rectangle. You choose the rectangles
and the encoder saves them in order.

| What you need | Where to start |
| --- | --- |
| A file you can save or send | [Write frames in order](#write-frames-in-order) with `png.encode.animation.alloc`. |
| A different preview for still viewers | [Choose a poster](#choose-a-poster) in `png.AnimationInput`. |
| A reusable destination | [Plan the buffers](#plan-the-buffers) with `png.encode.animation.requirements`. |
| A way to check the result | [Inspect the controls or play the animation](png-playback.md). |

## Write frames in order

This is the [three-frame playback example](png-playback.md#play-two-pixels-through-three-frames)
from the writer's side. Start with two blue pixels. Tint the left one
purple by drawing half-opaque red over it. Before drawing solid red on
the right, restore the original blue on the left.

Run the examples with the [Zig 0.17.0 package setup](../README.md#use-it-in-a-project).

```zig
const std = @import("std");
const png = @import("wingman").png;

test "write a blue background and two small changes" {
    const allocator = std.testing.allocator;
    const blue = [_]u8{ 0, 0, 255, 255 };
    const delay: png.FrameControl.Delay = .{ .numerator = 1, .denominator = 10 };
    const frames = [_]png.AnimationInput.Frame{
        .{
            .width = 2,
            .height = 1,
            .samples = .{ .packed_bytes = .{ .bytes = &(blue ++ blue) } },
            .delay = delay,
        },
        .{
            .width = 1,
            .height = 1,
            .samples = .{ .packed_bytes = .{ .bytes = &.{ 255, 0, 0, 128 } } },
            .delay = delay,
            .blend = .over,
            .dispose = .previous,
        },
        .{
            .width = 1,
            .height = 1,
            .x = 1,
            .samples = .{ .packed_bytes = .{ .bytes = &.{ 255, 0, 0, 255 } } },
            .delay = delay,
        },
    };
    const input: png.AnimationInput = .{
        .width = 2,
        .height = 1,
        .color_type = .rgba,
        .bit_depth = 8,
        .frames = &frames,
        .play_count = 2,
    };
    const bytes = try png.encode.animation.alloc(allocator, input, .{});
    defer allocator.free(bytes);

    const source = try png.AnimationSource.open(bytes, .{});
    try std.testing.expect(source.default_is_frame);
    try std.testing.expectEqual(3, source.frame_count);
    try std.testing.expectEqual(2, source.play_count);
    try std.testing.expectEqual(4, source.total_frame_pixels);
}
```

The file stores four pixels across the three frames. A viewer draws
two pixels on screen at every step. Playing the sequence twice takes
six tenths of a second at the requested speed. The file stores the
sequence just once.

`alloc(allocator, input, options)` uses one allocator for the finished
file and temporary work. For separate allocators, use
`png.encode.animation.allocWithScratch(output_allocator, scratch_allocator, input, options)`.
Both functions compress each picture to measure it, then compress again
to fill an exact-sized allocation. Free the result with the output
allocator. Temporary storage is released before return.

### Describe the canvas

`png.AnimationInput` borrows all the frame descriptions and pixel data.
Keep them, the palette, transparency and any metadata alive and unchanged
throughout encoding. The finished allocation is independent of the input.

| Field | What to supply |
| --- | --- |
| `width`, `height` | Canvas dimensions in pixels, each from 1 through 2147483647. |
| `color_type`, `bit_depth` | One [sample layout](png-encoding.md#describe-the-rows) shared by all frames and any poster. |
| `palette`, `transparency` | The same [palette and transparency choices](png-encoding.md#pack-palette-indices-and-skip-padding) as a still PNG. Defaults are an empty palette and `.none`. |
| `frames` | A nonempty slice of `png.AnimationInput.Frame` in display order. |
| `poster` | Optional full-canvas samples for a still viewer. The default is `null`. |
| `play_count` | Number of complete plays, up to 2147483647. The default zero repeats indefinitely. |

### Describe one frame

Each `AnimationInput.Frame` has its own rows and display instructions.
The encoder preserves the supplied colors and controls. The viewer
combines the rectangles during playback.

| Field | What to supply |
| --- | --- |
| `width`, `height` | Positive rectangle dimensions in pixels. The entire rectangle must fit on the canvas. |
| `x`, `y` | Distance from the left and top edges of the canvas, both zero by default. |
| `samples` | The rectangle's own `png.Samples`. Count stride in bytes for `.packed_bytes` or in 16-bit values for `.words`. |
| `delay` | A required `png.FrameControl.Delay`. A numerator of 1 and denominator of 10 means one tenth of a second. A zero denominator means hundredths. |
| `blend` | Replace the rectangle with `.source` (default) or mix with the existing pixels using `.over`. |
| `dispose` | Before drawing the next frame, keep the result with `.none` (default), clear the rectangle with `.background` or restore what was underneath with `.previous`. |

Supply color values before multiplication by alpha. To erase an area,
draw transparent pixels with `.source`. To reveal the old picture through
a partially transparent overlay, use `.over`. See
[frame controls](png-playback.md#read-the-frame-controls) for the timing
of each operation.

## Choose a poster

A still PNG viewer shows the default image, stored in IDAT image data
chunks. Choose where that image comes from before planning the buffers.

| `poster` | Default image | Animation frames |
| --- | --- | --- |
| `null` | Frame zero supplies IDAT and must cover the canvas at (0, 0). | The remaining frames use fdAT frame data chunks. |
| Full-canvas samples | The poster supplies IDAT. | Every frame uses fdAT. Even frame zero can be a small rectangle. |

A separate poster is outside the play sequence. The player starts on
transparent black. If you want a background throughout the animation,
draw it in the first frame and keep it with `.dispose = .none`.

## Plan the buffers

This test places a red pixel on the right of a two-pixel canvas. Without
a poster the first frame is too small. Adding a white poster makes it
valid. We can now use `into` to compress each picture once.

```zig
const std = @import("std");
const png = @import("wingman").png;

test "reserve storage for a poster and a smaller first frame" {
    const allocator = std.testing.allocator;
    const white: [8]u8 = @splat(255);
    var input: png.AnimationInput = .{
        .width = 2,
        .height = 1,
        .color_type = .rgba,
        .bit_depth = 8,
        .frames = &.{.{
            .width = 1,
            .height = 1,
            .x = 1,
            .samples = .{ .packed_bytes = .{ .bytes = &.{ 255, 0, 0, 255 } } },
            .delay = .{ .numerator = 5, .denominator = 0 },
        }},
        .play_count = 1,
    };
    const writer = png.encode.animation;
    try std.testing.expectError(error.InvalidDefaultFrame, writer.requirements(input, .{}));
    input.poster = .{ .packed_bytes = .{ .bytes = &white } };

    // Force several data chunks even for this tiny picture.
    var options: writer.Options = .{ .data_chunk_bytes = 1 };
    const plan = try writer.requirements(input, options);
    try std.testing.expectEqual(14, plan.filtered_bytes);
    const output = try allocator.alloc(u8, plan.output_bytes);
    defer allocator.free(output);
    var workspace = try png.encode.Workspace.initAlloc(allocator, plan.workspace_extra_bytes);
    defer workspace.deinit(allocator);

    // A single frame data chunk would fit in 51 metadata bytes.
    options.limits.maximum_metadata_bytes = 51;
    _ = try writer.requirements(input, options);
    try std.testing.expectError(
        error.MetadataLimitExceeded,
        writer.into(input, output, workspace, options),
    );

    options.limits.maximum_metadata_bytes = 1024;
    const file = try writer.into(input, output, workspace, options);
    const source = try png.AnimationSource.open(file, .{});
    try std.testing.expect(!source.default_is_frame);
    try std.testing.expectEqual(1, source.total_frame_pixels);
    try std.testing.expectEqual(5, source.filtered_bytes);
}
```

The white poster takes eight RGBA bytes and the red pixel takes four.
Each row has a filter byte, making 14 bytes before compression. The
reader reports only five filtered bytes for the animation because its
frame totals exclude the poster.

`png.encode.animation.requirements(input, options)` checks all pictures,
controls and metadata without allocating or compressing. The returned
`png.encode.animation.Requirements` has four fields.

| Field | How to use it |
| --- | --- |
| `output_bytes` | Reserve this many destination bytes for the whole file. The finished file can be smaller. |
| `workspace_bytes` | Total backing size for one reusable `png.encode.Workspace`, including alignment. |
| `workspace_extra_bytes` | Pass this to `initAlloc` or `initBuffer`. It covers three canvas-width rows and is already included in the total. |
| `filtered_bytes` | Uncompressed bytes sent to zlib across the poster and frames, including filter bytes for each row of each nonempty pass. |

For existing storage use [`Workspace.initBuffer`](png-encoding.md#manage-the-workspace).
Keep inputs, workspace and destination separate. Recheck capacities if
the input or encoding settings change. The example changes only the
metadata limit, which leaves the required capacities unchanged.

`png.encode.animation.into` allocates nothing. Save only the returned
prefix of the destination. The unused tail stays unchanged on success.
A short destination or workspace fails before writing. On a later failure
discard the output and start again.

## Choose options and limits

`png.encode.animation.Options` shares the still writer's
[filter and compression settings](png-encoding.md#filters-and-compression).
`filter` defaults to `.adaptive`, `compression` to level 6 with automatic
lookahead and `interlace` to `.none`. You can select `.adam7` for all
pictures. Each picture starts its own compressed stream and each pass
starts with fresh filter history. Optional [`metadata`](png-metadata.md#write-metadata)
applies to the whole file.

`maximum_frames` defaults to 4096. A poster adds no frame to that count.
`data_chunk_bytes` defaults to 64 KiB and accepts 1 through 2147483643.
It limits compressed bytes per IDAT or fdAT chunk. Splitting a stream
adds 12 framing bytes per additional chunk and another four bytes for
each fdAT sequence number.

### Why 51 bytes can pass planning and fail writing

Before compression, the encoder knows there will be at least one data
chunk per picture. The second example has no optional metadata, yet the
following records already count toward `limits.maximum_metadata_bytes`.

| Record | Bytes counted |
| --- | --- |
| Image header (IHDR) | 13 |
| Animation control (acTL) | 8 |
| One frame control (fcTL) | 26 |
| Sequence number for the first fdAT | 4 |
| Total | 51 |

The one-byte chunk size forces more fdAT chunks. Each costs another
four metadata bytes. A successful plan can therefore be followed by
`MetadataLimitExceeded` during writing. Normally leave the chunk size at
its default unless you need smaller records.

### Account for the whole file

`limits` uses [`png.Limits`](png-encoding.md#handle-errors-and-limits).
The defaults match still images. The limits apply across the sequence.

- `maximum_pixels` covers the sum of the frame areas plus the poster
  area once. Repeated plays add no pixels.
- `maximum_output_bytes` covers the complete file, including chunk framing.
- `maximum_scratch_bytes` covers temporary memory in use at the same time.
  One workspace serves the entire sequence.
- `maximum_work_units` covers row preparation and filtering for up to
  two passes through the input, palette checks and metadata. Compression
  settings govern the search for repeated data separately.
- `maximum_records` includes every control and data chunk, other PNG
  chunks and checked ICC and Exif records.
- `maximum_metadata_bytes` includes the structural costs above, palette
  and transparency payloads, and optional metadata. The input and encoded
  metadata must each fit the remaining space.

## Handle writing errors

`png.encode.animation.Error` includes [still-image failures](png-encoding.md#handle-errors-and-limits)
and [metadata errors](png-metadata.md#handle-invalid-metadata).
Check these animation-specific conditions first.

| Error | What to check |
| --- | --- |
| `InvalidFrameCount` | Supply 1 through 2147483647 frames. |
| `FrameLimitExceeded` | The frame count exceeds `maximum_frames`. |
| `InvalidDefaultFrame` | Without a poster, frame zero must fill the canvas at the origin. |
| `InvalidFrameRectangle` | Each rectangle needs positive dimensions and must stay on the canvas. |
| `InvalidPlayCount` | The play count must fit in 31 bits. |
| `InvalidDataChunkSize` | Leave room for the four-byte sequence number when choosing a chunk size. |
| `SequenceOverflow` | Frame controls and fdAT chunks share sequence numbers from 0 through 2147483647. Use fewer frames or larger data chunks. |
