//! A Multi-Picture Format (MPF) index identifies complete JPEGs in one file, often called an MPO.
//! Pass the entire file to [open](#wingman.jpeg.MultiPicture.open). Choose a zero-based position
//! and call [picture](#wingman.jpeg.MultiPicture.picture) to get a JPEG source for decoding. Keep
//! the file alive and unchanged while using the collection or any selected source.
//!
//! For small previews stored inside a single picture, use
//! [Source.thumbnails](#wingman.jpeg.Source.thumbnails). See CIPA DC-007 for the MP index format.

const std = @import("std");
const ExifMetadata = @import("../exif.zig").Metadata;
const MarkerReader = @import("MarkerReader.zig");
const Source = @import("Source.zig");
const MultiPicture = @This();

/// Complete MPO bytes. Keep them unchanged through all entry and picture uses.
bytes: []const u8,
/// First JPEG, which contains the index. Also returned by `picture(0)`.
first: Source,
/// Number of pictures in index order. The order can differ from their positions in the file.
picture_count: usize,
/// Checked sixteen-byte MP entries.
entry_records: []const u8,
/// Absolute position of the index byte-order field. Later entries measure their offsets from here.
/// Use `Entry.offset` for a position relative to the beginning of the file.
offset_base: usize,
/// Byte order of the MP index.
endian: std.builtin.Endian,
/// Policy used to re-open a selected picture.
limits: Limits,

/// Limits for opening the whole collection. These checks run before you select a picture.
pub const Limits = struct {
    /// Aggregate bytes, markers and APP/COM payload across the collection. The dimension limit
    /// applies to each picture.
    jpeg: Source.Limits = .{},
    /// TIFF index directory and entry bounds.
    index: ExifMetadata.Limits = .{},
    /// Maximum number of indexed pictures.
    maximum_pictures: usize = 1024,
    /// Two checks per picture plus comparisons with earlier entries when the pictures appear out of
    /// file order.
    maximum_index_work: usize = 1024 * 1024,
};

/// Absent, malformed or unsupported index data, malformed JPEG spans, or a resource refusal.
pub const OpenError = Source.OpenError || ExifMetadata.Error || error{
    MissingMultiPicture,
    InvalidMultiPicture,
    UnsupportedMultiPicture,
    WorkBudgetExceeded,
};

/// MP entry attributes in TIFF byte order. The type code remains the producer's declaration.
pub const Attributes = packed struct(u32) {
    /// Registered or application-specific MP type.
    type_code: u24,
    /// Encoded image data format. Zero identifies JPEG.
    data_format: u3,
    /// Reserved bits, zero for the admitted format.
    reserved: u2,
    /// Designates a representative picture.
    representative: bool,
    /// This picture is named by a parent's dependency entries.
    dependent_child: bool,
    /// This picture names dependent entries.
    dependent_parent: bool,
};

/// One copied index record. The dependency fields number pictures starting at one. Zero means
/// absent. For a nonzero number, subtract one before calling `entry` or `picture`.
pub const Entry = struct {
    /// Type and relationship declarations.
    attributes: Attributes,
    /// Absolute offset of the indexed picture's SOI.
    offset: usize,
    /// Byte count through the indexed picture's EOI.
    size: u32,
    /// Original offset relative to the MP endian field. Entry zero uses zero.
    relative_offset: u32,
    /// First dependent picture number.
    dependent_image_1: u16,
    /// Second dependent picture number.
    dependent_image_2: u16,
};

/// Reads the MPF index in the first JPEG and checks the structure of every indexed picture without
/// allocating. Pictures may have gaps between them but cannot overlap. The last picture in file
/// order must end at the end of the slice. A single indexed picture is valid. Decode a selected
/// picture to verify its compressed pixels.
pub fn open(bytes: []const u8, limits: Limits) OpenError!MultiPicture {
    if (bytes.len > limits.jpeg.maximum_encoded_bytes) return error.EncodedBudgetExceeded;
    const first = try Source.openPrefix(bytes, limits.jpeg);
    var reader: MarkerReader = .{ .bytes = first.application_span };
    var index_bytes: ?[]const u8 = null;
    while (reader.next() catch unreachable) |record| {
        if (record.marker != .app2 or !std.mem.startsWith(u8, record.payload, "MPF\x00")) continue;
        if (index_bytes != null) return error.InvalidMultiPicture;
        index_bytes = record.payload[4..];
    }
    const tiff = index_bytes orelse return error.MissingMultiPicture;
    const view = try ExifMetadata.open(tiff, limits.index);
    const directory = try view.primary();
    const version = (try directory.find(0xb000)) orelse return error.InvalidMultiPicture;
    if (version.field_type != 7 or version.value_count != 4) return error.InvalidMultiPicture;
    if (!std.mem.eql(u8, try version.data(), "0100")) return error.UnsupportedMultiPicture;
    const number = (try directory.find(0xb001)) orelse return error.InvalidMultiPicture;
    if (number.field_type != 4 or number.value_count != 1) return error.InvalidMultiPicture;
    const count = try number.unsignedScalar();
    if (count == 0) return error.InvalidMultiPicture;
    if (count > limits.maximum_pictures) return error.MetadataLimitExceeded;
    const list = (try directory.find(0xb002)) orelse return error.InvalidMultiPicture;
    const size = std.math.mul(usize, count, 16) catch return error.InvalidMultiPicture;
    if (list.field_type != 7 or list.value_count != size) return error.InvalidMultiPicture;
    const result: MultiPicture = .{
        .bytes = bytes,
        .first = first,
        .entry_records = try list.data(),
        .endian = view.endian,
        .offset_base = @intFromPtr(tiff.ptr) - @intFromPtr(bytes.ptr),
        .picture_count = count,
        .limits = limits,
    };
    try result.checkEntries();
    return result;
}

