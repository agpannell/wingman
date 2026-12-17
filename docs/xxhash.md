# xxHash

A hash turns a sequence of bytes into an integer, called a digest. Use xxHash to find candidates
in a lookup table, identify cached data, or calculate a checksum required by a file format.
Different inputs can produce the same digest. Compare the original keys if equality matters.
xxHash is a family of noncryptographic hashes.

## Choose a variant

Start with the exact algorithm required by the file format or application. The result width alone
can be ambiguous. For example, XXH64 and XXH3-64 each return a 64-bit integer and use different
calculations. Import these types from `@import("wingman").xxhash`.

| Type | Algorithm | Result | Seed |
| --- | --- | --- | --- |
| `Xxh32` | XXH32 | `u32` | `u32` |
| `Xxh64` | XXH64 | `u64` | `u64` |
| `Xxh3_64` | XXH3-64 | `u64` | `u64` |
| `Xxh3_128` | XXH3-128, also called XXH128 | `u128` | `u64` |

A *seed* is an integer that changes how the input is mixed. To recompute a digest, use the same
variant, configuration, and input bytes. Seed zero is the default. Both XXH3 variants also accept
a custom sequence of mixing bytes called a *secret*.

Set up the [named Wingman dependency](../README.md#use-it-in-a-project) with Zig 0.17.0 to run
the tests below in your project. From the checkout, run `zig build xxhash-example` to print
the digests of `abc` and check seeded and custom-secret streams. Pass your own text with
`zig build xxhash-example -- "your text"`. [Runnable example](../examples/xxhash.zig).

## Complete buffers

Use `hash(bytes)` for seed zero or `hashSeeded(seed, bytes)` for another seed. All four types
accept the exact slice, including empty input and input at any alignment. The call borrows the
slice until it returns, and the digest is an independent value.

```zig
const std = @import("std");
const xxhash = @import("wingman").xxhash;

test "hash the same bytes with each variant" {
    try std.testing.expectEqual(@as(u32, 0x32d153ff), xxhash.Xxh32.hash("abc"));
    try std.testing.expectEqual(@as(u64, 0x44bc2cf5ad770999), xxhash.Xxh64.hash("abc"));
    try std.testing.expectEqual(@as(u64, 0x78af5f94892f3950), xxhash.Xxh3_64.hash("abc"));
    try std.testing.expectEqual(
        @as(u128, 0x06b05ab6733a618578af5f94892f3950),
        xxhash.Xxh3_128.hash("abc"),
    );
}
```

## Incremental input

Keep a state when input arrives in pieces. For XXH32 or XXH64, `init(seed)` returns a new state.
All four types accept `reset(seed)` on existing or uninitialized storage. For example,
declare `var state: xxhash.Xxh3_64 = undefined;` and call `state.reset(0)` before the first update.

Call `update` with each piece in input order. You can call `final` to read a snapshot while the
stream continues, or copy the state to hash different endings after the same prefix.

```zig
const std = @import("std");
const xxhash = @import("wingman").xxhash;

test "continue from a seeded snapshot and a copied prefix" {
    var state = xxhash.Xxh64.init(42);
    state.update("a");
    const prefix = state.final();
    var copy = state;
    state.update("bc");
    copy.update("d");

    try std.testing.expectEqual(xxhash.Xxh64.hashSeeded(42, "a"), prefix);
    try std.testing.expectEqual(xxhash.Xxh64.hashSeeded(42, "ad"), copy.final());
    try std.testing.expectEqual(@as(u64, 0x13c1d910702770e6), state.final());
}
```

Keep the input separate from the state during the update. The state copies any pending bytes
it needs. The input slice only needs to stay readable until the call returns. Serialize writes
to a shared state and read snapshots between them.

## XXH3 custom secrets

`Xxh3Options.mode` chooses one of two configurations. Use `.{ .seed = seed }` for an integer
seed, including zero, or `.{ .secret = secret }` for a byte slice. The secret must contain at
least `Xxh3Options.minimum_secret_length` bytes (136). Pass its full length. The selected input
length determines which portions the mix reads. Long input can use bytes beyond the first 192.
A secret parameter changes the digest mapping within the same noncryptographic hash.

Use `hashWithOptions(options, bytes)` to hash a whole slice. In custom-secret mode, the input
and secret are borrowed during the call and can overlap. Use `resetWithOptions(options)` to
start a stream. Keep a custom secret alive, unchanged, and separate from the state for as
long as that state or any copy uses it. A successful reset or the last use of a copy ends its
borrow. A seeded stream owns its derived bytes, so its state carries everything it needs
when copied or moved.

If a reset fails, the previous stream and its borrow stay in effect. A failed first reset
leaves the storage as it was. Initialize it successfully before using `update` or `final`.

```zig
const std = @import("std");
const xxhash = @import("wingman").xxhash;

test "continue a borrowed-secret stream after a rejected reset" {
    const secret: [137]u8 = @splat(0xa5);
    const options: xxhash.Xxh3Options = .{ .mode = .{ .secret = &secret } };
    const short_secret = secret[0 .. xxhash.Xxh3Options.minimum_secret_length - 1];
    var state: xxhash.Xxh3_128 = undefined;
    try state.resetWithOptions(options);
    state.update("a");
    const prefix = state.final();
    var copy = state;

    try std.testing.expectError(
        error.InvalidSecret,
        state.resetWithOptions(.{ .mode = .{ .secret = short_secret } }),
    );
    try std.testing.expectEqual(prefix, state.final());

    state.update("bc");
    const expected: u128 = 0x42d23058767a303ffd6e986c28fac4d3;
    try std.testing.expectEqual(expected, state.final());
    try std.testing.expectEqual(expected, try xxhash.Xxh3_128.hashWithOptions(options, "abc"));
    state.reset(0);

    // The original has released the secret. Its copy can still extend the prefix.
    copy.update("bc");
    try std.testing.expectEqual(expected, copy.final());
    copy.reset(0);
}
```

Each successful reset ends one state's borrow. Keep `secret` alive and unchanged
until the last copy has been reset or is no longer in use.

## Numeric results and byte order

The digest is an integer that stays the same across host byte orders. The upstream canonical
byte representation puts the most significant byte first (big-endian). For XXH3-128 this places
the high 64-bit word before the low word. Use `Xxh3_64` directly for the 64-bit variant. For
some inputs its digest differs from the low word of `Xxh3_128`.
[xxHash output specification](https://github.com/Cyan4973/xxHash/blob/v0.8.4/doc/xxhash_spec.md#xxh3-algorithm-overview).

```zig
const std = @import("std");
const xxhash = @import("wingman").xxhash;

test "write XXH3-128 in canonical byte order" {
    var canonical: [16]u8 = undefined;
    std.mem.writeInt(u128, &canonical, xxhash.Xxh3_128.hash("abc"), .big);
    const expected = [16]u8{
        0x06, 0xb0, 0x5a, 0xb6, 0x73, 0x3a, 0x61, 0x85,
        0x78, 0xaf, 0x5f, 0x94, 0x89, 0x2f, 0x39, 0x50,
    };
    try std.testing.expectEqualSlices(u8, &expected, &canonical);
}
```

When a file format defines the field, follow its byte order and bit selection. LZ4 stores its
block and content checks as seed-zero XXH32 in little-endian order. Zstandard stores the low
32 bits of seed-zero XXH64 as a little-endian content checksum.
[LZ4 frame format](https://github.com/lz4/lz4/blob/v1.10.0/doc/lz4_Frame_format.md) ·
[Zstandard frame format](https://www.rfc-editor.org/rfc/rfc8878.html#section-3.1.1).

## API reference

The types in [Choose a variant](#choose-a-variant) supply the result and seed widths for
the calls below. Both XXH3 types use the same options. The hash and state operations allocate
nothing and perform no I/O.

| API | Contract |
| --- | --- |
| `hash(bytes)` | Returns a digest of the complete slice with seed zero. |
| `hashSeeded(seed, bytes)` | Returns a complete digest using the supplied integer seed. |
| `init(seed)` | Returns a fresh XXH32 or XXH64 state. A zero-seed classic state can also be initialized with `.{}`. |
| `reset(seed)` | Starts a new seeded stream in the supplied state, including in undefined storage. Ends any previous secret borrow by that state. |
| `update(input)` | Appends a byte slice. Keep it readable and disjoint from the mutable state during the call. Empty input leaves the state as it was. |
| `final()` | Returns the digest of the bytes accepted so far. The value is independent of the state, and later calls can still update that state. |
| `hashWithOptions(options, bytes)` | XXH3 whole-buffer call. Accepts either options mode and validates a custom secret. |
| `resetWithOptions(options)` | Starts an XXH3 stream with the selected mode. For a custom secret, validates the length and separation from the destination before changing it. |

### XXH3 options and errors

| API | Contract |
| --- | --- |
| `Xxh3Options`, `Xxh3Options.mode` | Options shared by both widths. The `mode` field defaults to `.{ .seed = 0 }`. |
| `Xxh3Options.Mode` | A choice between `.seed`, which holds a `u64`, and `.secret`, which holds a borrowed `[]const u8`. |
| `Xxh3Options.minimum_secret_length` | `usize` constant giving the minimum secret length in bytes (136). |
| `Xxh3Options.Error` | `hashWithOptions` returns `InvalidSecret` when the secret is too short. |
| `Xxh3_64.ResetError`, `Xxh3_128.ResetError` | Returned by the respective `resetWithOptions`. `InvalidSecret` precedes the overlap check. `OverlappingStorage` means the secret overlaps any of the destination state's storage. Both errors preserve the entire destination. |

### State fields

The library manages these fields. Use the initializer or reset to start a sequence, `update`
to extend it, and `final` to read a digest.

| Fields | Role |
| --- | --- |
| `Xxh32.accumulators`, `Xxh64.accumulators` | Four running values that mix input in stripes of 16 or 32 bytes respectively. |
| `Xxh32.tail`, `Xxh64.tail`, and their `buffered` counts | Copied trailing bytes and the length of the active prefix in bytes. The count stays below the stripe size. |
| `Xxh32.total`, `Xxh64.total`, and their `striped` flags | Counts wrap modulo 2³² or 2⁶⁴ respectively. The flag records a processed stripe so wraparound leaves the long-input calculation selected. |
| `Xxh3_64.state`, `Xxh3_128.state` | Shared engine containing the 64-bit wraparound count, copied history and running mix, alongside the selected seed, inline derived bytes or borrowed secret slice. |

## How the calculation works

XXH32 and XXH64 process groups of bytes called stripes. They mix four running values, then
incorporate the tail bytes and length. A final round of mixing spreads changes in the input
across the bits of the digest.

XXH3 uses direct mixes for inputs through 240 bytes. For longer input it mixes 64-byte stripes
with overlapping windows of the secret. The seed-zero calculation uses the built-in secret.
For nonzero seeds the long-input mix uses derived bytes. Both XXH3 widths share the stripe
calculations, and the 128-bit result uses a second merge of the running values. Streaming copies
pending bytes and preserves enough of the previous stripe to build the final 64-byte mix across
a fragment boundary.
The wrapped 64-bit length selects the same finalization path as the reference calculation.

The build target selects instructions. Tests compare independent digests, exercise unaligned
and fragmented inputs, check protected page boundaries for the classic variants, and verify
reset and copy behavior. Synthetic state tests exercise the length wraps. The original design
is by Yann Collet and the xxHash contributors. [xxHash v0.8.4](https://github.com/Cyan4973/xxHash/tree/c87183a77d67f7d37e3d2d1b7eaac5e7c695e4f0).
