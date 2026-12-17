# BLAKE3 compression API

A BLAKE3 tree builder compresses message blocks into intermediate values, combines pairs of
children, and generates output at the root. `@import("wingman").blake3.compression` supplies
those operations. Callers supply the tree order, flags, counters, and storage. For hashing a
complete buffer, stream, or keyed message, start with the [BLAKE3 guide](blake3.md).

## Words, counters, and flags

| API | Meaning |
| --- | --- |
| `Cv` | `[8]u32` in algorithm order. A chaining value carries an intermediate node's result to the next compression. |
| `Block` | `[16]u32` in algorithm order, representing a 64-byte message block. |
| `iv` | Initial `Cv` for unkeyed hashing or for the derivation-context phase. |
| `flags` | The bit masks below. Combine the flags that apply to a block with bitwise OR. |
| `Kernel` | `.scalar` mixes one block with scalar words. `.row` uses four-word vectors for the independent mixes within one block. |
| `preferred` | Build-selected single-block kernel. It is `.row` on x86-64 and AArch64 and `.scalar` elsewhere. |
| `max_lanes` | Native width for batches of independent messages on the build target. A value of one means there is no native column batch. |
| `MessageWorkspace(lanes)` | Caller-owned scratch type for lanes 4, 8, or 16. Its `words` field has one vector per block word. Leave the scratch undefined before use and read results from the output argument. |

