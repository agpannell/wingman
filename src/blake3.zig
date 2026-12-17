//! BLAKE3 hashes bytes into a 32-byte digest. Use unkeyed hashing for content, keyed hashing for an
//! authentication tag, or derivation to produce a key for a named purpose.
//!
//! Use `Hasher.hash` for a complete unkeyed buffer. For incremental input, call
//! [reset](#wingman.blake3.hasher.HasherFor.reset),
//! [update](#wingman.blake3.hasher.HasherFor.update) for each fragment, then
//! [final](#wingman.blake3.hasher.HasherFor.final) for a digest snapshot. Updates append bytes.
//! Encode field boundaries in the caller when the boundaries matter.
//!
//! Start keyed hashing with [resetKeyed](#wingman.blake3.hasher.HasherFor.resetKeyed) or derivation
//! with [resetDerive](#wingman.blake3.hasher.HasherFor.resetDerive).
//! [finalizeSeek](#wingman.blake3.hasher.HasherFor.finalizeSeek) writes a selected byte range from
//! the same output. Offset zero starts with the ordinary digest.
//!
//! Initialize the state in caller-owned storage. It copies pending input and keeps no input or
//! output pointers after the call. Digest snapshots can outlive the state. An initialized copy
//! continues independently. [clear](#wingman.blake3.hasher.HasherFor.clear) erases the state
//! reservation, including retained key-derived scratch. Clear each sensitive copy separately.
//!
//! `Hasher` selects a kernel from the build target. `ScalarHasher` has the same interface and uses
//! scalar compression. [updateParallel](#wingman.blake3.hasher.HasherFor.updateParallel) takes a
//! supplied `std.Io` provider and `ParallelWorkspace` storage. Use `compression` for individual
//! blocks, chunks and parents when you own the tree.
//! <https://github.com/BLAKE3-team/BLAKE3/blob/f55849f89cd85083c1c9daa2c5de20766f309c00/README.md>.

const hasher = @import("blake3/hasher.zig");
const parallel = @import("blake3/parallel.zig");
const compression_impl = @import("blake3/compression.zig");

pub const digest_length = hasher.digest_length;
pub const key_length = hasher.key_length;
pub const Digest = hasher.Digest;
pub const Error = hasher.Error;
pub const ParallelError = hasher.ParallelError;
pub const Hasher = hasher.Hasher;
pub const ScalarHasher = hasher.ScalarHasher;

pub const ParallelOptions = parallel.ParallelOptions;
pub const ParallelWorkspace = @import("blake3/ParallelWorkspace.zig");

/// Block, chunk and parent operations for callers that build their own BLAKE3 tree. Supply the
/// counters, flags and storage. A chunk contains 1024 input bytes, divided into 64-byte blocks.
/// Compression returns numeric words. An interior node carries eight of those words forward as a
/// chaining value (`Cv`). The root flag selects digest or extended-output words.
pub const compression = struct {
    pub const Cv = compression_impl.Cv;
    pub const Block = compression_impl.Block;
    pub const iv = compression_impl.iv;
    pub const flags = compression_impl.flags;
    pub const Kernel = compression_impl.Kernel;
    pub const preferred = compression_impl.preferred;
    pub const max_lanes = compression_impl.max_lanes;
    pub const loadBlock = compression_impl.loadBlock;
    pub const storeCv = compression_impl.storeCv;
    pub const compress = compression_impl.compress;
    pub const chaining = compression_impl.chaining;
    pub const MessageWorkspace = compression_impl.MessageWorkspace;
    pub const chunks = compression_impl.chunks;
    pub const parents = compression_impl.parents;
    pub const pairChunks = compression_impl.pairChunks;
    pub const batchChunks = compression_impl.batchChunks;
    pub const batchParents = compression_impl.batchParents;
};

test {
    _ = hasher;
    _ = ParallelWorkspace;
    _ = parallel;
    _ = compression_impl;
}
