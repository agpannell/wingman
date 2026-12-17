//! Describes how a texture stores its pixels, called texels. For example, a red-only texture can
//! store one byte per texel. Its descriptor says where the eight red bits are. The texture itself
//! supplies the red value at each location.
//!
//! A texel block is the region encoded together, such as one texel or a compressed tile. A
//! descriptor block is a record about the format. The first record must be a Khronos basic block,
//! version 2. Later records can be inspected as bytes with blocks.
//!
//! Use open for a complete descriptor or read the descriptor field of an opened KTX2 container.
//! Both views borrow immutable input. Copies of the view, blocks and iterators share the same
//! bytes. A Sample is independent of the input. Use BasicInput to write a new basic descriptor.
//!
//! Integer fields use little-endian storage. The reader checks record boundaries and returns native
//! Zig integers. The caller checks color-model rules and agreement with a graphics API format such
//! as a Vulkan format.
//!
//! Reference: https://registry.khronos.org/DataFormat/specs/1.4/dataformat.1.4.html
const std = @import("std");
const memory = @import("byte_ranges.zig");
const KhronosDataFormatDescriptor = @This();
const testing = std.testing;

/// Complete borrowed descriptor bytes, including the total-size field and all blocks.
data: []const u8,
/// Raw Khronos color-model identifier from the leading basic block.
color_model: u8,
/// Khronos identifier for the reference colors. Zero leaves the primaries unspecified.
color_primaries: u8,
/// Identifier for the relationship between stored values and light. Zero means unspecified.
transfer_function: u8,
/// Raw flags, including whether color values have been multiplied by alpha.
flags: u8,
/// Sizes of one texel block in four dimensions. Each value is a count from 1 through 256.
block_extent: [4]u16,
/// Bytes contributed by each storage plane to one texel block. A zero can also indicate an unknown
/// or variable size.
bytes_plane: [8]u8,
/// Number of sample records in the leading basic block, independent of following vendor blocks.
sample_count: usize,

/// Malformed framing, or a descriptor without the supported leading basic-format version 2 block.
pub const OpenError = error{ InvalidDescriptor, UnsupportedDescriptor };

/// Describes one channel sample within a texel block. The record contains no texture pixels. You
/// can keep it after releasing the descriptor bytes.
pub const Sample = struct {
    /// First bit of the sample, counting from zero. Count the storage planes in sequence even when
    /// their bytes occupy separate regions of memory.
    bit_offset: u16,
    /// Actual number of bits, in 1..256; the wire stores one less.
    bit_length: u16,
    /// Low four bits identify a model-specific channel; high bits are Khronos sample qualifiers.
    channel_type: u8,
    /// Four raw fractional sample-position bytes, interpreted using the block dimensions.
    position: [4]u8 = .{ 0, 0, 0, 0 },
    /// Raw 32-bit lower endpoint; integer signedness/float meaning follows channel qualifiers.
    lower: u32,
    /// Raw 32-bit upper endpoint; numeric interpretation follows the channel qualifiers.
    upper: u32,
};

/// One descriptor record. Its identifiers and version are copied. Its bytes borrow the input.
pub const Block = struct {
    /// Seventeen-bit vendor identifier; zero denotes Khronos.
    vendor_id: u17,
    /// Fifteen-bit descriptor type, retained without interpreting vendor-specific semantics.
    descriptor_type: u15,
    /// Encoded block version.
    version: u16,
    /// Complete borrowed block bytes, including its eight-byte header.
    data: []const u8,

    /// Independent traversal of admitted blocks. Advancing does not invalidate earlier views.
    pub const Iterator = struct {
        /// Remaining admitted blocks; read-only except through next. Backing must remain immutable.
        remaining: []const u8,

        /// Returns the next block, or null at the exact descriptor boundary.
        pub fn next(self: *Iterator) ?Block {
            if (self.remaining.len == 0) return null;
            const word = read(u32, self.remaining, 0);
            const size = read(u16, self.remaining, 6);
            const data = self.remaining[0..size];
            self.remaining = self.remaining[size..];
            return .{
                .vendor_id = @truncate(word),
                .descriptor_type = @intCast(word >> 17),
                .version = read(u16, data, 4),
                .data = data,
            };
        }
    };
};

/// Borrows exactly one descriptor, including its four-byte total size. Keep the bytes and returned
/// fields unchanged while using the view. Checks the block sizes and the first block's sample
/// records without allocating. Later blocks are checked only for framing.
pub fn open(data: []const u8) OpenError!KhronosDataFormatDescriptor {
    if (data.len < 44 or data.len % 4 != 0 or read(u32, data, 0) != data.len) {
        return error.InvalidDescriptor;
    }
    var remaining = data[4..];
    while (remaining.len != 0) {
        if (remaining.len < 8) return error.InvalidDescriptor;
        const size = read(u16, remaining, 6);
        if (size < 8 or size % 4 != 0 or size > remaining.len) return error.InvalidDescriptor;
        remaining = remaining[size..];
    }
    if (read(u32, data, 4) != 0 or read(u16, data, 8) != 2) return error.UnsupportedDescriptor;
    const basic_size = read(u16, data, 10);
    if (basic_size < 40 or (basic_size - 24) % 16 != 0) return error.InvalidDescriptor;
    var extent: [4]u16 = undefined;
    for (&extent, data[16..20]) |*value, byte| value.* = @as(u16, byte) + 1;
    return .{
        .data = data,
        .color_model = data[12],
        .color_primaries = data[13],
        .transfer_function = data[14],
        .flags = data[15],
        .block_extent = extent,
        .bytes_plane = data[20..28].*,
        .sample_count = (basic_size - 24) / 16,
    };
}

