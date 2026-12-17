//! Read a BVH motion capture file. Its skeleton connects joints and describes their resting
//! offsets. A channel is one changing quantity, such as a shoulder angle. Each recorded frame
//! supplies one value per channel.
//!
//! [Motion.parseAlloc](#wingman.bvh.Motion.parseAlloc) reads the whole clip. Borrow a
//! [frame](#wingman.bvh.Motion.frame) to inspect the recorded numbers. Rotations are in degrees.
//! The file supplies the interval in seconds but sets no universal unit of length.
//!
//! To locate joints, pass the frame and your own [RigidTransform](#wingman.RigidTransform) buffer
//! to [localPoseInto](#wingman.bvh.localPoseInto) for positions relative to each parent or
//! [globalPoseInto](#wingman.bvh.globalPoseInto) for positions in the file's coordinates. Both
//! include unnamed endpoints. Release the clip once with [deinit](#wingman.bvh.Motion.deinit).

const Lexer = @import("bvh/Lexer.zig");
const pose = @import("bvh/pose.zig");

pub const Motion = @import("bvh/Motion.zig");
pub const Skeleton = @import("bvh/Skeleton.zig");
pub const Channel = Skeleton.Channel;
pub const ParseLimits = Lexer.ParseLimits;
pub const ParseError = Lexer.ParseError;
pub const Diagnostic = Lexer.Diagnostic;
pub const PoseOptions = pose.PoseOptions;
pub const PoseError = pose.PoseError;
pub const localPoseInto = pose.localPoseInto;
pub const globalPoseInto = pose.globalPoseInto;

test {
    _ = @import("common/ascii_number.zig");
    _ = Motion;
    _ = Skeleton;
    _ = Lexer;
    _ = pose;
}