fn checkEntries(self: MultiPicture) OpenError!void {
    var remaining_work = self.limits.maximum_index_work;
    var jpeg = self.limits.jpeg;
    jpeg.maximum_markers -= self.first.marker_count;
    jpeg.maximum_metadata_bytes -= self.first.metadata_bytes;
    var furthest_end = self.first.bytes.len;
    var has_representative = false;
    // APP2's 16-bit length bounds the number of sixteen-byte entries.
    const maximum_entries = std.math.maxInt(u16) / 16;
    var referenced: std.bit_set.StaticBitSet(maximum_entries) = .empty;
    try charge(&remaining_work, self.picture_count);
    for (0..self.picture_count) |index| {
        const current = try self.readEntry(index);
        const attributes = current.attributes;
        if (attributes.reserved != 0 or attributes.data_format != 0)
            return error.UnsupportedMultiPicture;
        if (attributes.representative) {
            if (has_representative) return error.InvalidMultiPicture;
            has_representative = true;
        }
        const a = current.dependent_image_1;
        const b = current.dependent_image_2;
        if (a > self.picture_count or b > self.picture_count or a == index + 1 or b == index + 1 or
            (a != 0 and a == b)) return error.InvalidMultiPicture;
        if (attributes.dependent_parent != (a != 0) or (a == 0 and b != 0))
            return error.InvalidMultiPicture;
        if (a != 0) referenced.set(a - 1);
        if (b != 0) referenced.set(b - 1);

        const end = std.math.add(
            usize,
            current.offset,
            current.size,
        ) catch return error.InvalidMultiPicture;
        if (current.size < 4 or end > self.bytes.len) return error.InvalidMultiPicture;
        // MP offsets name SOI itself, including for the first picture.
        if (!std.mem.eql(
            u8,
            self.bytes[current.offset..][0..2],
            &.{ 0xff, 0xd8 },
        )) return error.InvalidMultiPicture;
        if (index == 0) {
            if (current.relative_offset != 0 or end != self.first.bytes.len)
                return error.InvalidMultiPicture;
            continue;
        }
        if (current.relative_offset == 0 or current.offset < self.first.bytes.len)
            return error.InvalidMultiPicture;
        if (current.offset < furthest_end) {
            try charge(&remaining_work, index - 1);
            for (1..index) |previous_index| {
                const previous = self.entry(previous_index).?;
                const previous_end = previous.offset + previous.size;
                if (current.offset < previous_end and previous.offset < end)
                    return error.InvalidMultiPicture;
            }
        }
        const picture_source = try Source.open(self.bytes[current.offset..end], jpeg);
        jpeg.maximum_markers -= picture_source.marker_count;
        jpeg.maximum_metadata_bytes -= picture_source.metadata_bytes;
        furthest_end = @max(furthest_end, end);
    }
    if (furthest_end != self.bytes.len) return error.InvalidMultiPicture;
    try charge(&remaining_work, self.picture_count);
    for (0..self.picture_count) |index| {
        if (self.entry(
            index,
        ).?.attributes.dependent_child != referenced.isSet(index)) return error.InvalidMultiPicture;
    }
}

fn charge(remaining: *usize, count: usize) OpenError!void {
    if (count > remaining.*) return error.WorkBudgetExceeded;
    remaining.* -= count;
}

fn readEntry(self: MultiPicture, index: usize) error{InvalidMultiPicture}!Entry {
    const data = self.entry_records[index * 16 ..][0..16];
    const endian = self.endian;
    const relative = std.mem.readInt(u32, data[8..12], endian);
    const offset = if (index == 0) 0 else std.math.add(
        usize,
        self.offset_base,
        relative,
    ) catch return error.InvalidMultiPicture;
    return .{
        .attributes = @bitCast(std.mem.readInt(u32, data[0..4], endian)),
        .offset = offset,
        .size = std.mem.readInt(u32, data[4..8], endian),
        .relative_offset = relative,
        .dependent_image_1 = std.mem.readInt(u16, data[12..14], endian),
        .dependent_image_2 = std.mem.readInt(u16, data[14..16], endian),
    };
}

