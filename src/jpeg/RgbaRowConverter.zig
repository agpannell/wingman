//! Converts a selected rectangle of admitted native planes into a reusable RGBA row buffer.

const std = @import("std");
const ImageRegion = @import("../common/ImageRegion.zig");
const RgbaRenderer = @import("RgbaRenderer.zig");
const FrameDecoder = @import("FrameDecoder.zig");
const RgbaRowConverter = @This();

converter: RgbaRenderer,
region: ImageRegion,
taps: []RgbaRenderer.Tap,
horizontal: [4][]const RgbaRenderer.Tap,
storage: Storage,
next_y: usize = 0,

/// Channel representation of a borrowed row. Both formats use opaque alpha and full-range codes.
pub const Format = enum {
    /// Four eight-bit channels per pixel.
    rgba8,
    /// Four normalized sixteen-bit channels per pixel.
    rgba16,
};

/// One borrowed row of the selected rectangle. Coordinates start at zero in the full stored
/// picture, before Exif orientation. For a crop starting at (2, 1), the first row has `x = 2` and
/// `y = 1`. Copying the row structure alone still shares the reader's pixel buffer.
pub const Row = struct {
    /// First column on the stored picture grid.
    x: u32,
    /// Row position on the stored picture grid.
    y: u32,
    /// Tightly packed pixels in increasing column order.
    pixels: Pixels,

    /// Read the field matching the requested format. Red, green, blue and alpha each use the full
    /// channel range. Alpha is always 255 for `rgba8` and 65535 for `rgba16`.
    pub const Pixels = union(Format) {
        /// Borrows eight-bit RGBA pixels.
        rgba8: []const [4]u8,
        /// Borrows sixteen-bit RGBA pixels.
        rgba16: []const [4]u16,
    };
};

const Storage = union(Format) { rgba8: [][4]u8, rgba16: [][4]u16 };

pub fn rowBytes(format: Format, width: usize) usize {
    return width * if (format == .rgba8) @as(usize, 4) else 8;
}

pub fn scratchBytes(converter: *const RgbaRenderer, region: ImageRegion, format: Format) usize {
    // JPEG dimensions fit u16, and there are at most four horizontal tap arrays.
    return rowBytes(
        format,
        region.width,
    ) + converter.tapCount(region.width) * @sizeOf(RgbaRenderer.Tap);
}

pub fn init(
    allocator: std.mem.Allocator,
    converter: RgbaRenderer,
    region: ImageRegion,
    format: Format,
) std.mem.Allocator.Error!RgbaRowConverter {
    const taps = try allocator.alloc(RgbaRenderer.Tap, converter.tapCount(region.width));
    errdefer allocator.free(taps);
    const storage: Storage = switch (format) {
        .rgba8 => .{ .rgba8 = try allocator.alloc([4]u8, region.width) },
        .rgba16 => .{ .rgba16 = try allocator.alloc([4]u16, region.width) },
    };
    return .{
        .converter = converter,
        .region = region,
        .taps = taps,
        .horizontal = converter.prepareTaps(region, taps),
        .storage = storage,
    };
}

pub fn deinit(self: RgbaRowConverter, allocator: std.mem.Allocator) void {
    switch (self.storage) {
        inline else => |row| allocator.free(row),
    }
    allocator.free(self.taps);
}

pub fn next(self: *RgbaRowConverter, native: FrameDecoder.Storage) ?Row {
    if (self.next_y == self.region.height) return null;
    const y = self.region.y + self.next_y;
    const pixels: Row.Pixels = switch (self.storage) {
        inline else => |destination, format| result: {
            const Channel = if (format == .rgba8) u8 else u16;
            switch (native) {
                inline else => |samples| self.converter.writeRow(
                    Channel,
                    @TypeOf(samples[0]),
                    samples,
                    destination,
                    self.region.x,
                    y,
                    &self.horizontal,
                ),
            }
            break :result @unionInit(Row.Pixels, @tagName(format), destination);
        },
    };
    self.next_y += 1;
    return .{ .x = self.region.x, .y = @intCast(y), .pixels = pixels };
}
