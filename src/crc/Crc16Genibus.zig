//! CRC-16/GENIBUS computes the checksum used by GENIBUS fields in formats such as Basis. Use `hash`
//! for a whole slice or `init()`, `update` and `final` for pieces.
//!
//! The caller owns the state and can copy it to continue the same prefix independently. Combine
//! separately computed checksums using `combine` and the second sequence's byte length. To reuse
//! that length, prepare a `CombineOperator`.
//!
//! The normal polynomial is 0x1021 with its leading term omitted. The initial remainder and final
//! XOR are 0xffff. The calculation uses the most significant bit of each byte first. The check of
//! "123456789" is 0xd64e.
//! [GENIBUS parameters](https://reveng.sourceforge.io/crc-catalogue/16.htm#crc.cat.crc-16-genibus).
const Crc16Genibus = @This();
const Core = @import("portable.zig").Algorithm(u16, 0x1021, false);
const std = @import("std");

/// Nonreflected running value before the final XOR. Start with `init()` or copy a valid state. Use
/// `final` to obtain a checksum for comparison, storage or combination.
remainder: u16,

/// Returns a fresh state with checksum zero. Assign this value to start another sequence.
pub fn init() Crc16Genibus {
    return .{ .remainder = 0xffff };
}

/// Adds these bytes to the running sequence. Empty slices leave the state as it was. Input can have
/// any alignment and only needs to stay readable during the call.
pub fn update(self: *Crc16Genibus, bytes: []const u8) void {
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
    try std.testing.expectEqual(@as(u16, 0xd64e), state.final());
    try std.testing.expectEqual(hash("1234other"), copy.final());
}

/// Returns the current u16 checksum. Later updates extend the same sequence.
pub fn final(self: Crc16Genibus) u16 {
    return self.remainder ^ 0xffff;
}

/// Computes the u16 checksum of a complete slice. Empty input returns zero.
pub fn hash(bytes: []const u8) u16 {
    var state = init();
    state.update(bytes);
    return state.final();
}

test hash {
    try std.testing.expectEqual(@as(u16, 0xd64e), hash("123456789"));
}

/// Combines finalized checksums when the second sequence has a fixed byte length. Prepare the
/// operator with `forLength`, then call `apply` for each pair. Copies can be shared.
pub const CombineOperator = struct {
    /// Advance factor for a second sequence of `n` bytes: `x^(8*n)` modulo this CRC's generator.
    /// Bit `i` represents `x^i`. Construct with `forLength(n)`; for zero bytes the factor is one.
    factor: u16,

    /// Prepares an operator for exactly `second_length` bytes in the second sequence. Accepts any
    /// u64 length, including zero.
    pub fn forLength(second_length: u64) CombineOperator {
        return .{ .factor = Core.CombineOperator.forLength(second_length).factor };
    }

    /// Returns the checksum of the first sequence followed by the second. Supply the finalized
    /// CRC-16/GENIBUS checksums. The second sequence must have the length selected by `forLength`.
    pub fn apply(self: CombineOperator, first: u16, second: u16) u16 {
        const operator: Core.CombineOperator = .{ .factor = self.factor };
        return operator.apply(first, second);
    }
};

/// Joins two finalized CRC-16/GENIBUS checksums in stream order. Pass the exact byte length of the
/// second sequence. The checksums and length are sufficient.
pub fn combine(first: u16, second: u16, second_length: u64) u16 {
    return CombineOperator.forLength(second_length).apply(first, second);
}

test combine {
    const first = hash("1234");
    const second = hash("56789");
    try std.testing.expectEqual(@as(u16, 0xd64e), combine(first, second, 5));
}
