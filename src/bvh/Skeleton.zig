//! The shape of a BVH skeleton and the meaning of its recorded channels. Use joint indices to
//! follow parent links. Several joints can have the same name, and end sites have no name.
//!
//! The [Motion](#wingman.bvh.Motion) owns the joint array and the text behind the names. Copies of
//! this skeleton and its views borrow those allocations. Leave them unchanged and release the
//! motion after the last use.

const Skeleton = @This();

/// Joints in file order. Each parent appears before its children. Roots and end sites also have
/// indices.
joints: []const Joint,
/// Number of scalar channel values in every frame across all joints.
channel_count: u32,
/// Copied hierarchy prefix backing joint names; excludes the MOTION section. Owned by Motion.
source: []const u8,

/// Meaning of one recorded number. The tx, ty and tz channels are positions in file units along X,
/// Y and Z. The rx, ry and rz channels are angles in degrees around those axes.
pub const Channel = enum { tx, ty, tz, rx, ry, rz };

/// One entry in the hierarchy. The joint index also identifies its transform in a pose. An end site
/// marks the tip of a chain and contributes an offset but no channels.
pub const Joint = struct {
    /// Case-sensitive name borrowed from the hierarchy text, or null for an end site.
    name: ?[]const u8,
    /// Parent array index, or null for each root. Parents always precede their children.
    parent: ?u32,
    /// Parent-relative static offset in file units and parent axes; root offsets use file axes.
    offset: [3]f64,
    /// Ordered channel meanings; only the first channel_count entries are active.
    channels: [6]Channel = @splat(.rx),
    /// Active channel count, at most six. End sites and other static joints use zero.
    channel_count: u8 = 0,
    /// First value for this joint in a frame's channel array; static joints consume no values.
    channel_offset: u32 = 0,

    /// Borrows the first channel_count entries of channels. Pair them with
    /// [jointValues](#wingman.bvh.Motion.Frame.jointValues) to interpret a frame. The order can
    /// differ between joints.
    pub fn channelOrder(self: *const Joint) []const Channel {
        return self.channels[0..self.channel_count];
    }
};

/// Joint records and frame width borrowed from a motion. Obtain a view with
/// [view](#wingman.bvh.Skeleton.view) or use the one in a frame.
pub const View = struct {
    /// Borrowed source-preorder records, including unnamed end sites.
    joints: []const Joint,
    /// Required width of a frame's flat channel values.
    channel_count: u32,
};

/// Borrows immutable hierarchy/channel data until the owning Motion is released or modified.
pub fn view(self: *const Skeleton) View {
    return .{ .joints = self.joints, .channel_count = self.channel_count };
}
