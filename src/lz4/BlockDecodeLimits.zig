//! Resource limits for one raw block. Work adds accepted encoded bytes to restored bytes.
//! Dictionary setup is outside this count. A streaming worker restarts its counters at nextBlock.
const std = @import("std");

/// Maximum accepted encoded bytes in one raw block.
input_bytes: u64 = std.math.maxInt(u64),
/// Maximum restored bytes in one raw block.
output_bytes: u64 = std.math.maxInt(u64),
/// Maximum accepted encoded plus restored bytes.
work_units: u64 = std.math.maxInt(u64),