/// Copies the record at a zero-based index. Returns null outside `picture_count`. The copy can
/// outlive the file.
pub fn entry(self: MultiPicture, index: usize) ?Entry {
    if (index >= self.picture_count) return null;
    return self.readEntry(index) catch unreachable;
}

/// Returns the JPEG at a zero-based index, or null outside `picture_count`. The result borrows the
/// file. Pass it directly to [rgbaAlloc](#wingman.jpeg.decode.rgbaAlloc) to recover pixels.
pub fn picture(self: MultiPicture, index: usize) ?Source {
    const selected = self.entry(index) orelse return null;
    if (index == 0) return self.first;
    return Source.open(
        self.bytes[selected.offset..][0..selected.size],
        self.limits.jpeg,
    ) catch unreachable;
}

const testing = std.testing;
const body = [_]u8{
    0xff, 0xc0, 0, 11, 8, 0, 1, 0, 1, 1, 1, 0x11, 0, 0xff, 0xda, 0, 8, 1, 1, 0, 0, 63, 0, 0x3f,
    0xff, 0xd9,
};
const entry_origin = 60;

fn testIndex(
    comptime count: u8,
    comptime endian: std.builtin.Endian,
) [entry_origin + 16 * count + body.len]u8 {
    const tiff_length = 50 + 16 * count;
    var data: [entry_origin + 16 * count + body.len]u8 = @splat(0);
    data[0..4].* = .{ 0xff, 0xd8, 0xff, 0xe2 };
    std.mem.writeInt(u16, data[4..6], 6 + tiff_length, .big);
    data[6..10].* = .{ 'M', 'P', 'F', 0 };
    data[10..12].* = if (endian == .little) "II".* else "MM".*;
    std.mem.writeInt(u16, data[12..14], 42, endian);
    std.mem.writeInt(u32, data[14..18], 8, endian);
    std.mem.writeInt(u16, data[18..20], 3, endian);
    for ([_]u16{ 0xb000, 0xb001, 0xb002 }, [_]u16{ 7, 4, 7 }, 0..) |tag, field_type, index| {
        const field = data[20 + 12 * index ..][0..12];
        std.mem.writeInt(u16, field[0..2], tag, endian);
        std.mem.writeInt(u16, field[2..4], field_type, endian);
        std.mem.writeInt(
            u32,
            field[4..8],
            if (index == 0) 4 else if (index == 1) 1 else count * 16,
            endian,
        );
    }
    data[28..32].* = "0100".*;
    std.mem.writeInt(u32, data[40..44], count, endian);
    std.mem.writeInt(u32, data[52..56], 50, endian);
    const first = data[entry_origin..][0..16];
    std.mem.writeInt(u32, first[0..4], 0x20030000, endian);
    std.mem.writeInt(u32, first[4..8], data.len, endian);
    data[entry_origin + count * 16 ..].* = body;
    return data;
}

test open {
    inline for (.{ .little, .big }) |endian| {
        const single = testIndex(1, endian);
        try testing.expectEqual(1, (try open(&single, .{})).picture_count);
        var primary = testIndex(2, endian);
        const size = 2 + body.len;
        const padding = [_]u8{ 0x72, 0, 0x81 };
        const offset = primary.len + padding.len;
        const second = primary[entry_origin + 16 ..][0..16];
        std.mem.writeInt(u32, second[4..8], size, endian);
        std.mem.writeInt(u32, second[8..12], offset - 10, endian);
        const soi = [_]u8{ 0xff, 0xd8 };
        var child = body;
        child[8] = 2;
        var multi = primary ++ padding ++ soi ++ child;
        const admitted = try open(&multi, .{ .maximum_index_work = 4 });
        try testing.expectEqual(2, admitted.picture_count);
        try testing.expectEqual(offset, admitted.entry(1).?.offset);
        try testing.expectEqual(2, admitted.picture(1).?.header.width);
        try testing.expectEqual(null, admitted.picture(2));
        try testing.expectError(
            error.WorkBudgetExceeded,
            open(&multi, .{ .maximum_index_work = 3 }),
        );
        const trailer = multi ++ [_]u8{0};
        try testing.expectError(error.InvalidMultiPicture, open(&trailer, .{}));

        std.mem.writeInt(u16, multi[entry_origin + 12 ..][0..2], 2, endian);
        try testing.expectError(error.InvalidMultiPicture, open(&multi, .{}));
        std.mem.writeInt(u32, multi[entry_origin..][0..4], 0xa0030000, endian);
        try testing.expectError(error.InvalidMultiPicture, open(&multi, .{}));
        std.mem.writeInt(u32, multi[entry_origin + 16 ..][0..4], 0x40000000, endian);
        _ = try open(&multi, .{});
        multi[offset + 1] = 0xff;
        try testing.expectError(error.InvalidMultiPicture, open(&multi, .{}));
    }
}
