//! Places an object in another coordinate system by rotating it and then shifting it. A rigid
//! transform preserves distances. For example, turning a shoulder moves the elbow while the length
//! of the upper arm stays the same.
//!
//! Use [transformPoint](#wingman.RigidTransform.transformPoint) to locate a point and
//! [compose](#wingman.RigidTransform.compose) to combine a parent's placement with a child's. BVH
//! and Acclaim return one value per joint or bone. A local pose maps into the parent's coordinates.
//! A global pose maps directly into the file's coordinates.
//!
//! The twelve f64 components are stored by value. Use consistent axes and length units. If you
//! supply a matrix directly, you are responsible for it being a rotation.

const std = @import("std");
const matrix3 = @import("matrix3.zig");
const RigidTransform = @This();
const Matrix = matrix3.Matrix;

/// Three rows of a rotation matrix. Each row gives one output coordinate when multiplied by the
/// input point as a column vector. The columns are the rotated X, Y and Z axes.
rotation: [3][3]f64,
/// Position of the local origin in the destination coordinates. Added after rotation.
translation: [3]f64,

/// Leaves points unchanged. Copy this value and set translation for a shift without a turn.
pub const identity: RigidTransform = .{
    .rotation = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } },
    .translation = .{ 0, 0, 0 },
};

/// Returns `rotation * point + translation`. Use a local point in the same length units as
/// translation. A point at the origin maps to translation. Arithmetic can overflow.
pub fn transformPoint(self: RigidTransform, point: [3]f64) [3]f64 {
    return applyPoint(&self.rotation, self.translation, point);
}

test transformPoint {
    var joint = RigidTransform.identity;
    joint.translation = .{ 2, 0, 0 };
    const tip = joint.transformPoint(.{ 1, 0, 0 });
    try std.testing.expectEqualSlices(f64, &.{ 3, 0, 0 }, &tip);
}

/// Applies child first, then self. Use `parent_global.compose(child_local)` to place the child in
/// file coordinates. The parent rotates the child's offset before adding its own translation. Check
/// the result with [isFinite](#wingman.RigidTransform.isFinite) if overflow is possible.
pub fn compose(self: RigidTransform, child: RigidTransform) RigidTransform {
    var result: RigidTransform = undefined;
    matrix3.multiplyInto(&result.rotation, &self.rotation, &child.rotation);
    result.translation = applyPoint(&self.rotation, self.translation, child.translation);
    return result;
}

test compose {
    // The shoulder turns the arm from positive X toward positive Y.
    const shoulder: RigidTransform = .{
        .rotation = .{ .{ 0, -1, 0 }, .{ 1, 0, 0 }, .{ 0, 0, 1 } },
        .translation = .{ 10, 1, 0 },
    };
    var elbow = RigidTransform.identity;
    elbow.translation = .{ 2, 0, 0 };
    const placed = shoulder.compose(elbow);
    try std.testing.expectEqualSlices(f64, &.{ 10, 3, 0 }, &placed.translation);
}

/// Returns false if any rotation or translation component is NaN or infinite. A finite matrix can
/// still stretch or reflect points. This check leaves the supplied values unchanged.
pub fn isFinite(self: RigidTransform) bool {
    // Check independent components together. Explicit groups avoid assuming a struct layout or
    // reading padding, and the target chooses how these vectors are lowered.
    return finite(.{
        self.rotation[0][0],
        self.rotation[0][1],
        self.rotation[0][2],
        self.rotation[1][0],
    }) and finite(.{
        self.rotation[1][1],
        self.rotation[1][2],
        self.rotation[2][0],
        self.rotation[2][1],
    }) and finite(.{
        self.rotation[2][2],
        self.translation[0],
        self.translation[1],
        self.translation[2],
    });
}

test isFinite {
    var transform = RigidTransform.identity;
    try std.testing.expect(transform.isFinite());
    transform.translation[1] = std.math.inf(f64);
    try std.testing.expect(!transform.isFinite());
}

