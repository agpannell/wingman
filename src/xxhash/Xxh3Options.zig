//! Selects the mixing input for XXH3-64 and XXH3-128. Seeded streams own their derived bytes. In
//! custom-secret mode, keep the caller's secret available for the selected call or stream and any
//! copies of its state.

/// Selects the default seed zero, another seed or a borrowed custom secret.
mode: Mode = .{ .seed = 0 },

/// Chooses a numeric seed or a custom byte slice for the mix.
pub const Mode = union(enum) {
    /// Any u64 seed. A streaming state owns any bytes derived from this seed.
    seed: u64,
    /// At least `minimum_secret_length` immutable bytes. A complete hash borrows the slice during
    /// the call. Each streaming state copy borrows it until reset succeeds or that copy is no
    /// longer used. Keep the slice disjoint from each mutable copy.
    secret: []const u8,
};

/// Minimum custom secret length in bytes. The algorithm receives the full supplied slice.
pub const minimum_secret_length: usize = 136;

/// Option admission shared by complete hashing and streaming reset.
pub const Error = error{
    /// The custom secret contains fewer than `minimum_secret_length` bytes.
    InvalidSecret,
};
