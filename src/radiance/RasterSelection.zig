//! A checked top-left region and the portions of each encoded row or column that cross it.

const std = @import("std");
const ImageRegion = @import("../common/ImageRegion.zig");
const Limits = @import("Limits.zig");
const ScanLayout = @import("ScanLayout.zig");

const RasterSelection = @This();

layout: ScanLayout,
region: ImageRegion,
pixel_count: usize,

pub const Error = ImageRegion.Error || error{ SizeOverflow, PixelBudgetExceeded };

pub fn init(layout: ScanLayout, region: ?ImageRegion, limits: Limits) Error!RasterSelection {
    const rectangle = region orelse ImageRegion{
        .x = 0,
        .y = 0,
        .width = layout.width,
        .height = layout.height,
    };
    try rectangle.validate(layout.width, layout.height);
    const count = std.math.mul(
        usize,
        rectangle.width,
        rectangle.height,
    ) catch return error.SizeOverflow;
    if (count > limits.maximum_pixels) return error.PixelBudgetExceeded;
    return .{ .layout = layout, .region = rectangle, .pixel_count = count };
}

pub const Span = struct {
    /// Selected samples in their encoded order.
    words: []const [4]u8,
    /// Row or column index relative to the selection.
    index: usize,
    /// Whether to reverse the samples when writing them in raster order.
    reversed: bool,
};

/// Projects one complete encoded scanline onto the selection.
pub fn select(self: RasterSelection, index: u32, words: []const [4]u8) ?Span {
    const layout = self.layout;
    const region = self.region;
    const leftwards = layout.order.horizontal == .right_to_left;
    const upwards = layout.order.vertical == .bottom_to_top;
    if (layout.order.scanlines == .rows) {
        const y = if (upwards) layout.height - 1 - index else index;
        if (y < region.y or y - region.y >= region.height) return null;
        const start = if (leftwards) layout.width - region.x - region.width else region.x;
        return .{
            .words = words[start..][0..region.width],
            .index = y - region.y,
            .reversed = leftwards,
        };
    }
    const x = if (leftwards) layout.width - 1 - index else index;
    if (x < region.x or x - region.x >= region.width) return null;
    const start = if (upwards) layout.height - region.y - region.height else region.y;
    return .{
        .words = words[start..][0..region.height],
        .index = x - region.x,
        .reversed = upwards,
    };
}
