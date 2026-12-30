//! Wingman provides Zig libraries for working with binary data and media. Import `wingman` and
//! choose a library for the bytes you have. For example,
//! `@import("wingman").adler32.hash("Wikipedia")` returns the checksum `0x11e60398`. See
//! [hash](#wingman.adler32.hash) for an example of writing a checksum in zlib byte order.
//!
//! ## Check data or find a match
//!
//! Use [adler32](#wingman.adler32) or [crc](#wingman.crc) when a format calls for that checksum.
//! Both can combine checksums calculated on separate pieces. Use [xxhash](#wingman.xxhash) for fast
//! lookups and [blake3](#wingman.blake3) for cryptographic digests, keyed authentication or key
//! derivation. All four accept a complete buffer or a sequence of fragments.
//!
//! ## Compress or restore bytes
//!
//! Choose [gzip](#wingman.gzip) for a .gz file or [zlib](#wingman.zlib) for a zlib stream. Both
//! wrap [deflate](#wingman.deflate), which handles the raw compressed data. Use [lz4](#wingman.lz4)
//! for LZ4 blocks or frames. When decoding in pieces, keep unconsumed input for the next call and
//! wait for the required checksum checks before accepting output.
//!
//! ## Read or write sound
//!
//! Start with [wav](#wingman.wav) for a WAVE or RF64 file. Use [riff](#wingman.riff) to inspect
//! named chunks in a RIFF or RIFX container. If you already know how the samples are stored, use
//! [lpcm](#wingman.lpcm) for integer or floating-point samples, [g711](#wingman.g711) for A-law or
//! mu-law voice bytes, or [adpcm](#wingman.adpcm) for Microsoft and IMA/DVI WAVE blocks.
//!
//! ## Work with pictures
//!
//! Use [png](#wingman.png) for still PNG pictures and APNG animations, [jpeg](#wingman.jpeg) for
//! JPEG images, or [radiance](#wingman.radiance) for high dynamic range pictures. All three read
//! and write images. To decode a rectangle, select an [ImageRegion](#wingman.ImageRegion).
//!
//! Inspect camera settings and thumbnails with [exif](#wingman.exif) and color profiles with
//! [icc](#wingman.icc). Your application decides how to apply orientation and color information.
//!
//! ## Locate texture data
//!
//! Use [ktx2](#wingman.ktx2) or [dds](#wingman.dds) to read and write texture containers. A KTX2
//! level includes all images at one resolution. A DDS slice selects a single plane.
//! [KhronosDataFormatDescriptor](#wingman.KhronosDataFormatDescriptor) describes how texels are
//! stored. Use [bc](#wingman.bc) to encode or decode BC1–BC7 blocks or complete images. Use
//! [etc](#wingman.etc) to encode or decode one 4×4 tile of ETC1 color or unsigned EAC data at a
//! time.
//!
//! ## Find a font table
//!
//! Use [sfnt](#wingman.sfnt) to find tables in TrueType and OpenType fonts. For a collection,
//! select a face from the whole file. For a Macintosh resource file, select the font bytes with
//! [dfont](#wingman.dfont) first. Your application interprets the tables and renders text.
//!
//! ## Follow movement
//!
//! A skeleton describes how joints connect. Each frame records their movement. Use
//! [bvh](#wingman.bvh) for a file containing both or [acclaim](#wingman.acclaim) for a skeleton
//! shared by several recordings. Evaluating a frame gives one
//! [RigidTransform](#wingman.RigidTransform) per joint or bone, relative to its parent or in file
//! coordinates.
//!
//! ## Keep the right storage alive
//!
//! A borrowed view depends on its backing bytes. For example, a font table can point into the input
//! file, while audio decoded into your buffer refers to the output samples. Keep those bytes alive
//! and unchanged while using the view. Follow the owning type's cleanup instructions for allocated
//! results. Copying an owner shares its allocations.
//!
//! Flush a buffered `std.Io.Writer` after the final write. Parallel BLAKE3 and WAVE operations use
//! your `std.Io` and worker storage and finish all submitted jobs before returning.

pub const adler32 = @import("adler32.zig");
pub const crc = @import("crc.zig");
pub const xxhash = @import("xxhash.zig");
pub const blake3 = @import("blake3.zig");

pub const lz4 = @import("lz4.zig");
pub const deflate = @import("deflate.zig");
pub const zlib = @import("zlib.zig");
pub const gzip = @import("gzip.zig");

pub const wav = @import("wav.zig");
pub const riff = @import("riff.zig");

pub const lpcm = @import("lpcm.zig");
pub const g711 = @import("g711.zig");
pub const adpcm = @import("adpcm.zig");

pub const png = @import("png.zig");
pub const jpeg = @import("jpeg.zig");
pub const radiance = @import("radiance.zig");
pub const ImageRegion = @import("common/ImageRegion.zig");

pub const exif = @import("exif.zig");
pub const icc = @import("icc.zig");

pub const KhronosDataFormatDescriptor = @import("common/KhronosDataFormatDescriptor.zig");
pub const ktx2 = @import("ktx2.zig");
pub const dds = @import("dds.zig");
pub const bc = @import("bc.zig");
pub const etc = @import("etc.zig");

pub const dfont = @import("dfont.zig");
pub const sfnt = @import("sfnt.zig");

pub const bvh = @import("bvh.zig");
pub const acclaim = @import("acclaim.zig");
pub const RigidTransform = @import("common/RigidTransform.zig");

test {
    _ = adler32;
    _ = crc;
    _ = xxhash;
    _ = blake3;

    _ = lz4;
    _ = deflate;
    _ = zlib;
    _ = gzip;

    _ = wav;
    _ = riff;

    _ = lpcm;
    _ = g711;
    _ = adpcm;

    _ = png;
    _ = jpeg;
    _ = radiance;
    _ = ImageRegion;
    _ = exif;
    _ = icc;

    _ = KhronosDataFormatDescriptor;
    _ = ktx2;
    _ = dds;
    _ = bc;
    _ = etc;

    _ = dfont;
    _ = sfnt;

    _ = bvh;
    _ = acclaim;
    _ = @import("common/byte_ranges.zig");
    _ = RigidTransform;
}
