//! Radiance HDR pictures can represent dim and bright light in the same image. Each pixel stores
//! three color values and one shared scale in four bytes. RGBE uses red, green and blue. XYZE uses
//! the three components of CIE XYZ.
//!
//! Start with `Source.open` to inspect a header. Use `decode.alloc` for floating-point pixels
//! arranged in rows from the top left. Use `Source.scanlines` for the exact four-byte samples in
//! file order, which can run down columns or along rows.
//!
//! The `decode` namespace also supports crops, borrowed rows and fragmented input. The `encode`
//! namespace writes floating-point pictures, accepts scanlines or repacks stored samples without
//! changing them.

pub const ColorDescription = @import("radiance/ColorDescription.zig");
pub const decode = @import("radiance/decode.zig");
pub const DecodedImage = @import("radiance/DecodedImage.zig");
pub const encode = @import("radiance/encode.zig");
pub const ImageInput = @import("radiance/ImageInput.zig");
pub const Limits = @import("radiance/Limits.zig");
pub const ScanLayout = @import("radiance/ScanLayout.zig");
pub const Source = @import("radiance/Source.zig");

test {
    _ = decode;
    _ = encode;
    _ = ScanLayout;
    _ = Source;
}
