# Adler-32

A checksum is a short number computed from some bytes. Save the number with the bytes, then
recompute it after reading them to detect many accidental changes. Adler-32 produces a 32-bit
number. A [zlib stream](zlib.md) stores it at the end so the decoder can check the recovered bytes.
Different inputs can share a checksum, so use it for accidental corruption detection.

Set up the [named Wingman dependency](../README.md#use-it-in-a-project) with Zig 0.17.0
to copy the tests below into your test target. Run
`zig build example` from the checkout to see the checksum `091e01de` and its four stored bytes for
`123456789`. Pass your own text with `zig build example -- "your text"`.
[Runnable Adler-32 example](../examples/adler32.zig).

## Complete and incremental input

Call `hash` when you have all the bytes. If input arrives in pieces, start a `Hasher` and call
`update` with each piece in order. The pieces may be different lengths, including zero.

```zig
const std = @import("std");
const adler32 = @import("wingman").adler32;

test "checksum a complete buffer and pieces of it" {
    const expected: u32 = 0x091e01de;
    try std.testing.expectEqual(expected, adler32.hash("123456789"));

    var state = adler32.Hasher.init();
    state.update("1234");
    const prefix = state.final();
    state.update("56789");

    try std.testing.expectEqual(adler32.hash("1234"), prefix);
    try std.testing.expectEqual(expected, state.final());
}
```

`final` makes a snapshot, so the next update continues the same sequence. For example, keep a copy
of the state after a common prefix and update each copy with a different ending. To start over,
assign `state = adler32.Hasher.init();`. The state holds two sums and needs no cleanup.
Input only needs to remain readable while `hash` or `update` runs. Ordinary slices work at any
alignment, with no extra bytes required beyond the slice.

## Combine separately processed chunks

Use `combine` when you already have each piece's finalized checksum and need the checksum of the
pieces in sequence. Supply the exact byte length of the **second** piece. This works even after
you have released both original buffers.

```zig
const std = @import("std");
const adler32 = @import("wingman").adler32;

test "combine checksums and reuse a fixed right-hand length" {
    const prefix = adler32.hash("Wiki");
    const ending = "pedia";
    const joined = adler32.combine(prefix, adler32.hash(ending), ending.len);
    try std.testing.expectEqual(@as(u32, 0x11e60398), joined);

    const operator = adler32.CombineOperator.forLength(ending.len);
    try std.testing.expectEqual(joined, operator.apply(prefix, adler32.hash(ending)));
    try std.testing.expectEqual(
        adler32.hash("Wikimedia"),
        operator.apply(prefix, adler32.hash("media")),
    );
}
```

Both endings contain five bytes, so the same operator works with either checksum. To combine more
than two pieces, use the result so far as `first` each time and pass the length of the next piece.
An empty piece has length zero and checksum one.

## Numeric result and byte order

The result is a `u32` value. If a format stores that value in four consecutive bytes, use the
format's byte order. Zlib puts the most significant byte first, an order called big-endian.

```zig
const std = @import("std");
const adler32 = @import("wingman").adler32;

test "write the checksum in zlib trailer order" {
    var trailer: [4]u8 = undefined;
    std.mem.writeInt(u32, &trailer, adler32.hash("123456789"), .big);
    try std.testing.expectEqual([4]u8{ 0x09, 0x1e, 0x01, 0xde }, trailer);
}
```

## API reference

| API | Contract |
| --- | --- |
| `hash(bytes)` | Returns a complete checksum, with a result of 1 for zero bytes. |
| `Hasher`, `Hasher.init()` | Eight-byte value. Start a new stream or copy an existing state. Keep updates to a shared instance serialized. |
| `Hasher.update(bytes)` | Adds the offered bytes to this state. An empty update leaves the state as it was. |
| `Hasher.final()` | Returns a `u32` with `first` in the low 16 bits and `second` in the high 16 bits. The state remains usable for updates. |
| `Hasher.first`, `Hasher.second` | The running byte sum (starting at one) and the sum of its successive values. Each is reduced to 0 through 65,520. If you supply the sums yourself, keep that range. |
| `combine(first, second, second_length)` | Takes two finalized checksums in concatenation order and the second piece's length in bytes. The length accepts the full `u64` range. |
| `CombineOperator.forLength(second_length)`, `CombineOperator.apply(first, second)` | Prepare and reuse the same combination for any two valid checksums whose second piece has the selected length. Copies of the operator can be shared. |
| `CombineOperator.length_mod` | Holds the second length's remainder after division by 65,521. This four-byte operator keeps only that remainder. Construct it with `forLength`. |

These operations allocate nothing and have no recoverable error return. The caller supplies
readable slices, valid sums, and matching lengths and checksums.

## How the calculation works

Start with the two sums at 1 and 0. Add each byte to the first sum, then add the new first sum to
the second. Keep the remainder after dividing each sum by 65,521. The second sum gives earlier
bytes more weight. In a three-byte input, the first byte contributes to three successive sums and
the last byte contributes to one. This is how the calculation accounts for the input order.

The implementation uses that weighting to process blocks of bytes together. For a block of
`n` bytes, add their sum to `first`. Add `n` times the incoming `first` and the contribution of
the bytes with weights `n, n - 1, …, 1` to `second`. The vector paths can accumulate those
contributions independently, then add them together. For complete inputs shorter than 16 bytes,
the fixed initial sums and the input length permit a scalar calculation without reduction.

The delayed reduction fits both sums in `u32` for up to 5,552 bytes with reduced incoming sums.
Some vector paths reduce sooner to stay within signed 16-bit multiply inputs. The build target's
CPU features choose between portable columns, x86 SSE2/AVX2, and byte dot products on supported
x86 targets. All paths honor the same slice boundaries and result. [Implementation](../src/adler32.zig).

The tests compare independent checksum values and a scalar implementation, exercise fragmented
input, alignment and maximal reduced state, and check reads at protected page boundaries on Linux.
A repeated-byte formula checks combinations across the full `u64` length range. [RFC 1950, §2.2
and §8](https://www.rfc-editor.org/rfc/rfc1950.html).
