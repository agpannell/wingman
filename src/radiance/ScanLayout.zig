//! Dimensions and scanline order from a Radiance picture's resolution record. Each scanline stores
//! one complete row or column. The signed axis listed first advances between scanlines. The second
//! advances between pixels within a scanline. Coordinates returned by this type start at the top
//! left, regardless of the stored order. The layout retains no input bytes.

const std = @import("std");
const ascii_number = @import("../common/ascii_number.zig");
const ScanLayout = @This();
const testing = std.testing;

/// Number of pixels across the image. A resolution record requires a positive width.
width: u32,
/// Number of pixels down the image. A resolution record requires a positive height.
height: u32,
/// Order of rows or columns and the direction of travel along each axis.
order: Order = .{},

/// Scanline traversal and direction along each axis. The default writes `-Y height +X width`.
pub const Order = struct {
    /// A row groups horizontal neighbors. A column groups vertical neighbors.
    scanlines: enum { rows, columns } = .rows,
    /// Direction of increasing stored X index. Radiance writes `+X` for left to right.
    horizontal: enum { left_to_right, right_to_left } = .left_to_right,
    /// Direction of increasing stored Y index. Radiance writes `-Y` for top to bottom.
    vertical: enum { top_to_bottom, bottom_to_top } = .top_to_bottom,
};

/// One coordinate in a top-left image raster.
pub const Position = struct {
    /// Zero-based distance from the left edge in pixels.
    x: u32,
    /// Zero-based distance from the top edge in pixels.
    y: u32,
};

/// A malformed resolution record or a dimension outside the positive u32 range.
pub const ParseError = error{InvalidResolution};

/// A zero dimension or a failure reported by the supplied writer.
pub const WriteError = std.Io.Writer.Error || error{InvalidExtent};

/// Parses one resolution record without its line ending. Each signed uppercase axis appears once
/// and is followed by an unsigned decimal dimension. Spaces and tabs separate tokens.
pub fn parseResolution(line: []const u8) ParseError!ScanLayout {
    var tokens = std.mem.tokenizeAny(u8, line, " \t");
    const first = try AxisExtent.parse(&tokens);
    const second = try AxisExtent.parse(&tokens);
    if (first.axis == second.axis or tokens.next() != null) return error.InvalidResolution;

    const columns = first.axis == .x;
    const x = if (columns) first else second;
    const y = if (columns) second else first;
    return .{
        .width = x.extent,
        .height = y.extent,
        .order = .{
            .scanlines = if (columns) .columns else .rows,
            .horizontal = if (x.increasing) .left_to_right else .right_to_left,
            .vertical = if (y.increasing) .bottom_to_top else .top_to_bottom,
        },
    };
}

test parseResolution {
    const layout = try parseResolution("-X 3 +Y 2");
    try testing.expectEqual(3, layout.scanlineCount());
    try testing.expectEqual(2, layout.scanlineLength());
    try testing.expectEqual(Position{ .x = 2, .y = 1 }, layout.rasterPosition(0, 0).?);
    try testing.expectEqual(Position{ .x = 0, .y = 0 }, layout.rasterPosition(2, 1).?);
}

/// Writes the signed axes and decimal dimensions, followed by LF. A zero dimension fails before
/// writing. The caller owns the writer and flushes it. A writer failure can leave a prefix.
pub fn writeResolution(self: ScanLayout, writer: *std.Io.Writer) WriteError!void {
    if (self.width == 0 or self.height == 0) return error.InvalidExtent;
    const x_sign: u8 = if (self.order.horizontal == .left_to_right) '+' else '-';
    const y_sign: u8 = if (self.order.vertical == .top_to_bottom) '-' else '+';
    switch (self.order.scanlines) {
        .rows => try writer.print(
            "{c}Y {d} {c}X {d}\n",
            .{ y_sign, self.height, x_sign, self.width },
        ),
        .columns => try writer.print(
            "{c}X {d} {c}Y {d}\n",
            .{ x_sign, self.width, y_sign, self.height },
        ),
    }
}

/// Number of scanlines in stored order. This is the height for rows and the width for columns.
pub fn scanlineCount(self: ScanLayout) u32 {
    return if (self.order.scanlines == .rows) self.height else self.width;
}

/// Number of pixels in each stored scanline. This is the width for rows and the height for columns.
pub fn scanlineLength(self: ScanLayout) u32 {
    return if (self.order.scanlines == .rows) self.width else self.height;
}

/// Exact number of pixels before applying storage limits. The product of two u32 dimensions fits in
/// u64.
pub fn pixelCount(self: ScanLayout) u64 {
    return @as(u64, self.width) * self.height;
}

/// Maps a file scanline and a pixel within it to coordinates measured from the top left. Both
/// inputs start at zero. For `+X 4 +Y 3`, the first column runs from bottom to top, so `(0, 0)`
/// maps to `(0, 2)`. Returns null if either input is out of range.
pub fn rasterPosition(self: ScanLayout, scanline: u32, pixel: u32) ?Position {
    if (scanline >= self.scanlineCount() or pixel >= self.scanlineLength()) return null;
    const columns = self.order.scanlines == .columns;
    const x = if (columns) scanline else pixel;
    const y = if (columns) pixel else scanline;
    return .{
        .x = if (self.order.horizontal == .left_to_right) x else self.width - 1 - x,
        .y = if (self.order.vertical == .top_to_bottom) y else self.height - 1 - y,
    };
}

