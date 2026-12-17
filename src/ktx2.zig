//! A KTX2 file can hold several resolutions of the same texture. Each resolution is a mip level.
//! Use Container.open to inspect a complete file and level(0) to borrow its largest level. The
//! smallest stored level comes first in the file so a reader can load a preview early.
//!
//! The header describes the shape of the texture. The Khronos data format descriptor describes how
//! pixels are stored. A level can contain several array layers, cube faces or volume slices.
//! Container.open checks their declared layout without allocating or decompressing data.
//!
//! A level may contain blocks already compressed for the GPU. Zstandard or zlib can compress that
//! level again for storage. For ETC1S textures using BasisLZ, use Container.basisLz to locate image
//! slices and the shared tables needed by a decoder.
//!
//! To create a file, supply encoded levels to TextureInput in order from largest to smallest. Use
//! encodedSize to plan storage, encodeInto to fill your buffer or encodeAlloc to allocate a file.
//! The caller handles compression, color conversion and GPU upload.
//!
//! Reference: https://registry.khronos.org/KTX/specs/2.0/ktxspec.v2.html
const byte_ranges = @import("common/byte_ranges.zig");
const layout = @import("ktx2/layout.zig");

pub const Container = @import("ktx2/Container.zig");
pub const TextureInput = @import("ktx2/TextureInput.zig");
pub const Metadata = @import("ktx2/Metadata.zig");
pub const BasisLz = @import("ktx2/BasisLz.zig");
pub const Header = @import("ktx2/Header.zig");

/// Container framing, descriptor/metadata syntax, unsupported identifiers or caller limits.
pub const Error = error{ InvalidKtx2, UnsupportedFormat, LimitExceeded, SizeOverflow };

/// How the container stores each level in addition to its texture format.
pub const Supercompression = enum(u32) {
    /// Use the level bytes directly. The texture format can still use compressed blocks.
    none = 0,
    /// ETC1S image slices refer to tables shared across levels.
    basis_lz = 1,
    /// Each level is compressed separately with Zstandard.
    zstandard = 2,
    /// Each level is a separate zlib stream.
    zlib = 3,
};

/// Independent bounds for complete-container admission and writing. Metadata.open applies the
/// metadata-byte and entry bounds; other limits govern the enclosing file. No decompression occurs.
pub const Limits = struct {
    /// Maximum complete file size, including framing, padding and encoded payloads.
    maximum_encoded_bytes: usize = 256 * 1024 * 1024,
    /// Maximum width, height or depth in texels before mip reduction.
    maximum_extent: u32 = 16384,
    /// Maximum declared array layers; a zero declaration denotes a non-array texture.
    maximum_layers: u32 = 65536,
    /// Maximum stored levels, including the one stored for Header.levels = 0.
    maximum_levels: u32 = 32,
    /// Maximum total image records across all mips in a BasisLZ directory.
    maximum_image_slices: u64 = 1024 * 1024,
    /// Maximum complete Khronos descriptor size, including opaque following blocks.
    maximum_descriptor_bytes: usize = 1024 * 1024,
    /// Maximum serialized metadata bytes, including lengths, key terminators and padding.
    maximum_metadata_bytes: usize = 1024 * 1024,
    /// Maximum key/value entries; keys must also be sorted and unique.
    maximum_metadata_entries: usize = 65536,
    /// Maximum sum of declared expanded level sizes. BasisLZ declares zero expanded bytes.
    maximum_uncompressed_bytes: u64 = 1024 * 1024 * 1024,
};

/// Admission policy shared by borrowed inspection and serialization.
pub const Options = struct {
    /// Independent ceilings checked before accepting records, ranges or expanded declarations.
    limits: Limits = .{},
};

/// One resolution of the texture. After any level compression is removed, ordinary image data runs
/// in layer, face, depth, row and texel or block order. Uncompressed values use little-endian
/// bytes. Use BasisLz.image for ETC1S slices.
pub const Level = struct {
    /// Borrowed bytes for the entire level, excluding alignment padding.
    data: []const u8,
    /// Declared size in bytes after removing level compression. Equals data.len for none and zero
    /// for BasisLZ. This can still be the size of compressed GPU blocks.
    uncompressed_size: u64,
};

test {
    _ = Container;
    _ = TextureInput;
    _ = Metadata;
    _ = BasisLz;
    _ = Header;
    _ = layout;
    _ = byte_ranges;
}
