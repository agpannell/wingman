//! Read and write RIFF or RIFX forms. A form such as WAVE or WEBP packages its data in named byte
//! ranges called chunks. The form type determines how the caller interprets their payloads.
//!
//! [parse](#wingman.riff.parse) checks the header and declared outer extent. Use
//! [Container.iterator](#wingman.riff.Container.iterator) to check each child as you reach it and
//! [Chunk.list](#wingman.riff.Chunk.list) to open a nested group. Keep the source alive and
//! unchanged while using borrowed views.
//!
//! Use [writeHeader](#wingman.riff.writeHeader) and [writeChunk](#wingman.riff.writeChunk) with a
//! caller-supplied writer. RIFF sizes are little-endian and RIFX sizes are big-endian. IDs and
//! payloads are stored as bytes. Operations allocate nothing. The caller owns flushing.
//! [RIFF layout](https://www.mmsp.ece.mcgill.ca/Documents/AudioFormats/WAVE/Docs/riffmci.pdf).

const std = @import("std");
const testing = std.testing;

/// Four exact identifier bytes, including significant spaces and case.
pub const FourCc = [4]u8;

/// A header shorter than its eight-byte ID and size fields.
pub const HeaderError = error{InvalidRiff};

/// `InvalidRiff` indicates invalid or truncated framing. `SizeOverflow` indicates a declared extent
/// that cannot fit the selected address space.
pub const ParseError = HeaderError || error{SizeOverflow};

/// `SizeOverflow` means a payload cannot fit its size field or address space. `WriteFailed` comes
/// from the supplied writer and can leave a written prefix.
pub const WriteError = error{SizeOverflow} || std.Io.Writer.Error;

/// Byte order of the form's size fields. IDs and other payload bytes retain their stored order.
pub const ByteOrder = std.builtin.Endian;

/// Selects RIFF little-endian or RIFX big-endian framing when writing.
pub const WriteOptions = struct {
    /// Use little endian for RIFF or big endian for RIFX size fields.
    byte_order: ByteOrder = .little,
};

/// Copied fields from one eight-byte chunk header. The size excludes header bytes and padding.
pub const ChunkHeader = struct {
    /// Exact four-byte chunk identifier.
    id: FourCc,
    /// Declared payload size, excluding the header and padding.
    size: u32,
};

/// One chunk borrowing its ID and payload from the input. Keep those bytes alive and unchanged
/// while using either view. The copied padding byte is available for format-specific checks.
pub const Chunk = struct {
    /// Four ID bytes borrowing the source.
    id: []const u8,
    /// Borrowed encoded payload, excluding header and padding.
    data: []const u8,
    /// The actual pad byte after an odd payload, or null for an even payload.
    padding: ?u8 = null,
    /// Byte order of the chunk header in its containing form.
    byte_order: ByteOrder = .little,

    /// Reads the first four payload bytes as the type of a RIFF, RIFX, or LIST chunk. The returned
    /// list borrows the remaining payload. Its child headers use the parent's byte order and are
    /// checked as they are visited. Other IDs or a payload shorter than four bytes return
    /// `InvalidRiff`.
    pub fn list(self: Chunk) error{InvalidRiff}!List {
        const is_list = std.mem.eql(u8, self.id, "LIST");
        const is_riff = std.mem.eql(u8, self.id, "RIFF");
        const is_rifx = std.mem.eql(u8, self.id, "RIFX");
        if ((!is_list and !is_riff and !is_rifx) or self.data.len < 4) {
            return error.InvalidRiff;
        }
        return .{
            .list_type = self.data[0..4].*,
            .data = self.data[4..],
            .byte_order = self.byte_order,
        };
    }
};

