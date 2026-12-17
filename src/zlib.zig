//! A zlib stream contains a header, compressed DEFLATE blocks and an Adler-32 checksum of the
//! original bytes. Use `encode.into` and `decode.into` for whole buffers. `encode.bound` gives a
//! destination capacity for complete encoding. Each call borrows a workspace and the storage you
//! supply.
//!
//! Use `encode.StreamEncoder` and `decode.StreamDecoder` when buffers arrive in pieces. Advance by
//! the counts each call reports. A fragmented decoder needs a separate 32 KiB history buffer and
//! can ask for a preset dictionary. The header identifies the full dictionary by checksum, while
//! the codec keeps only the suffix it can refer to. Streamed output is ready to use when the
//! decoder reports .complete after verifying its trailer.
//!
//! `Reader` presents decoded bytes through std.Io.Reader. Read through EndOfStream to complete the
//! checksum check. `decode.StreamDecoder.readInto` uses an existing reader while keeping explicit
//! status and dictionary handling. `decode.consumeStoredReader` tries streams made of stored blocks
//! and can advance its input before returning null.
//!
//! `encode.short_stored` and `encode.four_byte_runs` provide specialized paths for small inputs or
//! repeated four-byte patterns. Their operations document capacity and storage requirements.
//! [RFC 1950](https://www.rfc-editor.org/rfc/rfc1950.html).

pub const encode = @import("zlib/encode.zig");
pub const decode = @import("zlib/decode.zig");
pub const Reader = @import("zlib/Reader.zig");

test {
    _ = decode;
    _ = Reader;
    _ = encode;
}
