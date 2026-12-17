//! Caller-owned scratch for one participant in a parallel BLAKE3 update. Reserve an entry for the
//! calling thread and each additional participant. Keep each entry at its address while the call is
//! active. `updateParallel` initializes the entries it uses, joins all submitted work, and empties
//! the input slices of participating entries before returning.
//!
//! Key-derived values can remain in the scratch. Call `clear` to erase sensitive entries when their
//! use ends. Manage the fields through these operations.

const std = @import("std");
const compression = @import("compression.zig");
const ParallelWorkspace = @This();
const ChainingValue = compression.Cv;

/// Internal copied mode key; retained until overwritten or clear erases it.
key: ChainingValue,
/// Internal hashing-mode flags for the admitted job.
mode: u32,
/// Borrowed job bytes. Participating entries have an empty slice after return.
input: []const u8,
/// Zero-based index of the job's first complete chunk.
counter: u64,
/// Ordered left/right subtree children, kept separate for possible root compression.
result: [2]ChainingValue,
/// Temporary chunk/parent values. Only the current job's active prefix is initialized.
batch: [128]ChainingValue,
/// Aligned transpose/compression scratch; it can retain key-derived words between operations.
messages: [256]u32 align(64),

/// Zeros the entire reservation with volatile stores, including key-derived scratch. The next
/// parallel update initializes any entries it uses.
pub fn clear(self: *ParallelWorkspace) void {
    const bytes: [*]volatile u8 = @ptrCast(self);
    for (bytes[0..@sizeOf(ParallelWorkspace)]) |*byte| byte.* = 0;
}

test "clear erases the complete parallel workspace reservation" {
    var workspace: ParallelWorkspace = undefined;
    @memset(std.mem.asBytes(&workspace), 0xa5);
    workspace.clear();
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&workspace), 0));
}
