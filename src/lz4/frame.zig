//! Write or restore standard LZ4 frames. A frame describes its block sizes, available history, and
//! optional integrity fields. Complete decoding stops after one frame by default. Choose
//! concatenation to verify a sequence or use stream iteration for separate frame boundaries.
//!
//! Frame encoding uses one workspace with block buffers and copied history. Complete decoding uses
//! output as history. Streaming decoding needs 128 KiB of caller scratch for history and dictionary
//! bytes, regardless of block size. Use decoded bytes after their frame verifies.

const std = @import("std");

pub const encode = @import("frame_encode.zig");
pub const decode = @import("frame_decode.zig");

/// Maximum uncompressed frame-block sizes. Streaming recovery requires only its history workspace,
/// regardless of the advertised block size.
pub const BlockSize = enum(u3) {
    /// 64 KiB blocks.
    k64 = 4,
    /// 256 KiB blocks.
    k256 = 5,
    /// 1 MiB blocks.
    m1 = 6,
    /// 4 MiB blocks.
    m4 = 7,

    /// Returns the maximum encoded or decoded data bytes per ordinary block.
    pub fn bytes(self: BlockSize) usize {
        const descriptor_id: std.math.Log2Int(usize) = @backingInt(self);
        const size_exponent = descriptor_id * 2 + 8;
        return @as(usize, 1) << size_exponent;
    }
};

/// External dictionary bytes and their optional application identifier. Use matching bytes on both
/// sides. Only the final 65,535 bytes can be referenced.
pub const Dictionary = struct {
    /// Initial history. Complete decoding borrows it for the call. Encoder setup and streaming
    /// decoder setup or attachment copy its reachable suffix.
    bytes: []const u8,
    /// Application-selected identity serialized in the descriptor; null omits it.
    id: ?u32 = null,
};

/// Verified frame header settings, available while streaming an ordinary frame. A present zero
/// content size or dictionary ID remains distinct from an absent field.
pub const Descriptor = struct {
    /// Maximum stored or decoded bytes in an ordinary frame block.
    block_size: BlockSize,
    /// True when every block starts from the initial dictionary rather than earlier blocks.
    independent: bool,
    /// A checksum of encoded or stored bytes follows each block.
    block_checksum: bool,
    /// A checksum of all decoded content follows the final block.
    content_checksum: bool,
    /// Declared decoded byte count; null means the frame omits it.
    content_size: ?u64,
    /// Application-selected dictionary ID; null means the frame omits it.
    dictionary_id: ?u32,
};

test {
    _ = encode;
    _ = decode;
}
