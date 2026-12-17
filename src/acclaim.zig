//! Acclaim motion capture uses two files. An ASF skeleton lists bones, how they connect and which
//! quantities can change. An AMC recording supplies those quantities for numbered frames.
//!
//! Start with [Skeleton.parseAlloc](#wingman.acclaim.Skeleton.parseAlloc). Pass the same skeleton's
//! view to [Motion.parseAlloc](#wingman.acclaim.Motion.parseAlloc) for each clip. A
//! [frame](#wingman.acclaim.Motion.frame) gives the recorded numbers. To turn them into positions
//! and rotations, prepare a [PoseEvaluator](#wingman.acclaim.PoseEvaluator) once and reuse it
//! across clips.
//!
//! You can release each input file after parsing. Keep the skeleton alive and unchanged until you
//! release every motion and evaluator. Each owner needs one deinit call with the allocator that
//! created it. Failed construction frees partial allocations.
//!
//! Frame numbers can have gaps. The reader preserves them and leaves timing to the caller. Lengths
//! stay in file units unless you choose a scale for pose evaluation.

const Lexer = @import("acclaim/Lexer.zig");

pub const Skeleton = @import("acclaim/Skeleton.zig");
pub const Motion = @import("acclaim/Motion.zig");
pub const PoseEvaluator = @import("acclaim/PoseEvaluator.zig");
pub const Channel = Skeleton.Bone.Channel;
pub const AngleUnit = Skeleton.Units.AngleUnit;
pub const ParseLimits = Lexer.ParseLimits;
pub const ParseError = Lexer.ParseError;
pub const Diagnostic = Lexer.Diagnostic;

test {
    _ = @import("common/ascii_number.zig");
    _ = Skeleton;
    _ = Motion;
    _ = PoseEvaluator;
    _ = Lexer;
}