test open {
    var data: [52]u8 = @splat(0);
    @memcpy(data[0..44], r8_descriptor_bytes[0..]);
    put(u32, &data, 0, 52);
    put(u32, &data, 44, 41);
    put(u16, &data, 48, 7);
    put(u16, &data, 50, 8);
    const descriptor = try KhronosDataFormatDescriptor.open(&data);
    var block_iterator = descriptor.blocks();
    try testing.expectEqual(0, block_iterator.next().?.vendor_id);
    const extra = block_iterator.next().?;
    try testing.expectEqual(41, extra.vendor_id);
    try testing.expectEqual(7, extra.version);
    try testing.expectEqual(null, block_iterator.next());
    data[50] = 12;
    try testing.expectError(error.InvalidDescriptor, KhronosDataFormatDescriptor.open(&data));
}

/// Copies a sample declaration from the first block. Index zero selects the first sample. Returns
/// null for any index at or beyond sample_count.
pub fn sample(self: KhronosDataFormatDescriptor, index: usize) ?Sample {
    if (index >= self.sample_count) return null;
    const record = self.data[28 + index * 16 ..][0..16];
    return .{
        .bit_offset = read(u16, record, 0),
        .bit_length = @as(u16, record[2]) + 1,
        .channel_type = record[3],
        .position = record[4..8].*,
        .lower = read(u32, record, 8),
        .upper = read(u32, record, 12),
    };
}

/// Starts an independent traversal including the basic block and any following vendor blocks.
pub fn blocks(self: KhronosDataFormatDescriptor) Block.Iterator {
    return .{ .remaining = self.data[4..] };
}

/// Writes a complete descriptor with one Khronos basic block, version 2. Keep the sample
/// declarations available during sizing and writing. To preserve additional blocks from an existing
/// descriptor, copy its data slice instead.
pub const BasicInput = struct {
    /// Khronos color-model identifier to write unchanged.
    color_model: u8,
    /// Khronos color-primaries identifier; zero leaves primaries unspecified.
    color_primaries: u8 = 0,
    /// Khronos transfer-function identifier; zero leaves the transfer unspecified.
    transfer_function: u8 = 0,
    /// Basic-block flag bits, written without semantic validation.
    flags: u8 = 0,
    /// Actual texel counts in each dimension; every count must be in 1..256.
    block_extent: [4]u16 = .{ 1, 1, 1, 1 },
    /// Declared bytes per block for eight storage planes; color-model rules belong to the caller.
    bytes_plane: [8]u8,
    /// Borrowed declarations, with 1..4094 records and each bit_length in 1..256.
    samples: []const Sample,

    /// A sample count, bit length or block extent is outside the representable basic profile.
    pub const SizeError = error{InvalidDescriptor};
    /// Sizing failure, insufficient destination capacity or protected input/output overlap.
    pub const EncodeError = SizeError || error{ DestinationTooSmall, OverlappingStorage };

    /// Checks the sample count, bit lengths and block dimensions. Returns the exact byte count,
    /// including the size field. The caller checks whether the samples describe the intended pixel
    /// format.
    pub fn encodedSize(self: *const BasicInput) SizeError!usize {
        if (self.samples.len == 0 or self.samples.len > (65535 - 24) / 16)
            return error.InvalidDescriptor;
        for (
            self.block_extent,
        ) |extent| if (extent == 0 or extent > 256) return error.InvalidDescriptor;
        for (
            self.samples,
        ) |item| if (item.bit_length == 0 or item.bit_length > 256) return error.InvalidDescriptor;
        return 28 + self.samples.len * 16;
    }

    /// Returns the written prefix of output. Keep that prefix separate from this BasicInput and its
    /// sample array. The result borrows only output. Spare capacity stays untouched and an error
    /// leaves the entire output unchanged.
    pub fn encodeInto(self: *const BasicInput, output: []u8) EncodeError![]u8 {
        const size = try self.encodedSize();
        if (size > output.len) return error.DestinationTooSmall;
        const result = output[0..size];
        if (memory.overlaps(
            std.mem.asBytes(self),
            result,
        ) or memory.overlaps(
            std.mem.sliceAsBytes(self.samples),
            result,
        )) return error.OverlappingStorage;
        @memset(result, 0);
        put(u32, result, 0, @intCast(size));
        put(u16, result, 8, 2);
        put(u16, result, 10, @intCast(size - 4));
        result[12] = self.color_model;
        result[13] = self.color_primaries;
        result[14] = self.transfer_function;
        result[15] = self.flags;
        for (self.block_extent, result[16..20]) |extent, *byte| byte.* = @intCast(extent - 1);
        @memcpy(result[20..28], &self.bytes_plane);
        for (self.samples, 0..) |item, index| {
            const record = result[28 + index * 16 ..][0..16];
            put(u16, record, 0, item.bit_offset);
            record[2] = @intCast(item.bit_length - 1);
            record[3] = item.channel_type;
            @memcpy(record[4..8], &item.position);
            put(u32, record, 8, item.lower);
            put(u32, record, 12, item.upper);
        }
        return result;
    }

    test encodeInto {
        const samples = [_]Sample{
            .{ .bit_offset = 0, .bit_length = 8, .channel_type = 0, .lower = 0, .upper = 255 },
        };
        const descriptor: BasicInput = .{
            .color_model = 1,
            .color_primaries = 1,
            .transfer_function = 1,
            .bytes_plane = .{ 1, 0, 0, 0, 0, 0, 0, 0 },
            .samples = &samples,
        };
        var output: [64]u8 = @splat(0xa5);
        const bytes = try descriptor.encodeInto(&output);
        try testing.expectEqualSlices(u8, r8_descriptor_bytes[0..], bytes);
        try testing.expectEqual(@as(u8, 0xa5), output[bytes.len]);
    }
};

