# WAVE and RF64 audio

A WAVE file tells you how to interpret the sound it contains. It gives the sample rate,
the number of channels and the encoding alongside the audio bytes. RF64 extends WAVE
to handle larger files. Give `@import("wingman").wav` the complete file in memory.
It returns the audio as `f32` samples and can also write a new mono or stereo PCM16 file.

A **sample** measures one channel at one instant. A **frame** contains one sample
from each channel. Stereo samples are *interleaved* in playback order, left, right,
left, right. At 48000 frames per second, one second of stereo audio has 96000 samples.

Use the [named Wingman dependency](../README.md#use-it-in-a-project) with Zig 0.17.0
to run the tests below. In a checkout, `zig build wav-example` writes a file, inspects
its chunks and compares three ways to decode it. [Runnable example](../examples/wav.zig).

## Decode a complete file

Start with `decodeAlloc(allocator, source)` if you want the samples to outlive the
file bytes. It reads the format, allocates storage and converts the audio. The test
creates its own tiny file so you can run it without an audio fixture. If you already
have a file in memory, pass its bytes directly to `decodeAlloc`.

```zig
const std = @import("std");
const wav = @import("wingman").wav;

test "keep two stereo frames after releasing the file bytes" {
    var file: [52]u8 = undefined;
    const encoded = try wav.encodePcm16Into(.{
        .sample_rate = 48000,
        .channels = .stereo,
        .samples = &.{ -1, 0.5, 0, -0.25 },
    }, &file);

    const allocator = std.testing.allocator;
    var audio = try wav.decodeAlloc(allocator, encoded);
    defer audio.deinit(allocator);
    @memset(&file, 0);

    const view = audio.view();
    try std.testing.expectEqual(48000, view.sample_rate);
    try std.testing.expectEqual(wav.Channels.stereo, view.channels);
    const channels: usize = @backingInt(view.channels);
    try std.testing.expectEqual(2, view.samples.len / channels);
    try std.testing.expectEqualSlices(f32, &.{ -1, 0.5 }, view.samples[0..channels]);
}
```

The returned `Audio` owns one allocation. `audio.view()` makes an `Audio.View` that
copies the metadata and borrows the samples for reading. Use it while the samples
are alive and unchanged. Once you finish with the view, you can edit `audio.samples`.

| Field | What it means |
| --- | --- |
| `sample_rate` | Frames per second. Divide the frame count by this rate to get the duration in seconds. |
| `channels` | Samples per frame in file order. Use `@backingInt` to get the count. |
| `samples` | Interleaved `[]f32` on the owner and `[]const f32` on the view. |
| `channel_mask` | Optional speaker assignments. Ordinary WAVE gives `null`. A zero mask leaves assignments unspecified. |
| `allocation` | Only on `Audio`. The full byte allocation, including any padding needed to align the samples. |

`wav.Channels` and `wav.Format.Channels` name the same enum. It has `.mono` and
`.stereo` tags. Extensible WAVE can carry more channels, so include an `else` branch
when switching on the value. Wingman keeps channel order and copies the mask without
checking speaker placement or rearranging samples.

Copying an `Audio` shares its allocation. Call `deinit` exactly once with the original
allocator after all views are finished. Never free `samples` separately. An empty
recording needs no sample storage. The decoder releases temporary storage and any
partial allocation on failure.

## Choose how to read

| Goal | Calls | Result |
| --- | --- | --- |
| Keep an independent copy | `decodeAlloc` | An `Audio` you release with `deinit`. |
| Reuse your own buffers | `decodeRequirements`, then `decodeInto` | An `Audio.View` borrowing your sample buffer. |
| Read headers and locate chunks | [`Container.parse` and `Format.parse`](wav-reference.md#walk-the-chunks) | File metadata and borrowed byte ranges. |
| Divide conversion among workers | [`decodeParallelAlloc` or `decodeParallelInto`](wav-reference.md#divide-conversion-among-workers) | The same ownership choices with an explicit `std.Io` provider. |

### Reuse your own buffers

Call `Container.parse(source)` to find out how much temporary storage the decoder
needs. Ordinary RIFF files need none. RF64 can have a directory of chunk sizes.
Reserve one `Container.Iterator.IndexEntry` per entry returned by `scratchCount()`.
You can reuse the same temporary storage for sizing and decoding in sequence.

```zig
const std = @import("std");
const wav = @import("wingman").wav;

test "check both buffers before decoding" {
    var file: [48]u8 = undefined;
    const encoded = try wav.encodePcm16Into(.{
        .sample_rate = 8000,
        .channels = .mono,
        .samples = &.{ -1, 0.5 },
    }, &file);

    const container = try wav.Container.parse(encoded);
    var entries: [4]wav.Container.Iterator.IndexEntry = undefined;
    if (container.scratchCount() > entries.len) return error.InsufficientScratch;
    const needed = try wav.decodeRequirements(encoded, &entries);
    try std.testing.expectEqual(2, needed.frames);
    try std.testing.expectEqual(8, needed.sample_bytes);

    var storage: [3]f32 = @splat(42);
    if (needed.samples > storage.len) return error.DestinationTooSmall;
    const view = try wav.decodeInto(encoded, &storage, &entries);
    try std.testing.expectEqualSlices(f32, &.{ -1, 0.5 }, view.samples);
    try std.testing.expectEqual(42, storage[2]);
}
```

`decodeRequirements(source, directory_index)` returns a `DecodeRequirements`.
It checks the file layout without converting samples. If you already have room
for the output, you can go straight to `decodeInto`.

| Field | Unit and use |
| --- | --- |
| `format` | Parsed `Format`. Microsoft ADPCM prediction coefficients still borrow file bytes. |
| `frames` | Frames to play after accounting for any ADPCM duration in the file. |
| `samples` | Number of `f32` elements needed, equal to `frames` times the channel count. |
| `sample_bytes` | Bytes occupied by those elements, excluding allocation padding. |
| `directory_entries` | Temporary entries needed per active pass, equal to `container.scratchCount()`. |

`decodeInto(source, destination, directory_index)` allocates nothing. On success
you can reuse the file and directory storage immediately. The returned view borrows
only the used sample range. Keep all of the destination separate from the file and
the used directory entries, even if you expect spare sample capacity.

Sizing can succeed before a bad float or ADPCM block causes decoding to fail. In
that case discard the requested output. See [storage and errors](wav-reference.md#storage-and-errors)
for the checks each operation performs.

### Size a buffer for raw audio

If you have a complete WAVE or RF64 file, `needed.samples` above already accounts for
the layout and duration. If another source gives you just the audio bytes, choose the
decoder from its description of the recording. Pass only the payload to a raw decoder.
A chunk header or pad byte would be mistaken for audio or cause a length error.

| What you have | Number of `f32` elements for decoding |
| --- | --- |
| [LPCM samples](lpcm.md#decode-two-stereo-frames) | `format.sampleCount(bytes.len)`. Each signed 16-bit sample takes two input bytes. |
| [G.711 voice bytes](g711.md#decode-normalized-samples) | `bytes.len`. Each byte represents one sample. Choose A-law or mu-law from the recording settings. |
| [ADPCM blocks](adpcm.md#describe-the-blocks) | Multiply `format.frameCount(bytes.len)` by `format.channels` with checked arithmetic. For a prefix, multiply the requested frame count instead. |

For example, **eight input bytes** can mean four PCM16 samples or eight G.711 samples.
In stereo those are two frames or four frames respectively. In the
[mono ADPCM example](wav-reference.md#count-playable-frames-across-chunks) eight bytes
hold nine frames, and the file can tell you to play fewer. Multiplying by the channel
count makes sense only when you start from a frame count.

All three raw decoders return a slice of your destination. You can reuse the input
after conversion. Keep any separately borrowed file metadata alive if you plan to
decode more blocks, especially a Microsoft ADPCM coefficient table.

## Interpret the samples

The decoder keeps the original sample rate. It leaves resampling and playback to
you. The encoding determines how the numbers relate to the stored audio.

| Stored audio | Decoded values |
| --- | --- |
| [Integer LPCM](lpcm.md#decode-normalized-samples) | Unsigned 8-bit or signed little-endian 16-, 24- or 32-bit values scaled around zero. Extensible PCM uses the high bits for reduced precision. |
| [IEEE binary32](lpcm.md#decode-normalized-samples) | Finite values keep their bits, including negative zero. Values outside −1 to +1 are possible. |
| [G.711](g711.md) | A-law or mu-law amplitudes divided by 32768. |
| [ADPCM](adpcm.md) | Four-bit Microsoft or IMA/DVI blocks, mono or stereo. Reconstructed PCM16 amplitudes divided by 32768. |

Integer PCM with more than 25 meaningful bits can round in `f32`. The result can
depend on the target and the executing thread's floating-point environment.
A Microsoft ADPCM correction scale that grows above the signed 32-bit limit fails
decoding, even for audio omitted from the result.

## Write a PCM16 file

Build an `Audio.View` over your `f32` samples or use a view from a decoder.
`Pcm16` in `encodePcm16Into` describes how the file stores each sample as a
signed 16-bit integer. Supply complete mono or stereo frames, a
nonzero sample rate and finite values from −1 through +1. Decide how to handle
louder floating-point input before writing. The encoder rejects out-of-range values.

`encodePcm16Requirements(source)` checks every sample and returns the exact file
size, a 44-byte header plus two bytes per sample. Both output calls perform the
same validation. Use the sizing call when deciding how much space to reserve.

```zig
const std = @import("std");
const wav = @import("wingman").wav;

test "write identical files to a slice and a writer" {
    const input: wav.Audio.View = .{
        .sample_rate = 8000,
        .channels = .mono,
        .samples = &.{ -1, 1 },
    };
    const size = try wav.encodePcm16Requirements(input);
    try std.testing.expectEqual(48, size);

    var buffer: [64]u8 = undefined;
    const file = try wav.encodePcm16Into(input, &buffer);
    try std.testing.expectEqual(size, file.len);
    try std.testing.expectEqualSlices(u8, &.{ 0, 128, 255, 127 }, file[44..]);

    var other: [48]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&other);
    try wav.writePcm16(input, &writer);
    try std.testing.expectEqualSlices(u8, file, writer.buffered());
}
```

`encodePcm16Into(source, destination)` returns the bytes it filled at the start of
your buffer. `writePcm16(source, writer)` sends the file to a `*std.Io.Writer`.
Keep writer storage separate from input samples. Flush a buffered file or network
writer yourself. A backend failure can leave some bytes buffered or sent.

The encoder multiplies by 32768, rounds halfway cases away from zero and uses
−32768 and 32767 for the two endpoints. Decoding the positive endpoint gives
32767/32768. The encoder adds no dither. It writes ordinary RIFF with 32-bit size
fields. It omits speaker masks and other source metadata. It cannot write RF64
or compressed audio.

For the exact format rules, RF64 directory handling, worker options and error
sets, see the [WAVE reference](wav-reference.md).
