//! An owned, top-left Radiance image. The raster and its color description are independent of the
//! encoded input and temporary workspace. Copies refer to the same allocation.

const std = @import("std");
const ColorDescription = @import("ColorDescription.zig");
const DecodedImage = @This();

/// Image width in pixels.
width: u32,
/// Image height in pixels.
height: u32,
/// Owned three-component samples in tightly packed top-left row order.
pixels: [][3]f32,
/// Basis, transfer and units of the returned samples.
color: ColorDescription,

/// Lends an immutable raster until the pixels are modified or released.
pub fn view(self: DecodedImage) View {
    return .{
        .width = self.width,
        .height = self.height,
        .stride = self.width,
        .pixels = self.pixels,
        .color = self.color,
    };
}

/// Releases the raster with the allocator that produced it. Ends all views and copied ownership.
pub fn deinit(self: *DecodedImage, allocator: std.mem.Allocator) void {
    allocator.free(self.pixels);
    self.* = undefined;
}

/// A top-left raster or crop backed by a live image or caller destination. Preserve the fields and
/// keep the backing live while using the view.
pub const View = struct {
    /// Width of this raster or crop in pixels.
    width: u32,
    /// Height of this raster or crop in pixels.
    height: u32,
    /// Distance between row starts, in three-component samples.
    stride: usize,
    /// Borrowed span through the last pixel, including any padding between rows.
    pixels: []const [3]f32,
    /// Basis, transfer and units of the returned samples.
    color: ColorDescription,

    /// Borrows one logical row without its padding. Returns null past the bottom of the view.
    pub fn row(self: View, y: u32) ?[]const [3]f32 {
        if (y >= self.height) return null;
        return self.pixels[@as(usize, y) * self.stride ..][0..self.width];
    }
};