test "nested form views retain the enclosing byte order" {
    const body = &[_]u8{
        'D', 'E', 'M', 'O', 'd', 'a', 't', 'a', 0x00, 0x00, 0x00, 0x01, 'x', 0x00,
    };
    for ([_][]const u8{ "RIFF", "RIFX", "LIST" }) |id| {
        const view = try (Chunk{ .id = id, .data = body, .byte_order = .big }).list();
        var children = view.iterator();
        try testing.expectEqualStrings("x", (try children.next()).?.data);
        try testing.expectEqual(null, try children.next());
    }
}

test "bounded lists preserve exact IDs padding and child extents" {
    const bytes = &[_]u8{
        'L',  'I',  'S',  'T',  0x0e, 0x00, 0x00, 0x00, 'I', 'N', 'F',  'O',  'a',  'B',  'c', ' ',
        0x01, 0x00, 0x00, 0x00, 'x',  0xa5, 'N',  'E',  'X', 'T', 0x00, 0x00, 0x00, 0x00,
    };
    var outer: ChunkIterator = .{ .source = bytes };
    const parent = (try outer.next()).?;
    const view = try parent.list();
    try testing.expectEqualStrings("INFO", &view.list_type);
    var children = view.iterator();
    const child = (try children.next()).?;
    try testing.expectEqualStrings("aBc ", child.id);
    try testing.expectEqual(0xa5, child.padding.?);
    try testing.expectEqual(null, try children.next());
    try testing.expectEqualStrings("NEXT", (try outer.next()).?.id);
    try testing.expectEqual(null, try outer.next());
    try testing.expectError(error.InvalidRiff, (Chunk{ .id = "data", .data = "INFO" }).list());
    try testing.expectError(error.InvalidRiff, (Chunk{ .id = "LIST", .data = "INF" }).list());
}

/// A list's borrowed child bytes, excluding its copied four-byte type. Keep the source alive and
/// unchanged while this view or an iterator derived from it is in use.
pub const List = struct {
    /// Copied four-byte type from the beginning of the parent's payload.
    list_type: FourCc,
    /// Borrowed child region, excluding the type and the parent's outer padding.
    data: []const u8,
    /// Inherited byte order for this list's child sizes.
    byte_order: ByteOrder = .little,

    /// Starts an independent bounded traversal without changing this view.
    pub fn iterator(self: List) ChunkIterator {
        return .{ .source = self.data, .byte_order = self.byte_order };
    }
};

/// One RIFF or RIFX form whose header and declared extent have been checked. Keep the borrowed
/// source alive and unchanged. Each child is checked during iteration.
pub const Container = struct {
    /// Borrowed declared prefix, including the complete twelve-byte form header.
    source: []const u8,
    /// Copied form identifier, such as WAVE or WEBP.
    form_type: FourCc,
    /// Byte order declared by RIFF or RIFX.
    byte_order: ByteOrder = .little,

    /// Starts an independent traversal of the child region immediately after the form type.
    pub fn iterator(self: Container) ChunkIterator {
        return .{ .source = self.source[12..], .byte_order = self.byte_order };
    }
};

/// Reads the header of one RIFF or RIFX form and returns a view borrowing its declared prefix. The
/// returned container's source length identifies the first following byte. Its form type and byte
/// order are copied values. Use the iterator to check the children.
///
/// ```zig
/// const std = @import("std");
/// const riff = @import("wingman").riff;
///
/// test "inspect a RIFF chunk" {
///     const bytes = &[_]u8{
///         'R', 'I', 'F', 'F', 0x0e, 0x00, 0x00, 0x00, 'D', 'E', 'M', 'O',
///         'n', 'o', 't', 'e', 0x01, 0x00, 0x00, 0x00, 'x', 0x00,
///     };
///     const form = try riff.parse(bytes);
///     var chunks = form.iterator();
///     const chunk = (try chunks.next()).?;
///     try std.testing.expectEqualStrings("x", chunk.data);
///     try std.testing.expectEqual(null, try chunks.next());
/// }
/// ```
pub fn parse(source: []const u8) ParseError!Container {
    if (source.len < 12) return error.InvalidRiff;
    const signature = source[0..4];
    const byte_order: ByteOrder = order: {
        if (std.mem.eql(u8, signature, "RIFF")) break :order .little;
        if (std.mem.eql(u8, signature, "RIFX")) break :order .big;
        return error.InvalidRiff;
    };
    const size = std.mem.readInt(u32, source[4..8], byte_order);
    if (size < 4) return error.InvalidRiff;
    const bytes = std.math.cast(usize, size) orelse return error.SizeOverflow;
    const end = std.math.add(usize, 8, bytes) catch return error.SizeOverflow;
    if (end > source.len) return error.InvalidRiff;
    return .{ .source = source[0..end], .form_type = source[8..12].*, .byte_order = byte_order };
}

