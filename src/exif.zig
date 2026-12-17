//! Read picture attributes and previews from Exif metadata without allocating.
//!
//! Start with [Metadata.open](#wingman.exif.Metadata.open) at the TIFF header, after any JPEG Exif
//! signature. A directory is a table of attributes. Opening checks the main chain of directories in
//! either TIFF byte order. Selecting an attribute checks its value separately.
//!
//! Use [orientation](#wingman.exif.Metadata.orientation) for the primary picture's display order.
//! Use [thumbnail](#wingman.exif.Metadata.thumbnail) to find an optional preview. Decode embedded
//! JPEG bytes with a JPEG decoder. For uncompressed RGB or YCbCr strips, use
//! [ThumbnailRaster.open](#wingman.exif.ThumbnailRaster.open) to read pixels in stored order. The
//! caller handles rotation, reflection and color profile conversion.
//!
//! Keep the TIFF bytes alive and unchanged while using any view. Copied numbers and pixels are
//! independent. No cleanup is required. Bound repeated child directory lookups in your application.
//!
//! See CIPA DC-008 sections 4.5.8 and 4.6 and TIFF 6.0 for directory and value layouts.

pub const Metadata = @import("exif/Metadata.zig");
pub const ThumbnailRaster = @import("exif/ThumbnailRaster.zig");

test {
    _ = Metadata;
    _ = ThumbnailRaster;
}
