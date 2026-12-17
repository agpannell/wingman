# When can I reuse a buffer?

Suppose a voice packet contains three [G.711](g711.md) bytes. You want to save
them in a [WAVE](wav.md) file and keep a copy of the sound for playback. You
have room for eight samples. Pass all eight to the file writer and you can
record five unwanted samples or get an error if any value is out of range.

The tests below use the [named Wingman dependency](../README.md#use-it-in-a-project)
with Zig 0.17.0.

## Pass on the part you filled

A call ending in `Into` writes to storage you supply. Here the returned slices
identify the written part of each buffer. Check the units before passing a length on.

| Call | Result | When you can reuse the buffer in this example |
| --- | --- | --- |
| `g711.decodeInto` | Three `f32` samples in `sample_buffer` | After the WAVE encoder reads them |
| `wav.encodePcm16Into` | 50 bytes in `file` | After the WAVE decoder reads them |
| `wav.decodeAlloc` | An owned `Audio` | Call `deinit` after the last use of its views |

This packet uses mu-law, one of G.711's two ways to represent a sample.
The recorder tells us the rate and channel count. The packet alone cannot
tell us either. We choose floating-point samples because the WAVE encoder
takes `f32` values and stores each as a signed 16-bit integer (PCM16).
The 44-byte header and three two-byte samples fill 50 bytes in all.

```zig
const std = @import("std");
const wingman = @import("wingman");

test "keep a recording after reusing the sample and file buffers" {
    const packet = [_]u8{ 0xff, 0x80, 0x00 };
    var sample_buffer: [8]f32 = @splat(42);
    const samples = try wingman.g711.decodeInto(&packet, &sample_buffer, .mulaw);
    try std.testing.expectEqual(3, samples.len);
    try std.testing.expectEqual(42, sample_buffer[3]);

    var file: [64]u8 = undefined;
    const encoded = try wingman.wav.encodePcm16Into(
        .{ .sample_rate = 8000, .channels = .mono, .samples = samples },
        &file,
    );
    try std.testing.expectEqual(50, encoded.len);

    const allocator = std.testing.allocator;
    var audio = try wingman.wav.decodeAlloc(allocator, encoded);
    defer audio.deinit(allocator);
    @memset(&file, 0);
    @memset(&sample_buffer, 0);

    const view = audio.view();
    try std.testing.expectEqualSlices(
        f32,
        &.{ 0, 32124.0 / 32768.0, -32124.0 / 32768.0 },
        view.samples,
    );
}
```

The test fills unused slots with 42, outside the allowed range of −1 to 1.
Passing the whole sample buffer would give `InvalidSamples`.
The three codes represent 0, 32124 and −32124 in PCM16. Dividing by 32768
puts those numbers on the scale the decoder uses. The last check still
sees all three values after we erase both temporary buffers. The view
borrows the samples owned by `audio`, so finish using it before `deinit`.

Choose the next operation by the samples it accepts. `wav.encodePcm16Into`
takes `f32` samples and writes a PCM16 file. `g711.encodeI16Into` takes
`i16` samples and writes G.711 codes. To switch between G.711 laws
directly, use the conversion below.

## Check which bytes overlap

Two slices overlap when they include some of the same memory. A writer
could overwrite input it has yet to read. `OverlappingStorage` means that
two ranges the operation needs to keep separate share at least one byte.
Slices can sit next to each other in one array. The question is where
each range ends.

### When only the written bytes count

For `g711.transcodeInto`, each input byte produces one output byte.
Only the part of the destination
that will receive those bytes must be separate from the input.

```text
Position             0     1     2     3
Input                            ff    80
Write at position 1        X     X          touches input at 2
Write at position 0  X     X                leaves input alone
```

The first call returns `OverlappingStorage` before writing anything. The second
passes the whole buffer as the destination. Its two unused slots still
hold the original codes.

```zig
const std = @import("std");
const g711 = @import("wingman").g711;

test "keep the input outside the bytes that will be written" {
    var buffer = [_]u8{ 0, 0, 0xff, 0x80 };
    const source = buffer[2..];
    const original = buffer;
    try std.testing.expectError(
        error.OverlappingStorage,
        g711.transcodeInto(source, buffer[1..], .mulaw_to_alaw),
    );
    try std.testing.expectEqualSlices(u8, &original, &buffer);

    const result = try g711.transcodeInto(source, &buffer, .mulaw_to_alaw);
    try std.testing.expectEqual(2, result.len);
    try std.testing.expectEqual(g711.mulawToAlaw(0xff), result[0]);
    try std.testing.expectEqual(g711.mulawToAlaw(0x80), result[1]);
    try std.testing.expectEqualSlices(u8, original[2..], source);
}
```

### When the entire slice counts

The [short zlib encoder](zlib-reference.md#compact-encoders) checks every
byte of the output slice you pass. To store one input byte, it needs twelve
bytes including the stream header and checksum. Put the input at position
12 in a 13-byte array. Passing the whole array as output includes that
input byte, even though the result only needs positions 0 through 11.
Shorten the output slice to tell the encoder exactly which bytes it can use.

```zig
const std = @import("std");
const stored = @import("wingman").zlib.encode.short_stored;

test "reserve the last byte for the input" {
    var buffer: [13]u8 = @splat(0);
    buffer[12] = 42;
    const source = buffer[12..];
    try std.testing.expectError(error.OverlappingStorage, stored.into(source, &buffer));
    const stream = try stored.into(source, buffer[0..12]);
    try std.testing.expectEqual(12, stream.len);
    try std.testing.expectEqual(42, source[0]);
}
```

### Before you retry

Check the operation's rules for both output and state. The two examples
above leave the destination untouched on failure. Other calls can reserve
more than the output or require recovery before another call.

| Operation | What to check |
| --- | --- |
| [BVH pose evaluation](bvh-parsing.md#handle-pose-errors) | Keep even unused output slots separate from joint records, names and frame values. |
| [XXH3 reset](xxhash.md#xxh3-options-and-errors) | Keep the secret outside the hasher itself. A rejected reset preserves the old state and any secret it still borrows. |
| [LZ4 block decoding in pieces](lz4-block-reference.md#streaming-decoding) | Keep the input, output, decoder and history separate. A failed `step` requires `reset` even when it detected overlap before writing output. |

## Release a workspace and keep the result

A PNG decoder needs room to unpack the file while it fills your pixel buffer.
You can release that temporary memory as soon as the decode finishes.
The example keeps one pixel in `output`. Each `defer` runs when the
`decode` block ends, before the test reads the pixel.

```zig
const std = @import("std");
const png = @import("wingman").png;

test "keep the pixels after releasing both the file and workspace" {
    const allocator = std.testing.allocator;
    var output: [4]u8 = undefined;
    const view = decode: {
        const input = try png.ImageInput.rgba8(&.{ 40, 80, 120, 255 }, 1, 1);
        const file = try png.encode.alloc(allocator, input, .{});
        defer allocator.free(file);

        const source = try png.Source.open(file, .{});
        var workspace = try png.decode.Workspace(u8).initAlloc(allocator, source.header());
        defer workspace.deinit(allocator);

        break :decode try source.decodeRgbaInto(u8, &output, workspace.storage, .{});
    };
    try std.testing.expect(view.texels.ptr == output[0..].ptr);
    try std.testing.expectEqualSlices(u8, &.{ 40, 80, 120, 255 }, view.texels);
}
```

The file is a byte slice, so `allocator.free` releases it. The workspace
manages its own allocation, so `deinit` releases it. The view points into
`output` and needs no cleanup. If you already have memory for the
workspace, [`initBuffer`](png-buffers.md#choose-who-owns-the-workspace)
borrows it and you remain responsible for that buffer.

### Who releases the memory?

| Operation | What to do |
| --- | --- |
| [DDS](dds-writing.md) or [KTX2](ktx2-writing.md) `encodeAlloc` | Free the returned file slice with the same allocator. |
| `encodeInto` on the same texture | Keep your destination alive while you use the file. |
| [JPEG row reader](jpeg-rows.md) `initAlloc` | You can free the input after success. Copy rows you need before advancing. Call `deinit` on the reader. |
| [Prepared JPEG](jpeg-writing.md#measure-before-writing) `initAlloc` | Keep the input samples alive and unchanged through `deinit`. Each completed file lives in its own destination. |
| [DEFLATE workspace](deflate.md) `create` | The result is a pointer. Call `destroy` with the original allocator. |

Owning working memory and borrowing input can happen at the same time.
For example, a prepared JPEG keeps its own tables and still reads your
picture when you ask it to write a file.

## Apply the same questions to other formats

- **Which storage holds the result?** [WAVE `decodeInto`](wav.md) returns a
  view into your sample buffer. Its directory index is temporary workspace.
  Keep the sample buffer unchanged while using the view.
- **What else needs memory?** [JPEG `rgbaInto`](jpeg-decoding.md#reuse-a-buffer-for-a-crop)
  takes an allocator for temporary work even when you supply all the pixels.
  [PNG `rgbaInto`](png-buffers.md) takes explicit working storage.
- **What counts as one element?** [A two-by-two crop](image-region.md)
  needs 16 individual RGBA channel values in PNG or four RGBA pixels in JPEG.
- **What can I keep after an error?** Check the operation's guarantees.
  [Streaming decoders](streaming.md) can deliver output before the final
  checksum or file boundary has been verified.
