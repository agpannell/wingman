//! SFNT directory framing and table bounds. Opening a collection checks the record array of every
//! face. Selecting a face also checks its signature and each table's byte range.

const std = @import("std");
const Directory = @import("Directory.zig");
const binary = @import("../common/font_binary.zig");

const header_size = 12;
pub const record_size = 16;

/// An incomplete directory or an unrepresentable array position.
pub const Error = binary.Error;

/// Returns the absolute end of the complete table-record array, without inspecting its records.
pub fn endOffset(source: []const u8, offset: usize) Error!usize {
    const header_end = try binary.arrayOffset(offset, 1, header_size);
    if (header_end > source.len) return error.InvalidFont;
    const table_count = try binary.read(u16, source, offset + 4);
    const records_end = try binary.arrayOffset(header_end, table_count, record_size);
    if (records_end > source.len) return error.InvalidFont;
    return records_end;
}

test endOffset {
    var bytes: [28]u8 = @splat(0);
    try std.testing.expectEqual(12, try endOffset(&bytes, 0));
    std.mem.writeInt(u16, bytes[4..6], 1, .big);
    try std.testing.expectEqual(28, try endOffset(&bytes, 0));
    try std.testing.expectError(error.InvalidFont, endOffset(bytes[0..27], 0));
    try std.testing.expectError(error.InvalidFont, endOffset(&bytes, 17));
    try std.testing.expectError(error.InvalidFont, endOffset(&bytes, std.math.maxInt(usize)));
}

/// The directory starts at offset, but every table offset is relative to source[0]. A standalone
/// font starts at zero. Only a collection supplies a member offset.
pub fn parse(source: []const u8, offset: usize) Directory.OpenError!Directory {
    const records_end = try endOffset(source, offset);
    const signature = try binary.read(u32, source, offset);
    const flavor = std.enums.fromInt(
        Directory.Flavor,
        signature,
    ) orelse return error.UnsupportedFormat;
    const table_count = try binary.read(u16, source, offset + 4);
    const records = source[offset + header_size .. records_end];
    var ordered_records = true;
    var previous_tag: u32 = 0;

    // Inspect the actual tag order because the stored search accelerators are not trusted. Admit
    // every payload range here so indexed access can borrow it without rescanning.
    for (0..table_count) |index| {
        const record_start = index * record_size;
        const record = records[record_start..][0..record_size];
        const record_tag = std.mem.readInt(u32, record[0..4], .big);
        if (index != 0 and record_tag < previous_tag) ordered_records = false;
        previous_tag = record_tag;
        const table_offset = std.mem.readInt(u32, record[8..12], .big);
        const table_bytes = std.mem.readInt(u32, record[12..16], .big);
        _ = try binary.slice(source, table_offset, table_bytes);
    }

    return .{
        .source = source,
        .offset = offset,
        .flavor = flavor,
        .table_count = table_count,
        .table_records = records,
        .tags_ordered = ordered_records,
    };
}

test "directory offset arithmetic rejects overflow" {
    try std.testing.expectError(error.InvalidFont, parse(&.{}, std.math.maxInt(usize)));
}
