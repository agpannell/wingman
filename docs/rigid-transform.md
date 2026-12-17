# Locate a joint or point in a pose

Imagine an arm with the elbow two units to the right of the
shoulder. When the shoulder turns a quarter turn upward, the
elbow moves too. The distance between the two joints stays the
same. A **rigid transform** describes that kind of movement
with a rotation and a shift, called a **translation**.

Both [BVH](bvh.md) and [Acclaim](acclaim.md) give you a
`wingman.RigidTransform` for each joint or bone in a pose.
You can also construct one directly. The examples use the
[Wingman package with Zig 0.17.0](../README.md#use-it-in-a-project).

## Locate a point

A point has three coordinates in X, Y, Z order. The **origin**
is the point `(0, 0, 0)` in the coordinate system you are using.
In this example the elbow is the origin for measuring along the
forearm. A point one unit farther along the forearm has elbow
coordinates `(1, 0, 0)`.

Start with `RigidTransform.identity`, which leaves every point
in place. Set `translation` to the elbow's position measured from
the shoulder. Now `transformPoint` converts a point measured from
the elbow to one measured from the shoulder.

```zig
const std = @import("std");
const RigidTransform = @import("wingman").RigidTransform;

test "locate the wrist relative to the shoulder" {
    var elbow = RigidTransform.identity;
    elbow.translation = .{ 2, 0, 0 };

    const wrist = elbow.transformPoint(.{ 1, 0, 0 });
    try std.testing.expectEqualSlices(f64, &.{ 3, 0, 0 }, &wrist);
    const origin = elbow.transformPoint(.{ 0, 0, 0 });
    try std.testing.expectEqualSlices(f64, &elbow.translation, &origin);
}
```

If you only need a joint's position, read its `translation`
directly. Use `transformPoint` when the point is offset from
the joint, such as the tip of a bone.

## Turn the shoulder

A **local** transform describes a joint relative to its parent.
A **global** transform describes it in the coordinate system of
the motion file. A root joint has no parent, so its local and
global transforms agree.

Place the shoulder at `(10, 1, 0)` in file coordinates. Rotate
it a quarter turn so positive X now points along positive Y.
The elbow's local offset stays `(2, 0, 0)`. The shoulder rotates
that offset to `(0, 2, 0)` and adds its own position. This
puts the elbow at `(10, 3, 0)`.

```text
Before the turn                     After the turn

                                    (10,4)  wrist
                                               |
                                    (10,3)  elbow
                                               |
                                               |
shoulder ───── elbow ── wrist       (10,1)  shoulder
 (10,1)        (12,1)   (13,1)
```

All three Z coordinates stay zero. Use
`parent_global.compose(child_local)` to obtain the child's global
transform. The child acts on the point first, then the parent.

```zig
const std = @import("std");
const RigidTransform = @import("wingman").RigidTransform;

test "turn the arm and locate the wrist in file coordinates" {
    const shoulder: RigidTransform = .{
        .rotation = .{
            .{ 0, -1, 0 },
            .{ 1, 0, 0 },
            .{ 0, 0, 1 },
        },
        .translation = .{ 10, 1, 0 },
    };
    var elbow = RigidTransform.identity;
    elbow.translation = .{ 2, 0, 0 };

    const placed = shoulder.compose(elbow);
    try std.testing.expectEqualSlices(f64, &.{ 10, 3, 0 }, &placed.translation);

    const wrist: [3]f64 = .{ 1, 0, 0 };
    const direct = placed.transformPoint(wrist);
    const in_two_steps = shoulder.transformPoint(elbow.transformPoint(wrist));
    try std.testing.expectEqualSlices(f64, &.{ 10, 4, 0 }, &direct);
    try std.testing.expectEqualSlices(f64, &in_two_steps, &direct);
}
```

Reversing the call to `elbow.compose(shoulder)` would add two to
X **after** the turn. That places the origin at `(12, 1, 0)`.
In this example the order determines whether the two-unit offset
points along X or Y.

### Read the rotation matrix

`rotation` is a `[3][3]f64` matrix stored one row at a time.
The input point is treated as a column. Each row multiplies
the three input coordinates and adds the products to get one
rotated coordinate. Then the corresponding component of
`translation` (a `[3]f64`) is added.

| Row in the example | Rotated coordinate | After translation |
| --- | --- | --- |
| `{ 0, -1, 0 }` | `-y` | `10 - y` |
| `{ 1, 0, 0 }` | `x` | `1 + x` |
| `{ 0, 0, 1 }` | `z` | `z` |

You can also read down a column to see where a local axis points.
The first column is `(0, 1, 0)`, so moving along the arm's X axis
moves upward in this example. Your file determines which axis
represents up and what a unit of distance means. Keep point
coordinates and translations in the same units.

## Check the same arm in a motion file

This BVH frame records three position values for the shoulder
and a 90-degree turn around Z. The elbow has a fixed offset.
The end site marks the wrist, one more unit along the arm.

```zig
const std = @import("std");
const wingman = @import("wingman");
const bvh = wingman.bvh;

test "compare local and global joint positions" {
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
        \\Frames: 1
        \\Frame Time: 0.04
        \\10 1 0 90
    ;
    const allocator = std.testing.allocator;
    var motion = try bvh.Motion.parseAlloc(allocator, source, null, .{});
    defer motion.deinit(allocator);
    const frame = motion.frame(0) orelse return error.MissingFrame;

    var local_storage: [3]wingman.RigidTransform = undefined;
    var global_storage: [3]wingman.RigidTransform = undefined;
    const local = try bvh.localPoseInto(frame, &local_storage, .{});
    const global = try bvh.globalPoseInto(frame, &global_storage, .{});

    try std.testing.expectEqualSlices(f64, &.{ 2, 0, 0 }, &local[1].translation);
    const wrist = global[1].compose(local[2]);
    for ([_]f64{ 10, 4, 0 }, wrist.translation, global[2].translation) |expected, manual, actual| {
        try std.testing.expectApproxEqAbs(expected, manual, 1e-12);
        try std.testing.expectApproxEqAbs(expected, actual, 1e-12);
    }
}
```

Both pose calls write into your arrays. The example uses separate
arrays so the second call leaves the first pose available.
`global[1]` already includes the shoulder's placement. Composing
it with `local[2]` adds the final step to the wrist. When you
already have `global[2]`, read its translation directly.

The BVH reader computes a rotation from an angle, so small
rounding differences are possible. The example allows an
absolute difference of `1e-12` in these coordinates.

- [BVH poses](bvh.md#evaluate-local-or-global-poses) include an
  entry for each end site. The example's wrist is one.
- [Acclaim poses](acclaim.md#prepare-and-evaluate-poses) place
  each bone's origin at its starting joint. To find its endpoint,
  multiply each component of `bone.direction` by `bone.length`
  and the evaluator's `length_scale`. Pass that local point to
  the bone's global `transformPoint`. The [Acclaim example](../examples/acclaim.zig)
  shows the calculation.

## Check numerical results

A transform contains twelve `f64` numbers and borrows no storage.
Copying a transform gives an independent value. Its operations
allocate nothing. They use the supplied numbers directly, so even
finite inputs can overflow during arithmetic.

`isFinite()` checks all twelve components for infinity or NaN
(an undefined numerical result). It cannot tell whether the
matrix is a valid rotation. For a rotation, the three axes must
each have length one, meet at right angles and preserve the
original handedness (a mirror image reverses it). Wingman leaves a manually supplied matrix
unchanged even if it stretches or mirrors the object.

```zig
const std = @import("std");
const RigidTransform = @import("wingman").RigidTransform;

test "distinguish finite numbers from a valid rotation" {
    var stretch = RigidTransform.identity;
    stretch.rotation[0][0] = 2;
    try std.testing.expect(stretch.isFinite());
    const point = stretch.transformPoint(.{ 1, 0, 0 });
    try std.testing.expectEqual(2, point[0]);

    var far = RigidTransform.identity;
    far.translation[0] = std.math.floatMax(f64);
    try std.testing.expect(far.isFinite());
    const beyond = far.compose(far);
    try std.testing.expect(!beyond.isFinite());
    const moved = far.transformPoint(far.translation);
    try std.testing.expect(!std.math.isFinite(moved[0]));
}
```

If a transformed point must be finite, check each coordinate
of the returned point with `std.math.isFinite`. Checking the
transform alone cannot detect overflow in a later point calculation.

[RigidTransform source](../src/common/RigidTransform.zig) ·
[BVH guide](bvh.md) · [Acclaim guide](acclaim.md)