const AxisExtent = struct {
    axis: Axis,
    increasing: bool,
    extent: u32,

    const Axis = enum { x, y };

    fn parse(tokens: *std.mem.TokenIterator(u8, .any)) ParseError!AxisExtent {
        const axis_text = tokens.next() orelse return error.InvalidResolution;
        const extent_text = tokens.next() orelse return error.InvalidResolution;
        if (axis_text.len != 2 or (axis_text[0] != '+' and axis_text[0] != '-')) {
            return error.InvalidResolution;
        }
        const axis: Axis = switch (axis_text[1]) {
            'X' => .x,
            'Y' => .y,
            else => return error.InvalidResolution,
        };
        const extent = ascii_number.integer(extent_text) catch return error.InvalidResolution;
        if (extent == 0) return error.InvalidResolution;
        return .{ .axis = axis, .increasing = axis_text[0] == '+', .extent = extent };
    }
};

test "all signed axis orders map an asymmetric raster and write the authored records" {
    // In the top-left raster, the first row contains 0, 1, 2 and the next contains 3, 4, 5. Each
    // sequence below lists those labels in file order.
    const Case = struct { resolution: []const u8, labels: [6]u8, scanline_length: u32 };
    const cases = [_]Case{
        .{ .resolution = "-Y 2 +X 3\n", .labels = .{ 0, 1, 2, 3, 4, 5 }, .scanline_length = 3 },
        .{ .resolution = "-Y 2 -X 3\n", .labels = .{ 2, 1, 0, 5, 4, 3 }, .scanline_length = 3 },
        .{ .resolution = "+Y 2 +X 3\n", .labels = .{ 3, 4, 5, 0, 1, 2 }, .scanline_length = 3 },
        .{ .resolution = "+Y 2 -X 3\n", .labels = .{ 5, 4, 3, 2, 1, 0 }, .scanline_length = 3 },
        .{ .resolution = "+X 3 -Y 2\n", .labels = .{ 0, 3, 1, 4, 2, 5 }, .scanline_length = 2 },
        .{ .resolution = "-X 3 -Y 2\n", .labels = .{ 2, 5, 1, 4, 0, 3 }, .scanline_length = 2 },
        .{ .resolution = "+X 3 +Y 2\n", .labels = .{ 3, 0, 4, 1, 5, 2 }, .scanline_length = 2 },
        .{ .resolution = "-X 3 +Y 2\n", .labels = .{ 5, 2, 4, 1, 3, 0 }, .scanline_length = 2 },
    };
    for (cases) |case| {
        const layout = try parseResolution(case.resolution[0 .. case.resolution.len - 1]);
        try testing.expectEqual(3, layout.width);
        try testing.expectEqual(2, layout.height);
        try testing.expectEqual(6, layout.pixelCount());
        try testing.expectEqual(case.scanline_length, layout.scanlineLength());
        try testing.expectEqual(6 / case.scanline_length, layout.scanlineCount());
        for (case.labels, 0..) |label, index| {
            const scanline: u32 = @intCast(index / case.scanline_length);
            const pixel: u32 = @intCast(index % case.scanline_length);
            const position = layout.rasterPosition(scanline, pixel).?;
            try testing.expectEqual(label, position.y * 3 + position.x);
        }
        try testing.expect(layout.rasterPosition(layout.scanlineCount(), 0) == null);
        try testing.expect(layout.rasterPosition(0, layout.scanlineLength()) == null);

        var bytes: [32]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&bytes);
        try layout.writeResolution(&writer);
        try testing.expectEqualStrings(case.resolution, writer.buffered());
    }
}

test "resolution admission separates decimal syntax from storage size" {
    const layout = try parseResolution(" \t-Y\t4294967295 +X 4294967295  ");
    try testing.expectEqual(18_446_744_065_119_617_025, layout.pixelCount());
    for ([_][]const u8{
        "",              "-Y 2",               "-Y 0 +X 3",       "-Y 2 +X 0",   "-Y -2 +X 3",
        "-Y 2 +X +3",    "-Y 4294967296 +X 3", "-Y 2 +X 4_096",   "-Y 2 +X 0x3", "-Y 2 +Y 3",
        "-y 2 +X 3",     "Y 2 +X 3",           "-Y 2 +X 3 extra", "-Y 2 +X 3\r", "-Y 2\n+X 3",
        "-Y 2 +X 3\x00",
    }) |line|
        try testing.expectError(error.InvalidResolution, parseResolution(line));

    var bytes: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    const empty: ScanLayout = .{ .width = 3, .height = 0 };
    try testing.expectError(error.InvalidExtent, empty.writeResolution(&writer));
    try testing.expectEqual(0, writer.buffered().len);
    try testing.expect(empty.rasterPosition(0, 0) == null);
}

test writeResolution {
    const layout: ScanLayout = .{ .width = 3, .height = 2 };
    var too_short: [4]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&too_short);
    try testing.expectError(error.WriteFailed, layout.writeResolution(&writer));
}
