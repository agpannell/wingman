//! Compress or restore a gzip file. Each member contains a header, a DEFLATE payload, and a trailer
//! with its checksum and original size modulo 2^32. A file can contain several independent members.
//!
//! Use [encode.into](#wingman.gzip.encode.into) to write one complete member and
//! [decode.into](#wingman.gzip.decode.into) to verify and restore one or more members. Complete
//! calls borrow caller buffers and scratch until return. The encoder takes timestamps and optional
//! metadata from its options.
//!
//! [Header.parse](#wingman.gzip.Header.parse) reads metadata whose views borrow the encoded input.
//! Header inspection ends at the start of the payload.
//! [Member.Iterator](#wingman.gzip.Member.Iterator) restores and verifies members one at a time.
//!
//! For fragments, use [encode.StreamEncoder](#wingman.gzip.encode.StreamEncoder) or
//! [decode.StreamDecoder](#wingman.gzip.decode.StreamDecoder). Advance by the returned counts. The
//! workers borrow exclusive scratch. Decoding also uses 32 KiB of caller history and can copy
//! metadata to caller capture buffers. Publish each member's restored bytes after its trailer
//! verifies.
//!
//! Keep the used storage separate and release workspaces through their construction allocator.
//! Codec calls allocate nothing. A failed step can change scratch or output and requires reset.
//! [RFC 1952 format reference](https://www.rfc-editor.org/rfc/rfc1952.html).

pub const encode = @import("gzip/encode.zig");
pub const decode = @import("gzip/decode.zig");
pub const Header = @import("gzip/Header.zig");
pub const Member = @import("gzip/Member.zig");

test {
    _ = decode;
    _ = encode;
}
