//! Application markers can serve several purposes. Check the signature inside the marker before
//! interpreting its payload as JFIF, Adobe, Exif or ICC data.

const std = @import("std");

pub const exif_signature = [_]u8{ 'E', 'x', 'i', 'f', 0, 0 };
pub const icc_signature = [_]u8{ 'I', 'C', 'C', '_', 'P', 'R', 'O', 'F', 'I', 'L', 'E', 0 };
// Two bytes follow the ICC signature. They number the fragment and declare the total.
pub const icc_header_bytes = icc_signature.len + 2;

/// Selects the TIFF payload of an Exif application marker.
pub fn exifTiff(payload: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, payload, &exif_signature)) return null;
    return payload[exif_signature.len..];
}

/// Pixel density and an optional small preview from [Source.jfif](#wingman.jpeg.Source.jfif). For a
/// physical unit, divide the picture width by `horizontal_density` to get its intended width in
/// that unit. With `.aspect_ratio`, only the shape of a pixel is known.
pub const Jfif = struct {
    /// Major and minor version bytes. The reader accepts 1.00, 1.01 and 1.02.
    version: [2]u8,
    /// Interpretation of the two density values.
    density_unit: DensityUnit,
    /// Stored horizontal pixel density. Always nonzero.
    horizontal_density: u16,
    /// Stored vertical pixel density. Always nonzero.
    vertical_density: u16,
    /// Preview stored inside the JFIF record. Null when either dimension is zero. Its RGB bytes
    /// borrow the original JPEG.
    thumbnail: ?Thumbnail,

    /// Physical units or an indication that only the density ratio has meaning.
    pub const DensityUnit = enum(u8) {
        /// Pixel width to height is the ratio of vertical density to horizontal density.
        aspect_ratio = 0,
        /// Pixels per inch.
        pixels_per_inch = 1,
        /// Pixels per centimeter.
        pixels_per_centimeter = 2,
    };

    /// Packed RGB8 thumbnail with no row padding, stored left-to-right and top-to-bottom.
    pub const Thumbnail = struct {
        /// Width in pixels.
        width: u8,
        /// Height in pixels.
        height: u8,
        /// Three RGB bytes per pixel, borrowed from the picture.
        rgb: []const u8,
    };

    /// Malformed, misplaced or repeated JFIF declaration.
    pub const Error = error{InvalidJfif};

    fn parse(payload: []const u8) Error!Jfif {
        if (payload.len < 14 or payload[5] != 1 or payload[6] > 2 or payload[7] > 2)
            return error.InvalidJfif;
        const horizontal = std.mem.readInt(u16, payload[8..10], .big);
        const vertical = std.mem.readInt(u16, payload[10..12], .big);
        const width = payload[12];
        const height = payload[13];
        const rgb = payload[14..];
        if (horizontal == 0 or vertical == 0 or rgb.len != 3 * @as(
            usize,
            width,
        ) * height) return error.InvalidJfif;
        return .{
            .version = payload[5..7].*,
            .density_unit = @fromBackingInt(payload[7]),
            .horizontal_density = horizontal,
            .vertical_density = vertical,
            .thumbnail = if (rgb.len == 0) null else .{
                .width = width,
                .height = height,
                .rgb = rgb,
            },
        };
    }
};

/// Color information copied by [Source.adobe](#wingman.jpeg.Source.adobe). The same transform can
/// have different meanings for three and four components.
pub const Adobe = struct {
    /// Encoded Adobe marker version.
    version: u16,
    /// First flags word, preserved as encoded.
    flags0: u16,
    /// Second flags word, preserved as encoded.
    flags1: u16,
    /// Zero indicates RGB for three components or inverted CMYK for four. One indicates YCbCr and
    /// two indicates YCCK. The reader preserves other codes for the caller to interpret.
    transform: u8,

    /// Truncated Adobe fields or conflicting repeated declarations.
    pub const Error = error{InvalidAdobe};
};

pub fn jfif(payload: []const u8, follows_soi: bool) Jfif.Error!?Jfif {
    if (!std.mem.startsWith(u8, payload, "JFIF\x00")) return null;
    if (!follows_soi) return error.InvalidJfif;
    return try Jfif.parse(payload);
}

pub fn adobe(payload: []const u8, previous: ?Adobe) Adobe.Error!?Adobe {
    if (!std.mem.startsWith(u8, payload, "Adobe")) return previous;
    if (payload.len < 12) return error.InvalidAdobe;
    const fields: Adobe = .{
        .version = std.mem.readInt(u16, payload[5..7], .big),
        .flags0 = std.mem.readInt(u16, payload[7..9], .big),
        .flags1 = std.mem.readInt(u16, payload[9..11], .big),
        .transform = payload[11],
    };
    if (previous) |prior| if (!std.meta.eql(prior, fields)) return error.InvalidAdobe;
    return fields;
}
