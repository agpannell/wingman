//! A picture borrowed by the Radiance encoder. Supply pixels from left to right, starting at the
//! top. The encoder changes their order for the file and packs each triple into four bytes. It
//! leaves color conversion and exposure adjustments to the caller.

const ColorDescription = @import("ColorDescription.zig");
const ScanLayout = @import("ScanLayout.zig");

/// Positive image dimensions and the desired traversal of the encoded picture.
layout: ScanLayout,
/// One RGB or XYZ triple per pixel. Each visible component must be finite, nonnegative and less
/// than 2^127. Keep the slice alive and unchanged throughout encoding.
pixels: []const [3]f32,
/// Distance between row starts in pixels. Use zero for tightly packed rows or at least the width
/// for padded rows. The final row needs no padding.
stride: usize = 0,
/// RGB selects RGBE and XYZ selects XYZE. The default uses the Radiance RGB primaries. Custom RGB
/// primaries are written to the header.
basis: ColorDescription.Basis = .{ .rgb = .radiance },
