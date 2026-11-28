//! Writes or counts JPEG marker records and byte-stuffed entropy. An owned destination grows within
//! its output limit.

const std = @import("std");
const application_headers = @import("application_headers.zig");
const byte_ranges = @import("../common/byte_ranges.zig");
const encode = @import("encode.zig");
const ImageInput = @import("ImageInput.zig");
const PictureWriter = @This();

destination: ?[]u8 = null,
// Storage capacity, or the byte limit when counting.
capacity: usize,
growth: ?Growth = null,
size: usize = 0,
reservoir: u64 = 0,
pending_bits: u6 = 0,

pub const Error = std.mem.Allocator.Error || error{OutputBudgetExceeded};
pub const MetadataError = Error || error{InvalidMetadata};

const Growth = struct { allocator: std.mem.Allocator, limit: usize };

const segment_capacity = 65533;
const icc_capacity = segment_capacity - application_headers.icc_header_bytes;

pub fn counting(limit: usize) PictureWriter {
    return .{ .capacity = limit };
}

pub fn fixed(destination: []u8) PictureWriter {
    return .{ .destination = destination, .capacity = destination.len };
}

pub fn growing(allocator: std.mem.Allocator, limit: usize) PictureWriter {
    return .{
        .destination = &.{},
        .capacity = 0,
        .growth = .{ .allocator = allocator, .limit = limit },
    };
}

/// Releases the growing destination if ownership has yet to be transferred.
pub fn deinit(self: *PictureWriter) void {
    self.growth.?.allocator.free(self.destination.?);
    self.* = undefined;
}

/// Transfers the growing destination as an allocation of exactly the used length.
pub fn toOwnedSlice(self: *PictureWriter) std.mem.Allocator.Error![]u8 {
    const growth = self.growth.?;
    const storage = self.destination.?;
    const result = if (storage.len == self.size) storage else try growth.allocator.realloc(
        storage,
        self.size,
    );
    self.* = growing(growth.allocator, growth.limit);
    return result;
}

noinline fn grow(self: *PictureWriter, additional: usize) Error!void {
    const growth = self.growth orelse return error.OutputBudgetExceeded;
    if (additional > growth.limit - self.size) return error.OutputBudgetExceeded;
    // Keep the first allocation small for thumbnails. Jump to 4 KiB before geometric growth.
    const preferred = if (self.capacity == 0) 256 else @max(
        4096,
        self.capacity +| (self.capacity / 2),
    );
    const capacity = @min(growth.limit, @max(self.size + additional, preferred));
    self.destination = try growth.allocator.realloc(self.destination.?, capacity);
    self.capacity = capacity;
}

pub inline fn write(self: *PictureWriter, bytes: []const u8) Error!void {
    if (bytes.len > self.capacity - self.size) try self.grow(bytes.len);
    if (self.destination) |destination| @memcpy(destination[self.size..][0..bytes.len], bytes);
    self.size += bytes.len;
}

pub inline fn byte(self: *PictureWriter, value: u8) Error!void {
    if (self.size == self.capacity) try self.grow(1);
    if (self.destination) |destination| destination[self.size] = value;
    self.size += 1;
}

pub fn marker(self: *PictureWriter, code: u8) Error!void {
    try self.write(&.{ 0xff, code });
}

pub fn segment(self: *PictureWriter, code: u8, payload_length: usize) Error!void {
    std.debug.assert(payload_length <= segment_capacity);
    const length: u16 = @intCast(payload_length + 2);
    var header: [4]u8 = .{ 0xff, code, 0, 0 };
    std.mem.writeInt(u16, header[2..4], length, .big);
    try self.write(&header);
}

pub inline fn entropyByte(self: *PictureWriter, octet: u8) Error!void {
    try self.byte(octet);
    if (octet == 0xff) try self.byte(0);
}

pub inline fn bits(self: *PictureWriter, value: u32, count: u5) Error!void {
    // At most 31 bits carry over and a code with its magnitude adds at most 31 more.
    self.reservoir = (self.reservoir << count) | value;
    self.pending_bits += count;
    if (self.pending_bits < 32) return;
    self.pending_bits -= 32;
    const word: u32 = @truncate(self.reservoir >> self.pending_bits);
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, word, .big);

    // A zero byte in the complement identifies a data byte that needs stuffing.
    const inverted = ~word;
    if ((inverted -% 0x01010101) & word & 0x80808080 == 0) return self.write(&bytes);
    for (bytes) |octet|
        try self.entropyByte(octet);
}

pub fn finishEntropy(self: *PictureWriter) Error!void {
    const tail: u3 = @truncate(self.pending_bits);
    if (tail != 0) {
        const fill: u3 = @intCast(8 - @as(u4, tail));
        self.reservoir = (self.reservoir << fill) | ((@as(u64, 1) << fill) - 1);
        self.pending_bits += fill;
    }
    while (self.pending_bits != 0) {
        self.pending_bits -= 8;
        try self.entropyByte(@truncate(self.reservoir >> self.pending_bits));
    }
}