test parse {
    const bytes = &[_]u8{
        'R',  'I',  'F',  'F', 0x10, 0x00, 0x00, 0x00, 'W', 'E', 'B', 'P', 'V', 'P', '8', ' ', 0x03,
        0x00, 0x00, 0x00, 'a', 'b',  'c',  0x00, 't',  'a', 'i', 'l',
    };
    const container = try parse(bytes);
    try testing.expectEqualStrings("WEBP", &container.form_type);
    try testing.expectEqual(24, container.source.len);
    var chunks = container.iterator();
    const chunk = (try chunks.next()).?;
    try testing.expectEqualStrings("VP8 ", chunk.id);
    try testing.expectEqualStrings("abc", chunk.data);
    try testing.expectEqual(0, chunk.padding.?);
    try testing.expectEqual(null, try chunks.next());
}

test "RIFX traversal inherits byte order through lists and preserves padding" {
    const bytes = &[_]u8{
        'R',  'I',  'F',  'X',  0x00, 0x00, 0x00, 0x22, 'D',  'E',  'M',  'O',  'L', 'I',  'S',
        'T',  0x00, 0x00, 0x00, 0x0e, 'I',  'N',  'F',  'O',  'x',  't',  'r',  'a', 0x00, 0x00,
        0x00, 0x01, 'z',  0xa5, 'Z',  'E',  'R',  'O',  0x00, 0x00, 0x00, 0x00,
    };
    const form = try parse(bytes);
    try testing.expectEqual(.big, form.byte_order);
    var chunks = form.iterator();
    const list = try (try chunks.next()).?.list();
    try testing.expectEqualStrings("INFO", &list.list_type);
    var children = list.iterator();
    const child = (try children.next()).?;
    try testing.expectEqualStrings("xtra", child.id);
    try testing.expectEqualStrings("z", child.data);
    try testing.expectEqual(0xa5, child.padding.?);
    try testing.expectEqual(null, try children.next());
    try testing.expectEqualStrings("ZERO", (try chunks.next()).?.id);
    try testing.expectEqual(null, try chunks.next());
}

test "RIFF outer admission leaves malformed children lazy and trailing bytes outside" {
    const bytes = &[_]u8{
        'R', 'I', 'F', 'F', 0x05, 0x00, 0x00, 0x00, 'T', 'E', 'S', 'T', 'x', 'i', 'g', 'n', 'o',
        'r', 'e', 'd',
    };
    const form = try parse(bytes);
    try testing.expectEqualStrings("TEST", &form.form_type);
    try testing.expectEqual(13, form.source.len);
    var chunks = form.iterator();
    try testing.expectError(error.InvalidRiff, chunks.next());
    try testing.expectEqual(0, chunks.offset);
    for (0..form.source.len) |cut| {
        try testing.expectError(error.InvalidRiff, parse(bytes[0..cut]));
    }
    try testing.expectError(
        error.InvalidRiff,
        parse(&[_]u8{ 'R', 'F', '6', '4', 0x04, 0x00, 0x00, 0x00, 'T', 'E', 'S', 'T' }),
    );
}

