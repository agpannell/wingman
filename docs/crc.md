# CRC family

A cyclic redundancy check (CRC) is a short number computed from bytes. Save it with the data and
compute it again after reading the data. If the values differ, the data or the saved checksum has
changed. Different inputs can produce the same CRC, so use it to detect accidental changes.

## Choose a CRC

Start with the algorithm named by the file format or protocol. Check the full name because two
algorithms can produce integers of the same size and calculate different values. The types below
are available under `@import("wingman").crc`.

| Type | Use | Result | Check of `123456789` |
| --- | --- | --- | --- |
| `Crc32IsoHdlc` | IEEE CRC-32 for gzip and PNG | `u32` | `0xcbf43926` |
| `Crc32Iscsi` | CRC-32C, also called Castagnoli, for iSCSI | `u32` | `0xe3069283` |
| `Crc16Genibus` | CRC-16/GENIBUS fields, such as Basis and RFID checks using that variant | `u16` | `0xd64e` |
| `Crc64Xz` | CRC-64 checks in XZ | `u64` | `0x995dc9bbdf1939fa` |

Each type supports the same operations. The examples use `Crc32IsoHdlc`. Use the type and
integer width specified by your format.
[Basis checksum specification](https://github.com/BinomialLLC/basis_universal/wiki/.basis-File-Format-and-ETC1S-Texture-Video-Specification#50-crc-16-function).

Set up the [named Wingman dependency](../README.md#use-it-in-a-project) with Zig 0.17.0 to run
the tests below in your project. From the checkout, run `zig build crc-example` to see all four
check values and the encoded IEEE checksum bytes. Pass your own input with
`zig build crc-example -- "your text"`. [Runnable example](../examples/crc.zig).

## Complete and incremental input

Use `hash` when you have all the bytes in a single slice. When input arrives in pieces, call
`init()` and then call `update` with the pieces in their original order. `final` reads the checksum
so far and leaves the state ready for more bytes.

```zig
const std = @import("std");
const Crc32IsoHdlc = @import("wingman").crc.Crc32IsoHdlc;

test "check a complete buffer and continue after a snapshot" {
    const expected: u32 = 0xcbf43926;
    try std.testing.expectEqual(expected, Crc32IsoHdlc.hash("123456789"));

    var state = Crc32IsoHdlc.init();
    state.update("1234");
    const prefix = state.final();
    state.update("56789");

    try std.testing.expectEqual(Crc32IsoHdlc.hash("1234"), prefix);
    try std.testing.expectEqual(expected, state.final());
}
```

Each input slice only needs to stay readable during its call. The code reads exactly the bytes
you supply, with any alignment or length. Copy a state to try different endings after the
same prefix, or assign `init()` to start a new sequence. Use one writer at a time if you share
a mutable state.

## Format coverage and byte order

A format defines both the bytes included in the CRC and the order of the bytes that store the
result. For example, the same IEEE calculation supplies both PNG and gzip fields. PNG covers
encoded chunk data. The gzip trailer covers the original bytes after decompression.
[PNG chunk layout](https://www.w3.org/TR/2025/REC-png-3-20250624/#5Chunk-layout) ·
[gzip member format](https://www.rfc-editor.org/rfc/rfc1952.html#section-2.3.1).

| Field | Bytes to pass to the CRC | How to store the result |
| --- | --- | --- |
| PNG chunk CRC | The four-byte chunk type followed by its data | Four bytes, most significant first (big-endian) |
| gzip trailer CRC | The uncompressed content of one member | Four bytes, least significant first (little-endian) |
| Optional gzip header CRC (`FHCRC`) | The gzip header bytes before the checksum field | The low 16 bits of the IEEE result, stored little-endian |

For a PNG chunk with data, update the state with the four-byte type and then with the data.
PNG's final `IEND` chunk has no data, so the CRC covers just its type. To read the field, use
`std.mem.readInt` with the same byte order and compare the value to the CRC you compute.

```zig
const std = @import("std");
const Crc32IsoHdlc = @import("wingman").crc.Crc32IsoHdlc;

test "write the CRC for a PNG end chunk" {
    var field: [4]u8 = undefined;
    std.mem.writeInt(u32, &field, Crc32IsoHdlc.hash("IEND"), .big);
    try std.testing.expectEqual([4]u8{ 0xae, 0x42, 0x60, 0x82 }, field);
}
```

CRC gives you a checksum of the bytes you selected. For parsing and validating full containers,
use the [PNG guide](png.md) or the [gzip guide](gzip.md).

## Combine separately processed chunks

Use `combine` when you already have the finalized checksums of two sequences. Pass them in input
order and supply the byte length of the **second** sequence. You can release the original buffers
before combining.

```zig
const std = @import("std");
const Crc32IsoHdlc = @import("wingman").crc.Crc32IsoHdlc;

test "join independently processed chunks" {
    const suffix = "56789";
    const first = Crc32IsoHdlc.hash("1234");
    const second = Crc32IsoHdlc.hash(suffix);
    const joined = Crc32IsoHdlc.combine(first, second, suffix.len);
    try std.testing.expectEqual(@as(u32, 0xcbf43926), joined);
}
```

For equally sized chunks, prepare a `CombineOperator` once. For each new chunk, pass the combined
checksum so far as the first argument and the new chunk's finalized checksum as the second.

```zig
const std = @import("std");
const Crc32IsoHdlc = @import("wingman").crc.Crc32IsoHdlc;

test "combine a sequence of three-byte chunks" {
    const operator = Crc32IsoHdlc.CombineOperator.forLength(3);
    var result: u32 = 0;
    for ([_][]const u8{ "123", "456", "789" }) |chunk| {
        result = operator.apply(result, Crc32IsoHdlc.hash(chunk));
    }
    try std.testing.expectEqual(@as(u32, 0xcbf43926), result);
}
```

If the last chunk is shorter, call `combine` with its actual length or prepare another operator.
An empty sequence has length zero and checksum zero. Both `combine` and `forLength` take the full
`u64` length range, even on a target with smaller addresses.

## API reference

Use these members on any of the four named types. A state and its operator each contain one
integer of the variant's result type. The operations allocate nothing and return no errors.

| API | Contract |
| --- | --- |
| `init()` | Returns a fresh streaming state whose checksum is zero. Assign it to start a new sequence. |
| `update(bytes)` | Appends the supplied `[]const u8` to the sequence. An empty slice leaves the state as it was. |
| `final()` | Returns the checksum of all bytes supplied so far. You can keep updating the state. |
| `hash(bytes)` | Returns the checksum of a complete `[]const u8`, including zero for an empty slice. |
| `remainder` | Holds the running residue before the final XOR, which flips every bit. Use `init()` or a copy of a valid state to supply the running value. |
| `combine(first, second, second_length)` | Joins finalized checksums of the same variant. Supply the exact second length in bytes. |
| `CombineOperator`, `CombineOperator.forLength(second_length)` | Prepare a reusable operator for an exact second length in bytes. Copies can be shared across threads. |
| `CombineOperator.apply(first, second)` | Joins finalized checksums of the same variant. The second sequence must have the length used to prepare the operator. |
| `CombineOperator.factor` | Stores the polynomial advance for the chosen length. Construct it with `forLength`. See its representation below. |

The caller supplies readable slices and matching checksums and lengths. Treat `remainder` as
running state and use `final` when you need the value to compare, store or combine.

### Algorithm parameters and representation

The polynomial, also called the generator, determines the remainder as each input bit is
processed. The table gives the normal polynomial with its leading term omitted.
Reflection describes the bit orientation of the calculation. It is separate from the order of
the bytes in a stored field.

| Type | Normal polynomial | Initial remainder and final XOR | Reflect input and output |
| --- | --- | --- | --- |
| `Crc32IsoHdlc` | `0x04c11db7` | `0xffffffff` | Yes |
| `Crc32Iscsi` | `0x1edc6f41` | `0xffffffff` | Yes |
| `Crc16Genibus` | `0x1021` | `0xffff` | No |
| `Crc64Xz` | `0x42f0e1eba9ea3693` | `0xffffffffffffffff` | Yes |

For example, a reflected variant processes a byte from its least significant bit in the
bit-by-bit calculation. GENIBUS starts from the most significant bit. The complete parameter
set distinguishes CRC-64/XZ from CRC-64/ECMA-182, which uses the same generator.
[CRC catalogue for 16-bit variants](https://reveng.sourceforge.io/crc-catalogue/16.htm#crc.cat.crc-16-genibus) ·
[CRC catalogue for wider variants](https://reveng.sourceforge.io/crc-catalogue/17plus.htm).

`CombineOperator.factor` stores `x^(8*n)` modulo the generator for a second sequence of
`n` bytes. IEEE uses reflected coefficients, so bit `31-i` represents `x^i` and the zero-byte
factor is `0x80000000`. The other variants store normal coefficients, so bit `i` represents
`x^i` and their zero-byte factor is one. The operator prepares this value from the length and
applies it to a finalized checksum.

## How the calculation works

Read the bits as polynomial coefficients, where each bit selects a power of `x`. Adding these
polynomials is XOR, with no carries. Dividing by the generator leaves a remainder that fits the
CRC width. As bytes arrive, the calculator updates that remainder. After the last byte, it
flips all bits to produce the finalized checksum for these four variants.

The portable path precomputes eight tables. For each eight-byte block, the tables account for
the position of each byte, and XOR joins the eight results. Folding does the same kind of
positional calculation on larger blocks. Carryless multiply advances each block's contribution
to its place in the stream. The code joins the contributions and reduces them to the CRC width.

To combine checksums, advance the first checksum by the size of the second sequence, then XOR
in the second checksum. The equal initial and final masks cancel in this calculation. Powers of
the one-byte advance are squared to cover one, two, four, and successively doubled byte counts.
Using the byte count directly handles all 64 length bits without a bytes-to-bits overflow.

## Target selection and validation

The build target selects CPU-specific instructions. Every path returns the same checksum for
its variant, and the binary needs the CPU features used at build time.

| IEEE target features | Implementation |
| --- | --- |
| x86 SSE2 + PCLMUL | 128-bit folding. SSSE3 also enables shuffled tails. |
| x86 PCLMUL + VPCLMUL + AVX2 | 256-bit folding |
| x86 PCLMUL + VPCLMUL + AVX-512F | 512-bit folding |
| AArch64 AES + NEON | 128-bit PMULL folding with byte normalization on big-endian targets |
| AArch64 CRC | IEEE CRC instructions for short spans and scalar tails |

CRC-32C uses x86-64 CRC32 or little-endian AArch64 CRC32C instructions when available. Three
independent chains calculate bulk spans, and polynomial skips align the results for XOR.
The x86 spans are 4 KiB, 1 KiB and 256 bytes, with three 4 KiB advance tables. AArch64 uses
256-byte spans and one 4 KiB table. These are shared read-only tables. CRC-64/XZ uses 128-bit
carryless folding with eight chains for bulk input on x86 with SSE2 and PCLMUL or little-endian
AArch64 with AES and NEON. The accelerated paths use LLVM. Other targets use the portable
tables, which also implement all GENIBUS calculations. [CRC sources](../src/crc/).

The tests compare known checksums and independent bitwise calculations, exercise snapshots and
unaligned fragments, and validate Linux page boundaries. Separate matrix tests check combination
for each of the 64 length bits and the maximum `u64` byte length.

[iSCSI digest calculation](https://www.rfc-editor.org/rfc/rfc7143.html#section-13.1) ·
[XZ check algorithms](https://tukaani.org/xz/xz-file-format.txt).
