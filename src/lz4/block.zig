//! Raw LZ4 blocks encode literals and backward matches. The enclosing record supplies the encoded
//! boundary and any expected decoded size or integrity check. Complete calls borrow their buffers
//! until return. Use StreamDecoder with a caller-owned ring to retire fragments as their bytes are
//! accepted. Byte slices can be unaligned and need no padding.

/// Largest representable backward distance in the raw block wire format.
pub const maximum_distance: usize = 65535;
pub const encode = @import("block_encode.zig");
pub const decode = @import("block_decode.zig");

test {
    _ = encode;
    _ = decode;
}
