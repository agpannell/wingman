//! Settings for writing one member. Setup copies the optional metadata into the serialized header.
//! Supply new options to start another member with its own compression and limits.
const deflate = @import("../deflate.zig");

/// DEFLATE compression strategy and search effort. The default uses level 6.
compression: deflate.encode.Compression = .{},
/// Maximum backward distance, a power of two from 256 through 32768 bytes.
window_bytes: usize = 32768,
/// Source, encoded byte and work limits for one member. Encoded bytes include framing.
limits: deflate.encode.Limits = .{},
/// Unix timestamp in seconds. Zero means the time is unspecified.
modification_time: u32 = 0,
/// Format's operating-system identifier byte. The default of 255 is unspecified.
operating_system: u8 = 255,
/// Set the header's text hint. Encoding treats the payload as bytes.
text: bool = false,
/// Optional extra bytes, at most 65,535. A present empty slice writes a zero-length field.
extra: ?[]const u8 = null,
/// Optional name without embedded NUL. The encoder appends a zero terminator.
name: ?[]const u8 = null,
/// Optional comment without embedded NUL. The encoder appends a zero terminator.
comment: ?[]const u8 = null,
/// Include the low 16 bits of the CRC-32 of the preceding header bytes.
header_crc: bool = false,
