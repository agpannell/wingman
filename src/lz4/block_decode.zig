//! Restore a complete raw block or read it in fragments. A complete call uses caller output and
//! optionally borrows preceding bytes as history. The streaming decoder copies reachable history
//! into a separate caller ring, so consumed and produced fragments can retire.
const recovery = @import("block_recovery.zig");

pub const into = recovery.into;
pub const Options = recovery.Options;
pub const Limits = @import("BlockDecodeLimits.zig");
pub const Result = recovery.Result;
pub const Error = recovery.Error;
pub const History = recovery.History;
pub const StreamDecoder = @import("BlockStreamDecoder.zig");

test {
    _ = recovery;
    _ = StreamDecoder;
}
