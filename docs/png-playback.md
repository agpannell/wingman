# Inspect and play an animated PNG

An animated PNG (APNG) stores a sequence of pictures in one PNG file.
To save space, a frame can describe just the rectangle that changes.
The **canvas** is the whole picture you display. The **player** draws
each rectangle on that canvas and tells you how long to show it.

| What do you want to see? | Where to start |
| --- | --- |
| The picture a still PNG viewer shows | [Decode the default image](png.md#inspect-and-decode). |
| Frame positions, timing or loop count | [Inspect the animation](#inspect-the-animation) with `png.AnimationSource.open`. |
| Only the pixels stored for one frame | Decode the frame's `image` as a [PNG source](png-buffers.md). |
| Every rectangle, ready to draw | Call `png.decode.animation.alloc` with `u8` or `u16`. |
| The complete picture at each step | [Advance a player](#play-two-pixels-through-three-frames) with `player.next()`. |
| Create a file from your own rectangles | [Write an animated PNG](png-animation-encoding.md). |

## Inspect the animation

Every APNG has a default image. It can be the first frame, or it can be
a separate still picture called a **poster**. A separate poster never
appears behind the animation. Playback starts on a transparent canvas.

This test creates a two-pixel white poster and a single red pixel on
the right. It inspects the frame, decodes just that pixel and checks
that the left side stays transparent during playback.

Run the examples with the [Zig 0.17.0 package setup](../README.md#use-it-in-a-project).

```zig
const std = @import("std");
const png = @import("wingman").png;

test "a poster is separate from the animation" {
    const allocator = std.testing.allocator;
    const poster: [8]u8 = @splat(255);
    const red = [_]u8{ 255, 0, 0, 255 };
    const bytes = try png.encode.animation.alloc(allocator, .{
        .width = 2,
        .height = 1,
        .color_type = .rgba,
        .bit_depth = 8,
        .poster = .{ .packed_bytes = .{ .bytes = &poster } },
        .frames = &.{.{
            .width = 1,
            .height = 1,
            .x = 1,
            .samples = .{ .packed_bytes = .{ .bytes = &red } },
            .delay = .{ .numerator = 5, .denominator = 0 },
        }},
        .play_count = 1,
    }, .{});
    defer allocator.free(bytes);

    const source = try png.AnimationSource.open(bytes, .{});
    try std.testing.expect(!source.default_is_frame);
    try std.testing.expectEqual(2, source.default_image.width);
    var frames = source.frames();
    const frame = frames.next() orelse return error.MissingFrame;
    try std.testing.expectEqual(1, frame.control.x);
    try std.testing.expectEqual(1, frame.image.width);
    try std.testing.expectEqual(100, frame.control.delay.effectiveDenominator());
    try std.testing.expect(frames.next() == null);

    var workspace = try png.decode.Workspace(u8).initAlloc(allocator, frame.image.header());
    defer workspace.deinit(allocator);
    var pixel: [4]u8 = undefined;
    const local = try frame.image.decodeRgbaInto(u8, &pixel, workspace.storage, .{});
    try std.testing.expectEqualSlices(u8, &red, local.texels);

    var animation = try png.decode.animation.alloc(u8, allocator, bytes, .{});
    defer animation.deinit(allocator);
    var player = try png.Animation(u8).Player.initAlloc(allocator, &animation, .{});
    defer player.deinit(allocator);
    const picture = player.next() orelse return error.MissingFrame;
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 255, 0, 0, 255 }, picture.pixels);
}
```

`AnimationSource.open` checks the file structure, checksums, frame order
and rectangle boundaries without allocating or decoding pixels. A valid
structure can still contain damaged compressed pixels. Keep the file
alive and unchanged while using the source, its iterators or frame images.

| `AnimationSource` field | What it tells you |
| --- | --- |
| `default_image` | A [`png.Source`](png-inspection.md) for the full canvas and the default image data. |
| `default_is_frame` | True when the default picture is frame zero. In that case it covers the entire canvas. |
| `frame_count`, `play_count` | Frames per play and number of complete plays. Zero plays means repeat indefinitely. |
| `total_frame_pixels`, `maximum_frame_pixels` | Sum of all rectangle areas in one play and the largest single area. |
| `compressed_bytes` | Total compressed frame bytes, excluding sequence numbers in frame data chunks. |
| `filtered_bytes` | Total bytes after decompression, including a filter byte on each stored row of each pass. |

The frame totals exclude a separate poster. Calling `source.frames()`
starts a fresh `AnimationSource.Iterator` for one pass through the file,
regardless of the loop count. Each `next()` returns an `AnimationSource.Frame`
or `null` at the end. Let the iterator manage `chunks`, `default_image`,
`index`, `control` and `data` as it collects each frame.

- `frame.index` starts at zero. `frame.control` is a copy of the drawing
  and timing instructions. Both can outlive the file.
- `frame.image` borrows the file and remains usable after advancing.
  Its `width` and `height` describe the rectangle. Its `canvas_width`
  and `canvas_height` describe the full picture. Use local coordinates
  for a [crop](png.md#decode-a-crop) or [row reader](png-rows.md).
  Its [chunk iterator](png-chunks.md) still sees the entire file.

## Play two pixels through three frames

Start with two blue pixels. Draw a half-opaque red pixel over the left
one, then move to the right. To keep the red mark from leaving a trail,
the middle frame asks the player to restore what was underneath.

| Frame index | Stored pixels | Left side on screen | Right side on screen |
| --- | --- | --- | --- |
| 0 | Two blue pixels | Blue | Blue |
| 1 | One half-opaque red pixel at x = 0 | Purple | Blue |
| 2 | One opaque red pixel at x = 1 | Blue again | Red |

The test plays the sequence twice without waiting. A viewer would draw
each returned picture and schedule the next call using its delay.

```zig
const std = @import("std");
const png = @import("wingman").png;

test "restore the left pixel before drawing on the right" {
    const allocator = std.testing.allocator;
    const blue = [_]u8{ 0, 0, 255, 255 };
    const red = [_]u8{ 255, 0, 0, 255 };
    const purple = [_]u8{ 128, 0, 127, 255 };
    const delay: png.FrameControl.Delay = .{ .numerator = 1, .denominator = 10 };
    var animation = decoded: {
        const bytes = try png.encode.animation.alloc(allocator, .{
            .width = 2,
            .height = 1,
            .color_type = .rgba,
            .bit_depth = 8,
            .play_count = 2,
            .frames = &.{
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
                    .samples = .{ .packed_bytes = .{ .bytes = &red } },
                    .delay = delay,
                },
            },
        }, .{});
        defer allocator.free(bytes);
        try std.testing.expectError(error.FrameLimitExceeded, png.AnimationSource.open(bytes, .{
            .maximum_frames = 2,
        }));
        break :decoded try png.decode.animation.allocWithScratch(
            u8,
            allocator,
            allocator,
            bytes,
            .{},
        );
    };
    defer animation.deinit(allocator);
    try std.testing.expect(animation.default_is_frame);
    try std.testing.expectEqual(4, animation.frames[1].pixels.len);

    const Player = png.Animation(u8).Player;
    // Eight bytes for the canvas plus four to restore the left pixel.
    try std.testing.expectError(error.OutputBudgetExceeded, Player.initAlloc(
        allocator,
        &animation,
        .{ .limits = .{ .maximum_output_bytes = 8 } },
    ));
    var player = try Player.initAlloc(allocator, &animation, .{});
    defer player.deinit(allocator);
    const pictures = [_][8]u8{ blue ++ blue, purple ++ blue, blue ++ red };
    for (0..2) |play| {
        for (pictures, 0..) |expected, index| {
            const visible = player.next() orelse return error.MissingFrame;
            try std.testing.expectEqual(play, visible.play_index);
            try std.testing.expectEqual(index, visible.index);
            try std.testing.expectEqualSlices(u8, &expected, visible.pixels);
        }
    }
    try std.testing.expect(player.next() == null);
    try std.testing.expectEqualSlices(u8, &pictures[2], player.canvas);
    player.reset();
    const first = player.next() orelse return error.MissingFrame;
    try std.testing.expectEqual(0, first.play_index);
    try std.testing.expectEqualSlices(u8, &pictures[0], first.pixels);
}
```

### Read the frame controls

`png.FrameControl` describes a rectangle and when to show it. Its `x`
and `y` are the distances in pixels from the left and top of the canvas.
`width` and `height` are positive and the entire rectangle must fit.

`sequence` identifies a frame control chunk (fcTL). Frame data chunks
(fdAT) share the numbering, starting at zero. A frame can have several
data chunks, so use `index` to select a frame by position.

`blend` (`FrameControl.Blend`) controls how to draw the new pixels.

- `.source` replaces the rectangle. A transparent pixel can erase what
  was there.
- `.over` mixes colors using alpha, the opacity channel. An opaque pixel
  replaces what was there. A fully transparent pixel leaves the visible
  picture underneath unchanged.

`dispose` (`FrameControl.Disposal`) controls what happens **after** the
delay, just before drawing the next frame of the same play.

- `.none` keeps the picture as drawn.
- `.background` clears the rectangle to transparent black.
- `.previous` restores the rectangle as it looked before this frame.
  On the first frame this has the same effect as `.background`.

### Schedule playback

`delay` is a `FrameControl.Delay`. Divide `numerator` by
`effectiveDenominator()` to get seconds. Use a fraction or floating-point
division so a short delay survives the conversion. The encoded
`denominator` stays unchanged. When it is zero, the method returns 100.
For example, 5 over 0 means five hundredths of a second, or 50 ms.
A zero numerator requests the next picture as soon as possible.

`player.next()` draws one frame immediately. It never sleeps, drops
frames or enforces a minimum delay. Each new play starts on transparent
black. For a finite animation, `null` leaves the last picture visible.
For unlimited playback, arrange a stopping condition in your application.
`player.reset()` clears the canvas and restarts both counters at zero.

## Know which pixels you own

`png.decode.animation.alloc(Sample, allocator, bytes, options)` checks
every frame and any separate poster. It returns a `png.Animation(Sample)`
only if the whole decode succeeds. Pick `u8` or `u16` for each red, green,
blue and alpha channel using the [same precision rules as still PNGs](png-inspection.md#choose-the-output-precision).

`allocWithScratch(Sample, output_allocator, scratch_allocator, bytes, options)`
lets you separate temporary memory from the result. The second test uses
the same allocator for both. Temporary storage is released before return,
and the encoded file can be freed before playback.

| Owner | What you can use | When to release it |
| --- | --- | --- |
| `Animation(Sample)` | `frames` in file order. Each `Frame` holds `control` and tightly packed RGBA `pixels` for its rectangle. | Call `animation.deinit(output_allocator)` after releasing all players. |
| `Animation(Sample).Player` | `initAlloc(allocator, &animation, options)` reserves the full canvas and any backup. Keep the animation unchanged at the same address. | Call `player.deinit(allocator)` when finished. |
| `Player.VisibleFrame` | `index`, `play_index` and `delay` are copies. `pixels` borrows the full canvas in row order. | Copy the pixels before `next`, `reset` or `deinit` if you need a snapshot. |

The animation's `width` and `height` describe the canvas. `play_count`
and `default_is_frame` have the same meanings as on the source.
`encoded_bit_depth`, `encoded_color_type` and `metadata_presence` describe
the original file. Inspect [metadata](png-metadata.md) before releasing
the file if you need its values.

The animation's `pixels` slice contains the rectangles back to back.
`frames_allocation` and `pixels_allocation` hold the two allocations.
The player borrows `animation` and owns a separate `allocation` for
`canvas` and `backup`. Let it manage `next_frame`, `previous` and
`play_index`. Frame and play indices start at zero. On unlimited repeats
the play counter stops increasing at the largest `u64`. Copies of either
owner share storage. Release each owner exactly once.

## Set limits and handle failures

`AnimationSource.Options` and `decode.animation.Options` both accept
`maximum_encoded_bytes` for the complete file (default the largest
`usize`), `maximum_canvas_extent` for each axis (default 4096 pixels)
and `maximum_frames` for one play (default 4096). Decode also accepts
`palette_index_policy`. The default `.opaque_black` substitutes opaque
black for a missing palette entry. Choose `.reject` to fail instead,
including when checking a separate poster.

Each stage takes its own `limits` of type [`png.Limits`](png-inspection.md#set-resource-limits).
A successful inspection or decode does not guarantee space for playback.

| Stage | What counts |
| --- | --- |
| Inspection | File length in work units, chunk count and metadata bytes. Pixel and output limits apply during decoding. |
| Decode | Total rectangle pixels, their RGBA bytes and one `Animation(Sample).Frame` record per frame. A separate poster must independently fit the pixel and RGBA byte limits, even though it is discarded. Scratch covers temporary decoding storage. |
| Playback (`Player.Options`) | Canvas pixels and the bytes for the canvas plus the largest rectangle that needs restoration. The first and last frames need no backup. Advancing allocates nothing. |

Decode work equals the file length plus compressed payload bytes plus
four times the filtered bytes, including a separate poster. The player
checks four work units per canvas pixel plus 32 per pixel in the largest
frame. Repeating a play needs no additional reservation.

Check `AnimationSource.Error` for inspection and `decode.animation.Error`
for decoding. These are the main failures to handle alongside the
[common PNG errors](png-inspection.md#handle-a-failure).

| Error | What to do |
| --- | --- |
| `NotAnimatedPng` | If still pictures are acceptable, decode the default image. |
| `InvalidApng` | The frame sequence, counts, controls or rectangles are inconsistent. Do not play the animation. |
| `FrameLimitExceeded` | Check the declared frame count against your limit. |
| `InvalidPng` | Check the PNG data and canvas extent. A bad compressed stream can surface only when decoding. |
| `PixelBudgetExceeded`, `OutputBudgetExceeded`, `ScratchBudgetExceeded`, `WorkBudgetExceeded` | Review the failing stage's limits. A small rectangle can still require a large canvas. |
| `OutOfMemory` | The decoder or player could not allocate storage. Inspection needs no allocator. |
