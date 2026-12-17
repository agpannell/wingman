//! CRC-64/XZ computes the 64-bit checksum used by XZ. Use `hash` for a whole slice or `init()`,
//! `update` and `final` for pieces. The result is a u64 checksum.
//!
//! The caller owns the state and can copy it to continue the same prefix independently. Combine
//! separately computed checksums using `combine` and the second sequence's byte length. To reuse
//! that length, prepare a `CombineOperator`.
//!
//! The normal polynomial is 0x42f0e1eba9ea3693 with its leading term omitted. The initial remainder
//! and final XOR are 0xffffffffffffffff. Input and output are reflected. The check of "123456789"
//! is 0x995dc9bbdf1939fa. [XZ file format](https://tukaani.org/xz/xz-file-format.txt).
const Crc64Xz = @This();
const Core = @import("portable.zig").Algorithm(u64, 0x42f0e1eba9ea3693, true);
const std = @import("std");

/// Reflected running value before the final XOR. Start with `init()` or copy a valid state. Use
/// `final` to obtain a checksum for comparison, storage or combination.
remainder: u64,

/// Returns a fresh state with checksum zero. Assign this value to start another sequence.
pub fn init() Crc64Xz {
    return .{ .remainder = 0xffffffffffffffff };
}

/// Adds these bytes to the running sequence. Empty slices leave the state as it was. Input can have
/// any alignment and only needs to stay readable during the call.
pub fn update(self: *Crc64Xz, bytes: []const u8) void {
    if (@inComptime()) {
        var comptime_state: Core = .{ .remainder = self.remainder };
        comptime_state.updatePortable(bytes);
        self.remainder = comptime_state.remainder;
        return;
    }
    // Separate runtime helpers keep the folding kernel out of short calls.
    if (bytes.len < 16) {
        self.remainder = @call(.never_inline, updateShort, .{ self.remainder, bytes });
        return;
    }
    self.remainder = @call(.never_inline, updateLarge, .{ self.remainder, bytes });
}

fn updateShort(initial: u64, bytes: []const u8) u64 {
    var state: Core = .{ .remainder = initial };
    @call(.always_inline, Core.updatePortable, .{ &state, bytes });
    return state.remainder;
}

fn updateLarge(initial: u64, bytes: []const u8) u64 {
    var state: Core = .{ .remainder = initial };
    state.update(bytes);
    return state.remainder;
}

test update {
    var state = init();
    state.update("1234");
    const prefix = state.final();
    var copy = state;
    state.update("56789");
    copy.update("other");
    try std.testing.expectEqual(hash("1234"), prefix);
    try std.testing.expectEqual(@as(u64, 0x995dc9bbdf1939fa), state.final());
    try std.testing.expectEqual(hash("1234other"), copy.final());
}

/// Returns the current u64 checksum. Later updates extend the same sequence.
pub fn final(self: Crc64Xz) u64 {
    return self.remainder ^ 0xffffffffffffffff;
}

/// Computes the u64 checksum of a complete slice. Empty input returns zero.
pub fn hash(bytes: []const u8) u64 {
    var state = init();
    state.update(bytes);
    return state.final();
}

test hash {
    try std.testing.expectEqual(@as(u64, 0x995dc9bbdf1939fa), hash("123456789"));
}

test "compile-time CRC64/XZ crosses the folding threshold" {
    const input = "0123456789abcdef0123456789abcdef";
    const sixteen = comptime hash(input[0..16]);
    const complete = comptime hash(input);
    const streamed = comptime blk: {
        var state = init();
        state.update(input[0..8]);
        state.update(input[8..24]);
        state.update(input[24..]);
        break :blk state.final();
    };
    try std.testing.expectEqual(@as(u64, 0x33e722fc976b006c), sixteen);
    try std.testing.expectEqual(@as(u64, 0xcfc0f04acab7e09c), complete);
    try std.testing.expectEqual(complete, streamed);
}

/// Combines finalized checksums when the second sequence has a fixed byte length. Prepare the
/// operator with `forLength`, then call `apply` for each pair. Copies can be shared.
pub const CombineOperator = struct {
    /// Advance factor for a second sequence of `n` bytes: `x^(8*n)` modulo this CRC's generator.
    /// Bit `i` represents `x^i` even though the checksum is reflected. Construct with
    /// `forLength(n)`; for zero bytes the factor is one.
    factor: u64,

    /// Prepares an operator for exactly `second_length` bytes in the second sequence. Accepts any
    /// u64 length, including zero.
    pub fn forLength(second_length: u64) CombineOperator {
        return .{ .factor = Core.CombineOperator.forLength(second_length).factor };
    }

    /// Returns the checksum of the first sequence followed by the second. Supply the finalized
    /// CRC-64/XZ checksums. The second sequence must have the length selected by `forLength`.
    pub fn apply(self: CombineOperator, first: u64, second: u64) u64 {
        const operator: Core.CombineOperator = .{ .factor = self.factor };
        return operator.apply(first, second);
    }
};

/// Joins two finalized CRC-64/XZ checksums in stream order. Pass the exact byte length of the
/// second sequence. The checksums and length are sufficient.
pub fn combine(first: u64, second: u64, second_length: u64) u64 {
    return CombineOperator.forLength(second_length).apply(first, second);
}

test combine {
    const first = hash("1234");
    const second = hash("56789");
    try std.testing.expectEqual(@as(u64, 0x995dc9bbdf1939fa), combine(first, second, 5));
}
