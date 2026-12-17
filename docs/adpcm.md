# Microsoft and IMA/DVI ADPCM blocks

Audio samples close together in time often have similar values. Adaptive differential
pulse-code modulation (ADPCM) predicts the next value and stores a small correction.
The size of each correction step changes as the sound changes. This saves space at the
cost of some precision.

Use `@import("wingman").adpcm` for raw blocks in the four-bit Microsoft and IMA/DVI
WAVE layouts. If you have a whole WAVE file, [WAVE](wav.md) reads the format, finds
the audio and applies
[one frame count across all data chunks](wav-reference.md#count-playable-frames-across-chunks).
The raw codec leaves the sample rate, file headers and playback to you.

Three units matter when you size a buffer.

- A **sample** is one channel's amplitude at one instant.
- A **frame** contains one sample per channel. In stereo the samples alternate left,
  right, left, right. This arrangement is called interleaving.
- A **block** is a fixed number of bytes. Its header supplies starting samples called
  *seeds*. The remaining bytes hold two four-bit corrections each. Each block starts
  fresh, so you can decode it independently.

Use the [named Wingman dependency](../README.md#use-it-in-a-project) with Zig 0.17.0
to run the tests below. From the checkout, `zig build adpcm-example` decodes both
layouts, writes PCM16 bytes and encodes a short final block.
[Runnable example](../examples/adpcm.zig).

## Decode one IMA block

This eight-byte mono block starts with a four-byte header. It supplies the first
sample and selects the smallest correction step. Each half of `0x11` adds one here.
Four bytes of corrections give eight more samples, for nine frames altogether.

```zig
const std = @import("std");
const adpcm = @import("wingman").adpcm;

test "decode nine mono frames from eight bytes" {
    const block = [_]u8{ 0, 0, 0, 0, 0x11, 0x11, 0x11, 0x11 };
    const format: adpcm.Format = .{
        .encoding = .ima_wave,
        .channels = 1,
        .block_bytes = block.len,
        .frames_per_block = 9,
    };
    try format.validate();
    const frames = try format.frameCount(block.len);
    const count = try std.math.mul(usize, frames, format.channels);
    var storage: [9]f32 = undefined;
    try std.testing.expectEqual(storage.len, count);
    const samples = try adpcm.decodeInto(&block, &storage, format);
    for (samples, 0..) |sample, index| {
        try std.testing.expectEqual(@as(f32, @floatFromInt(index)) / 32768, sample);
    }
    try std.testing.expectError(error.InvalidData, format.frameCount(block.len - 1));
}
```

`decodeInto(source, destination, format)` returns the part of your `f32` destination
that holds the decoded samples. Each value is a signed 16-bit integer (PCM16) divided
by 32768. That gives a range from −1 through 32767/32768. This scaling is exact.
[LPCM encoding](lpcm.md#encode-and-write-normalized-samples) can write those numbers
as PCM16 bytes without introducing any more rounding.

## Describe the blocks

Supply a `Format` from your file or protocol. The same number of bytes can describe
very different audio under different layouts.

| Field | What to supply |
| --- | --- |
| `encoding` | A `Format.Encoding` tag, either `.ima_wave` or `.microsoft_wave`. |
| `channels` | 1 for mono or 2 for stereo. |
| `block_bytes` | Size of one complete block, including all channel headers. |
| `frames_per_block` | Frames in a complete block, including seeds and any final padding. |
| `coefficients` | Borrowed bytes for the Microsoft prediction table. Leave the default empty slice for IMA. |

To check a layout by hand, let `C` be the channel count. Subtract the header size
from `block_bytes` to get the number of correction bytes `P`. Each byte supplies two
samples, so the corrections add `2 × P / C` frames.

| Layout | Header bytes | Seed frames | Required `frames_per_block` |
| --- | --- | --- | --- |
| IMA/DVI | `4 × C` | 1 | `1 + 2 × P / C`, with `P` a multiple of `4 × C` |
| Microsoft | `7 × C` | 2 | `2 + 2 × P / C` |

Both layouts allow a block containing only headers. Use `format.validate()` to check
these relationships and the Microsoft table length before any audio arrives.
`format.frameCount(byte_count)` repeats those checks, requires whole blocks and
counts **all** frames, including padding. Neither call examines block contents.

Multiply the frame count by `format.channels` with checked arithmetic to size a
decode buffer. For example, a 16-byte stereo IMA block has eight header bytes and
eight correction bytes. It represents nine frames, so you need 18 sample slots.

## Decode a Microsoft block

The eight bytes below hold just four mono frames. The seven-byte header supplies
two seeds and leaves one byte for two corrections.

Each channel's header selects a pair of *coefficients*, numbers that weight the
two previous samples to predict the next one. Supply a nonempty table of signed
little-endian `i16` pairs, four bytes per pair. The raw codec accepts custom tables
and supplies no default. A one-byte index selects a pair, so at most the first
256 pairs are addressable.

Here pair zero is (256, 0). Dividing the weighted sum by 256 gives the most recent
sample. The header stores 100 before −100, but playback starts with −100. The initial
step is 16. The two halves of `0x12` add 16 and then 32, giving 116 and 148.

```zig
const std = @import("std");
const adpcm = @import("wingman").adpcm;

test "decode a raw Microsoft block" {
    const coefficients = [_]u8{ 0, 1, 0, 0 };
    const block = [_]u8{ 0, 16, 0, 100, 0, 0x9c, 0xff, 0x12 };
    var output: [6]f32 = @splat(42);
    const samples = try adpcm.decodeInto(&block, &output, .{
        .encoding = .microsoft_wave,
        .channels = 1,
        .block_bytes = block.len,
        .frames_per_block = 4,
        .coefficients = &coefficients,
    });
    try std.testing.expectEqualSlices(
        f32,
        &.{ -100.0 / 32768.0, 100.0 / 32768.0, 116.0 / 32768.0, 148.0 / 32768.0 },
        samples,
    );
    try std.testing.expectEqualSlices(f32, &.{ 42, 42 }, output[4..]);
}
```

## Keep only the first frames

Use `decodePrefixInto(source, destination, frames, format)` to trim padding or read
the beginning of a recording. Pass a frame count and provide `frames × channels`
sample slots. The decoder checks every block, even for a zero-frame request. A
shorter result saves output space but still requires processing the omitted audio.

Here the second block has a bad step index. The byte count is correct, yet even a
request for just the first block fails.

```zig
const std = @import("std");
const adpcm = @import("wingman").adpcm;

test "an omitted IMA block still has to be valid" {
    const format: adpcm.Format = .{
        .encoding = .ima_wave,
        .channels = 1,
        .block_bytes = 4,
        .frames_per_block = 1,
    };
    const source = [_]u8{ 0, 128, 0, 0, 255, 127, 89, 0 };
    try std.testing.expectEqual(2, try format.frameCount(source.len));
    var output: [1]f32 = undefined;
    try std.testing.expectError(
        error.InvalidData,
        adpcm.decodePrefixInto(&source, &output, 1, format),
    );
    try std.testing.expectError(
        error.InvalidData,
        adpcm.decodePrefixInto(&source, &.{}, 0, format),
    );
}
```

Discard the requested output on failure. The decoder may already have written the
first sample when it discovers the invalid second header.

## Encode a short final block

Choose `encodeI16Into` for signed PCM16 samples or `encodeInto` for normalized
`f32` samples. Both take interleaved samples, a byte destination, a `Format` and
`EncodeOptions`. Both produce whole blocks. An empty input produces no blocks.
[Compare the two encoders on one voice packet](g711.md#pass-samples-to-adpcm).

First call `encodeRequirements(sample_count, format, tail)` if you need to size
the destination. Pass the number of **samples across all channels**. The result
is an `EncodeRequirements`. The actual encoder returns an `EncodeResult`.

| Before encoding | After encoding | Meaning |
| --- | --- | --- |
| `byte_count` | `bytes.len` | Bytes for all blocks. `bytes` borrows the start of your destination. |
| `frame_count` | `frame_count` | Original frames to play. Save this count alongside the bytes. |
| `encoded_frame_count` | `encoded_frame_count` | Frames a full decode will produce, including padding. |

Here six stereo samples fill three frames. The encoder must write a nine-frame
block, so it adds six frames of padding. Use the original frame count to get just
the six samples you want back.

```zig
const std = @import("std");
const adpcm = @import("wingman").adpcm;

test "size and trim one padded stereo block" {
    const format: adpcm.Format = .{
        .encoding = .ima_wave,
        .channels = 2,
        .block_bytes = 16,
        .frames_per_block = 9,
    };
    const input = [_]i16{ 1000, -1000, 1100, -1100, 1200, -1200 };
    const options: adpcm.EncodeOptions = .{ .strategy = .preview };
    const needed = try adpcm.encodeRequirements(input.len, format, options.tail);
    try std.testing.expectEqual(16, needed.byte_count);
    try std.testing.expectEqual(3, needed.frame_count);
    try std.testing.expectEqual(9, needed.encoded_frame_count);

    var bytes: [16]u8 = undefined;
    const result = try adpcm.encodeI16Into(&input, &bytes, format, options);
    try std.testing.expectEqual(needed.byte_count, result.bytes.len);
    try std.testing.expectEqual(needed.frame_count, result.frame_count);
    try std.testing.expectEqual(needed.encoded_frame_count, result.encoded_frame_count);

    var storage: [input.len]f32 = undefined;
    const audio = try adpcm.decodePrefixInto(result.bytes, &storage, result.frame_count, format);
    try std.testing.expectEqual(input.len, audio.len);
    const first_left: f32 = 1000.0 / 32768.0;
    try std.testing.expectEqualSlices(f32, &.{ first_left, -first_left }, audio[0..2]);
}
```

### Choose a tail policy

`EncodeOptions.tail` uses `EncodeOptions.Tail`. Use the same policy for sizing and
encoding. Neither policy accepts half a stereo frame.

- `.pad` (default) supplies zero PCM samples to finish a short block. Decoded padding
  can still be audible because the corrections are lossy.
- `.strict` rejects a partial block with `InvalidData`. Use this when the receiver
  has no way to tell where the supplied audio ends.

Raw blocks carry no original duration. WAVE can use a `fact` chunk to specify the
number of frames to play. Wingman's WAVE reader uses that count for ADPCM. Its
writer produces PCM16 files. The raw encoders here produce no file header.

### Choose how much work to spend

Set `EncodeOptions.strategy` explicitly. Both `EncodeOptions.Strategy` choices use
the same number of bytes. Each channel starts independently in each block.

- `.fast` starts IMA at step index zero. Microsoft starts at predictor zero with
  the absolute difference between the two seeds limited to 16 through 32767.
- `.preview` tries starting values on up to 16 supplied samples after the seeds.
  It tests 89 IMA indices or up to 256 Microsoft predictors with seven initial
  step sizes each. It keeps the candidate only if it reduces the sum of squared
  PCM16 errors over the supplied frames for that channel and block. Ties use
  `.fast`. This extra work need not improve a shorter excerpt or perceived sound.

Both strategies choose the closest reconstructed value at each step, taking the
lowest four-bit code on a tie. Preview excludes padding from its score. Appending
zeros yourself can therefore change its result. With `.fast` the bytes are the same.

## Encode normalized samples

`encodeInto` accepts finite numbers from −1 to +1 inclusive. It multiplies by
32768, rounds halfway cases away from zero and limits +1 to 32767. The following
mono block contains one seed and eight corrections. Removing a sample would leave
a partial block, which the strict policy rejects. A value above +1 also fails,
leaving the earlier output intact.

```zig
const std = @import("std");
const adpcm = @import("wingman").adpcm;

test "encode a complete block of normalized audio" {
    const format: adpcm.Format = .{
        .encoding = .ima_wave,
        .channels = 1,
        .block_bytes = 8,
        .frames_per_block = 9,
    };
    const options: adpcm.EncodeOptions = .{ .strategy = .fast, .tail = .strict };
    var input = [_]f32{ -1, -0.75, -0.5, -0.25, 0, 0.25, 0.5, 0.75, 1 };
    var bytes: [8]u8 = undefined;
    const result = try adpcm.encodeInto(&input, &bytes, format, options);
    try std.testing.expectEqual(result.frame_count, result.encoded_frame_count);
    try std.testing.expectError(
        error.InvalidData,
        adpcm.encodeInto(input[0..8], &bytes, format, options),
    );

    const saved = bytes;
    input[8] = 1.5;
    try std.testing.expectError(
        error.InvalidSamples,
        adpcm.encodeInto(&input, &bytes, format, options),
    );
    try std.testing.expectEqualSlices(u8, &saved, &bytes);
}
```

## Storage and errors

Operations allocate nothing. Keep the source and coefficient bytes alive and
unchanged during the call. The result borrows your destination. Release the inputs
after the call if you no longer need them. Keep the destination alive while using
the result. No codec state carries over between calls.

| Error set | Where it applies |
| --- | --- |
| `Format.Error` | `validate` reports `InvalidFormat` for a bad layout or table length and `SizeOverflow` if a count cannot fit in `usize`. |
| `Format.CountError` | `frameCount` and `encodeRequirements` add `InvalidData` for incomplete blocks, incomplete frames or a strict tail violation. |
| `DecodeError` | Both decoders include the count errors, `DestinationTooSmall` and `OverlappingStorage`. An excessive prefix or invalid block also gives `InvalidData`. |
| `EncodeI16Error` | `encodeI16Into` adds `DestinationTooSmall` and `OverlappingStorage` to the count errors. Every `i16` value is allowed. |
| `EncodeError` | `encodeInto` also reports `InvalidSamples` for a nonfinite or out-of-range value. |

Both directions check the format and counts first, even on empty input. Decoding
checks the requested frame limit before multiplying by the channel count. Encoding
checks the total byte, frame and sample counts including padding, then all float
values. Both check capacity before overlap.

The source and the **entire** coefficient slice must each be disjoint from the
bytes to write. This includes an optional coefficient slice supplied for IMA,
even though IMA ignores its contents. Ranges can touch at their ends, and either
input may overlap spare destination capacity. Spare capacity always stays untouched.

Encoding errors leave the entire destination unchanged. Decoding also leaves it
unchanged on format, input length, prefix length, capacity or overlap errors.
Once block processing starts, a later failure can leave partial output. There is
no result to resume.

## How the two layouts differ

**IMA/DVI** stores a seed, a step index from 0 through 88 and a reserved byte
per channel. The decoder ignores the reserved byte. It reads four correction bytes
per channel in turn, low half first within each byte. It keeps the index within
bounds and clips reconstructed samples to PCM16.

**Microsoft** stores two seeds per channel. Each prediction divides the weighted
sum by 256, rounding toward zero even for negative fractions. Corrections come
high half first. A stereo byte holds the left correction followed by the right.
A predictor index outside the supplied table gives `InvalidData`.

Wingman reads the initial Microsoft correction scale (*delta*) as an unsigned
16-bit word. Decoders using signed words can give different results. Reconstructed
samples are clipped to PCM16. If an updated delta exceeds the signed 32-bit range,
Wingman returns `InvalidData`, even on the final update or in omitted audio.
This limit belongs to Wingman's decoder.

See the [Microsoft block layouts](https://www.mmsp.ece.mcgill.ca/Documents/AudioFormats/WAVE/Docs/RIFFNEW.pdf)
and [IMA arithmetic](https://www.cs.columbia.edu/~hgs/audio/dvi/IMA_ADPCM.pdf).
Three-bit DVI and other ADPCM layouts are outside this module's scope.
