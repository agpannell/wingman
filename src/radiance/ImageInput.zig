//! A borrowed floating-point raster for Radiance writing. The samples already have the stated color
//! meaning and brightness. Encoding quantizes the samples in their stated basis.

const ColorDescription = @import("ColorDescription.zig");
const ScanLayout = @import("ScanLayout.zig");

/// Positive image dimensions and the desired traversal of the encoded picture.
layout: ScanLayout,
/// Three stored components per pixel, in top-left row-major order regardless of wire traversal.
/// Keep the offered slice live and unchanged throughout encoding.
pixels: []const [3]f32,
/// Distance between row starts in pixels. Zero selects the width. The final row needs no padding.
stride: usize = 0,
/// Radiance RGB primaries or CIE XYZ, which select the corresponding file format.
basis: ColorDescription.Basis = .{ .rgb = .radiance },
