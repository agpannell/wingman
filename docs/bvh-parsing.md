# Read limits and diagnose a BVH file

Start with the [two-frame arm example](bvh.md#load-and-retain-a-motion)
for a complete file. `bvh.Motion.parseAlloc` takes an allocator,
the file bytes, an optional place to write a diagnostic and
`Motion.ParseOptions`. Use the default options `.{}` unless you
need to change the frame layout or impose different limits.

## Choose where one frame ends

The file declares a frame count. The joints' channel counts
tell you how many numbers belong to each frame. The
`frame_layout` option (`Motion.ParseOptions.FrameLayout`)
determines whether line breaks also matter.

- `.lines` is the default. The first frame with values starts
  on a new line after `Frame Time`. Each nonblank line must hold
  exactly one frame. This catches a missing column before it can
  shift the interpretation of later values.
- `.whitespace` groups numbers by the declared counts. Choose
  this when the producer wraps a long row across lines or puts
  several frames on one line. The total count must still match.

This file has two channels and four values. The first line of
numbers ends after just one value. In whitespace mode the first
pair is `(10, 20)` and the second is `(30, 40)`.

```zig
const std = @import("std");
const bvh = @import("wingman").bvh;

test "read a wrapped frame when the exporter splits lines" {
    const source =
        \\HIERARCHY ROOT hand { OFFSET 0 0 0 CHANNELS 2 Xposition Yposition }
        \\MOTION Frames: 2 Frame Time: 0.04
        \\10
        \\20 30 40
    ;
    const allocator = std.testing.allocator;
    try std.testing.expectError(
        error.ChannelCount,
        bvh.Motion.parseAlloc(allocator, source, null, .{}),
    );
    const options: bvh.Motion.ParseOptions = .{ .frame_layout = .whitespace };
    var motion = try bvh.Motion.parseAlloc(allocator, source, null, options);
    defer motion.deinit(allocator);

    try std.testing.expectEqualSlices(f64, &.{ 10, 20 }, motion.frame(0).?.values);
    try std.testing.expectEqualSlices(f64, &.{ 30, 40 }, motion.frame(1).?.values);
}
```

A clip may have zero frames. If the entire skeleton has zero
channels, the declared frames have empty values and need no
data rows. The frame interval must still be positive and finite.

## Set limits before allocating

Set `Motion.ParseOptions.limits` to a `bvh.ParseLimits` value.
Each maximum is inclusive. Unspecified fields keep their defaults.

| Field | Default | What counts |
| --- | --- | --- |
| `input_bytes` | 256 MiB | The complete source |
| `line_bytes` | 1 MiB | Bytes on one physical line, including spaces |
| `token_bytes` | 256 | Bytes in a single name, number or other token |
| `joints` | 4,096 | All roots, named joints and end sites |
| `depth` | 128 | Levels on a path, counting the root as one and the end site as another level |
| `frames` | 1,000,000 | Recorded frames, even when they have no channels |
| `values` | 67,108,864 | Frame count multiplied by the total channel count |

The arm example has three joints, depth three and eight stored
values. The values alone occupy 64 bytes because each `f64`
takes eight bytes. Budget separately for the joint records and
copied hierarchy text. Passing the limits does not guarantee
that the allocator has enough memory.

```zig
const std = @import("std");
const bvh = @import("wingman").bvh;

test "limit the total number of recorded values" {
    const source =
        \\HIERARCHY ROOT hand { OFFSET 0 0 0 CHANNELS 2 Xposition Yposition }
        \\MOTION Frames: 2 Frame Time: 0.04
        \\10 20
        \\30 40
    ;
    const allocator = std.testing.allocator;
    var limits: bvh.ParseLimits = .{ .frames = 2, .values = 3 };
    try std.testing.expectError(
        error.LimitExceeded,
        bvh.Motion.parseAlloc(allocator, source, null, .{ .limits = limits }),
    );
    limits.values = 4;
    var motion = try bvh.Motion.parseAlloc(allocator, source, null, .{ .limits = limits });
    defer motion.deinit(allocator);
    try std.testing.expectEqual(4, motion.values.len);
}
```

## Locate a parse failure

Pass a pointer to a `bvh.Diagnostic` if you want the failure
location. `line` starts at one. `offset` counts bytes from zero
and can equal the length of the input at the end of a file.
`reason` holds the reported `bvh.ParseError`.

```zig
const std = @import("std");
const bvh = @import("wingman").bvh;

test "find a malformed angle in the second frame" {
    const source =
        \\HIERARCHY ROOT shoulder { OFFSET 0 0 0 CHANNELS 1 Zrotation }
        \\MOTION Frames: 2 Frame Time: 0.04
        \\0
        \\ninety
    ;
    var diagnostic: bvh.Diagnostic = undefined;
    try std.testing.expectError(
        error.InvalidNumber,
        bvh.Motion.parseAlloc(std.testing.allocator, source, &diagnostic, .{}),
    );
    try std.testing.expectEqual(error.InvalidNumber, diagnostic.reason);
    try std.testing.expectEqual(4, diagnostic.line);
    try std.testing.expectEqualStrings("ninety", source[diagnostic.offset..]);
}
```

Read the diagnostic only after a failure that sets it. Success,
`OutOfMemory` and `OverlappingStorage` leave it unchanged. A failed
parse frees any partial allocations. Only a successful parse
returns a motion that needs `deinit`.

### Check the text and hierarchy

The reader accepts printable ASCII tokens, ASCII whitespace,
LF or CRLF line endings and an optional initial UTF-8 byte order
mark. Positions, angles and timing values accept finite decimal
numbers, including exponent notation. Counts are unsigned integers.

Each named joint declares `OFFSET` and then `CHANNELS` before
any children. A channel name is case-sensitive and may appear
only once in that joint. A joint can use any subset of the
[six channels](bvh.md#read-the-skeleton-and-recorded-channels).
An `End Site` contains only an offset. Multiple root trees and
repeated joint names are allowed.

| Parse error | What to check |
| --- | --- |
| `InvalidText` | Check for unsupported bytes, a lone carriage return or a brace in place of a joint name. |
| `InvalidNumber` | Check numeric spelling and range. NaN and infinity are rejected. |
| `InvalidTiming` | Check for a nonpositive interval or overflow in the time of the last frame. |
| `UnexpectedEnd` | Look for a missing token or a frame cut short at the end of the file. |
| `UnexpectedToken` | Check keyword order, spelling and extra text after the final frame. |
| `UnsupportedChannel` | Check the axis, spelling and case of the channel label. |
| `DuplicateChannel` | Check whether a joint lists a channel twice. |
| `ChannelCount` | Check for more than six channels on a joint or a misplaced frame boundary. |
| `InvalidHierarchy` | Check for a missing root or inconsistent nesting. |
| `LimitExceeded` | Check each configured bound and whether the required storage size fits the target. |
| `OverlappingStorage` | Give the diagnostic separate memory from the source bytes. |

`OutOfMemory` comes from the allocator in addition to the
errors in `ParseError`.

## Handle pose errors

The [pose functions](bvh.md#evaluate-local-or-global-poses) return
`bvh.PoseError`. They check the frame, options and storage before
writing any transforms. These four failures leave every entry
unchanged.

| Error | What to check |
| --- | --- |
| `InvalidScale` | Use a positive, finite `length_scale`. |
| `InvalidFrame` | Supply exactly one finite number per channel. |
| `OutputTooSmall` | Include space for every joint, root and end site. |
| `OverlappingStorage` | Keep the entire output slice, including unused capacity, separate from joint records, names and frame values. |

A fifth error, `NonFiniteResult`, can occur during calculation.
Even finite values can overflow when scaled or combined. Earlier
joints may already have been written. The failing joint and all
later entries stay unchanged.

This example supplies a replacement frame. The first attempt
is missing its only channel. The second supplies that value but
overflows while doubling the child's offset.

```zig
const std = @import("std");
const wingman = @import("wingman");
const bvh = wingman.bvh;

test "distinguish a rejected frame from a partially written pose" {
    const source =
        \\HIERARCHY ROOT a { OFFSET 0 0 0 CHANNELS 1 Xposition
        \\  JOINT b { OFFSET 1e308 0 0 CHANNELS 0 }
        \\}
        \\MOTION Frames: 1 Frame Time: 1
        \\0
    ;
    const allocator = std.testing.allocator;
    var motion = try bvh.Motion.parseAlloc(allocator, source, null, .{});
    defer motion.deinit(allocator);
    var frame = motion.frame(0).?;
    var output: [3]wingman.RigidTransform = @splat(.identity);
    const before = output;

    frame.values = &.{};
    try std.testing.expectError(error.InvalidFrame, bvh.localPoseInto(frame, &output, .{}));
    try std.testing.expectEqualDeep(before, output);

    frame.values = &.{1};
    try std.testing.expectError(
        error.NonFiniteResult,
        bvh.localPoseInto(frame, &output, .{ .length_scale = 2 }),
    );
    try std.testing.expectEqualSlices(f64, &.{ 2, 0, 0 }, &output[0].translation);
    try std.testing.expectEqualDeep(before[1..].*, output[1..].*);
}
```

Discard an incomplete pose. If you need to keep displaying the
previous pose on failure, evaluate into a second buffer and
switch buffers only after success.

[Back to BVH](bvh.md) · [Text reader](../src/bvh/Lexer.zig) ·
[Pose evaluation](../src/bvh/pose.zig)
