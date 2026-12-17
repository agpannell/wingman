//! How one channel value is stored. Choose an [Encoding](#wingman.lpcm.Format.Encoding) and set the
//! byte order and precision if the defaults do not match your source.
//!
//! Use [validBitCount](#wingman.lpcm.Format.validBitCount) to check the precision and
//! [sampleCount](#wingman.lpcm.Format.sampleCount) to size a decode buffer. These queries work from
//! the format and byte count alone.

const std = @import("std");
const Format = @This();
const testing = std.testing;

/// Storage type and width of one sample. The int32 operations accept only integer encodings.
encoding: Encoding,
/// Number of meaningful bits. Null uses the full width, which float encodings require. Integers
/// allow one bit through the full width. For 20 bits in a 24-bit sample, decoding ignores the
/// bottom four bits and encoding clears them.
valid_bits: ?u7 = null,
/// Byte order within each sample. Little-endian puts the least significant byte first. This setting
/// has no effect on one-byte samples.
endian: std.lang.Endian = .little,

/// The number in each name gives the storage width in bits. Signed integers use two's complement.
/// Unsigned integers put silence at the midpoint. Floating-point samples use IEEE binary32 or
/// binary64 and must be finite.
pub const Encoding = enum {
    unsigned8,
    signed16,
    signed24,
    signed32,
    float32,
    float64,
    signed8,
    unsigned16,
    unsigned24,
    unsigned32,

    /// Byte width of one encoded sample, independent of its meaningful precision.
    pub fn byteCount(self: Encoding) usize {
        return switch (self) {
            .unsigned8, .signed8 => 1,
            .unsigned16, .signed16 => 2,
            .unsigned24, .signed24 => 3,
            .unsigned32, .signed32, .float32 => 4,
            .float64 => 8,
        };
    }
};

/// The selected container cannot use the requested count of valid encoded bits.
pub const Error = error{InvalidFormat};

/// Counting also rejects byte extents that end inside an encoded sample.
pub const CountError = Error || error{InvalidData};

/// Returns the valid encoded bit count, using the full container width when valid_bits is null.
/// Zero, excessive counts and reduced floating-point widths return InvalidFormat.
pub fn validBitCount(self: Format) Error!u16 {
    const width: u16 = @intCast(self.encoding.byteCount() * 8);
    const bits: u16 = self.valid_bits orelse @intCast(width);
    if (bits == 0 or bits > width) return error.InvalidFormat;
    switch (self.encoding) {
        .float32, .float64 => if (bits != width) return error.InvalidFormat,
        else => {},
    }
    return bits;
}

test validBitCount {
    const full: Format = .{ .encoding = .signed24 };
    const padded: Format = .{ .encoding = .signed24, .valid_bits = 20 };
    const excessive: Format = .{ .encoding = .signed24, .valid_bits = 25 };
    try testing.expectEqual(24, try full.validBitCount());
    try testing.expectEqual(20, try padded.validBitCount());
    const binary64: Format = .{ .encoding = .float64 };
    try testing.expectEqual(64, try binary64.validBitCount());
    try testing.expectError(error.InvalidFormat, excessive.validBitCount());
}

/// Returns the number of samples across all channels. For example, eight bytes of signed 16-bit
/// audio hold four samples, enough for two stereo frames. Check the channel count separately if you
/// need whole frames.
///
/// An invalid format takes precedence over a partial final sample. This step does not inspect
/// sample values.
pub fn sampleCount(self: Format, byte_count: usize) CountError!usize {
    _ = try self.validBitCount();
    const width = self.encoding.byteCount();
    if (byte_count % width != 0) return error.InvalidData;
    return byte_count / width;
}

test sampleCount {
    const pcm24: Format = .{ .encoding = .signed24 };
    const pcm8: Format = .{ .encoding = .unsigned8 };
    const zero_precision: Format = .{ .encoding = .unsigned8, .valid_bits = 0 };
    const reduced_binary32: Format = .{ .encoding = .float32, .valid_bits = 24 };
    const binary64: Format = .{ .encoding = .float64, .valid_bits = 64 };
    const reduced_binary64: Format = .{ .encoding = .float64, .valid_bits = 32 };
    try testing.expectEqual(2, try pcm24.sampleCount(6));
    try testing.expectEqual(0, try pcm8.sampleCount(0));
    try testing.expectError(error.InvalidData, pcm24.sampleCount(5));
    try testing.expectError(error.InvalidFormat, zero_precision.sampleCount(0));
    try testing.expectError(error.InvalidFormat, reduced_binary32.sampleCount(0));
    try testing.expectError(error.InvalidFormat, reduced_binary32.sampleCount(1));
    try testing.expectEqual(1, try binary64.sampleCount(8));
    try testing.expectError(error.InvalidFormat, reduced_binary64.sampleCount(0));

    // Counting only inspects geometry; even the largest complete container needs no allocation.
    const pcm32: Format = .{ .encoding = .signed32 };
    const largest_complete = std.math.maxInt(usize) - 3;
    try testing.expectEqual(largest_complete / 4, try pcm32.sampleCount(largest_complete));
}
