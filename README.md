# Wingman

Wingman is a collection of Zig libraries for working with binary data and media. You can
check a download, decompress a stream, read an image or follow a joint through a motion
recording. Import `wingman` and choose the [library](#libraries) for your task.

Wingman is under active development. APIs may change between revisions, and performance
work is ongoing. Pin the revision you use in your project.

## Try it

Use **Zig 0.17.0** from the [official downloads](https://ziglang.org/download/).
From the root of a Wingman checkout, run the [Adler-32 example](examples/adler32.zig).

```sh
zig version
zig build example -- Wikipedia
```

A checksum is a number calculated from bytes. The example reads `Wikipedia` all at once,
then in pieces, and checks that the results agree. It also combines two independently
calculated checksums. You should see the same value as a number and as the four bytes
that end a zlib stream.

```text
checksum: 11e60398
bytes: 9; streaming and combination agree
zlib footer: 11 e6 03 98
```

To try another library, run `zig build` followed by its example step from the tables
below. For instance, `zig build png-example` runs the [PNG example](examples/png.zig).
Run `zig build examples` to check them all. The checksum, hash, RIFF, LZ4,
DEFLATE, `zlib-example` and gzip examples also accept text after `--`.

## Use it in a project

The [standalone consumer](examples/consumer/) is a small Zig project that imports Wingman
by name. To try it with the checkout you already have, run this from the Wingman root.

```sh
(cd examples/consumer && zig build test -Doptimize=ReleaseSafe --summary all)
```

### Add the dependency

From your own project's root, replace `COMMIT` with the full Git commit ID you want to use.
Zig records the dependency as `wingman` in `build.zig.zon` along with the package hash.

```sh
zig fetch --save=wingman https://github.com/agpannell/wingman/archive/COMMIT.tar.gz
```

For a local checkout you can instead use the `.path` entry in the
[consumer manifest](examples/consumer/build.zig.zon). Its `"../.."` points from that manifest
to the Wingman root. Adjust it to match your directories.

In `build.zig`, pass your target and optimization mode to the dependency. Add its module
to the module that imports Wingman. The [consumer build](examples/consumer/build.zig)
calls that module `consumer` and runs its tests.

```zig
const dependency = b.dependency("wingman", .{ .target = target, .optimize = optimize });
consumer.addImport("wingman", dependency.module("wingman"));
```

### Run a first test

Put this test in a source file compiled by that module. The test checks a known value,
then checks that feeding the same bytes in two pieces gives the same result.

```zig
const std = @import("std");
const adler32 = @import("wingman").adler32;

test "complete and streaming checksums" {
    const checksum = adler32.hash("Wikipedia");
    var stream = adler32.Hasher.init();
    stream.update("Wiki");
    stream.update("pedia");
    try std.testing.expectEqual(@as(u32, 0x11e60398), checksum);
    try std.testing.expectEqual(checksum, stream.final());
}
```

Run `zig build test` in your project if it defines a `test` step. To try this test on
its own, replace the contents of `src/main.zig` in a copy of the consumer and run its
test step. Keep the dependency path pointing at your Wingman checkout.

## How to read the guides

The guides use `@import("wingman")` just like the test above. Look for these distinctions
when choosing a function.

- **Borrowed view.** A view refers to someone else's bytes. A PNG metadata view, for
  example, can point into the file buffer. Keep those bytes alive and unchanged while
  using the view.
- **Caller storage.** You provide the destination. If a function returns a slice of that
  buffer, use the returned length. Reusing the buffer can overwrite the result.
- **Owned result.** A call such as `encodeAlloc` returns a slice you free with the original
  allocator. An object returned by `initAlloc` owns storage you release with `deinit`.
  Copying an owning value shares its allocations. Release them once.
- **Temporary storage.** An `Into` call can still need memory to do its work. For example,
  JPEG `rgbaInto` takes a scratch allocator. [Compare the lifetimes of a file, workspace
  and result](docs/buffers.md#release-a-workspace-and-keep-the-result).
- **Validation.** Reading a header tells you about the file. Later decoding or checksum
  checks can still fail. Before using partial output, check what the operation promises
  on failure. [When can I use decoded bytes or pixels?](docs/streaming.md) shows how a
  checksum can fail after you receive the last byte and compares PNG, JPEG and Radiance rows.

[Follow a voice packet into a WAVE file](docs/buffers.md) to see which slices you can reuse,
how much of a buffer to pass on and when to release an allocation.

You can pass ordinary byte slices without adding padding or aligning the input. For streaming
code, check how many bytes the operation consumed before reusing a buffer. When writing to a
`std.Io.Writer`, flush it after the last write so buffered bytes reach their destination.

For exact signatures and field descriptions, run `zig build docs` from the Wingman root.
Serve the result with `python3 -m http.server --bind 127.0.0.1 --directory zig-out/docs 8000`
and open [the local reference](http://127.0.0.1:8000).

## Libraries

Choose a guide by what you have in hand.

- [Bytes to verify or identify](#checksums-and-hashes) or [compressed data](#compression)
- [An audio file](#audio-files-and-containers) or [raw samples](#audio-samples)
- [A picture](#images) or [camera settings and color information](#image-metadata)
- [A texture for a graphics application](#textures)
- [A font file or collection](#font-containers)
- [A recording of a person's movement](#motion-capture)

### Checksums and hashes

| Library and guide | Purpose | Example step |
| --- | --- | --- |
| [`adler32`](docs/adler32.md) | zlib checksums, streaming and checksum combination | `example` |
| [`crc`](docs/crc.md) | IEEE CRC-32, CRC-32C, GENIBUS and XZ CRC-64 with streaming and combination | `crc-example` |
| [`xxhash`](docs/xxhash.md) | Seeded and streaming XXH32/64 and XXH3-64/128, custom secrets for XXH3 | `xxhash-example` |
| [`blake3`](docs/blake3.md) | Cryptographic digests, keyed hashing, key derivation and seekable output | `blake3-example` |

Adler-32, CRC and xxHash help detect accidental changes or speed up lookups. Two different
inputs can give the same result. If a lookup needs an exact match, compare the bytes too.
These functions cannot authenticate a message. BLAKE3 provides
a cryptographic digest and separate keyed and key-derivation modes. IEEE CRC-32 differs from
CRC-32C and the x86 instruction named CRC32.

All four families accept complete buffers and streamed fragments. `final` reads a snapshot.
Later updates continue the same stream. Adler-32 and CRC can also combine
separately computed checksums without the original bytes.

### Compression

Use `lz4` for compatible raw blocks or standard frames, `deflate` for raw RFC 1951 streams,
`zlib` for RFC 1950 framing and `gzip` for RFC 1952 members.
If you have a `.gz` file, start with `gzip`.
Both gzip and zlib wrap DEFLATE data with a header and a checksum. Raw DEFLATE has neither.
LZ4 uses a different compression method and its frames can include checksums.

| Library and guide | Purpose | Example step |
| --- | --- | --- |
| [`lz4`](docs/lz4.md) | Raw/frame encoding and decoding, dictionaries, resumable codecs and bounded HC search | `lz4-example` |
| [`deflate`](docs/deflate.md) | Raw DEFLATE encoding and decoding, dictionaries and resumable streams | `deflate-example` |
| [`zlib`](docs/zlib.md) | zlib stream framing, checksum verification, dictionaries and Reader decoding | `zlib-example`, `zlib-stream-example` |
| [`gzip`](docs/gzip.md) | gzip member encoding, verified decoding, metadata and concatenation | `gzip-example` |

### Audio files and containers

Use `wav` when you have a WAVE/RF64 audio file. Use `riff` for generic chunk framing in RIFF
formats such as WAVE or WebP. A chunk is a named block of bytes. RIFF can find its boundaries
without interpreting the audio or picture inside.

| Library and guide | Purpose | Example step |
| --- | --- | --- |
| [`wav`](docs/wav.md) | Supported WAVE/RF64 audio decoding and PCM16 RIFF writing | `wav-example` |
| [`riff`](docs/riff.md) | Borrowed RIFF/RIFX traversal, nested lists and checked writing | `riff-example` |

### Audio samples

A sample is one measurement of a sound signal. Use these libraries when you already know how
the samples are stored and grouped. For a WAVE file, `wav` reads that information for you.
[Compare buffer sizes](docs/wav.md#size-a-buffer-for-raw-audio) to see why eight encoded
bytes can represent four, eight or nine samples.

| Library and guide | Purpose | Example step |
| --- | --- | --- |
| [`lpcm`](docs/lpcm.md) | Integer and float sample conversion with explicit precision and byte order | `lpcm-example` |
| [`g711`](docs/g711.md) | PCM16 encoding/decoding, normalized floats and direct A-law/mu-law conversion | `g711-example` |
| [`adpcm`](docs/adpcm.md) | Microsoft and IMA/DVI WAVE block encoding and decoding, including validated frame prefixes | `adpcm-example` |

Choose the sample type your next operation accepts. For example, `g711.decodeI16Into` gives
you signed integers for `adpcm.encodeI16Into`. Use `g711.decodeInto` for floating-point samples.
[Compare both paths on one packet](docs/g711.md#pass-samples-to-adpcm) or
[choose a sample type for LPCM](docs/lpcm.md#choose-the-samples-in-memory).

The raw codecs convert samples or complete blocks without parsing a file. Callers own playback,
resampling and speaker placement.

### Images

Use `png` to inspect and encode PNG images, recover RGBA samples, or work with APNG animation.
It reports metadata without applying color or orientation transforms.
Use `radiance` for high-dynamic-range RGBE or XYZE pictures and explicit color interpretation.
Use `jpeg` to inspect JPEG-1 files, decode native planes or RGBA, and encode sequential,
progressive or predictive pictures. The guide covers metadata, crops, fragmented input and
embedded pictures.

[Select part of an image](docs/image-region.md) explains the shared `ImageRegion`
coordinates and how to size a crop for each decoder.

| Library and guide | Purpose | Example step |
| --- | --- | --- |
| [`png`](docs/png.md) | PNG/APNG inspection, decoding, encoding and animation playback | `png-example`, `png-animation-example` |
| [`jpeg`](docs/jpeg.md) | JPEG-1 inspection, native and RGBA decoding, and Huffman or arithmetic writing | `jpeg-example` |
| [`radiance`](docs/radiance.md) | Radiance HDR inspection, floating-point rasters and rows, writing and exact repacking | `radiance-example` |

### Image metadata

Use `exif` for classic TIFF image attributes and stored thumbnail data, or `icc` for uncompressed
color-profile headers and raw tag bodies. Callers extract metadata from its container and choose
when to apply orientation or color transforms. Inspecting a profile checks only its structure.

| Library and guide | Purpose | Example step |
| --- | --- | --- |
| [`exif`](docs/exif.md) | Borrowed fields, orientation, thumbnail ranges and supported RGB/YCbCr thumbnail pixels | `exif-example` |
| [`icc`](docs/icc.md) | Bounded v2/v4 profile headers, raw tag lookup and shared body storage | `icc-example` |

### Textures

A texture file can store several sizes of the same image, called mip levels. Use `ktx2` to
inspect these levels or package them with metadata and a description of the pixel format.
Use `dds` to inspect or serialize DirectDraw Surface textures in memory,
including arrays, cube maps and volumes. Use `bc` to decode BC1–BC7 blocks
or complete images. Use `etc` to encode or decode
individual ETC1 color and unsigned EAC component blocks. Applications handle GPU upload.

[`KhronosDataFormatDescriptor`](docs/khronos-data-format-descriptor.md) describes how a
texture stores its pixels. You can read or write a descriptor on its own or use it with KTX2.
[Find the right texture bytes](docs/texture-layout.md) walks through moving a DDS array
into KTX2 and decoding a block-compressed image with uneven edges.

| Library and guide | Purpose | Example step |
| --- | --- | --- |
| [`ktx2`](docs/ktx2.md) | Borrowed texture levels, metadata, descriptors and supplied-level writing | `ktx2-example` |
| [`dds`](docs/dds.md) | DDS header ranges, borrowed mips and serialization into the final buffer | `dds-example` |
| [`bc`](docs/bc.md) | Decode BC1–BC7 rasters and encode BC1–BC5 and BC7 blocks | [Consumer tests](examples/consumer/src/main.zig) |
| [`etc`](docs/etc.md) | ETC1 color and unsigned EAC alpha8/R11 block encoding and decoding | `etc-example` |

### Font containers

A font file groups related data into tables. A collection can hold several fonts that share
some of those tables. For a standalone TrueType or OpenType font, start with `sfnt.Directory`.
For a TTC or OTC collection, select a face with `sfnt.Collection`. For a Macintosh DFONT file,
use `dfont.Container` to get the font bytes first.

[Compare the starting points for table offsets](docs/sfnt.md#where-does-the-table-start)
before selecting a table. Opening a directory checks that the table ranges fit. You can
verify checksums separately. Your application interprets the tables and renders the text.

| Library and guide | Purpose | Example step |
| --- | --- | --- |
| [`sfnt`](docs/sfnt.md) | Borrowed table directories, collection faces, raw tag lookup and checksums | `sfnt-example` |
| [`dfont`](docs/dfont.md) | Borrowed SFNT resources from Macintosh data-fork containers | `dfont-example` |

### Motion capture

A skeleton describes how joints connect. Each frame records values such as the position of a
joint or the angle of a turn. Evaluating a pose turns those values into one placement per joint
or bone. The [RigidTransform guide](docs/rigid-transform.md) shows how turning a shoulder moves
an elbow and wrist.

Use `bvh` for a clip that owns its skeleton and frames. Use `acclaim` to share one ASF skeleton
across AMC clips. Frames borrow the parsed data, so keep their owners alive. Both readers write
local or global poses into your buffer. You choose coordinate conversion, interpolation and
playback.

| Library and guide | Purpose | Example step |
| --- | --- | --- |
| [`bvh`](docs/bvh.md) | Owned skeletons and motion channels, caller-output local/global joint poses | `bvh-example` |
| [`acclaim`](docs/acclaim.md) | Paired ASF/AMC ownership, sparse frames and reusable prepared bone poses | `acclaim-example` |

## Contributing and validation

Tests and examples use Zig 0.17.0 with LLVM. Format Zig and Markdown to 100 columns.
Run the tests in checked and optimized modes, run every example and build the API reference.

```sh
zig fmt --check build.zig build.zig.zon src examples tools
zig build test -Doptimize=ReleaseSafe --seed=0 --summary all
zig build test -Doptimize=ReleaseFast --seed=0 --summary all
zig build examples
zig build docs
```

Use `-Dtarget` and `-Dcpu` for a different compile-time target. Hash and checksum kernels select
portable or SIMD implementations from that target. There is no runtime CPU dispatcher. A binary built
with additional CPU features requires those features on the machine that runs it. CI checks
baseline x86-64 Linux, including the separate consumer.

To compare public APIs, run these commands in each checkout. Save the tab-separated inventory
and the sorted list of paths and kinds under separate names for each revision.

```sh
zig run --dep wingman -Mroot=tools/api_inventory.zig -Mwingman=src/wingman.zig > api.tsv
cut -f1,2 api.tsv | LC_ALL=C sort > api-paths.tsv
```

Compare the sorted lists first. Each alias has its own path. The inventory expands PNG and JPEG image
types for `u8` and `u16`, BC images for `u8` and `f32`, and BLAKE3 workspaces for each supported
lane count. The detail column uses compiler names, which can change between builds. Check the
source for parameter names, generic constraints and ownership rules.

## License

[MIT](LICENSE). Algorithm and format references are credited beside the relevant source.
