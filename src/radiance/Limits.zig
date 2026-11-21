//! Independent resource ceilings for reading and writing Radiance pictures. A zero limit permits no
//! use of that resource.

/// Maximum declared width or height, in pixels.
maximum_dimension: u32 = 65_536,
/// Maximum encoded picture bytes, including the header.
maximum_encoded_bytes: usize = 160 * 1024 * 1024,
/// Maximum bytes through the resolution line's terminating LF.
maximum_header_bytes: usize = 1024 * 1024,
/// Maximum nonempty header lines between the optional identifier and the blank separator.
maximum_header_records: usize = 4096,
/// Maximum logical pixels in an encoded image or selected decoded output.
maximum_pixels: usize = 32 * 1024 * 1024,
/// Maximum addressed decoded bytes, including padding between rows of caller output. Row delivery
/// charges the tightly packed selection even when it reuses backing.
maximum_decoded_bytes: usize = 384 * 1024 * 1024,
/// Maximum live bytes of adopted temporary backing. Row decoding charges one raw scanline plus its
/// converted backing. A stream charges its offered header scratch in the earlier header phase.
/// Writing charges one scanline and its temporary packet and component storage.
maximum_scratch_bytes: usize = 192 * 1024 * 1024,
/// Maximum work per operation. Opening charges header bytes. Decoding also charges packet bytes,
/// reconstructed samples and converted samples. Encoding charges bytes and scanline visits, with
/// additional source traversal for repacking. Repeated passes count toward the total.
maximum_work_units: usize = 1024 * 1024 * 1024,
