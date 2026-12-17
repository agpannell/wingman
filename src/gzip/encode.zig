//! Write a gzip member into a complete buffer or with a streaming encoder. Use bound to size output
//! for a complete call. Each member starts with fresh history and includes its own checksum and
//! size trailer.
const std = @import("std");
const deflate = @import("../deflate.zig");
const overlaps = @import("../common/byte_ranges.zig").overlaps;
const header_encode = @import("header_encode.zig");
const decoding = @import("decode.zig");
const Header = @import("Header.zig");
const DecoderWorkspace = deflate.decode.Workspace;

pub const Options = @import("EncodeOptions.zig");
pub const StreamEncoder = @import("StreamEncoder.zig");
pub const Workspace = deflate.encode.Workspace;
pub const Compression = deflate.encode.Compression;
pub const Limits = deflate.encode.Limits;
pub const Action = deflate.encode.Action;
pub const Status = deflate.encode.Status;
pub const Progress = deflate.encode.Progress;
pub const Stats = deflate.encode.Stats;

/// Storage, settings, and encoding failures for one complete member.
pub const Error = deflate.encode.Error || error{HeaderTooLong};

/// Returns a sufficient byte capacity for a complete member, including its selected metadata and
/// trailer. Explicit flushes can require additional bytes. Header sizing checks the metadata here.
/// The encoder validates compression and resource limits during setup and encoding.
pub fn bound(
    source_bytes: usize,
    options: Options,
) error{ HeaderTooLong, CounterOverflow, InvalidOptions }!usize {
    return std.math.add(
        usize,
        try deflate.encode.bound(source_bytes),
        try header_encode.size(options) + 8,
    ) catch error.CounterOverflow;
}

/// Encodes one member and returns its used prefix in caller output. Keep source, output and
/// workspace separate. Metadata can overlap source. Keep it disjoint from output and workspace.
/// Scratch and output can change on failure.
pub fn into(source: []const u8, output: []u8, workspace: *Workspace, options: Options) Error![]u8 {
    if (overlaps(source, output)) return error.OverlappingStorage;
    if (overlaps(source, std.mem.asBytes(workspace))) return error.OverlappingStorage;
    if (overlaps(output, std.mem.asBytes(workspace))) return error.OverlappingStorage;
    inline for (.{ options.extra, options.name, options.comment }) |field| {
        if (field) |bytes| if (overlaps(bytes, output)) return error.OverlappingStorage;
    }
    var encoder: StreamEncoder = undefined;
    try encoder.reset(workspace, options);
    const progress = encoder.step(source, output, .finish) catch |err| switch (err) {
        // This is the only step, using a complete source and finish action.
        error.InvalidState, error.NeedReset => unreachable,
        else => |failure| return failure,
    };
    if (progress.status != .complete) return error.OutputTooSmall;
    return output[0..progress.produced];
}

test {
    _ = Options;
    _ = StreamEncoder;
}