pub fn metadata(
    self: *PictureWriter,
    image: ImageInput,
    options: encode.Metadata,
) MetadataError!void {
    if (options.jfif) |jfif| {
        if (image.precision != 8 or (image.color != .grayscale and image.color != .ycbcr) or jfif
            .horizontal_density == 0 or jfif.vertical_density == 0) return error.InvalidMetadata;
        for (image.components, 1..) |component, index| {
            if (component.id != index) return error.InvalidMetadata;
        }
        const width = if (jfif.thumbnail) |thumb| thumb.width else 0;
        const height = if (jfif.thumbnail) |thumb| thumb.height else 0;
        const pixels: []const [3]u8 = if (jfif.thumbnail) |thumb| thumb.pixels else &.{};
        if (jfif.thumbnail != null and (width == 0 or height == 0 or pixels.len != @as(
            usize,
            width,
        ) * height)) return error.InvalidMetadata;
        const rgb = std.mem.sliceAsBytes(pixels);
        if (rgb.len > segment_capacity - 14) return error.InvalidMetadata;
        try self.segment(0xe0, 14 + rgb.len);
        var fields: [14]u8 = .{
            'J',
            'F',
            'I',
            'F',
            0,
            1,
            2,
            @backingInt(jfif.density_unit),
            0,
            0,
            0,
            0,
            width,
            height,
        };
        std.mem.writeInt(u16, fields[8..10], jfif.horizontal_density, .big);
        std.mem.writeInt(u16, fields[10..12], jfif.vertical_density, .big);
        try self.write(&fields);
        try self.write(rgb);
    }
    const transform: ?u8 = switch (image.color) {
        .rgb, .adobe_cmyk => 0,
        .ycbcr => if (options.jfif == null) 1 else null,
        .ycck => 2,
        else => null,
    };
    if (transform) |value| {
        try self.segment(0xee, 12);
        try self.write(&.{ 'A', 'd', 'o', 'b', 'e', 0, 100, 0, 0, 0, 0, value });
    }
    const exif_signature = &application_headers.exif_signature;
    if (options.exif.len > segment_capacity - exif_signature.len) return error.InvalidMetadata;
    if (options.exif.len != 0) {
        try self.segment(0xe1, options.exif.len + exif_signature.len);
        try self.write(exif_signature);
        try self.write(options.exif);
    }
    const chunks = options.icc_profile.len / icc_capacity + @intFromBool(
        options.icc_profile.len % icc_capacity != 0,
    );
    if (chunks > 255) return error.InvalidMetadata;
    for (0..chunks) |index| {
        const offset = index * icc_capacity;
        const part = options.icc_profile[offset..][0..@min(
            icc_capacity,
            options.icc_profile.len - offset,
        )];
        try self.segment(0xe2, part.len + application_headers.icc_header_bytes);
        try self.write(&application_headers.icc_signature);
        try self.write(&.{ @intCast(index + 1), @intCast(chunks) });
        try self.write(part);
    }
    for (options.comments) |comment| {
        if (comment.len > segment_capacity) return error.InvalidMetadata;
        try self.segment(0xfe, comment.len);
        try self.write(comment);
    }
}

pub fn metadataOverlaps(options: encode.Metadata, destination: []const u8) bool {
    if (byte_ranges.overlaps(
        options.exif,
        destination,
    ) or byte_ranges.overlaps(
        options.icc_profile,
        destination,
    ) or byte_ranges.overlaps(std.mem.sliceAsBytes(options.comments), destination)) return true;
    for (options.comments) |comment| {
        if (byte_ranges.overlaps(comment, destination)) return true;
    }
    if (options.jfif) |jfif| {
        if (jfif.thumbnail) |thumb| {
            if (byte_ranges.overlaps(std.mem.sliceAsBytes(thumb.pixels), destination)) return true;
        }
    }
    return false;
}

test "entropy pads with ones and stuffs data bytes, without stuffing markers" {
    const testing = std.testing;
    var output: [10]u8 = @splat(0xa5);
    var writer = PictureWriter.fixed(&output);
    try writer.bits(0b111, 3);
    try writer.finishEntropy();
    try writer.marker(0xd7);
    try writer.bits(0b010010100110, 12);
    try writer.finishEntropy();
    try testing.expectEqualSlices(
        u8,
        &.{ 0xff, 0, 0xff, 0xd7, 0x4a, 0x6f },
        output[0..writer.size],
    );
    try testing.expectEqual(0xa5, output[6]);
}

test "Huffman words and their pending tail are counted and stuffed before a restart" {
    const expected = [_]u8{ 0xff, 0, 0, 0xab, 0xff, 0, 0xff, 0, 0xff, 0xd2, 0x33, 0x7f };
    var bytes: [expected.len]u8 = undefined;
    var counting_writer = PictureWriter.counting(expected.len);
    var fixed_writer = PictureWriter.fixed(&bytes);
    for ([_]*PictureWriter{ &counting_writer, &fixed_writer }) |writer| {
        try writer.bits(0xff00, 16);
        try writer.bits(0xabff, 16);
        try writer.bits(0b11, 2);
        try writer.finishEntropy();
        try writer.marker(0xd2);
        try writer.bits(0x33, 8);
        try writer.bits(0, 1);
        try writer.finishEntropy();
        try std.testing.expectEqual(expected.len, writer.size);
    }
    try std.testing.expectEqual(expected, bytes);
}
