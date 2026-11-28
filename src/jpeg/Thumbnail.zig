//! A borrowed embedded thumbnail selected from JFIF, JFXX or Exif IFD1. Packed and indexed RGB stay
//! in their stored form. Exif owns its TIFF strip interpretation. An encoded thumbnail is a checked
//! JPEG picture that can be passed to the ordinary decoder.

const std = @import("std");
const application_headers = @import("application_headers.zig");
const exif = @import("../exif.zig");
const MarkerReader = @import("MarkerReader.zig");
const Source = @import("Source.zig");
const Thumbnail = @This();

/// Application convention that supplied this view.
origin: Origin,
/// Selected checked storage on its own top-left grid.
storage: Storage,
/// Immutable parent JPEG backing. Keep it live through every use of the view.
parent_bytes: []const u8,

/// Thumbnail declaration's application convention.
pub const Origin = enum {
    /// Inline thumbnail in the JFIF APP0 header.
    jfif,
    /// Extension APP0 immediately following JFIF 1.02 or another JFXX record.
    jfxx,
    /// Thumbnail directory in classic TIFF carried by Exif.
    exif,
};

/// Checked RGB, palette, embedded JPEG or TIFF strip storage.
pub const Storage = union(enum) {
    /// Three packed eight-bit RGB channels per pixel.
    rgb: Rgb,
    /// Eight-bit indices into a 256-entry RGB palette.
    indexed: Indexed,
    /// Exact embedded JPEG with independent geometry and metadata.
    jpeg: Source,
    /// Uncompressed RGB or YCbCr strips admitted by the Exif facade.
    tiff: exif.ThumbnailRaster,
};

/// Packed RGB samples in top-left row order.
pub const Rgb = struct {
    /// Nonzero width in pixels.
    width: u8,
    /// Nonzero height in pixels.
    height: u8,
    /// Borrowed from the parent picture. Rows contain exactly `width` RGB triples.
    pixels: []const [3]u8,
};

/// Palette and one index per stored pixel.
pub const Indexed = struct {
    /// Nonzero width in pixels.
    width: u8,
    /// Nonzero height in pixels.
    height: u8,
    /// Borrowed palette in index order.
    palette: *const [256][3]u8,
    /// Borrowed row-major palette indices.
    indices: []const u8,
};

/// Geometry before orientation or resampling.
pub const Size = struct {
    /// Width in stored pixels.
    width: u32,
    /// Height in stored pixels.
    height: u32,
};

/// Returns the admitted dimensions of this selected thumbnail.
pub fn size(self: Thumbnail) Size {
    return switch (self.storage) {
        .jpeg => |source| .{ .width = source.header.width, .height = source.header.height },
        inline else => |raster| .{ .width = raster.width, .height = raster.height },
    };
}

/// Reads an uncompressed thumbnail pixel. JPEG storage and out-of-grid coordinates return null.
pub fn rgbAt(self: Thumbnail, x: usize, y: usize) ?[3]u8 {
    const extent = self.size();
    if (x >= extent.width or y >= extent.height) return null;
    return switch (self.storage) {
        .rgb => |raster| raster.pixels[y * raster.width + x],
        .indexed => |raster| raster.palette[raster.indices[y * raster.width + x]],
        .tiff => |raster| raster.rgb(x, y),
        .jpeg => null,
    };
}

/// Independent limits on embedded storage and Exif interpretation.
pub const Options = struct {
    /// Bounds each embedded JPEG. Its dimension ceiling also applies to uncompressed thumbnails.
    image: Source.Limits = .{},
    /// Limits checked TIFF directories and entries.
    metadata: exif.Metadata.Limits = .{},
    /// Bounds TIFF strips and selects missing YCbCr reference defaults.
    raster: exif.ThumbnailRaster.OpenOptions = .{},
};

/// Malformed thumbnail declarations, unsupported extension storage or admission failures.
pub const Error = Source.OpenError || Source.Jfif.Error || exif.ThumbnailRaster.Error || error{
    InvalidThumbnail,
    UnsupportedThumbnail,
};

