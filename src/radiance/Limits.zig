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
/// Maximum pixels in the image being encoded or the rectangle being decoded. A crop counts only
/// visible pixels here, even though its decoder still reads the whole file.
maximum_pixels: usize = 32 * 1024 * 1024,
/// Maximum bytes through the last visible output pixel, including gaps between rows. Row readers
/// count the entire tightly packed selection even when they reuse the same output buffer.
maximum_decoded_bytes: usize = 384 * 1024 * 1024,
/// Maximum temporary bytes in use at once. Image decoding needs one full stored scanline. Row
/// readers also need space for converted pixels. During header parsing a stream counts the supplied
/// header buffer. Writing counts a scanline and its packet and component storage.
maximum_scratch_bytes: usize = 192 * 1024 * 1024,
/// Maximum work per operation. Count header bytes, then packet bytes and pixels reconstructed or
/// converted on each decode pass. Encoding counts bytes and scanline visits. Repacking also counts
/// the work of reading the source.
maximum_work_units: usize = 1024 * 1024 * 1024,