BLAKE3 reads input words and writes output words in little-endian byte order. `Block` and
`Cv` themselves hold numeric Zig integers. Use the byte helpers when entering or leaving the
word representation. [BLAKE3 specification](https://github.com/BLAKE3-team/BLAKE3-specs/blob/ac784c9f22a48327782f042ec2f4d8126b3b1744/blake3.tex).

| Flag | Value | Use |
| --- | --- | --- |
| `flags.chunk_start` | 1 | First block in a chunk. |
| `flags.chunk_end` | 2 | Last block in a chunk. Empty input uses both start and end. |
| `flags.parent` | 4 | A parent block containing two ordered child chaining values. |
| `flags.root` | 8 | Produces digest or extended-output words from the root. |
| `flags.keyed` | 16 | Keyed hashing with the supplied key words. |
| `flags.derive_context` | 32 | Hashes the application context to obtain a context key. |
| `flags.derive_material` | 64 | Hashes key material with the context-derived key. |

Use mode zero for an unkeyed hash. Combine the selected mode with the block's position flags.
A chunk's blocks share their zero-based chunk index as the counter. For an interior parent,
use counter zero and a 64-byte block of the left child followed by the right child. The root's
counter is the index of the 64-byte output block, beginning at zero for the default digest.
Keep the last block or pair of child values until you know the node's role. Root compression
needs those inputs and the root flag.

## Single-block operations

| API | Contract |
| --- | --- |
| `loadBlock(bytes)` | Reads 0 to 64 input bytes as little-endian words. Pads the rest of the block with zero bytes. Input may be unaligned. |
| `storeCv(cv, out)` | Writes eight words as exactly 32 little-endian bytes into `*[32]u8`. |
| `compress(kernel, cv, block, counter, length, block_flags)` | Runs one block with a compile-time kernel and returns all sixteen words. Supply the incoming chaining value, the correct counter and flags, and the meaningful byte count from 0 to 64. |
| `chaining(kernel, cv, block, counter, length, block_flags)` | Uses the same inputs as `compress` and returns the first eight words. An interior node uses these words as its chaining value. |

For a short unkeyed input such as `abc`, one block is both the start and end of the only
chunk. Apply all three position flags to produce root output. The first eight output words
give the default digest when written as bytes.

```zig
const std = @import("std");
const blake3 = @import("wingman").blake3;
const compression = blake3.compression;

test "produce the default digest from a single root block" {
    const input = "abc";
    const flags = compression.flags.chunk_start |
        compression.flags.chunk_end | compression.flags.root;
    const words = compression.compress(
        .scalar,
        compression.iv,
        compression.loadBlock(input),
        0,
        input.len,
        flags,
    );
    var digest: blake3.Digest = undefined;
    compression.storeCv(words[0..8].*, &digest);

    var state: blake3.ScalarHasher = undefined;
    try std.testing.expectEqual(try state.hash(input), digest);
}
```

## Chunk and parent batches

A *chunk* is 1024 input bytes. Chunk calls take whole chunks and produce non-root chaining
values in original input order. Parent calls take ordered pairs of existing chaining values
and produce interior parents. The batch functions add the chunk or parent flags themselves.
Pass the mode bits in `mode` and supply the corresponding initial or key words in `key`.

Many-item pointers rely on the caller to supply the full extents. Chunk counters are zero-based,
and the last chunk index in a call must fit in `u64`. Keep scratch disjoint from input and output.
Chunk input and output must also be disjoint. Parent input and output can overlap even at offsets
that span part of a chaining value, provided the pointers meet the type alignment.

| API | Shape | Scratch |
| --- | --- | --- |
| `chunks(lanes, key, input, counter, mode, messages, out)` | Exactly `lanes * 1024` bytes to `lanes` chaining values. Compile-time lanes are 4, 8, or 16. | One `MessageWorkspace(lanes)`. |
| `pairChunks(key, input, counter, mode, out)` | Exactly 2048 bytes to two chaining values. Uses paired row vectors. | Only the supplied output. |
| `parents(lanes, key, input, mode, messages, out)` | Exactly `lanes * 2` children to `lanes` parents, for lanes 4, 8, or 16. | One `MessageWorkspace(lanes)`. |
| `batchChunks(key, input, counter, mode, count, messages, out)` | `count * 1024` bytes to `count` chaining values. Count is a power of two and at least two. | A separate `[256]u32` aligned to 64 bytes. |
| `batchParents(key, input, mode, count, messages, out)` | `count * 2` children to `count` parents. Count is a positive power of two. | A separate `[256]u32` aligned to 64 bytes. |

The `batch` calls choose the width based on the target and size. Their scratch can start
undefined and may be reused between calls. Supply the array even for sizes that select a smaller
kernel. When reducing parents with overlapping buffers, each output still corresponds to the
child pair at the same index in the original input.

The following example reduces four full chunks to two parents in place. It keeps those two
parents for root compression and compares the digest to the high-level API.

```zig
const std = @import("std");
const blake3 = @import("wingman").blake3;
const compression = blake3.compression;

test "reduce four chunk values to a root" {
    const input: [4 * 1024]u8 = @splat(7);
    var scratch: [256]u32 align(64) = undefined;
    var nodes: [4]compression.Cv = undefined;

    compression.batchChunks(compression.iv, &input, 0, 0, 4, &scratch, &nodes);
    compression.batchParents(compression.iv, &nodes, 0, 2, &scratch, &nodes);
    const root = compression.chaining(
        compression.preferred,
        compression.iv,
        nodes[0] ++ nodes[1],
        0,
        64,
        compression.flags.parent | compression.flags.root,
    );
    var digest: blake3.Digest = undefined;
    compression.storeCv(root, &digest);

    var state: blake3.ScalarHasher = undefined;
    try std.testing.expectEqual(try state.hash(&input), digest);
}
```

## Kernel selection

Row vectors distribute the mixes within a block across four lanes. A chunk or parent batch
instead places the same word of independent messages into each vector, so it can advance
several nodes at once. The scratch array holds this transposed layout or temporary records used
by the selected kernel.

On x86-64, the native batch width is four by default, eight with AVX2, and sixteen with
AVX-512F and AVX-512VL. Native AArch64 uses four lanes. These choices are made at compile time.
Explicit fixed-width batches can be lowered to narrower instructions on the build target.
The library's tests compare scalar output, batch output, counter carry, and overlapping parent
reductions. [Compression implementation](../src/blake3/compression.zig).
