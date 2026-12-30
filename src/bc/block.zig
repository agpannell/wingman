//! Single-block admission and the shared dispatch for BC reconstruction.

const std = @import("std");
const byte_ranges = @import("../common/byte_ranges.zig");
const ColorBlock = @import("ColorBlock.zig");
const ScalarBlock = @import("ScalarBlock.zig");
const bc6h = @import("bc6h.zig");
const bc7 = @import("bc7.zig");
const bptc = @import("bptc.zig");
const Format = @import("../bc.zig").Format;

/// Format or storage failure before reconstructing one block.
pub const DecodeError = error{
    /// The format requires the other destination sample type.
    UnsupportedFormat,
    /// The input ends before the block is complete.
    TruncatedBlock,
    /// The destination cannot hold all sixteen reconstructed texels.
    DestinationTooSmall,
    /// The used input and destination prefixes overlap.
    OverlappingStorage,
};

/// Decodes the first `format.encodedBlockByteCount()` bytes to sixteen tightly packed texels in
/// row-major order. Each texel occupies `format.decodedTexelLayout().byteCount()` bytes. RGB565
/// endpoints expand by bit replication. BC1–BC5 truncate unsigned interpolation and round signed
/// interpolation to the nearest code. Signed BC4/5 map endpoint -128 to -127 before choosing the
/// palette. BC7 preserves transparent RGB and reconstructs its reserved mode as transparent black.
/// BC6H requires `decodeBlockF32`.
///
/// The used input and output prefixes must be disjoint. Every error preserves the destination, and
/// success preserves any spare output bytes. Allocates nothing and retains no borrows.
pub fn decodeBlock(format: Format, encoded: []const u8, destination: []u8) DecodeError!void {
    const encoded_bytes = format.encodedBlockByteCount();
    const layout = format.decodedTexelLayout();
    if (layout == .rgb_f32) return error.UnsupportedFormat;
    const decoded_bytes = 16 * layout.byteCount();
    try admitDecodeStorage(u8, encoded, encoded_bytes, destination, decoded_bytes);
    switch (format) {
        .bc6h_ufloat, .bc6h_sfloat => unreachable,
        inline else => |stored| reconstructBytes(
            stored,
            encoded[0..encoded_bytes],
            destination[0..decoded_bytes],
        ),
    }
}

/// Reconstructs an admitted byte block. Raster callers have already checked both spans.
pub fn reconstructBytes(comptime format: Format, source: []const u8, output: []u8) void {
    switch (format) {
        .bc1_rgb, .bc1_rgba => ColorBlock.decodeBc1(
            source[0..8],
            @ptrCast(output.ptr),
            format == .bc1_rgba,
        ),
        .bc2 => ColorBlock.decodeBc2(source[0..16], @ptrCast(output.ptr)),
        .bc3 => ColorBlock.decodeBc3(source[0..16], @ptrCast(output.ptr)),
        .bc4_unorm => output[0..16].* = ScalarBlock.decode(u8, source[0..8]),
        .bc4_snorm => output[0..16].* = ScalarBlock.decode(i8, source[0..8]),
        .bc5_unorm => ScalarBlock.decodePair(u8, source[0..16], @ptrCast(output.ptr)),
        .bc5_snorm => ScalarBlock.decodePair(i8, source[0..16], @ptrCast(output.ptr)),
        .bc7 => bc7.decode(source[0..16], @ptrCast(output.ptr)),
        .bc6h_ufloat, .bc6h_sfloat => unreachable,
    }
}

/// Decodes one 16-byte BC6H block to 48 samples in row-major RGB order. Signed reconstruction
/// follows Direct3D 11.3. Small negative values that scale to zero produce positive zero, and
/// representable subnormals and negative infinity are preserved. Reserved modes return zero RGB.
/// Storage, allocation and failure guarantees match `decodeBlock`. Use `decodeBlock` for byte
/// formats.
pub fn decodeBlockF32(format: Format, encoded: []const u8, destination: []f32) DecodeError!void {
    if (format.decodedTexelLayout() != .rgb_f32) return error.UnsupportedFormat;
    try admitDecodeStorage(f32, encoded, 16, destination, 48);
    reconstructF32(format, encoded[0..16], destination.ptr, 4 * 3);
}

/// Reconstructs one admitted BC6H block into four rows of twelve RGB samples each.
pub fn reconstructF32(
    format: Format,
    encoded: *const [16]u8,
    output: [*]f32,
    row_pitch: usize,
) void {
    bc6h.decodeRows(encoded, output, row_pitch, format == .bc6h_sfloat);
}

fn admitDecodeStorage(
    comptime Sample: type,
    encoded: []const u8,
    encoded_bytes: usize,
    destination: []Sample,
    samples: usize,
) DecodeError!void {
    if (encoded.len < encoded_bytes) return error.TruncatedBlock;
    if (destination.len < samples) return error.DestinationTooSmall;
    if (byte_ranges.overlaps(
        encoded[0..encoded_bytes],
        std.mem.sliceAsBytes(destination[0..samples]),
    )) {
        return error.OverlappingStorage;
    }
}