fn finite(values: @Vector(4, f64)) bool {
    const bits: @Vector(4, u64) = @bitCast(values);
    const magnitude_mask: @Vector(4, u64) = @splat(std.math.maxInt(u64) >> 1);
    const infinity_bits: @Vector(4, u64) = @splat(@bitCast(std.math.inf(f64)));
    const magnitude_bits = bits & magnitude_mask;
    const finite_components = magnitude_bits < infinity_bits;
    return @reduce(.And, finite_components);
}

inline fn applyPoint(rotation: *const Matrix, translation: [3]f64, point: [3]f64) [3]f64 {
    // Each coordinate scales its local axis. Accumulate all three destination coordinates together,
    // starting from the position of the local origin.
    var result: @Vector(3, f64) = translation;
    inline for (0..3) |column| {
        const basis_column: @Vector(
            3,
            f64,
        ) = .{ rotation[0][column], rotation[1][column], rotation[2][column] };
        const point_component: @Vector(3, f64) = @splat(point[column]);
        result += basis_column * point_component;
    }
    return result;
}

test "rigid finiteness covers every component and admits finite extremes" {
    for (0..12) |index| {
        for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |value| {
            var invalid = RigidTransform.identity;
            if (index < 9) {
                invalid.rotation[index / 3][index % 3] = value;
            } else {
                invalid.translation[index - 9] = value;
            }
            try std.testing.expect(!invalid.isFinite());
        }
        var finite_value = RigidTransform.identity;
        if (index < 9) {
            finite_value.rotation[index / 3][index % 3] = std.math.floatMax(f64);
        } else {
            finite_value.translation[index - 9] = -std.math.floatMax(f64);
        }
        try std.testing.expect(finite_value.isFinite());
    }
}

test "rigid composition carries local coordinates through a translated rotated parent" {
    const parent: RigidTransform = .{
        .rotation = .{ .{ 0, -1, 0 }, .{ 1, 0, 0 }, .{ 0, 0, 1 } },
        .translation = .{ 1, 2, 3 },
    };
    const child: RigidTransform = .{
        .rotation = .{ .{ 1, 0, 0 }, .{ 0, 0, -1 }, .{ 0, 1, 0 } },
        .translation = .{ 4, 5, 6 },
    };
    const result = parent.compose(child);
    try std.testing.expectEqualDeep(
        @as(Matrix, .{ .{ 0, 0, 1 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } }),
        result.rotation,
    );
    try std.testing.expectEqualSlices(f64, &.{ -4, 6, 9 }, &result.translation);
    try std.testing.expectEqualSlices(f64, &.{ -1, 7, 11 }, &result.transformPoint(.{ 1, 2, 3 }));
    try std.testing.expect(result.isFinite());
    var invalid = RigidTransform.identity;
    invalid.rotation[1][2] = std.math.nan(f64);
    try std.testing.expect(!invalid.isFinite());
    invalid = RigidTransform.identity;
    invalid.translation[2] = std.math.inf(f64);
    try std.testing.expect(!invalid.isFinite());
}

test "rigid composition evaluates every caller-supplied component without normalization" {
    const parent: RigidTransform = .{
        .rotation = .{ .{ 1, 2, 3 }, .{ 4, 5, 6 }, .{ 7, 8, 9 } },
        .translation = .{ 10, 20, 30 },
    };
    const child: RigidTransform = .{
        .rotation = .{ .{ 9, 8, 7 }, .{ 6, 5, 4 }, .{ 3, 2, 1 } },
        .translation = .{ 3, 5, 7 },
    };
    const expected: RigidTransform = .{
        .rotation = .{ .{ 30, 24, 18 }, .{ 84, 69, 54 }, .{ 138, 114, 90 } },
        .translation = .{ 44, 99, 154 },
    };
    try std.testing.expectEqualDeep(expected, parent.compose(child));
    var assigned = parent;
    assigned = assigned.compose(child);
    try std.testing.expectEqualDeep(expected, assigned);
}