/// Visits thumbnails in application record order without allocating.
pub const Iterator = struct {
    /// Admitted parent picture backing.
    parent: Source,
    /// Admission policy for the embedded data.
    options: Options,
    /// Next application record, including records between application spans.
    records: MarkerReader,
    /// Whether the immediate JFIF 1.02 extension sequence is open.
    jfxx_allowed: bool = false,
    /// Whether a unique Exif declaration has been seen.
    saw_exif: bool = false,
    /// Sticky error until a new iterator is opened.
    failure: ?Error = null,

    /// Returns a checked thumbnail or null at the end. Results borrow the parent JPEG. A malformed
    /// selected declaration ends iteration with a repeatable error.
    pub fn next(self: *Iterator) Error!?Thumbnail {
        if (self.failure) |err| return err;
        return self.selectNext() catch |err| {
            self.failure = err;
            return err;
        };
    }

    fn selectNext(self: *Iterator) Error!?Thumbnail {
        while (try self.records.next()) |record| {
            const bytes = record.payload;
            const extension = record.marker == .app0 and std.mem.startsWith(u8, bytes, "JFXX\x00");
            if (extension) {
                if (!self.jfxx_allowed) return error.InvalidThumbnail;
                return try self.admit(.jfxx, try self.extensionStorage(bytes));
            }
            self.jfxx_allowed = false;
            if (record.marker == .app0) {
                const first = self.parent.first_application_follows_soi and record.offset == 0;
                if (try application_headers.jfif(bytes, first)) |jfif| {
                    self.jfxx_allowed = jfif.version[1] == 2;
                    if (jfif.thumbnail) |raster| {
                        return try self.admit(
                            .jfif,
                            .{
                                .rgb = .{
                                    .width = raster.width,
                                    .height = raster.height,
                                    .pixels = std.mem.bytesAsSlice([3]u8, raster.rgb),
                                },
                            },
                        );
                    }
                }
            } else if (record.marker == .app1) {
                const tiff = application_headers.exifTiff(bytes) orelse continue;
                if (self.saw_exif) return error.InvalidExif;
                self.saw_exif = true;
                const metadata = try exif.Metadata.open(tiff, self.options.metadata);
                const selected = (try metadata.thumbnail()) orelse continue;
                if (selected.jpeg) |encoded| return try self.admit(
                    .exif,
                    .{ .jpeg = try Source.open(encoded, self.options.image) },
                );
                const raster = try exif.ThumbnailRaster.open(
                    selected.directory,
                    self.options.raster,
                );
                return try self.admit(.exif, .{ .tiff = raster });
            }
        }
        return null;
    }

    fn extensionStorage(self: *const Iterator, bytes: []const u8) Error!Storage {
        if (bytes.len < 6) return error.InvalidThumbnail;
        if (bytes[5] == 0x10) return .{ .jpeg = try Source.open(bytes[6..], self.options.image) };
        if (bytes[5] != 0x11 and bytes[5] != 0x13) return error.UnsupportedThumbnail;
        if (bytes.len < 8) return error.InvalidThumbnail;
        const width = bytes[6];
        const height = bytes[7];
        if (width == 0 or height == 0) return error.InvalidThumbnail;
        const pixels = @as(usize, width) * height;
        if (bytes[5] == 0x11) {
            const index_start = 8 + 3 * 256;
            if (bytes.len != index_start + pixels) return error.InvalidThumbnail;
            return .{
                .indexed = .{
                    .width = width,
                    .height = height,
                    .palette = @ptrCast(bytes[8..index_start].ptr),
                    .indices = bytes[index_start..],
                },
            };
        }
        if (bytes.len != 8 + 3 * pixels) return error.InvalidThumbnail;
        return .{
            .rgb = .{
                .width = width,
                .height = height,
                .pixels = std.mem.bytesAsSlice([3]u8, bytes[8..]),
            },
        };
    }

    fn admit(self: *const Iterator, origin: Origin, storage: Storage) Error!Thumbnail {
        const thumbnail: Thumbnail = .{
            .origin = origin,
            .storage = storage,
            .parent_bytes = self.parent.bytes,
        };
        const extent = thumbnail.size();
        const maximum = self.options.image.maximum_dimension;
        if (extent.width > maximum or extent.height > maximum) return error.DimensionBudgetExceeded;
        return thumbnail;
    }
};
