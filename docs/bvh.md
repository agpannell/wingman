# Read a BVH motion capture clip

A BVH (Biovision Hierarchical Data) file describes a skeleton
and how it moves. The **hierarchy** connects joints. A **channel**
is one recorded quantity, such as the angle of a shoulder. Each
**frame** supplies one number for every channel. A **pose** tells
you where those numbers place the joints.

Use [Zig 0.17.0 and the Wingman package](../README.md#use-it-in-a-project).
If you already have a file in memory, pass its bytes to
`bvh.Motion.parseAlloc` in place of the text below.

## Load and retain a motion

Imagine a straight arm pointing to the right. The shoulder is
the root, the elbow is two units along the arm, and an unnamed
**end site** marks the wrist one unit beyond the elbow.
In the second frame the shoulder turns 90 degrees around Z.
The wrist moves even though it has no channels of its own.

```zig
const std = @import("std");
const wingman = @import("wingman");
const bvh = wingman.bvh;

test "follow the wrist over two frames" {
    const source =
        \\HIERARCHY
        \\ROOT shoulder {
        \\  OFFSET 0 0 0
        \\  CHANNELS 4 Xposition Yposition Zposition Zrotation
        \\  JOINT elbow {
        \\    OFFSET 2 0 0
        \\    CHANNELS 0
        \\    End Site { OFFSET 1 0 0 }
        \\  }
        \\}
        \\MOTION
        \\Frames: 2
        \\Frame Time: 0.04
        \\10 1 0 0
        \\10 1 0 90
    ;
    const allocator = std.testing.allocator;
    var motion = try bvh.Motion.parseAlloc(allocator, source, null, .{});
    defer motion.deinit(allocator);

    try std.testing.expectEqual(2, motion.frame_count);
    try std.testing.expectEqual(4, motion.skeleton.channel_count);
    var storage: [3]wingman.RigidTransform = undefined;
    const wrists = [_][3]f64{ .{ 13, 1, 0 }, .{ 10, 4, 0 } };
    for (wrists, 0..) |expected, index| {
        const frame = motion.frame(index) orelse return error.MissingFrame;
        const pose = try bvh.globalPoseInto(frame, &storage, .{});
        for (expected, pose[2].translation) |coordinate, actual| {
            try std.testing.expectApproxEqAbs(coordinate, actual, 1e-12);
        }
    }
    try std.testing.expect(motion.frame(2) == null);
}
```

The four values on each line correspond to the four labels after
`CHANNELS 4`. The shoulder stays at `(10, 1, 0)`. Only the last
value, `Zrotation`, changes. The [RigidTransform walkthrough](rigid-transform.md#turn-the-shoulder)
shows the same turn step by step.

| Frame index | Time in seconds | Shoulder angle | Elbow position | Wrist position |
| --- | --- | --- | --- | --- |
| 0 | 0 | 0° | (12, 1, 0) | (13, 1, 0) |
| 1 | 0.04 | 90° | (10, 3, 0) | (10, 4, 0) |

The `null` argument skips diagnostics and `.{}` selects the
default parsing rules. See [read limits and diagnose a file](bvh-parsing.md)
for wrapped rows, resource limits and errors.

### Which bytes must stay alive?

`Motion.parseAlloc` copies the hierarchy text, builds joint records
and reads the frame values into its own allocations. You can
release or reuse the original file bytes as soon as parsing succeeds.

- Keep the `Motion` unchanged while using its frames, joint names
  or skeleton views. They point into the motion's allocations.
- Call `motion.deinit(allocator)` exactly once with the allocator
  used to parse it. Copying a motion shares those allocations.
  Releasing either copy invalidates both and all borrowed views.
- The pose values live in your output buffer. You can keep them
  after releasing the motion. The loop above reuses the buffer,
  so the next call overwrites the previous pose. Copy any results
  you need before advancing.

## Read the skeleton and recorded channels

`motion.skeleton` is a `bvh.Skeleton`. Its `source` holds the
copied hierarchy text that backs the joint names. Its `joints`
array follows file order, with each parent before its children.
Use array indices to identify joints. A name can occur more
than once.

Each `Skeleton.Joint` has a case-sensitive `name`, a `parent`
index and a three-coordinate `offset` in its parent's axes.
A root has `parent = null` and uses the file's axes. An end site
has `name = null`. Branches and multiple roots are allowed.

| Joint index | Name | Parent | Offset | Channels |
| --- | --- | --- | --- | --- |
| 0 | shoulder | `null` | (0, 0, 0) | 4 |
| 1 | elbow | 0 | (2, 0, 0) | 0 |
| 2 | `null` (wrist) | 1 | (1, 0, 0) | 0 |

A joint's `channel_count` says how many entries in its six-slot
`channels` array are active. Use `joint.channelOrder()` to borrow
just those entries. `bvh.Channel` is the same type as
`Skeleton.Channel`.

| BVH labels | Channel values | Meaning |
| --- | --- | --- |
| `Xposition`, `Yposition`, `Zposition` | `.tx`, `.ty`, `.tz` | Position along each axis in file units |
| `Xrotation`, `Yrotation`, `Zrotation` | `.rx`, `.ry`, `.rz` | Rotation about each axis in degrees |

`motion.values` stores all the `f64` numbers for frame zero, then
frame one, and so on. `skeleton.channel_count` is the number of
values per frame across all joints. A joint's `channel_offset`
is the index of its first value within a frame.

### Match labels to values

The next clip gives the elbow two channels. Its rotation comes
before its position. Pair the labels and numbers in their stored
order so that you can tell which number is an angle.

```zig
const std = @import("std");
const bvh = @import("wingman").bvh;

test "read one joint's channels in declaration order" {
    const source =
        \\HIERARCHY ROOT shoulder { OFFSET 0 0 0 CHANNELS 1 Zrotation
        \\  JOINT elbow { OFFSET 2 0 0 CHANNELS 2 Yrotation Xposition
        \\    End Site { OFFSET 1 0 0 }
        \\  }
        \\}
        \\MOTION Frames: 2 Frame Time: 0.04
        \\0 0 0
        \\90 30 5
    ;
    const allocator = std.testing.allocator;
    var motion = try bvh.Motion.parseAlloc(allocator, source, null, .{});
    defer motion.deinit(allocator);

    const skeleton = motion.skeleton.view();
    const elbow = &skeleton.joints[1];
    try std.testing.expectEqual(1, elbow.channel_offset);
    try std.testing.expectEqualSlices(bvh.Channel, &.{ .ry, .tx }, elbow.channelOrder());

    const frame = motion.frame(1) orelse return error.MissingFrame;
    try std.testing.expectEqual(motion.frame_time, frame.time);
    const values = frame.jointValues(1) orelse return error.MissingJoint;
    try std.testing.expectEqualSlices(f64, &.{ 30, 5 }, values);
    try std.testing.expectEqual(0, frame.jointValues(2).?.len);
    try std.testing.expect(frame.jointValues(3) == null);
}
```

`motion.skeleton.view()` returns a `Skeleton.View` containing the
borrowed `joints` and the total `channel_count`. Each `Motion.Frame`
has the same kind of view in `frame.skeleton`.

`motion.frame(index)` returns `null` at or beyond `frame_count`.
A recorded frame's `index` starts at zero. Its `time` is the
index multiplied by `motion.frame_time`, the interval in seconds
from the file. `frame.values` covers just that frame.
`frame.jointValues(index)` returns an empty slice for an existing
joint with no channels and `null` for a missing joint.

## Evaluate local or global poses

Both operations write one `wingman.RigidTransform` per joint,
including roots and end sites. Use the same index for a joint
and its transform. Read `translation` for the joint's position.

| Operation | Where is the joint? |
| --- | --- |
| `bvh.localPoseInto(frame, storage, options)` | Relative to its parent, or in file coordinates for a root |
| `bvh.globalPoseInto(frame, storage, options)` | In file coordinates after applying its ancestors' transforms |

For the first clip the elbow's local position is always
`(2, 0, 0)`. Its global position changes with the shoulder.
An end site has no local rotation of its own. Its global
rotation follows its parent. Each root starts a separate tree.

Reserve at least `motion.skeleton.joints.len` transforms. Both
calls return a slice covering just the entries written. Extra
entries stay unchanged. Pose evaluation allocates nothing.
For a full example using both coordinate systems, see
[the same arm in a motion file](rigid-transform.md#check-the-same-arm-in-a-motion-file).

### Choose how positions combine with offsets

`bvh.PoseOptions.position_policy` is a `PoseOptions.PositionPolicy`.
The default `.add_offset` adds recorded positions to the static
offset. Some producers store a complete coordinate instead.
Use `.replace_offset` for those files. Only axes with position
channels are replaced.

`length_scale` multiplies offsets and positions. It must be
positive and finite. The default of one keeps file units.
If the source is in centimetres, a scale of 0.01 gives metres.
Confirm the units with the producer before converting.

```zig
const std = @import("std");
const wingman = @import("wingman");
const bvh = wingman.bvh;

test "replace only the recorded axis and convert lengths" {
    const source =
        \\HIERARCHY ROOT hand { OFFSET 20 40 0 CHANNELS 1 Xposition }
        \\MOTION Frames: 1 Frame Time: 0.04
        \\50
    ;
    const allocator = std.testing.allocator;
    var motion = try bvh.Motion.parseAlloc(allocator, source, null, .{});
    defer motion.deinit(allocator);
    const frame = motion.frame(0).?;
    var storage: [1]wingman.RigidTransform = undefined;
    const added = try bvh.localPoseInto(frame, &storage, .{});
    try std.testing.expectEqualSlices(f64, &.{ 70, 40, 0 }, &added[0].translation);

    const replaced = try bvh.localPoseInto(frame, &storage, .{
        .position_policy = .replace_offset,
        .length_scale = 0.01,
    });
    try std.testing.expectApproxEqAbs(0.5, replaced[0].translation[0], 1e-12);
    try std.testing.expectApproxEqAbs(0.4, replaced[0].translation[1], 1e-12);
    try std.testing.expectEqualSlices(f64, &.{50}, frame.values);
}
```

Position channels use parent axes even when written between
rotation channels. Rotations use the joint's moving axes in
the declared order, called **intrinsic rotation**. For example,
Z, X, Y gives the matrix product `Rz * Rx * Ry` for column
vectors. Reordering the labels can change the pose. Length
scaling leaves angles alone.

### Supply your own frame values

You can copy a `Motion.Frame` and point its `values` at your own
finite numbers. Keep the parsed `skeleton` view and supply exactly
`skeleton.channel_count` entries in the original order before
calling `jointValues` or evaluating a pose. The pose functions
ignore `index` and `time`. Keep both the motion and the replacement
values alive during use.

For buffer requirements, overflow and recovery, see
[handle pose errors](bvh-parsing.md#handle-pose-errors).

## Syntax, limits and diagnostics

[Read limits and diagnose a file](bvh-parsing.md) covers the
accepted text, frame layout, parser options, error locations and
pose failures.

## Implementation and references

Run `zig build bvh-example` from the checkout to [load a clip
and evaluate both poses](../examples/bvh.zig). The example uses
the motion after overwriting the original input bytes.

The [Biovision format description](https://research.cs.wisc.edu/graphics/Courses/cs-838-1999/Jeff/BVH.html)
describes the hierarchy and channel order. BVH supplies offsets
without a complete set of resting joint rotations. Wingman
leaves coordinate conversion, interpolation, playback, adapting
motion to a different skeleton and BVH writing to the application.

[Motion source](../src/bvh/Motion.zig) · [Skeleton source](../src/bvh/Skeleton.zig) ·
[Pose source](../src/bvh/pose.zig)
