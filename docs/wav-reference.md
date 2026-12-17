# WAVE reference

Start with the [WAVE guide](wav.md) to decode a file or write PCM16. Use this
reference to inspect a file without decoding it, work with RF64 sizes or share
conversion work across threads. The examples use the same
[named dependency](../README.md#use-it-in-a-project).

## Walk the chunks

A [RIFF chunk](riff.md#sizes-identifiers-and-padding) is a named range of bytes.
The four-byte name `"fmt "` includes a trailing space. Its payload describes the
audio. Each `"data"` chunk holds encoded samples or blocks.

`Container.parse(source)` checks that the slice contains exactly one RIFF/WAVE
or RF64 file. It checks the outer size and reads the required first `ds64` chunk
in RF64. It leaves later boundaries to the iterator. Keep the file bytes unchanged
while using the container, chunks or any borrowed format data.

The example scans once to find the format and again to count frames. This also
works when audio precedes the format. For a complete file's playable frame count,
use [`decodeRequirements`](wav.md#reuse-your-own-buffers) to account for padding.

```zig
const std = @import("std");
const wav = @import("wingman").wav;

test "find the format before counting data frames" {
    var storage: [48]u8 = undefined;
    const file = try wav.encodePcm16Into(.{
        .sample_rate = 8000,
        .channels = .mono,
        .samples = &.{ -1, 0.5 },
    }, &storage);
    const container = try wav.Container.parse(file);
    var chunks = try container.iterator(&.{});
    var found: ?wav.Format = null;
    while (try chunks.next()) |chunk| {
        if (std.mem.eql(u8, chunk.id, "fmt ")) {
            if (found != null) return error.UnsupportedWave;
            found = try wav.Format.parse(chunk.data);
        }
    }
    const format = found orelse return error.InvalidWave;
    try std.testing.expectEqual(wav.Channels.mono, format.channels());
    try std.testing.expectEqual(2, format.blockLayout().block_bytes);

    chunks.restart();
    var frames: usize = 0;
    while (try chunks.next()) |chunk| {
        if (std.mem.eql(u8, chunk.id, "data")) {
            frames = try std.math.add(usize, frames, try format.frameCount(chunk.data.len));
        }
    }
    try std.testing.expectEqual(2, frames);
}
```

The `Container` holds the full borrowed `source`, the byte offset `chunks_start`
and optional `rf64` metadata. `container.iterator(directory_index)` starts a
`Container.Iterator` at `chunks_start`. Pass `&.{}` for ordinary RIFF. Each active
RF64 pass needs its own temporary entries.

- `next()` returns a `riff.Chunk` with `id`, `data` and optional `padding`, or
  `null` at the end. The chunk still refers to the file after you advance.
- `restart()` resets a successfully completed pass. Keep the same source and
  scratch alive. After a failed `next()`, construct a fresh iterator.
- `tableEntryUsed(ordinal)` reports whether this pass has consumed a particular
  RF64 size record. It returns `null` for an out-of-range zero-based index and
  leaves the iterator in place.

## Read the format

Pass the complete format payload to `Format.parse`. Omit the chunk header and pad
byte. Keep the parsed fields intact. `sample_rate` counts frames per second.
`channel_mask` carries the optional [speaker assignments](wav.md#decode-a-complete-file).
The `encoding` field is a `Format.Encoding` union. Switch on its tag to access the
corresponding description.

| Tag | Payload | What to read |
| --- | --- | --- |
| `.lpcm` | `Format.Encoding.Lpcm` | `channels` and an [`lpcm.Format`](lpcm.md#describe-the-bytes) named `sample_format`. |
| `.g711` | `Format.Encoding.G711` | `channels` and the [G.711](g711.md) `law`. |
| `.adpcm` | [`adpcm.Format`](adpcm.md#describe-the-blocks) | Channel count, block size, frames per block and any Microsoft coefficients. |

Microsoft coefficients borrow the format payload. Copying a `Format` copies the
slice, so keep its backing bytes alive. The other descriptions need no backing
storage. No format requires cleanup.

`format.channels()` returns `Format.Channels`, also available as `wav.Channels`.
`format.blockLayout()` returns a `Format.BlockLayout`. Its `block_bytes` and
`frames_per_block` describe one independently decodable unit. For LPCM and G.711
that unit is one whole frame. For ADPCM it includes the block headers and seeds.

`format.frameCount(byte_count)` counts frames in one data chunk. Zero bytes give
zero frames. It checks that the chunk contains whole units without inspecting
samples or applying a file's `fact` count.

### Complete-file rules

The decoders require one format and at least one top-level data chunk. Each data
chunk must contain whole units on its own. The decoder concatenates them in file
order. It skips unknown chunks and accepts nonzero pad bytes. Trailing bytes after
the container are an error.

An optional `fact` chunk must contain at least four bytes and occur at most once.
For ADPCM its count selects the first frames across all data chunks. It cannot
exceed the total available. Missing `fact` means all frames, including padding.
Even a zero count leaves every ADPCM block subject to validation. Other encodings
use their full frame count.

Ordinary formats allow mono and stereo. Supported
[extensible formats](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/ksmedia/ns-ksmedia-waveformatextensible)
allow any nonzero channel count that fits the block layout. Wingman accepts
extensible integer PCM with 1 through the stored width of meaningful bits, full
32-bit IEEE float, and eight-bit A-law or mu-law. ADPCM uses its own block layout.
The reader checks block alignment, treats the byte rate as advisory and accepts
16-byte ordinary float and G.711 format records.

Use the [encoding table](wav.md#interpret-the-samples) for sample limits. RIFX,
Wave64, BW64 and binary64 audio are outside this reader's scope. It does not
assemble audio from `LIST/wavl` or `slnt`, seek or retain incomplete file fragments.

## Count playable frames across chunks

Suppose a recorder saves audio in blocks of nine frames. You stop recording three
frames into the second block. The recorder finishes writing that block and stores
the actual duration in a `fact` chunk. How much space should you reserve for playback?

| What you count | First `data` chunk | Second `data` chunk | Total |
| --- | ---: | ---: | ---: |
| Encoded bytes, excluding chunk headers | 8 | 8 | 16 |
| Frames the blocks can hold | 9 | 9 | 18 |
| Frames to play | 9 | 3 | 12 |

The `fact` count applies once to the entire recording. The first nine frames leave
three to take from the second block. The other six are padding. This recording is
mono, so the destination needs 12 `f32` elements, occupying 48 bytes.

This test uses the [RIFF writer](riff.md#write-with-caller-storage) to build a small
file in memory. The `"fmt "` chunk describes [IMA ADPCM](adpcm.md#decode-one-ima-block).
Each block starts with an initial sample and a step index that sets the size of the
corrections. The first block starts at zero. The second starts at 16384, which the
decoder converts to 0.5. With index zero and zero corrections both values stay steady.

```zig
const std = @import("std");
const wingman = @import("wingman");
const riff = wingman.riff;
const wav = wingman.wav;

fn recording(storage: []u8, second_step_index: u8) ![]const u8 {
    // IMA ADPCM, mono, 8000 frames per second, 7111 bytes per second.
    // Eight bytes per block, four bits per correction, nine frames per block.
    const format = [_]u8{
        0x11, 0, 1, 0, 0x40, 0x1f, 0, 0, 0xc7, 0x1b, 0, 0,
        8,    0, 4, 0, 2,    0,    9, 0,
    };
    const count = [_]u8{ 12, 0, 0, 0 };
    const first = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0 };
    const second = [_]u8{ 0, 64, second_step_index, 0, 0, 0, 0, 0 };

    var writer: std.Io.Writer = .fixed(storage);
    const metadata_size = try riff.chunkSize(format.len) + try riff.chunkSize(count.len);
    const size = metadata_size + 2 * try riff.chunkSize(first.len);
    try riff.writeHeader("WAVE".*, size, &writer, .{});
    try riff.writeChunk("fmt ".*, &format, &writer, .{});
    try riff.writeChunk("fact".*, &count, &writer, .{});
    try riff.writeChunk("data".*, &first, &writer, .{});
    try riff.writeChunk("data".*, &second, &writer, .{});
    return writer.buffered();
}

test "one frame count covers both data chunks" {
    var storage: [84]u8 = undefined;
    const file = try recording(&storage, 0);
    const needed = try wav.decodeRequirements(file, &.{});
    try std.testing.expectEqual(9, try needed.format.frameCount(8));
    try std.testing.expectEqual(12, needed.frames);
    try std.testing.expectEqual(12, needed.samples);
    try std.testing.expectEqual(48, needed.sample_bytes);

    var samples: [12]f32 = @splat(-1);
    try std.testing.expectError(
        error.DestinationTooSmall,
        wav.decodeInto(file, samples[0..11], &.{}),
    );
    for (samples) |sample| try std.testing.expectEqual(-1, sample);

    const audio = try wav.decodeInto(file, &samples, &.{});
    for (audio.samples[0..9]) |sample| try std.testing.expectEqual(0, sample);
    try std.testing.expectEqualSlices(f32, &.{ 0.5, 0.5, 0.5 }, audio.samples[9..]);

    // The second block now has an invalid step index. Its length is unchanged.
    const damaged = try recording(&storage, 89);
    const same_size = try wav.decodeRequirements(damaged, &.{});
    try std.testing.expectEqual(12, same_size.samples);
    try std.testing.expectError(error.InvalidWave, wav.decodeInto(damaged, &samples, &.{}));
}
```

The short buffer fails before any writes. Retry with the required capacity.
Changing the second block's step index to 89 puts it outside the allowed range
of 0 through 88. The file still has the right size, so `decodeRequirements` succeeds.
`decodeInto` discovers the bad block during conversion. Discard the requested samples,
including any written from the first block. A larger buffer cannot repair the file.

If you already have raw blocks and know the playable count, use
[`adpcm.decodePrefixInto`](adpcm.md#keep-only-the-first-frames). Both paths check
every supplied block, even when the requested frames end in an earlier block.

## Resolve RF64 sizes

[RF64](https://tech.ebu.ch/docs/tech/tech3306v1_1.pdf) uses `0xffffffff` in a
32-bit field to signal that the real value is elsewhere. This marker is called
a *sentinel*. An explicit size takes precedence. `Container.rf64` is `null` for
RIFF. For RF64 it holds `Container.Rf64Metadata` from the initial `ds64` chunk.
Iteration begins after that chunk.

| Field | Meaning |
| --- | --- |
| `riff_size` | Replacement outer length, excluding the first eight bytes. |
| `data_size` | Replacement size for a single sentinel-sized `data` chunk. A second such request fails. |
| `frame_count` | Replacement frame count when an ADPCM `fact` chunk contains the sentinel. |
| `table` | Borrowed 12-byte records for other chunks. Each holds a four-byte ID and a little-endian 64-bit size. |

The example builds a tiny RF64 file to exercise a directory lookup without a
large recording. The extra `JUNK` chunk asks for its size from record zero. The
ordinary PCM16 chunks that follow carry explicit sizes.

```zig
const std = @import("std");
const wav = @import("wingman").wav;

test "resolve an RF64 directory entry twice" {
    var ordinary: [46]u8 = undefined;
    const pcm = try wav.encodePcm16Into(.{
        .sample_rate = 8000,
        .channels = .mono,
        .samples = &.{0.5},
    }, &ordinary);

    // The 12-byte outer header and 48-byte ds64 chunk precede JUNK and the PCM chunks.
    var file: [104]u8 = @splat(0);
    @memcpy(file[0..4], "RF64");
    @memset(file[4..8], 0xff);
    @memcpy(file[8..16], "WAVEds64");
    std.mem.writeInt(u32, file[16..20], 40, .little);
    std.mem.writeInt(u64, file[20..28], file.len - 8, .little);
    std.mem.writeInt(u64, file[28..36], 2, .little);
    std.mem.writeInt(u64, file[36..44], 1, .little);
    std.mem.writeInt(u32, file[44..48], 1, .little);

    // Record zero gives JUNK a two-byte payload. Its chunk header asks for that size.
    @memcpy(file[48..52], "JUNK");
    std.mem.writeInt(u64, file[52..60], 2, .little);
    @memcpy(file[60..64], "JUNK");
    @memset(file[64..68], 0xff);

    // Skip the original RIFF header and keep its format and data chunks.
    @memcpy(file[70..], pcm[12..]);

    const container = try wav.Container.parse(&file);
    try std.testing.expectEqual(1, container.scratchCount());
    var scratch: [1]wav.Container.Iterator.IndexEntry = undefined;
    {
        var chunks = try container.iterator(&scratch);
        for (0..2) |pass| {
            if (pass != 0) chunks.restart();
            try std.testing.expect(!chunks.tableEntryUsed(0).?);
            const junk = (try chunks.next()).?;
            try std.testing.expectEqualStrings("JUNK", junk.id);
            try std.testing.expectEqual(2, junk.data.len);
            try std.testing.expect(chunks.tableEntryUsed(0).?);
            while (try chunks.next() != null) {}
        }
    }
    var samples: [1]f32 = undefined;
    const audio = try wav.decodeInto(&file, &samples, &scratch);
    try std.testing.expectEqual(0.5, audio.samples[0]);
}
```

### Directory storage

`container.scratchCount()` counts table records. The separate data size takes no
entry. Allocate that many `Container.Iterator.IndexEntry` values. Each needs
eight bytes with byte alignment. Repeated IDs consume matching records in file
order. Explicit sizes leave records unused.

Treat the following fields as iterator state. Let the methods change them. Copying
a live iterator shares its temporary storage and cannot start an independent pass.

| Fields | Purpose |
| --- | --- |
| `container`, `offset` | File being traversed and byte position of the next chunk. |
| `directory_index`, `directory_index_ready` | Reserved entries and whether a large directory has been ordered for lookup. |
| `used_rf64_data_size` | Tracks whether the separate replacement data size has been used. |
| `IndexEntry.table_index`, `IndexEntry.next_match` | Original record position and a consumption flag or cursor for matching IDs. |

Up to 32 entries are scanned directly. For larger tables the iterator sorts the
index by ID and original position on the first lookup that needs it. Preparation
takes O(N log N) work for N records. `restart` preserves that ordering and resets
consumption. A separate call starts fresh. Allocating decoders release inspection
scratch before reserving samples, then obtain fresh conversion scratch. This lets
allocators that reclaim the most recent allocation release temporary storage.

For untrusted input, limit the file size first. Check `scratchCount()` before
reserving entries, then check `DecodeRequirements.sample_bytes` before allocating
samples. Storage limits alone cannot bound processing time.

## Divide conversion among workers

Use the parallel calls when individual data chunks are large enough to split.
Supply a `std.Io` provider and a stable array of `DecodeWorker` slots. Wingman
borrows these slots until the call returns. The provider controls scheduling and
its own allocations and may run jobs inline. Wingman creates no thread pool.

- `decodeParallelInto(io, source, destination, directory_index, workers, options)`
  returns an `Audio.View` borrowing your samples.
- `decodeParallelAlloc(allocator, io, source, workers, options)` returns an owned
  `Audio`. Release it once with the same allocator.

The test lowers both thresholds to exercise the worker path with three frames.
`std.Io.failing` runs this work inline. In a program, pass the provider you use
for other work, such as `init.io`.

```zig
const std = @import("std");
const wav = @import("wingman").wav;

test "reuse worker slots after a parallel call returns" {
    var bytes: [56]u8 = undefined;
    const file = try wav.encodePcm16Into(.{
        .sample_rate = 48000,
        .channels = .stereo,
        .samples = &.{ -1, 1, -0.5, 0.5, 0, 0.25 },
    }, &bytes);
    var samples: [6]f32 = undefined;
    var workers: [2]wav.DecodeWorker = undefined;
    const options: wav.ParallelOptions = .{ .minimum_bytes = 0, .minimum_job_bytes = 1 };
    const io = std.Io.failing;
    const view = try wav.decodeParallelInto(io, file, &samples, &.{}, &workers, options);
    const allocator = std.testing.allocator;
    var audio = try wav.decodeParallelAlloc(allocator, io, file, &workers, options);
    defer audio.deinit(allocator);
    try std.testing.expectEqualSlices(f32, view.samples, audio.samples);
    try std.testing.expectEqual(32767.0 / 32768.0, audio.samples[1]);
}
```

`ParallelOptions.minimum_bytes` defaults to 256 KiB per data chunk.
`minimum_job_bytes` defaults to 64 KiB per participant, rounded up to whole
frames or ADPCM blocks. Even zero thresholds require at least one unit per
participant. The slots include the caller. With fewer than two usable slots
or too little work, conversion runs serially.

Leave slots uninitialized. Each selected worker receives a `format`, a `source`
range and a disjoint `destination` range. Its `failure` holds a possible
`DecodeWorker.Error`. A job checking omitted ADPCM blocks can have empty output.
The coordinator joins all jobs and reports the first content failure in input
order. On every exit, including cancellation, it clears the used slots' source,
destination and coefficient references. Unused slots may remain undefined.
Treat all fields as library-managed.

Workers may use different floating-point rounding modes. For integer PCM with
more than 25 meaningful bits, parallel and serial results can differ.

## Storage and errors

Keep the complete input unchanged until return. Caller-buffer decoding checks
the **entire** destination, every worker slot and the **used** directory entries
for overlap with each other and the file. Allocating parallel decode also requires
separate source and worker storage. Insufficient or overlapping directory storage
fails before the entries are cleared. Sizing can change used scratch even when the
sample buffer turns out to be too small. Extra entries stay untouched.

Capacity and overlap errors leave samples unchanged. If conversion fails or is
canceled, discard the requested output. Some samples may already have been written.
Spare samples stay untouched. Allocating calls release partial results on error.

| Error set | What can fail |
| --- | --- |
| `Container.Error` | `InvalidWave` for malformed framing, bad chunk extents or missing replacement sizes. |
| `Container.Iterator.InitError` | `InsufficientScratch` for too few entries or `OverlappingStorage` for overlap with the source. |
| `Format.Error` | `InvalidWave` for malformed metadata or `UnsupportedWave` for an unsupported representation. |
| `Format.CountError` | `InvalidWave` for an incomplete unit or `SizeOverflow` for an unrepresentable frame count. |
| `DecodeRequirementsError` | Combines iterator and format errors. A duplicate format gives `UnsupportedWave`. A missing format or data chunk gives `InvalidWave`. |
| `DecodeWorker.Error` | `InvalidWave` for invalid blocks, `InvalidSamples` for nonfinite floats or `SizeOverflow` for an unrepresentable count. |
| `DecodeError` | Adds `InvalidSamples` and `DestinationTooSmall` to the requirements errors. |
| `DecodeAllocError` | Format and worker errors, `OutOfMemory` or `OverlappingStorage`. The decoder sizes its own buffers. |
| `ParallelDecodeError`, `ParallelDecodeAllocError` | Add `Canceled` to the corresponding serial error set. |
| `EncodeRequirementsError` | `InvalidRate` for zero rate or a byte rate exceeding 32 bits, `InvalidSamples` for zero channels, a partial frame or invalid values, `UnsupportedWave` for more than two channels, or `SizeOverflow` for an oversized file. |
| `EncodeError` | Adds `DestinationTooSmall` and `OverlappingStorage` to the encoding requirements errors. |

`encodePcm16Into` checks input before capacity and checks overlap only against
the bytes it will write. Any error leaves the whole destination unchanged.
`writePcm16` combines `EncodeRequirementsError` with `std.Io.Writer.Error`.
Validation failures leave the writer unchanged. A later `WriteFailed` can leave
a prefix buffered or sent.
