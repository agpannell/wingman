# BLAKE3

BLAKE3 produces a cryptographic digest, a short sequence of bytes computed from the input.
Use an unkeyed digest to identify content or check it against a trusted value. Keyed hashing
produces an authentication tag with a shared secret key. Key derivation uses existing key
material to produce a key for a specific application purpose. The ordinary output is 32 bytes,
and each mode also supports longer output.

Use the [named Wingman dependency](../README.md#use-it-in-a-project) with Zig 0.17.0 to run the
tests below. From the checkout, run `zig build blake3-example` to hash `abc` and read a range of
extended output. Pass your own input with `zig build blake3-example -- "your text"`.
[Runnable example](../examples/blake3.zig).

## Complete buffers and incremental input

Call `hash` on a caller-owned `Hasher` to hash a complete buffer in unkeyed mode. It replaces any
previous stream, and the resulting state represents the buffer you just hashed. For input that
arrives in pieces, call `reset` to begin a stream, then call `update` on each piece in order.

A call to `final` reads a snapshot of the current digest. You can read it again or keep adding
input. The result is already a byte array. Use hexadecimal when you want to display those bytes.

```zig
const std = @import("std");
const blake3 = @import("wingman").blake3;

test "hash a complete buffer and continue after a snapshot" {
    var state: blake3.Hasher = undefined;
    const complete = try state.hash("abc");
    const hex = std.fmt.bytesToHex(complete, .lower);
    try std.testing.expectEqualStrings(
        "6437b3ac38465133ffb63b75273a8db548c558465d79db03fd359c6cd5bd9d85",
        &hex,
    );

    state.reset();
    try state.update("a");
    const prefix = state.final();
    try std.testing.expectEqual(prefix, state.final());
    try state.update("bc");
    try std.testing.expectEqual(complete, state.final());
}
```

Update boundaries are only a way to deliver input. Updating with `"ab"` followed by `"c"`
hashes the same sequence as updating with `"a"` followed by `"bc"`. When the division into fields
matters, encode the field lengths or use the framing defined by your format.

### State and storage

`Hasher` selects compression kernels from the compile-time target. `ScalarHasher` exposes the same
methods with scalar compression. Both are value types with scratch inside. Initialize the state
where you intend to use it to avoid copying that scratch. If you reserve storage yourself, use
the chosen type's `@sizeOf` and `@alignOf` for your build. A typed stack variable or an allocation
from your allocator can provide the storage.

Keep the state and the supplied input and output regions disjoint during a call. Input may have
any alignment and needs to stay readable only during the call. The state copies the bytes it
needs for later updates. A returned digest or a written output range can outlive the state.
Serialize mutations and take snapshots between writes.

An initialized state can move or be copied between calls. A copy can extend the same prefix
independently and includes any retained key-derived state. The hashing API allocates nothing
and has no destructor. If you allocated the state, release it through the allocator you used.
[Erasing retained state](#erasing-retained-state).

## Choose a mode

Each mode uses the same `update`, `final`, and `finalizeSeek` calls after initialization.

| Initialization | Bytes passed to `update` | Result |
| --- | --- | --- |
| `reset()` | Content | Unkeyed digest. Compare it to a trusted digest to check integrity. |
| `resetKeyed(key)` | Message | Authentication tag under a shared 32-byte secret key. |
| `try resetDerive(context)` | Existing key material | Derived key for the purpose named by the context. |

### Keyed hashing

`resetKeyed` takes the key by value and copies it into the state. Append the exact message
bytes and read the tag with `final`. Use your protocol's tag length and verification rules.
In this example the key is fixed so the test can check a known tag.
[BLAKE3 keyed mode](https://github.com/BLAKE3-team/BLAKE3/blob/f55849f89cd85083c1c9daa2c5de20766f309c00/README.md#the-blake3-crate).

```zig
const std = @import("std");
const blake3 = @import("wingman").blake3;

test "compute a keyed tag from two fragments" {
    const test_key: [blake3.key_length]u8 = @splat(0x42);
    var state: blake3.Hasher = undefined;
    state.resetKeyed(test_key);
    defer state.clear();
    try state.update("authenticated ");
    try state.update("bytes");

    const hex = std.fmt.bytesToHex(state.final(), .lower);
    try std.testing.expectEqualStrings(
        "e4314d8fa82d5b45b2704d3a8b8c7e50d704213b79cccf42afcaf5ca685c330e",
        &hex,
    );
}
```

### Key derivation

A *context* is a public label for one purpose. Choose a fixed, globally unique label that names
your application and that purpose. Use a different label for each purpose that needs its own key.
`resetDerive` reads the label during the call and retains the context-derived words. Pass the
actual key material to `update` afterward. The material needs sufficient entropy. Password-based
keys need a password-hardening function. The example uses a one-byte official test vector.
[BLAKE3 derivation mode and context requirements](https://github.com/BLAKE3-team/BLAKE3-specs/blob/ac784c9f22a48327782f042ec2f4d8126b3b1744/blake3.tex).

```zig
const std = @import("std");
const blake3 = @import("wingman").blake3;

test "derive a key from material under a context" {
    const test_material = [_]u8{0};
    var state: blake3.Hasher = undefined;
    const derived = blk: {
        defer state.clear();
        try state.resetDerive("BLAKE3 2019-12-27 16:29:52 test vectors context");
        try state.update(&test_material);
        break :blk state.final();
    };

    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&state), 0));
    const hex = std.fmt.bytesToHex(derived, .lower);
    try std.testing.expectEqualStrings(
        "b3e2e340a117a499c6cf2398a19ee0d29cca2bb7404c73063382693bf66cb06c",
        &hex,
    );
}
```

### Erasing retained state

Call `clear` when you are finished with sensitive state. It uses volatile stores to zero the
entire reservation, including padding and scratch. Clear each sensitive copy separately. Use
a reset method or `hash` to initialize the cleared state before updating or reading it.

Resetting starts a new stream and may leave old scratch bytes in its reservation. Before
releasing sensitive storage through an allocator, clear it explicitly. The original key,
material, copied output, and any other copies you made are separate storage under your control.

## Extended output and limits

`finalizeSeek(offset, out)` reads bytes starting at a zero-based byte offset. The length of
`out` determines how many bytes to write. The first 32 bytes match `final()`. Every call selects
a range independently, and the state can still accept input afterward.

```zig
const std = @import("std");
const blake3 = @import("wingman").blake3;

test "read a range across the 64-byte output boundary" {
    var state: blake3.Hasher = undefined;
    const digest = try state.hash("abc");
    var extended: [96]u8 = undefined;
    try state.finalizeSeek(0, &extended);
    var selected: [40]u8 = undefined;
    try state.finalizeSeek(31, &selected);
    try std.testing.expectEqualSlices(u8, &digest, extended[0..blake3.digest_length]);
    try std.testing.expectEqualSlices(u8, extended[31..71], &selected);
}
```

Input length and the exclusive end of the output range must fit in a `u64`. A rejected update
leaves the previous stream intact. A rejected output range leaves `out` untouched. An empty
output slice is allowed. `hash` and `resetDerive` start replacing the previous stream before
admitting the new input or context.

## Explicit parallel updates

`updateParallel` appends to the same stream as `update`. Supply a `std.Io` provider and reserve
one `ParallelWorkspace` per potential participant, including the calling thread. The provider
may run submitted jobs inline. It owns any scheduling resources or allocations. Ordinary
`update` runs on the calling thread.

Each scheduling round chooses a power-of-two group of participants with equal-size,
chunk-aligned jobs. One runs in the caller and the others may be submitted. A small update,
insufficient workspaces, or input that lacks a large enough aligned region uses ordinary
hashing for that portion. `ParallelOptions` supplies thresholds in bytes.

```zig
const std = @import("std");
const builtin = @import("builtin");
const blake3 = @import("wingman").blake3;

test "append a parallel update" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var provider = std.Io.Threaded.init(allocator, .{ .async_limit = .limited(3) });
    defer provider.deinit();
    const bytes = try allocator.alloc(u8, 256 * 1024);
    defer allocator.free(bytes);
    for (bytes, 0..) |*byte, i| byte.* = @truncate(i % 251);
    var workspaces: [4]blake3.ParallelWorkspace = undefined;
    defer for (&workspaces) |*workspace| workspace.clear();

    var state: blake3.Hasher = undefined;
    state.reset();
    defer state.clear();
    try state.updateParallel(provider.io(), bytes, &workspaces, .{});

    var expected: blake3.Digest = undefined;
    std.crypto.hash.Blake3.hash(bytes, &expected, .{});
    try std.testing.expectEqual(expected, state.final());
}
```

Keep the provider available and the state, input, and workspaces separate and stable until the
call returns. The hasher combines the jobs' results in input order and joins every submitted
job before returning, including on cancellation. Participating workspaces then have empty
input slices. Entries never used by the call retain their previous contents.

`SizeOverflow` leaves the state and scratch intact and occurs before jobs are submitted.
`Canceled` can leave part of the update applied. Reset before reuse. Key-derived values can
remain in the workspaces, so clear each sensitive reservation after the call.

## API reference

`blake3.digest_length` and `blake3.key_length` are both 32 bytes. A `blake3.Digest` is
`[blake3.digest_length]u8`. `Hasher` and `ScalarHasher` share the following method contracts.

| Method | Contract |
| --- | --- |
| `hash(bytes)` | Replaces the current stream with an unkeyed hash of a whole slice and returns a digest copy. Later updates can extend the new stream. |
| `reset()` | Starts an empty unkeyed stream in existing or undefined storage. |
| `resetKeyed(key)` | Starts an empty keyed stream, copying the supplied `[key_length]u8`. |
| `resetDerive(context)` | Reads the context immediately and starts a stream for key material with the derived context key. |
| `update(input)` | Appends the byte slice to the current stream. |
| `updateParallel(io, input, workspaces, options)` | Appends the byte slice, using the provider and participant scratch for eligible subtrees. |
| `final()` | Returns the default digest by value. Later updates continue the same stream. |
| `finalizeSeek(offset, out)` | Fills the supplied slice from the selected byte offset. The stream remains ready for more input. |
| `clear()` | Zeros the entire state reservation. Initialize again before reading or extending the stream. |

| Error set | Cases |
| --- | --- |
| `blake3.Error` | `SizeOverflow` for an input length or exclusive output endpoint outside the `u64` range. |
| `blake3.ParallelError` | `SizeOverflow` plus the provider's `Canceled`. After cancellation, reset the state before reusing it. |

### Parallel configuration and storage

- `ParallelOptions.minimum_bytes` defaults to 256 KiB of input per update. A smaller update
  takes the ordinary path.
- `ParallelOptions.minimum_job_bytes` defaults to 64 KiB per participant. The job minimum
  rounds up to a whole 1024-byte chunk, with a floor of two chunks per participant.
- `ParallelWorkspace` is the caller-owned scratch for one participant. It can start undefined.
  `ParallelWorkspace.clear()` zeros the whole reservation. A later update initializes the
  entries it uses.

The workspace fields are managed by `updateParallel`. `key` and `mode` carry the copied job
configuration. `input` and `counter` hold borrowed job bytes and their first chunk index.
`result` contains the two ordered child chaining values. `batch` holds temporary tree values
and `messages` holds aligned compression scratch.

### Hasher fields

Both state types manage their fields through their methods. `key` and `mode` hold the current
hashing configuration. `chunk` holds the active chunk, including copied pending bytes.
`total_bytes` counts accepted input. `stack` holds completed subtrees and `stack_len` measures
its active prefix in chaining values. `batch` and `messages` are compression scratch.

## How the tree works

BLAKE3 hashes 1024-byte chunks built from 64-byte blocks. An internal result called a *chaining
value* carries one part of the calculation forward. Pairs of chunk results form parent nodes
until one root represents the whole input. The hasher keeps the last block or the final pair
of children available, because root output uses a distinct flag and a counter for each 64-byte
output block. That is how a snapshot can read an output range without changing the input state.

`blake3.compression` exposes block and tree operations for callers who manage the counters,
flags, memory, and tree themselves. It includes single-block kernels and batches that process
independent chunks or parent nodes. [Compression reference](blake3-compression.md).

The tests use official vectors for unkeyed, keyed, and derive modes, covering 35 input lengths
and 131 output bytes per mode. They also check scalar and target kernels, seek ranges, overlap,
clearing, parallel cancellation, and protected input/output boundaries on Linux.
[BLAKE3 specification](https://github.com/BLAKE3-team/BLAKE3-specs/blob/ac784c9f22a48327782f042ec2f4d8126b3b1744/blake3.tex).

The [official vectors](https://github.com/BLAKE3-team/BLAKE3/blob/f55849f89cd85083c1c9daa2c5de20766f309c00/test_vectors/test_vectors.json)
carry a CC0 1.0 dedication, recorded beside the embedded data. Wingman's implementation is
covered by the package's [MIT license](../LICENSE).
