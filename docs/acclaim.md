# Acclaim skeletons and motion clips

Where is a person's wrist when they raise their arm? An Acclaim recording splits the answer
between two text files. The **ASF skeleton** describes how the bones connect and how long they
are. An **AMC clip** records what changes at each instant, called a frame. You can use one
skeleton with several clips, such as walking and waving.

Use `wingman.acclaim` to read either the recorded numbers or a **pose**, the position and
rotation of every bone at one frame. Start with the [package setup](../README.md#use-it-in-a-project).
For a second working pair of files, run `zig build acclaim-example` from the repository.
The [example](../examples/acclaim.zig) overwrites both inputs after parsing to show what survives.

## Follow a wrist through two frames

Imagine a straight arm pointing right along the X axis. Its upper arm is two units long and
its forearm is one. The root places the shoulder at (10, 1, 0). The first frame puts the wrist
three units to the right at **(13, 1, 0)**. In the second, the upper arm turns 90 degrees around
Z. The forearm follows, putting the wrist three units above the shoulder at **(10, 4, 0)**.

A **channel** is one number the recording can supply. The root takes three position channels
(`TX TY TZ`). The upper arm has one degree of freedom (`dof rz`), a turn around Z. The forearm
has no channels. Its position still changes because it is attached to the upper arm.

```zig
const std = @import("std");
const wingman = @import("wingman");
const acclaim = wingman.acclaim;

const asf =
    \\:version 1.10
    \\:units
    \\ angle deg
    \\:root
    \\ order TX TY TZ
    \\ axis XYZ
    \\ position 0 0 0
    \\ orientation 0 0 0
    \\:bonedata
    \\begin
    \\ id 42
    \\ name forearm
    \\ direction 1 0 0
    \\ length 1
    \\ axis 0 0 0 XYZ
    \\end
    \\begin
    \\ id 7
    \\ name arm
    \\ direction 1 0 0
    \\ length 2
    \\ axis 0 0 0 XYZ
    \\ dof rz
    \\ limits (-45 45)
    \\end
    \\:hierarchy
    \\begin
    \\ root arm
    \\ arm forearm
    \\end
;

const amc =
    \\:DEGREES
    \\1
    \\root 10 1 0
    \\arm 0
    \\5
    \\arm 90
;

test "follow the wrist even though the forearm has no motion row" {
    const allocator = std.testing.allocator;
    var skeleton = try acclaim.Skeleton.parseAlloc(allocator, asf, null, .{});
    defer skeleton.deinit(allocator);
    const view = skeleton.view();
    const forearm = view.findBone("forearm") orelse return error.MissingBone;
    const arm = view.findBone("arm") orelse return error.MissingBone;
    try std.testing.expectEqualSlices(u32, &.{ 0, 2, 1 }, view.traversal_order);

    var motion = try acclaim.Motion.parseAlloc(allocator, amc, view, null, .{});
    defer motion.deinit(allocator);
    const second = motion.frame(1).?;
    try std.testing.expectEqual(5, second.number);
    try std.testing.expectEqualSlices(f64, &.{ 10, 1, 0 }, second.boneValues(0).?);
    try std.testing.expectEqualSlices(f64, &.{90}, second.boneValues(arm).?);
    try std.testing.expectEqual(0, second.boneValues(forearm).?.len);

    var evaluator = try acclaim.PoseEvaluator.initAlloc(allocator, view, .{});
    defer evaluator.deinit(allocator);
    const bone = view.bones[forearm];
    var segment: [3]f64 = undefined;
    for (bone.direction, &segment) |axis, *out| out.* = axis * bone.length * evaluator.length_scale;

    var storage: [3]wingman.RigidTransform = undefined;
    const wrists = [_][3]f64{ .{ 13, 1, 0 }, .{ 10, 4, 0 } };
    for (wrists, 0..) |expected, index| {
        const global = try evaluator.globalPoseInto(motion.frame(index).?, &storage);
        const wrist = global[forearm].transformPoint(segment);
        for (expected, wrist) |a, b| try std.testing.expectApproxEqAbs(a, b, 1e-12);
    }
}
```

## Find a bone and read its channels

Read the `:hierarchy` lines as parent followed by children. The upper arm is the forearm's
parent even though it appears later in `:bonedata`.

| Bone | File `id` | Index in `bones` | `parent` index | Visit during global evaluation |
| --- | ---: | ---: | ---: | --- |
| root | 0 | 0 | `null` | First |
| forearm | 42 | 1 | 2 | Third |
| arm | 7 | 2 | 0 | Second |

`Skeleton.view()` returns a `Skeleton.View`. Its `findBone(name)` looks up a case-sensitive
name and returns the array index or `null`. Use that index for bones, channel values and pose
results. The implicit root always comes first. The other indices follow declaration order.
The separate `traversal_order` lets evaluation visit every parent before its children.

`motion.frame(1)` selects the second stored frame. Its `number` is 5. The gap adds no frames
and tells you nothing about seconds without a recording rate. An out-of-range index returns
`null`. The second frame omits the root, so the parser carries its position forward.
The complete `motion.values` array is `10, 1, 0, 0` followed by `10, 1, 0, 90`.

Each `Motion.Frame` borrows one frame's `values`. Its `boneValues(index)` returns `null` for
an invalid index and an empty slice for a static bone. Pair those numbers with
`Skeleton.Bone.channelOrder()`, the active prefix `channels[0..channel_count]`. A bone's
`channel_offset` is where its numbers begin within one frame. The view's `channel_count`
is the total frame width, four here.

The ASF editing limits suggest a range of −45 to 45 degrees. You still get the recorded 90.
See [reading ASF and AMC files](acclaim-parsing.md) for the fields, units, missing rows,
size limits and how to locate a parse error.

## Keep the skeleton alive

`Skeleton.parseAlloc` owns a copy of the ASF source and the skeleton arrays. Each call to
`Motion.parseAlloc` owns the clip's header, frame numbers and values. Both input buffers can
be reused immediately after their respective calls. Pass `null` to skip diagnostics and `.{}`
for the default options or limits.

A motion and an evaluator both borrow the skeleton's arrays. A frame also borrows its motion.
Keep those allocations unchanged while borrowed. The `defer` calls above run in reverse order,
so the evaluator and motion go away before the skeleton. Call `deinit` exactly once per owner
with its original allocator. Copying an owner shares its allocations. Failed construction
cleans up its own partial allocations.

## Prepare and evaluate poses

The forearm's starting joint is the elbow. Its global `translation` moves from (12, 1, 0)
to (10, 3, 0). The wrist is the **other end** of that bone. Multiply the supplied `direction`
by `length` and the evaluator's `length_scale` to get the endpoint relative to the elbow.
`transformPoint` then rotates that offset and adds the elbow position.
The [RigidTransform guide](rigid-transform.md) walks through the arithmetic.

`PoseEvaluator.initAlloc(allocator, skeleton.view(), options)` caches static axis bases and
parent-segment offsets. It borrows that exact immutable skeleton and owns its preparation array.
Reuse it across frames and clips sharing the same backing. A separately parsed identical ASF is a
different skeleton and returns `WrongSkeleton` during evaluation. Identity requires the same
`bones` and `traversal_order` slice addresses/lengths, copied unit metadata and channel width. Release
preparation with `evaluator.deinit(allocator)` before releasing the skeleton. Disjoint output
storage permits concurrent evaluation of immutable frames. Each call runs
without allocating memory.

`localPoseInto` returns one `wingman.RigidTransform` per bone relative to its parent. `globalPoseInto`
composes them into file coordinates, using `traversal_order` even when a parent was declared after
its child. Both return the used prefix of caller storage in declaration order and leave the unused
tail unchanged. The root is included.

The evaluator's `skeleton` view, `prepared` offsets and rotations, `length_scale` and
`root_orientation_policy` are read-only. Reusing `storage` overwrites the previous pose.
Copy any results you need before the next call.

### Choose how to interpret a resting turn

Suppose the ASF root faces 90 degrees left and the AMC records zero rotation. Should the
character still face left? `PoseEvaluator.Options.RootOrientationPolicy` controls this.
The default `.rest` keeps that turn. Choose `.basis` if the
producer used the turn only to define the axes for motion. This example supplies a frame
directly so you can see the effect of changing just that option.

```zig
const std = @import("std");
const wingman = @import("wingman");
const acclaim = wingman.acclaim;

test "compare root orientations with zero recorded motion" {
    const allocator = std.testing.allocator;
    const asf =
        \\:version 1.10
        \\:units
        \\ angle deg
        \\:root
        \\ order RZ
        \\ axis XYZ
        \\ position 0 0 0
        \\ orientation 0 0 90
        \\:bonedata
        \\:hierarchy
        \\begin
        \\end
    ;
    var skeleton = try acclaim.Skeleton.parseAlloc(allocator, asf, null, .{});
    defer skeleton.deinit(allocator);
    const frame: acclaim.Motion.Frame = .{
        .skeleton = skeleton.view(),
        .number = 1,
        .values = &.{0},
        .angle_unit = .degrees,
    };
    const Policy = acclaim.PoseEvaluator.Options.RootOrientationPolicy;
    for ([_]Policy{ .rest, .basis }) |policy| {
        var evaluator = try acclaim.PoseEvaluator.initAlloc(allocator, frame.skeleton, .{
            .root_orientation_policy = policy,
        });
        defer evaluator.deinit(allocator);
        var storage: [1]wingman.RigidTransform = undefined;
        const local = try evaluator.localPoseInto(frame, &storage);
        const point = local[0].transformPoint(.{ 1, 0, 0 });
        const expected: [3]f64 = if (policy == .rest) .{ 0, 1, 0 } else .{ 1, 0, 0 };
        for (expected, point) |a, b| try std.testing.expectApproxEqAbs(a, b, 1e-12);
    }
}
```

### Match the producer's coordinates

Set `PoseEvaluator.Options.length_scale` to a positive, finite multiplier. The default of one
keeps file units. If the producer measured distances in centimeters, use `0.01` for meters.
The ASF length declaration alone does not establish a universal conversion.

For readers comparing rotation matrices, let `C` be the static ASF rotation and `M` the
motion rotation. Acclaim applies the first declared rotation first. With column vectors,
X then Y then Z gives `Rz * Ry * Rx`. The shared transform stores its matrix in row-major order.

- The root uses `C * M` for `.rest` and `C * M * transpose(C)` for `.basis`. Both agree when
  the static root orientation is zero. Translation channels add to the static root position
  in file axes regardless of where they occur among the rotations.
- Each other bone uses `C * M * transpose(C)`. Its local starting position comes from
  its parent's direction and length. The evaluator applies no extra bone alignment.

If any bone has a length channel or a nonroot bone has translation channels,
`initAlloc` returns `UnsupportedChannel`. You can still read the raw frames.

### Handle a pose failure

| Error set | What to check |
| --- | --- |
| `PoseEvaluator.InitError` | `OutOfMemory` means preparation could not allocate. Check `length_scale` for `InvalidScale` and the channel list for `UnsupportedChannel`. |
| `PoseEvaluator.EvaluateError` | Use the original view for `WrongSkeleton`. Check frame width and finite numbers for `InvalidFrame`. Provide one slot per bone for `OutputTooSmall` and separate storage for `OverlappingStorage`. |
| Both | `NonFiniteResult` means the geometry or arithmetic produced an infinite value or NaN. Check the input magnitudes and scale. |

A caller-created `Motion.Frame` must supply exactly one finite value per channel and the
correct `angle_unit`. Evaluation ignores its frame number.

Keep output separate from the evaluator, its preparation array, the bones, traversal order
and frame values. The evaluator checks only the part of the destination it will use for
overlap. Keep names and other metadata unchanged too.

All checks before calculation leave the destination untouched on failure. If arithmetic
overflows during evaluation, discard the pose. `NonFiniteResult` can leave earlier local
transforms in array order or earlier global transforms in traversal order. Those global
entries may be scattered across the array. The failing bone and unused tail stay unchanged.

## Further reading

The [Acclaim 1.10 description](https://research.cs.wisc.edu/graphics/Courses/cs-838-1999/Jeff/ASF-AMC.html)
explains the paired formats. Follow [the public API](../src/acclaim.zig) into the
[skeleton reader](../src/acclaim/Skeleton.zig), [motion reader](../src/acclaim/Motion.zig)
or [pose evaluator](../src/acclaim/PoseEvaluator.zig) for the implementation and tests.
