//! Reads the optional key/value records that accompany a KTX2 texture. Use container.metadata for
//! an open file or Metadata.open for a separate metadata section. Neither path allocates.
//!
//! Keys are UTF-8 text. Values can contain arbitrary bytes. The iterator removes the zero byte that
//! ends each key and skips the padding between records. It keeps every byte in the value.
//!
//! Entries and iterators can outlive the view. Keep the original bytes alive and unchanged until
//! you finish using them. Copying a view or entry shares those bytes.
const std = @import("std");
const ktx2 = @import("../ktx2.zig");
const layout = @import("layout.zig");
const Metadata = @This();

/// Complete borrowed metadata section, including record lengths, key terminators and padding.
data: []const u8,
/// Number of key/value pairs. Zero means the section is empty.
entry_count: usize,
/// True when KTXanimData has a twelve-byte value. KTX2 uses this to check BasisLZ animation flags.
/// The caller interprets the timing fields.
has_animation_header: bool,

/// The section is malformed or exceeds a metadata size or entry limit.
pub const OpenError = error{ InvalidKtx2, LimitExceeded };

/// A pair of borrowed slices. When writing a TextureInput, supply just the key and value. The
/// writer adds the length, key terminator and padding.
pub const Entry = struct {
    /// Nonempty UTF-8 text without a leading byte order mark or any zero bytes. Supply unique keys
    /// in increasing UTF-8 byte order.
    key: []const u8,
    /// All bytes after the key terminator up to the declared end of the record. An empty value is
    /// valid, as are embedded and trailing zeros.
    value: []const u8,
};

/// Advances independently of other iterators over the same section.
pub const Iterator = struct {
    /// Bytes of the records still to visit. Advance only by calling next.
    remaining: []const u8,

    /// Returns the next borrowed pair or null at the end. Earlier pairs remain usable.
    pub fn next(self: *Iterator) ?Entry {
        if (self.remaining.len == 0) return null;
        const size = read(u32, self.remaining, 0);
        const data = self.remaining[4..][0..size];
        const terminator = std.mem.indexOfScalar(u8, data, 0).?;
        const padded = (4 - size % 4) % 4;
        self.remaining = self.remaining[4 + @as(usize, size) + padded ..];
        return .{ .key = data[0..terminator], .value = data[terminator + 1 ..] };
    }
};

/// Checks a complete metadata section, including record lengths, sorted unique keys and zero
/// padding. An empty slice is valid. Only maximum_metadata_bytes and maximum_metadata_entries apply
/// here. Use Container.open to check the surrounding file.
pub fn open(data: []const u8, options: ktx2.Options) OpenError!Metadata {
    if (data.len > options.limits.maximum_metadata_bytes) return error.LimitExceeded;
    var remaining = data;
    var previous: ?[]const u8 = null;
    var result: Metadata = .{ .data = data, .entry_count = 0, .has_animation_header = false };
    while (remaining.len != 0) {
        if (result.entry_count == options.limits.maximum_metadata_entries)
            return error.LimitExceeded;
        if (remaining.len < 4) return error.InvalidKtx2;
        const size: usize = read(u32, remaining, 0);
        remaining = remaining[4..];
        if (size < 2 or size > remaining.len) return error.InvalidKtx2;
        const entry_data = remaining[0..size];
        const terminator = std.mem.indexOfScalar(u8, entry_data, 0) orelse return error.InvalidKtx2;
        const entry: Entry = .{
            .key = entry_data[0..terminator],
            .value = entry_data[terminator + 1 ..],
        };
        try layout.validateMetadataKey(entry, previous);
        if (layout.isAnimationHeader(entry)) result.has_animation_header = true;
        previous = entry.key;
        const padding = (4 - size % 4) % 4;
        if (padding > remaining.len - size) return error.InvalidKtx2;
        try layout.zeroPadding(remaining, size, size + padding);
        remaining = remaining[size + padding ..];
        result.entry_count += 1;
    }
    return result;
}

/// Starts at the first entry, even if another iterator has reached the end.
pub fn iterator(self: Metadata) Iterator {
    return .{ .remaining = self.data };
}

fn read(comptime T: type, data: []const u8, offset: usize) T {
    return std.mem.readInt(T, data[offset..][0..@divExact(@bitSizeOf(T), 8)], .little);
}

test open {
    const metadata = try Metadata.open(&entries_bytes, .{});
    try std.testing.expectEqual(2, metadata.entry_count);
    try std.testing.expect(!metadata.has_animation_header);
    var entries = metadata.iterator();
    const first = entries.next().?;
    try std.testing.expectEqualStrings("a", first.key);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0 }, first.value);
    try std.testing.expect(first.key.ptr == entries_bytes[4..].ptr);
    const second = entries.next().?;
    try std.testing.expectEqualStrings("é", second.key);
    try std.testing.expectEqual(0, second.value.len);
    try std.testing.expectEqual(null, entries.next());
    var independent = metadata.iterator();
    try std.testing.expectEqualStrings("a", independent.next().?.key);
    try std.testing.expectEqual(0, (try Metadata.open(&.{}, .{})).entry_count);
}

test "metadata admission bounds records, padding, key order and caller limits" {
    for (0..entries_bytes.len) |size| {
        if (size == 0 or size == 12) continue; // Complete record boundaries are valid sections.
        try std.testing.expectError(error.InvalidKtx2, Metadata.open(entries_bytes[0..size], .{}));
    }
    for ([_]usize{ 0, 4, 5, 9, 12, 16, 19 }) |offset| {
        var changed = entries_bytes;
        changed[offset] = 0xff;
        try std.testing.expectError(error.InvalidKtx2, Metadata.open(&changed, .{}));
    }
    for ([_]u8{ 'A', 'a' }) |second_key| {
        var unordered = entries_bytes;
        unordered[16..18].* = .{ second_key, 0 }; // Decreasing and duplicate keys.
        try std.testing.expectError(error.InvalidKtx2, Metadata.open(&unordered, .{}));
    }
    try std.testing.expectError(
        error.LimitExceeded,
        Metadata.open(&entries_bytes, .{ .limits = .{ .maximum_metadata_entries = 1 } }),
    );
    try std.testing.expectError(
        error.LimitExceeded,
        Metadata.open(
            &entries_bytes,
            .{ .limits = .{ .maximum_metadata_bytes = entries_bytes.len - 1 } },
        ),
    );
    const animation_bytes = [_]u8{
        24, 0, 0, 0, 'K', 'T', 'X', 'a', 'n', 'i', 'm', 'D', 'a', 't', 'a', 0, 0, 0, 0, 0, 0, 0, 0,
        0,  0, 0, 0, 0,
    };
    try std.testing.expect((try Metadata.open(&animation_bytes, .{})).has_animation_header);
    var short_animation = animation_bytes;
    short_animation[0] = 23; // Eleven value bytes plus one padding byte is framed but not a header.
    try std.testing.expect(!(try Metadata.open(&short_animation, .{})).has_animation_header);
}

// Two independently framed entries: a binary value and an empty value, with zero wire padding.
const entries_bytes = [_]u8{
    0x05, 0x00, 0x00, 0x00, 0x61, 0x00, 0x00, 0xff, 0x00, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00,
    0xc3, 0xa9, 0x00, 0x00,
};