/// Reads the first eight bytes and returns a copied ID and payload size. Use the enclosing form's
/// byte order. Short headers return `InvalidRiff`. Iteration also checks the payload and pad
/// extent.
pub fn readHeader(source: []const u8, byte_order: ByteOrder) HeaderError!ChunkHeader {
    if (source.len < 8) return error.InvalidRiff;
    return .{ .id = source[0..4].*, .size = std.mem.readInt(u32, source[4..8], byte_order) };
}

test readHeader {
    var bytes = [_]u8{ 0, 0xff, ' ', 'a', 0x78, 0x56, 0x34, 0x12 };
    const header = try readHeader(&bytes, .little);
    @memset(&bytes, 0);
    try testing.expectEqual(FourCc{ 0, 0xff, ' ', 'a' }, header.id);
    try testing.expectEqual(0x12345678, header.size);
}

/// Traverse one region of encoded children. Obtain a cursor from a container or list, or supply the
/// region and a known chunk-header offset. Keep the source alive and immutable. Copies advance
/// independently. A failed step preserves the cursor.
pub const ChunkIterator = struct {
    /// Complete borrowed region containing encoded child chunks.
    source: []const u8,
    /// Byte offset of the next header in source. At source.len the traversal is complete.
    offset: usize = 0,
    /// Byte order for the headers in source.
    byte_order: ByteOrder = .little,

    /// Returns the next chunk, or null at the exact end. Success advances over the header, payload,
    /// and any pad byte. On error the cursor stays at the current header.
    pub fn next(self: *ChunkIterator) ParseError!?Chunk {
        return self.nextSized(null);
    }

    /// Uses a caller-resolved payload size for this chunk. The caller decides when a replacement
    /// applies, for example from an RF64 size directory. This checks the header, payload, and
    /// padding extent. An error preserves the cursor. At the exact end it returns null.
    pub fn nextResolved(self: *ChunkIterator, payload_bytes: u64) ParseError!?Chunk {
        return self.nextSized(payload_bytes);
    }

    fn nextSized(self: *ChunkIterator, resolved: ?u64) ParseError!?Chunk {
        if (self.offset == self.source.len) return null;
        if (self.offset > self.source.len) return error.InvalidRiff;
        const remaining = self.source[self.offset..];
        const header = try readHeader(remaining, self.byte_order);
        const payload_size = resolved orelse header.size;
        const bytes = std.math.cast(usize, payload_size) orelse return error.SizeOverflow;
        const end = std.math.add(usize, 8, bytes) catch return error.SizeOverflow;
        const padded = std.math.add(usize, end, bytes & 1) catch return error.SizeOverflow;
        if (padded > remaining.len) return error.InvalidRiff;
        self.offset += padded;
        return .{
            .id = remaining[0..4],
            .data = remaining[8..end],
            .padding = if (bytes & 1 != 0) remaining[end] else null,
            .byte_order = self.byte_order,
        };
    }
};

test "truncated and resolved chunk extents refuse without advancing" {
    const malformed = [_][]const u8{
        "x",
        &[_]u8{ 'A', 'B', 'C', 'D', 0x02, 0x00, 0x00, 0x00, 'x' },
        &[_]u8{ 'A', 'B', 'C', 'D', 0x01, 0x00, 0x00, 0x00, 'x' },
    };
    for (malformed) |bytes| {
        var chunks: ChunkIterator = .{ .source = bytes };
        try testing.expectError(error.InvalidRiff, chunks.next());
        try testing.expectEqual(0, chunks.offset);
    }
    var resolved: ChunkIterator = .{
        .source = &[_]u8{ 'A', 'B', 'C', 'D', 0xff, 0xff, 0xff, 0xff, 'x', 0x00 },
    };
    try testing.expectError(error.SizeOverflow, resolved.nextResolved(std.math.maxInt(u64)));
    try testing.expectEqual(0, resolved.offset);
    try testing.expectEqualStrings("x", (try resolved.nextResolved(1)).?.data);
    try testing.expectEqual(null, try resolved.next());
}

