//! An image with its own floating-point pixels in rows from top to bottom. You can release the
//! encoded bytes and reuse the scratch buffer as soon as decoding succeeds. Copying this value
//! shares the allocation. Call `deinit` only once, after the last use of any view or row.

const std = @import("std");
const ColorDescription = @import("ColorDescription.zig");
const DecodedImage = @This();

/// Image width in pixels.
width: u32,
/// Image height in pixels.
height: u32,
/// Consecutive pixels with no row padding. Pixel (x, y) is at index `y * width + x`.
pixels: [][3]f32,
/// Basis, transfer and units of the returned samples.
color: ColorDescription,

/// Returns a read-only view without copying pixels. Its stride equals the image width. Finish
/// reading the view before modifying or releasing the pixels.
pub fn view(self: DecodedImage) View {
    return .{
        .width = self.width,
        .height = self.height,
        .stride = self.width,
        .pixels = self.pixels,
        .color = self.color,
    };
}

/// Frees the pixels with the original allocator. All copies, views and rows become invalid.
pub fn deinit(self: *DecodedImage, allocator: std.mem.Allocator) void {
    allocator.free(self.pixels);
    self.* = undefined;
}

/// A read-only image or crop. The pixels belong to the image or destination buffer. Keep that
/// storage alive and unchanged while reading the view. Neither the source bytes nor the scratch
/// buffer are needed after decoding.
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

    /// Borrows one row without padding. Row zero is the top of the selection, even for a crop taken
    /// from the middle of the picture. Returns null when `y` is at least `height`.
    pub fn row(self: View, y: u32) ?[]const [3]f32 {
        if (y >= self.height) return null;
        return self.pixels[@as(usize, y) * self.stride ..][0..self.width];
    }
};
