//! Radiance HDR pictures store RGB or CIE XYZ intensities using three mantissas and a shared
//! exponent per pixel. Floating-point decodes recover each stored bin's midpoint.
//!
//! `Source` borrows a picture for header inspection and exact stored scanlines. The `decode`
//! namespace produces top-left images, crops or borrowed logical rows from complete or fragmented
//! input. The caller chooses whether to preserve stored color values or interpret exposure,
//! transfer and basis.

pub const ColorDescription = @import("radiance/ColorDescription.zig");
pub const decode = @import("radiance/decode.zig");
pub const DecodedImage = @import("radiance/DecodedImage.zig");
pub const Limits = @import("radiance/Limits.zig");
pub const ScanLayout = @import("radiance/ScanLayout.zig");
pub const Source = @import("radiance/Source.zig");

test {
    _ = decode;
    _ = ScanLayout;
    _ = Source;
}
