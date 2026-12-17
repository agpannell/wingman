//! RFC 1950 header admission shared by complete and fragmented decoding.

const std = @import("std");

/// Checks a two-byte zlib header for use in a format that forbids preset dictionaries. Admits
/// DEFLATE method 8, a history window of 256 through 32768 bytes and a valid header check value.
/// Use a decode to verify the payload and trailer.
pub fn validateDictionaryFreeHeader(header: *const [2]u8) error{InvalidStream}!void {
    if (header[1] & 32 != 0) return error.InvalidStream;
    return admitHeader(header);
}

/// Checks the common header fields before the caller applies its dictionary policy.
pub fn admitHeader(header: *const [2]u8) error{InvalidStream}!void {
    if (header[0] & 15 != 8 or header[0] >> 4 > 7) return error.InvalidStream;
    // FCHECK makes the two header bytes, taken as one big-endian integer, divisible by 31.
    const encoded = std.mem.readInt(u16, header, .big);
    if (encoded % 31 != 0) return error.InvalidStream;
}

test "dictionary-free zlib header admission rejects unsupported framing" {
    const valid_headers = [_][2]u8{ .{ 0x08, 0x1d }, .{ 0x18, 0x19 }, .{ 0x78, 0x01 } };
    for (valid_headers) |header| try validateDictionaryFreeHeader(&header);
    for ([_][2]u8{
        .{ 0x00, 0x00 }, // Unsupported compression method.
        .{ 0x88, 0x00 }, // Declared window exceeds 32 KiB.
        .{ 0x78, 0x20 }, // Valid FCHECK with a preset dictionary.
        .{ 0x78, 0x00 }, // Invalid FCHECK.
    }) |header| try std.testing.expectError(
        error.InvalidStream,
        validateDictionaryFreeHeader(&header),
    );
}