fn read(comptime T: type, data: []const u8, offset: usize) T {
    return std.mem.readInt(T, data[offset..][0..@divExact(@bitSizeOf(T), 8)], .little);
}

fn put(comptime T: type, data: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, data[offset..][0..@divExact(@bitSizeOf(T), 8)], value, .little);
}

test {
    _ = BasicInput;
}

test "Khronos basic input protects its root and sample records" {
    const sample_input: Sample = .{
        .bit_offset = 0,
        .bit_length = 8,
        .channel_type = 0,
        .lower = 0,
        .upper = 255,
    };
    for ([_]bool{ false, true }) |alias_root| {
        var arena: [256]u8 align(16) = @splat(0xa5);
        var descriptor: BasicInput = .{
            .color_model = 1,
            .bytes_plane = .{ 1, 0, 0, 0, 0, 0, 0, 0 },
            .samples = &.{sample_input},
        };
        var input = &descriptor;
        if (alias_root) {
            input = @ptrCast(&arena);
            input.* = descriptor;
        } else {
            const samples: *[1]Sample = @ptrCast(&arena);
            samples.* = .{sample_input};
            descriptor.samples = samples;
        }
        const before = arena;
        try testing.expectError(error.OverlappingStorage, input.encodeInto(&arena));
        try testing.expectEqualSlices(u8, &before, &arena);
    }
}

test "Khronos basic input refuses invalid declarations and short capacity without writing" {
    var samples = [_]Sample{
        .{ .bit_offset = 0, .bit_length = 8, .channel_type = 0, .lower = 0, .upper = 255 },
    };
    var descriptor: BasicInput = .{
        .color_model = 1,
        .bytes_plane = .{ 1, 0, 0, 0, 0, 0, 0, 0 },
        .samples = &samples,
    };
    var output: [64]u8 = @splat(0xa5);
    const before = output;
    for ([_]u16{ 0, 257 }) |invalid| {
        descriptor.block_extent[0] = invalid;
        try testing.expectError(error.InvalidDescriptor, descriptor.encodeInto(&output));
        descriptor.block_extent[0] = 1;
        samples[0].bit_length = invalid;
        try testing.expectError(error.InvalidDescriptor, descriptor.encodeInto(&output));
        samples[0].bit_length = 8;
    }
    descriptor.samples = &.{};
    try testing.expectError(error.InvalidDescriptor, descriptor.encodeInto(output[0..1]));
    descriptor.samples = &samples;
    try testing.expectError(error.DestinationTooSmall, descriptor.encodeInto(output[0..43]));
    try testing.expectEqualSlices(u8, &before, &output);

    // Both endpoints of the stored length/extent ranges are representable, independent of a model's
    // sample semantics. Such meanings are deliberately outside this descriptor builder's contract.
    descriptor.block_extent[0] = 256;
    samples[0].bit_length = 256;
    const bytes = try descriptor.encodeInto(&output);
    const parsed = try KhronosDataFormatDescriptor.open(bytes);
    try testing.expectEqual(256, parsed.block_extent[0]);
    try testing.expectEqual(256, parsed.sample(0).?.bit_length);
    try testing.expectEqualSlices(u8, before[bytes.len..], output[bytes.len..]);
}

// Literal R8_UNORM descriptor: linear transfer, BT.709 primaries and one eight-bit red sample. This
// independent wire input also supplies the expected basic-writer bytes.
const r8_descriptor_bytes = [_]u8{
    0x2c, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x28, 0x00, 0x01, 0x01, 0x01, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x07, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff, 0x00, 0x00, 0x00,
};
