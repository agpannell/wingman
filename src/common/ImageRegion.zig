//! Select a rectangle of pixels to decode from a PNG, JPEG or Radiance image. Count from (0, 0) at
//! the top left of the source. A crop keeps the selected pixels at their original size. The first
//! selected pixel becomes (0, 0) in the output image. Row readers report source coordinates. Use
//! `row.y - region.y` to place a row in the crop, even when rows arrive bottom first.
//!
//! Construct the four fields directly. Use [validate](#wingman.ImageRegion.validate) to check the
//! bounds before reserving storage. The decoder determines how many samples or bytes the output
//! needs.

const std = @import("std");
const ImageRegion = @This();

/// First column to include, counting right from zero.
x: u32,
/// First row to include, counting down from zero.
y: u32,
/// Number of columns to keep. Must be at least one.
width: u32,
/// Number of rows to keep. Must be at least one.
height: u32,

/// InvalidRegion means the selection is empty or extends outside the source.
pub const Error = error{InvalidRegion};

/// Checks that the whole rectangle fits within the supplied pixel dimensions. The right and bottom
/// edges may touch the source boundary. An invalid selection returns InvalidRegion without changing
/// the rectangle.
pub fn validate(self: ImageRegion, source_width: u32, source_height: u32) ImageRegion.Error!void {
    if (self.width == 0 or self.height == 0) return error.InvalidRegion;
    if (self.x > source_width or self.y > source_height) return error.InvalidRegion;
    // Check the space left after the origin so even a rejected x + width cannot overflow.
    const remaining_width = source_width - self.x;
    const remaining_height = source_height - self.y;
    if (self.width > remaining_width or self.height > remaining_height) return error.InvalidRegion;
}

test validate {
    const crop: ImageRegion = .{ .x = 2, .y = 1, .width = 2, .height = 2 };
    try crop.validate(4, 3);
    try std.testing.expectError(error.InvalidRegion, crop.validate(3, 3));
}

test "region containment rejects empty overflow and invalid endpoints" {
    try (ImageRegion{ .x = 1, .y = 2, .width = 3, .height = 4 }).validate(4, 6);
    try (ImageRegion{ .x = 0, .y = 0, .width = 1, .height = 1 }).validate(1, 1);
    for ([_]ImageRegion{
        .{ .x = 0, .y = 0, .width = 0, .height = 1 },
        .{ .x = 0, .y = 0, .width = 1, .height = 0 },
        .{ .x = 4, .y = 0, .width = 1, .height = 1 },
        .{ .x = 0, .y = 6, .width = 1, .height = 1 },
        .{ .x = 1, .y = 2, .width = 4, .height = 4 },
        .{ .x = 1, .y = 2, .width = 3, .height = 5 },
        .{ .x = 1, .y = 0, .width = std.math.maxInt(u32), .height = 1 },
        .{ .x = 0, .y = std.math.maxInt(u32), .width = 1, .height = 1 },
    }) |region|
        try std.testing.expectError(error.InvalidRegion, region.validate(4, 6));
}
