//! CRC-32C (Castagnoli) computes the checksum used by iSCSI. Use `hash` for a whole slice or
//! `init()`, `update` and `final` for pieces. The result is a u32 checksum.
//!
//! The caller owns the state and can copy it to continue the same prefix independently. Combine
//! separately computed checksums using `combine` and the second sequence's byte length. To reuse
//! that length, prepare a `CombineOperator`.
//!
//! The normal polynomial is 0x1edc6f41 with its leading term omitted. The initial remainder and
//! final XOR are 0xffffffff. Input and output are reflected. The check of "123456789" is
//! 0xe3069283.
//! [iSCSI digest calculation](https://www.rfc-editor.org/rfc/rfc7143.html#section-13.1).
const Crc32Iscsi = @This();
const Core = @import("portable.zig").Algorithm(u32, 0x1edc6f41, true);
const std = @import("std");

/// Reflected running value before the final XOR. Start with `init()` or copy a valid state. Use
/// `final` to obtain a checksum for comparison, storage or combination.
remainder: u32,

/// Returns a fresh state with checksum zero. Assign this value to start another sequence.
pub fn init() Crc32Iscsi {
    return .{ .remainder = 0xffffffff };
}

/// Adds these bytes to the running sequence. Empty slices leave the state as it was. Input can have
/// any alignment and only needs to stay readable during the call.
pub fn update(self: *Crc32Iscsi, bytes: []const u8) void {
    var state: Core = .{ .remainder = self.remainder };
    state.update(bytes);
    self.remainder = state.remainder;
}

test update {
    var state = init();
    state.update("1234");
    const prefix = state.final();
    var copy = state;
    state.update("56789");
    copy.update("other");
    try std.testing.expectEqual(hash("1234"), prefix);
    try std.testing.expectEqual(@as(u32, 0xe3069283), state.final());
    try std.testing.expectEqual(hash("1234other"), copy.final());
}

/// Returns the current u32 checksum. Later updates extend the same sequence.
pub fn final(self: Crc32Iscsi) u32 {
    return self.remainder ^ 0xffffffff;
}

/// Computes the u32 checksum of a complete slice. Empty input returns zero.
pub fn hash(bytes: []const u8) u32 {
    var state = init();
    state.update(bytes);
    return state.final();
}

test hash {
    try std.testing.expectEqual(@as(u32, 0xe3069283), hash("123456789"));
}

/// Combines finalized checksums when the second sequence has a fixed byte length. Prepare the
/// operator with `forLength`, then call `apply` for each pair. Copies can be shared.
pub const CombineOperator = struct {
    /// Advance factor for a second sequence of `n` bytes: `x^(8*n)` modulo this CRC's generator.
    /// Bit `i` represents `x^i` even though the checksum is reflected. Construct with
    /// `forLength(n)`; for zero bytes the factor is one.
    factor: u32,

    /// Prepares an operator for exactly `second_length` bytes in the second sequence. Accepts any
    /// u64 length, including zero.
    pub fn forLength(second_length: u64) CombineOperator {
        return .{ .factor = Core.CombineOperator.forLength(second_length).factor };
    }

    /// Returns the checksum of the first sequence followed by the second. Supply the finalized
    /// CRC-32C checksums. The second sequence must have the length selected by `forLength`.
    pub fn apply(self: CombineOperator, first: u32, second: u32) u32 {
        const operator: Core.CombineOperator = .{ .factor = self.factor };
        return operator.apply(first, second);
    }
};

/// Joins two finalized CRC-32C checksums in stream order. Pass the exact byte length of the second
/// sequence. The checksums and length are sufficient.
pub fn combine(first: u32, second: u32, second_length: u64) u32 {
    return CombineOperator.forLength(second_length).apply(first, second);
}

test combine {
    const first = hash("1234");
    const second = hash("56789");
    try std.testing.expectEqual(@as(u32, 0xe3069283), combine(first, second, 5));
}
