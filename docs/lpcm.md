# LPCM sample conversion

Linear pulse-code modulation (LPCM) stores the amplitude of a sound as a series of numbers.
Use `@import("wingman").lpcm` to turn raw audio bytes into numbers you can process, or to
write those numbers back as bytes. You need to know how each number is stored. If you have
a complete WAVE or RF64 file, start with [WAVE](wav.md) to read the format and find the audio.

A *sample* is one channel's value at one instant. A *frame* holds all channels at that
instant. In interleaved stereo the samples run left, right, left, right. LPCM preserves
this order. Your application supplies the channel layout and sample rate and handles any
changes to them.

Use the [named Wingman dependency](../README.md#use-it-in-a-project) with Zig 0.17.0 to run
the tests below. From the checkout, `zig build lpcm-example` prints a PCM16 round trip and
shows how to change the byte order of PCM24. [Runnable example](../examples/lpcm.zig).

## Decode two stereo frames

PCM16 here means each sample occupies two bytes and holds a signed 16-bit integer.
Eight bytes hold four samples, so the destination needs four `f32` elements. The first
pair below puts a positive value on the left and an equally negative value on the right.
The second pair is silent.

```zig
const std = @import("std");
const lpcm = @import("wingman").lpcm;

test "read two interleaved stereo frames" {
    const format: lpcm.Format = .{ .encoding = .signed16 };
    const bytes = [_]u8{ 0, 64, 0, 192, 0, 0, 0, 0 };
    const count = try format.sampleCount(bytes.len);
    try std.testing.expectEqual(4, count);
    try std.testing.expectEqual(2, count / 2);

    var storage: [4]f32 = undefined;
    const samples = try lpcm.decodeInto(&bytes, &storage, format);
    try std.testing.expectEqualSlices(f32, &.{ 0.5, -0.5, 0, 0 }, samples);
}
```

`format.sampleCount(byte_count)` checks the format and counts whole samples without
reading their values. Seven bytes would end halfway through a sample and return
`InvalidData`. Six bytes would succeed with three samples. For stereo, check that the
count is even before dividing by two. When reading in pieces, keep any incomplete sample
bytes for the next call.

## Describe the bytes

Set `Format.encoding` to a `Format.Encoding` tag. The *container* is the space one sample
occupies. `format.encoding.byteCount()` returns its size in bytes.

| Encoding | Bytes per sample | How to read the number |
| --- | --- | --- |
| `.unsigned8`, `.unsigned16`, `.unsigned24`, `.unsigned32` | 1, 2, 3, 4 | The midpoint is silence, such as 128 for unsigned 8-bit audio. |
| `.signed8`, `.signed16`, `.signed24`, `.signed32` | 1, 2, 3, 4 | Two's complement, with zero for silence. |
| `.float32`, `.float64` | 4, 8 | Finite IEEE floating-point values, also called binary32 and binary64. |

`Format.endian` defaults to `.little`, which puts the least significant byte first.
Thus `0, 64` in the first example means 64 × 256 = 16384. Choose `.big` for the opposite
order. Byte order has no effect on one-byte samples.

`Format.valid_bits` defaults to `null`, meaning all bits count. Integers allow one bit
through the full container width. Floating-point samples require the full width.
`format.validBitCount()` checks the setting and returns the number of meaningful bits.

For 20 bits in a 24-bit container, the top 20 bits carry the value and the bottom four
are padding. The sample still takes three bytes. Decoding ignores the padding and
encoding clears it. Check the original bytes separately if you require zero padding.

## Choose the samples in memory

The same byte format can serve different goals. Pick the row that describes what you
want to do with the decoded numbers.

| Namespace | Sample type | When to use it |
| --- | --- | --- |
| `lpcm` | `f32` | Process audio on a common scale. Wide integers and binary64 can round. |
| [`lpcm.int32`](#keep-integer-samples-exact) | `i32` | Copy integer audio exactly and reject any loss of meaningful bits. |
| [`lpcm.float64`](#keep-more-precision-with-f64) | `f64` | Decode any supported format exactly, including finite binary64. |

All three namespaces offer the same four calls. Replace `lpcm` with `lpcm.int32` or
`lpcm.float64` to use the matching sample type. The last argument is always a
`lpcm.Format`.

| Call | Result on success |
| --- | --- |
| `lpcm.decodeInto(bytes, storage, format)` | A slice of the samples written to `storage`. |
| `lpcm.validate(samples, format)` | `void`. Checks whether you can encode the samples without writing anything. |
| `lpcm.encodeInto(samples, buffer, format)` | A slice of the bytes written to `buffer`. |
| `lpcm.writeAll(samples, writer, format)` | `void`. Sends the encoded bytes to a `*std.Io.Writer`. |

## Decode normalized samples

Normalizing gives integers of different widths the same scale. For `n` valid bits, first
subtract the midpoint from unsigned values. Divide the signed or centered value by
`2^(n - 1)`. The first PCM16 sample above becomes 16384 / 32768 = 0.5. The most negative
value becomes −1. The largest positive value falls one step short of +1.

```zig
const std = @import("std");
const lpcm = @import("wingman").lpcm;

test "decode big-endian signed PCM24" {
    const format: lpcm.Format = .{ .encoding = .signed24, .endian = .big };
    const bytes = [_]u8{ 0x80, 0, 0, 0, 0, 0, 0x7f, 0xff, 0xff };
    try std.testing.expectEqual(3, try format.sampleCount(bytes.len));
    var storage: [4]f32 = @splat(42);
    const samples = try lpcm.decodeInto(&bytes, &storage, format);
    try std.testing.expectEqualSlices(f32, &.{ -1, 0, 8388607.0 / 8388608.0 }, samples);
    try std.testing.expectEqual(42, storage[3]);
}
```

With more than 25 meaningful integer bits, conversion to `f32` can round. The largest
signed 32-bit integer can even round to +1. Results can depend on the target and the
executing thread's rounding mode. Parallel WAVE decoding uses each worker's environment.

Floating-point input already carries a scale. Values such as 1.5 are valid. Binary32
retains every finite bit pattern, including negative zero and tiny values called
subnormals. Binary64 narrows as described [below](#keep-more-precision-with-f64).

## Encode and write normalized samples

For integer output, supply finite values from −1 to +1 inclusive. The encoder multiplies
by the same power of two, rounds halfway cases away from zero, and clamps the result
to the signed range. For PCM16, +1 becomes 32767. Unsigned output then adds the midpoint.
The encoder applies no gain or dither (noise added before rounding).

```zig
const std = @import("std");
const lpcm = @import("wingman").lpcm;

test "write normalized PCM16" {
    const format: lpcm.Format = .{ .encoding = .signed16 };
    const samples = [_]f32{ -1, 0.5, 1 };
    var bytes: [8]u8 = @splat(0xa7);
    const encoded = try lpcm.encodeInto(&samples, &bytes, format);
    try std.testing.expectEqualSlices(u8, &.{ 0, 128, 0, 64, 255, 127 }, encoded);
    try std.testing.expectEqualSlices(u8, &.{ 0xa7, 0xa7 }, bytes[6..]);
    var writer_bytes: [6]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&writer_bytes);
    try lpcm.writeAll(&samples, &writer, format);
    try std.testing.expectEqualSlices(u8, encoded, writer.buffered());
}
```

Both output calls validate the entire input first. Use `validate` separately when you
need to decide on a format before allocating storage or opening a file. After it succeeds,
`samples.len * format.encoding.byteCount()` fits in `usize` and gives the exact byte count.

## Keep integer samples exact

`lpcm.int32` removes any unsigned bias and places the meaningful bits at the high end
of a signed 32-bit number. For instance, PCM16 value 1 becomes 65536 in memory. Divide
the stored `i32` by 2³¹ to interpret it on the normalized scale.

Here the first unsigned sample is silence and the second is the largest 20-bit value.
Rewriting them clears four padding bits in each container. Reducing the precision to
16 bits would also remove meaningful bits from the second sample, so validation fails.

```zig
const std = @import("std");
const lpcm = @import("wingman").lpcm;

test "rewrite unsigned PCM24 with exact integer samples" {
    const source_format: lpcm.Format = .{
        .encoding = .unsigned24,
        .valid_bits = 20,
        .endian = .big,
    };
    const source = [_]u8{ 0x80, 0, 0x0f, 0xff, 0xff, 0xff };
    try std.testing.expectEqual(20, try source_format.validBitCount());
    try std.testing.expectEqual(3, source_format.encoding.byteCount());
    var samples: [2]i32 = undefined;
    const decoded = try lpcm.int32.decodeInto(&source, &samples, source_format);
    try std.testing.expectEqualSlices(i32, &.{ 0, 0x7fff_f000 }, decoded);

    try std.testing.expectError(
        error.PrecisionLoss,
        lpcm.int32.validate(decoded, .{ .encoding = .signed16 }),
    );
    var storage: [6]u8 = undefined;
    const canonical = try lpcm.int32.encodeInto(decoded, &storage, source_format);
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 0, 0, 0xff, 0xff, 0xf0 }, canonical);
}
```

For `n` valid output bits, the lowest `32 - n` bits of every `i32` must be zero, even
for negative samples. Use a floating-point path if you want the encoder to round instead.

## Keep more precision with f64

`lpcm.float64` decodes all supported integers on the normalized scale exactly. Converting
finite binary32 to binary64 is exact both when reading bytes into `f64` samples
and when writing `f32` samples as binary64. Matching float widths preserve every finite bit.
Integer output follows the same rounding rule as the `f32` path.

Going from binary64 to binary32 rounds to the closest value. An exact tie goes to
the value with an even last bit. A tiny value can become zero with its sign preserved.
A result that would become infinite fails with `InvalidSamples`. This applies both to
`lpcm.decodeInto` reading binary64 and to `lpcm.float64.encodeInto` or
`lpcm.float64.writeAll` writing binary32.

The test compares bits so that losing the sign of zero would fail the test.

```zig
const std = @import("std");
const lpcm = @import("wingman").lpcm;

test "encode binary64 samples as binary32" {
    const samples = [_]f64{ 1.5, -0.0 };
    var bytes: [8]u8 = undefined;
    const format: lpcm.Format = .{ .encoding = .float32 };
    const encoded = try lpcm.float64.encodeInto(&samples, &bytes, format);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0xc0, 0x3f, 0, 0, 0, 0x80 }, encoded);
    var storage: [2]f64 = undefined;
    const decoded = try lpcm.float64.decodeInto(encoded, &storage, format);
    for (samples, decoded) |expected, actual| {
        try std.testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(actual)));
    }
    try std.testing.expectError(
        error.InvalidSamples,
        lpcm.float64.validate(&.{std.math.floatMax(f64)}, format),
    );
}
```

## Storage and failure

LPCM allocates nothing. Keep the source unchanged during a call. Encoded bytes can
start at any byte address. Both buffer operations return a slice of your destination
starting at index zero. Spare capacity stays untouched. You can reuse the source after
the call. Free any allocation using its original full slice.

The source and the part of the destination that will be written must be disjoint.
They can touch at their boundaries, and the source may overlap unused capacity.
Keep writer storage separate from the source yourself. The writer path skips the
overlap check. Flush a buffered writer when you need the bytes to reach its backend.

| Error set | When it applies |
| --- | --- |
| `Format.Error` | `validBitCount` reports `InvalidFormat` for an invalid precision. |
| `Format.CountError` | `sampleCount` checks the format first, then reports `InvalidData` for an incomplete sample. |
| `DecodeError` | Adds `DestinationTooSmall` and `OverlappingStorage` to the count errors. Floating-point paths also report `InvalidSamples`. |
| `ValidateError` | Checks format, then `SizeOverflow` for the encoded byte count, then `InvalidSamples` for floating-point callers or `PrecisionLoss` for `int32`. |
| `EncodeError` | Adds `DestinationTooSmall` and `OverlappingStorage` to `ValidateError`, in that order. |
| `ValidateError \|\| std.Io.Writer.Error` | `writeAll` validates first. A later `WriteFailed` can leave some bytes buffered or sent. |

Use the error sets in the namespace you call. For example, `lpcm.int32.DecodeError`
includes `InvalidFormat` for either float encoding, even if `format.sampleCount` succeeds.

On a decode error involving format, byte count, capacity or overlap, the destination
is unchanged. While converting, a NaN, infinity or overflow to infinity can produce
`InvalidSamples` after writes have begun. Discard the output on that error.
`encodeInto` leaves the whole destination unchanged on every error, including a
nonfinite sample or a value outside the allowed range for integer output.