test "RIFF borrowed chunks survive independent iterator advancement" {
    const bytes = &[_]u8{
        'a',  'B',  'c', ' ', 0x01, 0x00, 0x00, 0x00, 'x', 0xa5, 'Z', 'E', 'R', 'O', 0x00, 0x00,
        0x00, 0x00,
    };
    var chunks: ChunkIterator = .{ .source = bytes };
    var independent = chunks;
    const first = (try chunks.next()).?;
    try testing.expectEqualStrings("aBc ", first.id);
    try testing.expectEqual(0xa5, first.padding.?);
    try testing.expectEqual(bytes[0..4].ptr, first.id.ptr);
    try testing.expectEqual(bytes[8..9].ptr, first.data.ptr);
    const empty = (try chunks.next()).?;
    try testing.expectEqualStrings("ZERO", empty.id);
    try testing.expectEqual(0, empty.data.len);
    try testing.expectEqual(null, empty.padding);
    try testing.expectEqual(bytes.len, chunks.offset);
    try testing.expectEqual(null, try chunks.next());
    try testing.expectEqualStrings("x", first.data);
    try testing.expectEqualStrings("aBc ", (try independent.next()).?.id);
}

test "RIFF externally resolved lengths preserve the failed cursor and exact end" {
    const bytes = &[_]u8{ 'd', 'a', 't', 'a', 0xff, 0xff, 0xff, 0xff, 'x', 0x00 };
    var chunks: ChunkIterator = .{ .source = bytes };
    try testing.expectError(error.InvalidRiff, chunks.nextResolved(3));
    try testing.expectEqual(0, chunks.offset);
    const chunk = (try chunks.nextResolved(1)).?;
    try testing.expectEqualStrings("x", chunk.data);
    try testing.expectEqual(0, chunk.padding.?);
    try testing.expectEqual(null, try chunks.nextResolved(std.math.maxInt(u64)));
    chunks.offset += 1;
    const failed_offset = chunks.offset;
    try testing.expectError(error.InvalidRiff, chunks.next());
    try testing.expectEqual(failed_offset, chunks.offset);
}

/// Returns a chunk's complete encoded extent, including its header and required padding. The
/// payload must fit a 32-bit RIFF field; address-space overflow is checked independently.
pub fn chunkSize(payload_bytes: usize) error{SizeOverflow}!usize {
    _ = std.math.cast(u32, payload_bytes) orelse return error.SizeOverflow;
    const end = std.math.add(usize, 8, payload_bytes) catch return error.SizeOverflow;
    return std.math.add(usize, end, payload_bytes & 1) catch error.SizeOverflow;
}

/// Writes a twelve-byte RIFF or RIFX header. Supply the total encoded child bytes, including
/// headers and padding, as `body_bytes`. The size field also counts the four-byte form type. An
/// overflowing size fails before writing. A writer failure can leave a prefix.
pub fn writeHeader(
    form_type: FourCc,
    body_bytes: usize,
    writer: *std.Io.Writer,
    options: WriteOptions,
) WriteError!void {
    const bytes = std.math.add(usize, 4, body_bytes) catch return error.SizeOverflow;
    const size = std.math.cast(u32, bytes) orelse return error.SizeOverflow;
    try writer.writeAll(if (options.byte_order == .little) "RIFF" else "RIFX");
    try writer.writeInt(u32, size, options.byte_order);
    try writer.writeAll(&form_type);
}

/// Writes one eight-byte chunk header. Follow it with exactly `payload_bytes` bytes and a zero pad
/// when that length is odd. An overflowing size fails before writing. A writer failure can leave a
/// prefix.
pub fn writeChunkHeader(
    id: FourCc,
    payload_bytes: usize,
    writer: *std.Io.Writer,
    options: WriteOptions,
) WriteError!void {
    _ = try chunkSize(payload_bytes);
    try writer.writeAll(&id);
    try writer.writeInt(u32, @intCast(payload_bytes), options.byte_order);
}

