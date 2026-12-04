//! Independent libraries for checksums, hashing, compression, containers, audio, images, font
//! containers, texture containers and motion capture.
//!
//! adler32 and crc provide format-specific checksums; xxhash provides classic and XXH3 seeded
//! hashes. Each supports complete input and caller-owned streaming state, and the checksum
//! libraries combine separately processed sequences. blake3 provides cryptographic hashing, keyed
//! authentication and context-separated key derivation with seekable output.
//!
//! lz4 provides raw blocks and standard frames, with dictionaries, bounded HC encoding and
//! resumable codecs using caller-owned storage. deflate encodes and decodes raw RFC 1951 streams;
//! zlib adds RFC 1950 framing, checksum verification and dictionary negotiation; gzip provides RFC
//! 1952 members with CRC-32, optional metadata and concatenation.
//!
//! wav connects WAVE/RF64 containers to sample decoding and PCM16 RIFF writing. riff provides
//! generic chunk framing. lpcm, g711 and adpcm convert raw sample representations or complete codec
//! blocks when the layout is already known; playback and resampling stay with callers.
//!
//! png reads and writes PNG images and APNG animations with explicit storage and sample policy.
//! jpeg inspects JPEG-1 metadata, decodes native planes or RGBA, and writes DCT or predictive
//! pictures. radiance reads and writes Radiance HDR pictures with explicit color and storage.
//!
//! exif borrows classic TIFF attributes and thumbnail storage, including supported RGB/YCbCr
//! thumbnail samples. icc inspects bounded uncompressed color-profile headers and opaque tag
//! bodies. Orientation transforms, complete profile validation and color transforms stay with
//! callers.
//!
//! dfont selects borrowed SFNT resources from Macintosh data-fork resource containers. sfnt borrows
//! SFNT table directories and TTC/OTC collection members. Table payloads remain opaque, with
//! explicit checksums; glyph interpretation, shaping and rendering stay with callers.
//!
//! dds inspects DDS texture containers and borrows stored mips. ktx2 inspects and writes KTX2
//! containers with caller-supplied texture data. KhronosDataFormatDescriptor inspects and writes
//! independent texel-format descriptors. etc encodes and decodes ETC1 color and unsigned EAC
//! component blocks.
//!
//! bvh owns a skeleton and its recorded frames; acclaim shares a reusable ASF skeleton among AMC
//! clips and prepared pose evaluators. A skeleton supplies geometry/channel meanings, a frame holds
//! raw values, and a pose interprets them as local/global RigidTransform values in caller storage.
//! The formats retain their distinct rotation and unit contracts. Playback, interpolation,
//! retargeting and producer coordinate conversion stay with callers.
//!
//! Container views and WAVE format coefficients can borrow encoded input. Decoded WAVE views borrow
//! output samples; allocated Audio owners are released with the original allocator. Parallel WAVE
//! conversion and BLAKE3 updates use std.Io and bounded caller workers, joining every job before
//! return. Writer APIs use the caller's std.Io.Writer and leave flushing to the caller.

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
    _ = etc;

    _ = dfont;
    _ = sfnt;

    _ = bvh;
    _ = acclaim;
    _ = @import("common/byte_ranges.zig");
    _ = RigidTransform;
}