test decodeBlock {
    // Red and blue endpoints followed by a row using all four selectors, repeated four times.
    const block = [8]u8{ 0, 0xf8, 0x1f, 0, 0xe4, 0xe4, 0xe4, 0xe4 };
    var texels: [64]u8 = undefined;
    try decodeBlock(.bc1_rgb, &block, &texels);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 0, 255, 255 }, texels[0..8]);
}

test decodeBlockF32 {
    // Unsigned BC6H with a maximum red endpoint and zero green and blue.
    const block = [16]u8{ 0xe3, 0x7f, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    var rgb: [48]f32 = undefined;
    try decodeBlockF32(.bc6h_ufloat, &block, &rgb);
    try std.testing.expectEqual([3]f32{ 65504, 0, 0 }, rgb[0..3].*);
}

test "BC decode refuses short or overlapping used storage before writing" {
    for (std.enums.values(Format)) |format| {
        if (format.decodedTexelLayout() == .rgb_f32) continue;
        const encoded_bytes = format.encodedBlockByteCount();
        const decoded_bytes = 16 * format.decodedTexelLayout().byteCount();
        const original: [81]u8 = @splat(0xa5);
        var storage = original;
        const block: [16]u8 = @splat(0);
        for (0..encoded_bytes) |len|
            try std.testing.expectError(
                error.TruncatedBlock,
                decodeBlock(format, block[0..len], &storage),
            );
        for (0..decoded_bytes) |len|
            try std.testing.expectError(
                error.DestinationTooSmall,
                decodeBlock(format, &block, storage[0..len]),
            );
        try std.testing.expectError(
            error.OverlappingStorage,
            decodeBlock(format, storage[0..encoded_bytes], storage[encoded_bytes - 1 ..]),
        );
        try std.testing.expectError(
            error.OverlappingStorage,
            decodeBlock(format, storage[decoded_bytes - 1 ..], storage[0..decoded_bytes]),
        );
        try std.testing.expectEqual(original, storage);
    }
}

test "BC decode accepts unaligned prefixes whose spare capacity touches used storage" {
    const block = [8]u8{ 0xff, 0xff, 0, 0, 0, 0, 0, 0 };
    var storage: [75]u8 = @splat(0xa5);
    storage[1..9].* = block;
    try decodeBlock(.bc1_rgb, storage[1..], storage[9..]);
    try std.testing.expectEqual(block, storage[1..9].*);
    try std.testing.expect(std.mem.allEqual(u8, storage[9..73], 255));
    try std.testing.expectEqual(0xa5, storage[0]);
    try std.testing.expectEqualSlices(u8, &.{ 0xa5, 0xa5 }, storage[73..]);

    storage[65..73].* = block;
    try decodeBlock(.bc1_rgb, storage[65..], storage[1..]);
    try std.testing.expect(std.mem.allEqual(u8, storage[1..65], 255));
    try std.testing.expectEqual(block, storage[65..73].*);
    try std.testing.expectEqualSlices(u8, &.{ 0xa5, 0xa5 }, storage[73..]);
}

test "BC6H validates used byte spans and counts output capacity in samples" {
    const original: [56]f32 = @splat(45);
    var output = original;
    const block = [1]u8{0x13} ++ @as([15]u8, @splat(0));
    const bytes = std.mem.asBytes(&output);
    try std.testing.expectError(error.UnsupportedFormat, decodeBlock(.bc6h_ufloat, &block, bytes));
    try std.testing.expectError(error.UnsupportedFormat, decodeBlockF32(.bc7, &block, &output));
    for (0..block.len) |len|
        try std.testing.expectError(
            error.TruncatedBlock,
            decodeBlockF32(.bc6h_ufloat, block[0..len], &output),
        );
    for (0..48) |len|
        try std.testing.expectError(
            error.DestinationTooSmall,
            decodeBlockF32(.bc6h_sfloat, &block, output[0..len]),
        );
    const used_bytes = 48 * @sizeOf(f32);
    try std.testing.expectError(
        error.OverlappingStorage,
        decodeBlockF32(.bc6h_sfloat, bytes[used_bytes - 1 ..], &output),
    );
    try std.testing.expectEqual(original, output);

    // The unaligned block lives in the spare output capacity and is outside the used span.
    bytes[used_bytes + 1 ..][0..block.len].* = block;
    const tail = bytes[used_bytes..].*;
    try decodeBlockF32(.bc6h_sfloat, bytes[used_bytes + 1 ..], &output);
    try std.testing.expectEqual(@as([48]f32, @splat(0)), output[0..48].*);
    try std.testing.expectEqual(tail, bytes[used_bytes..].*);
}

test {
    _ = ColorBlock;
    _ = ScalarBlock;
    _ = bc6h;
    _ = bc7;
    _ = bptc;
}