/// Writes a chunk header, the payload, and a zero pad when needed. Keep the payload and writer
/// storage disjoint. An overflowing size fails before writing. A writer failure can leave a prefix.
///
/// ```zig
/// const std = @import("std");
/// const riff = @import("wingman").riff;
///
/// test "write a RIFF chunk" {
///     var bytes: [10]u8 = undefined;
///     var writer: std.Io.Writer = .fixed(&bytes);
///     try riff.writeChunk("note".*, "x", &writer, .{});
///     try std.testing.expectEqualSlices(u8, &[_]u8{
///         'n', 'o', 't', 'e', 0x01, 0x00, 0x00, 0x00, 'x', 0x00,
///     }, writer.buffered());
/// }
/// ```
pub fn writeChunk(
    id: FourCc,
    source: []const u8,
    writer: *std.Io.Writer,
    options: WriteOptions,
) WriteError!void {
    try writeChunkHeader(id, source.len, writer, options);
    try writer.writeAll(source);
    if (source.len & 1 != 0) try writer.writeByte(0);
}

test writeChunk {
    var bytes: [10]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    try writeChunk("note".*, "x", &writer, .{});
    try testing.expectEqualSlices(
        u8,
        &[_]u8{ 'n', 'o', 't', 'e', 0x01, 0x00, 0x00, 0x00, 'x', 0x00 },
        writer.buffered(),
    );
}

test "RIFX writers emit big-endian sizes and reject truncated children" {
    var bytes: [22]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    const options: WriteOptions = .{ .byte_order = .big };
    try writeHeader("DEMO".*, try chunkSize(1), &writer, options);
    try writeChunk("note".*, "x", &writer, options);
    try testing.expectEqualSlices(
        u8,
        &[_]u8{
            'R',  'I',  'F',  'X',  0x00, 0x00, 0x00, 0x0e, 'D', 'E', 'M', 'O', 'n', 'o', 't', 'e',
            0x00, 0x00, 0x00, 0x01, 'x',  0x00,
        },
        &bytes,
    );
    const header = try readHeader(bytes[12..], .big);
    try testing.expectEqual(1, header.size);
    var chunks = (try parse(&bytes)).iterator();
    try testing.expectEqualStrings("x", (try chunks.next()).?.data);
    var truncated: ChunkIterator = .{
        .source = &[_]u8{ 'n', 'o', 't', 'e', 0x00, 0x00, 0x00, 0x01, 'x' },
        .byte_order = .big,
    };
    try testing.expectError(error.InvalidRiff, truncated.next());
    try testing.expectEqual(0, truncated.offset);
    var resolved: ChunkIterator = .{
        .source = &[_]u8{ 'n', 'o', 't', 'e', 0xff, 0xff, 0xff, 0xff, 'x', 0x00 },
        .byte_order = .big,
    };
    const is_32_bit = @sizeOf(usize) == 4;
    const oversized_error: ParseError = if (is_32_bit) error.SizeOverflow else error.InvalidRiff;
    try testing.expectError(oversized_error, resolved.next());
    try testing.expectEqual(0, resolved.offset);
    try testing.expectEqualStrings("x", (try resolved.nextResolved(1)).?.data);
    try testing.expectEqual(null, try resolved.next());
}

test "RIFF size and address-space refusals happen before output" {
    var bytes: [16]u8 = @splat(0xa7);
    var writer: std.Io.Writer = .fixed(&bytes);
    try testing.expectError(
        error.SizeOverflow,
        writeHeader("TEST".*, std.math.maxInt(usize), &writer, .{}),
    );
    try testing.expectError(
        error.SizeOverflow,
        writeChunkHeader("data".*, std.math.maxInt(usize), &writer, .{}),
    );
    try testing.expectEqual(0, writer.buffered().len);
    try testing.expect(std.mem.allEqual(u8, &bytes, 0xa7));
    try testing.expectEqual(8, try chunkSize(0));
    try testing.expectEqual(10, try chunkSize(1));
    if (@bitSizeOf(usize) > 32) {
        try testing.expectEqual(@as(usize, 0x1_0000_0008), try chunkSize(0xffffffff));
        try testing.expectError(error.SizeOverflow, chunkSize(0x1_0000_0000));
    } else {
        try testing.expectError(error.SizeOverflow, chunkSize(0xffffffff));
    }
}

