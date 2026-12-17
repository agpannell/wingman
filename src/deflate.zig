//! Raw DEFLATE compresses blocks of bytes using Huffman codes and matches to earlier bytes. The
//! enclosing format supplies any checksum, original size and dictionary identity. Use zlib or gzip
//! when the data carries that wrapper.
//!
//! Use `encode.into` and `decode.into` for whole buffers. `encode.bound` gives the output capacity
//! for one complete encode. Each call borrows caller-owned scratch and buffers. Decoding returns
//! the bytes accepted and restored, leaving following input available.
//!
//! Use `encode.StreamEncoder` and `decode.StreamDecoder` when input or output arrives in pieces.
//! Reset to start a stream, then advance by the counts returned by each step. The workers keep
//! exclusive scratch between calls. The decoder also needs 32 KiB of caller history.
//!
//! `encode.Compression` selects search effort and strategy. For patterns repeated at distance four,
//! `encode.four_byte_runs` has a compact streaming encoder and a short, workspace-free encoder.
//! Encoding and decoding accept explicit byte and work allowances.
//!
//! Codec operations allocate nothing. Keep caller reservations separate and release owned
//! workspaces through their construction allocator after use. A failed step requires reset. Apply
//! any enclosing format's integrity checks before publishing decoded bytes.
//!
//! [RFC 1951 format reference](https://www.rfc-editor.org/rfc/rfc1951.html).

pub const encode = @import("deflate/encode.zig");
pub const decode = @import("deflate/decode.zig");

test {
    _ = encode;
    _ = decode;
}
