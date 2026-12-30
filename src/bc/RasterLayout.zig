//! The same raster in two representations. Block pitches count encoded bytes. Texel pitches count
//! component samples, including for floating-point RGB. Neither span includes final-row padding.

const std = @import("std");
const bc = @import("../bc.zig");

blocks: BlockRows,
texels: TexelRows,

/// Invalid dimensions or a row layout that cannot describe the raster's storage.
pub const Error = error{
    /// The width or height is zero.
    InvalidExtent,
    /// The pitch is smaller than one complete row.
    InvalidRowPitch,
    /// A row length, block count or storage span exceeds `usize`, or a work estimate exceeds `u64`.
    SizeOverflow,
};

/// Checked geometry in blocks and bytes. The used span ends at the last block in the final row.
pub const BlockRows = struct {
    columns: usize,
    rows: usize,
    row_bytes: usize,
    count: usize,
    pitch: usize,
    span: usize,

    pub fn init(width: u32, height: u32, format: bc.Format, row_pitch: usize) Error!BlockRows {
        if (width == 0 or height == 0) return error.InvalidExtent;
        const columns = (@as(usize, width) - 1) / 4 + 1;
        const rows = (@as(usize, height) - 1) / 4 + 1;
        const row_bytes = std.math.mul(
            usize,
            columns,
            format.encodedBlockByteCount(),
        ) catch return error.SizeOverflow;
        const pitch = if (row_pitch == 0) row_bytes else row_pitch;
        const span = try rowSpan(rows, row_bytes, pitch);
        const count = std.math.mul(usize, columns, rows) catch return error.SizeOverflow;
        return .{
            .columns = columns,
            .rows = rows,
            .row_bytes = row_bytes,
            .count = count,
            .pitch = pitch,
            .span = span,
        };
    }

    /// Clear gaps only after every block has been written successfully.
    pub fn clearPadding(self: BlockRows, output: []u8) void {
        if (self.pitch == self.row_bytes) return;
        for (0..self.rows - 1) |row| {
            const start = row * self.pitch;
            @memset(output[start + self.row_bytes .. start + self.pitch], 0);
        }
    }
};

/// Checked sample pitch and span, plus the corresponding storage size in bytes.
pub const TexelRows = struct {
    pitch: usize,
    span: usize,
    bytes: usize,

    pub fn init(width: u32, height: u32, layout: bc.TexelLayout, row_pitch: usize) Error!TexelRows {
        if (width == 0 or height == 0) return error.InvalidExtent;
        const row_samples = std.math.mul(
            usize,
            width,
            layout.componentCount(),
        ) catch return error.SizeOverflow;
        const pitch = if (row_pitch == 0) row_samples else row_pitch;
        const span = try rowSpan(height, row_samples, pitch);
        const sample_bytes: usize = if (layout == .rgb_f32) @sizeOf(f32) else 1;
        const bytes = std.math.mul(usize, span, sample_bytes) catch return error.SizeOverflow;
        return .{ .pitch = pitch, .span = span, .bytes = bytes };
    }
};

// The final row ends at its last logical element. Inter-row padding belongs to the used span.
fn rowSpan(height: usize, row_size: usize, pitch: usize) Error!usize {
    if (pitch < row_size) return error.InvalidRowPitch;
    const prefix = std.math.mul(usize, height - 1, pitch) catch return error.SizeOverflow;
    return std.math.add(usize, prefix, row_size) catch return error.SizeOverflow;
}

test "a single row needs no trailing padding even at the largest pitch" {
    const pitch = std.math.maxInt(usize);
    const blocks = try BlockRows.init(5, 4, .bc7, pitch);
    try std.testing.expectEqual(32, blocks.span);
    var payload: [33]u8 = @splat(0xa5);
    blocks.clearPadding(&payload);
    try std.testing.expectEqual(@as([33]u8, @splat(0xa5)), payload);
    try std.testing.expectError(error.SizeOverflow, BlockRows.init(5, 5, .bc7, pitch));

    const texels = try TexelRows.init(5, 1, .rgb_f32, pitch);
    try std.testing.expectEqual(15, texels.span);
    try std.testing.expectEqual(60, texels.bytes);
    // The sample count fits, but converting the pitched span to bytes would overflow.
    try std.testing.expectError(error.SizeOverflow, TexelRows.init(5, 2, .rgb_f32, pitch / 4));
}
