//! Write complete raw blocks with greedy matching or the HC search. Use bound for either encoder's
//! output capacity and supply its workspace. The result borrows the used output prefix. Either
//! encoder borrows an optional dictionary for the call.
const greedy = @import("greedy_encode.zig");

pub const into = greedy.into;
pub const bound = greedy.bound;
pub const max_input_bytes = greedy.max_input_bytes;
pub const Options = greedy.Options;
pub const Workspace = @import("BlockEncodeWorkspace.zig");
pub const Error = greedy.Error;
pub const hc = @import("hc.zig");

test {
    _ = greedy;
    _ = hc;
    _ = Workspace;
}
