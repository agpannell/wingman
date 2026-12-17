//! Pixels to save as a PNG. Start with [rgba8](#wingman.png.ImageInput.rgba8) or
//! [rgba16](#wingman.png.ImageInput.rgba16) for tightly packed red, green, blue and alpha values.
//! Set the fields yourself for other layouts or padding between rows.
//!
//! Keep the samples, palette and transparency data alive and unchanged until encoding finishes.
//! Supply color values before multiplication by alpha. The encoder preserves these values.

const std = @import("std");
const format = @import("format.zig");
const ColorType = format.ColorType;
const Samples = format.Samples;
const Transparency = format.Transparency;

const ImageInput = @This();
/// Invalid dimensions, overflowing sample count or a mismatched texel slice.
pub const Error = error{ InvalidImageExtent, SizeOverflow, InvalidTexelCount };

/// Nonzero PNG width, at most 2^31-1.
width: u32,
/// Nonzero PNG height, at most 2^31-1.
height: u32,
/// Channels in one pixel, in the order given by [ColorType](#wingman.png.ColorType).
color_type: ColorType,
/// Bits per channel or palette index. A four-channel RGBA8 pixel has bit depth 8.
bit_depth: u8,
/// Rows from top to bottom. [Samples](#wingman.png.Samples) defines the stride units.
samples: Samples,
/// Required indexed RGB table; optional suggested palette for RGB/RGBA only.
palette: []const [3]u8 = &.{},
/// Explicit transparent source codes or palette alpha, never inferred from samples.
transparency: Transparency = .none,

/// Borrows exactly `width * height * 4` bytes. Each pixel starts with red and ends with alpha,
/// where 0 means transparent and 255 means opaque. Use [alloc](#wingman.png.encode.alloc) to write
/// the picture.
pub fn rgba8(texels: []const u8, width: u32, height: u32) Error!ImageInput {
    try validateRgbaCount(texels.len, width, height);
    return .{
        .width = width,
        .height = height,
        .color_type = .rgba,
        .bit_depth = 8,
        .samples = .{ .packed_bytes = .{ .bytes = texels } },
    };
}

test rgba8 {
    try std.testing.expectError(error.InvalidImageExtent, rgba8(&.{}, 0, 1));
    try std.testing.expectError(error.InvalidImageExtent, rgba8(&.{}, 0x80000000, 1));
    try std.testing.expectError(error.InvalidTexelCount, rgba8(&.{}, 1, 1));
}

/// Borrows exactly `width * height * 4` native `u16` values in RGBA order. Alpha ranges from 0
/// (transparent) to 65535 (opaque). The encoder arranges the bytes for PNG.
pub fn rgba16(texels: []const u16, width: u32, height: u32) Error!ImageInput {
    try validateRgbaCount(texels.len, width, height);
    return .{
        .width = width,
        .height = height,
        .color_type = .rgba,
        .bit_depth = 16,
        .samples = .{ .words = .{ .values = texels } },
    };
}

fn validateRgbaCount(count: usize, width: u32, height: u32) Error!void {
    if (width == 0 or height == 0 or width > 0x7fffffff or height > 0x7fffffff)
        return error.InvalidImageExtent;
    const pixels_count = std.math.mul(usize, width, height) catch return error.SizeOverflow;
    const required = std.math.mul(usize, pixels_count, 4) catch return error.SizeOverflow;
    if (count != required) return error.InvalidTexelCount;
}
