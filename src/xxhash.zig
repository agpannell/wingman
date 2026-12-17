//! xxHash calculates noncryptographic digests for lookup keys, caches and format checksums. Choose
//! the exact variant and seed required by the caller. XXH32 and XXH64 are the classic algorithms.
//! XXH3 has separate 64-bit and 128-bit variants.
//!
//! Call `hash` for seed zero or `hashSeeded` for another seed. For input that arrives in pieces,
//! call `reset`, then `update` for each fragment. `final` reads a digest while the same stream can
//! still accept more bytes. The classic states also offer `init` to return a new value. These
//! operations allocate nothing.
//!
//! Digest values are integers. The canonical byte representation is big-endian, with the high word
//! first for the 128-bit result. Follow the format's byte order when writing a field.
//!
//! Both XXH3 variants take `Xxh3Options` to select a seed or custom secret. A single call borrows
//! the secret until it returns. A streaming reset borrows the secret for each copy of the state
//! until that copy is reset successfully or no longer used. A rejected reset keeps any earlier
//! borrow in effect. See `Xxh3_64.resetWithOptions` for a custom-secret example.
//!
//! ```zig
//! const std = @import("std");
//! const xxhash = @import("wingman").xxhash;
//!
//! test "stream a seeded XXH3-64 digest" {
//!     var state: xxhash.Xxh3_64 = undefined;
//!     state.reset(1);
//!     state.update("a");
//!     state.update("bc");
//!     try std.testing.expectEqual(xxhash.Xxh3_64.hashSeeded(1, "abc"), state.final());
//! }
//! ```

const core = @import("xxhash/xxh3.zig");
const Xxh3State = @import("xxhash/Xxh3State.zig");
const small = @import("xxhash/xxh3_small.zig");
const StripeAccumulator = @import("xxhash/StripeAccumulator.zig");
const byte_ranges = @import("common/byte_ranges.zig");

pub const Xxh32 = @import("xxhash/Xxh32.zig");
pub const Xxh64 = @import("xxhash/Xxh64.zig");
pub const Xxh3_64 = @import("xxhash/Xxh3_64.zig");
pub const Xxh3_128 = @import("xxhash/Xxh3_128.zig");
pub const Xxh3Options = @import("xxhash/Xxh3Options.zig");

test {
    _ = Xxh32;
    _ = Xxh64;
    _ = Xxh3_64;
    _ = Xxh3_128;
    _ = core;
    _ = Xxh3State;
    _ = small;
    _ = StripeAccumulator;
    _ = byte_ranges;
}