test "headers and writing share checked RIFF framing" {
    var output: [22]u8 = undefined;
    var writer = std.Io.Writer.fixed(&output);
    try writeHeader("TEST".*, try chunkSize(1), &writer, .{});
    try writeChunk("raw ".*, "x", &writer, .{});
    try testing.expectEqualSlices(
        u8,
        &[_]u8{
            'R',  'I',  'F',  'F',  0x0e, 0x00, 0x00, 0x00, 'T', 'E', 'S', 'T', 'r', 'a', 'w', ' ',
            0x01, 0x00, 0x00, 0x00, 'x',  0x00,
        },
        &output,
    );
    const form = try parse(&output);
    var chunks = form.iterator();
    const chunk = (try chunks.next()).?;
    try testing.expectEqualStrings("raw ", chunk.id);
    try testing.expectEqualStrings("x", chunk.data);
    try testing.expectEqual(0, chunk.padding.?);
    try testing.expectError(
        error.InvalidRiff,
        parse(&[_]u8{ 'R', 'I', 'F', 'F', 0x03, 0x00, 0x00, 0x00, 'T', 'E', 'S', 'T' }),
    );
    try testing.expectError(
        error.InvalidRiff,
        parse(&[_]u8{ 'R', 'I', 'F', 'F', 0x05, 0x00, 0x00, 0x00, 'T', 'E', 'S', 'T' }),
    );
    try testing.expectError(
        error.InvalidRiff,
        parse(&[_]u8{ 'R', 'I', 'F', 'X', 0x00, 0x00, 0x00, 0x03, 'T', 'E', 'S', 'T' }),
    );
}

test "RIFF and RIFX fixed writer failures preserve guards and an honest output prefix" {
    const cases = [_]struct {
        bytes: []const u8,
        options: WriteOptions,
    }{
        .{
            .bytes = &[_]u8{
                'R', 'I',  'F',  'F',  0x0e, 0x00, 0x00, 0x00, 'T', 'E', 'S', 'T', 'n', 'o', 't',
                'e', 0x01, 0x00, 0x00, 0x00, 'x',  0x00,
            },
            .options = .{},
        },
        .{
            .bytes = &[_]u8{
                'R', 'I',  'F',  'X',  0x00, 0x00, 0x00, 0x0e, 'T', 'E', 'S', 'T', 'n', 'o', 't',
                'e', 0x00, 0x00, 0x00, 0x01, 'x',  0x00,
            },
            .options = .{ .byte_order = .big },
        },
    };
    for (cases) |case| {
        for (0..case.bytes.len + 1) |capacity| {
            const expected = case.bytes;
            var storage: [24]u8 = @splat(0xa7);
            var writer: std.Io.Writer = .fixed(storage[1..][0..capacity]);
            const result = writeHeader("TEST".*, try chunkSize(1), &writer, case.options);
            if (result) |_| {
                if (writeChunk("note".*, "x", &writer, case.options)) |_| {
                    try testing.expectEqual(expected.len, capacity);
                } else |err| try testing.expectEqual(error.WriteFailed, err);
            } else |err| try testing.expectEqual(error.WriteFailed, err);
            try testing.expectEqualStrings(expected[0..writer.buffered().len], writer.buffered());
            try testing.expect(std.mem.allEqual(u8, storage[0..1], 0xa7));
            try testing.expect(std.mem.allEqual(u8, storage[1 + capacity ..], 0xa7));
            if (capacity == expected.len) try testing.expectEqualStrings(
                expected,
                writer.buffered(),
            );
        }
    }
}
