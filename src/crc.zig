//! A cyclic redundancy check helps detect accidental changes in bytes. Select the algorithm named
//! by the format. `Crc32IsoHdlc` supplies IEEE CRC-32 for gzip and PNG, and `Crc32Iscsi` supplies
//! CRC-32C. `Crc16Genibus` and `Crc64Xz` supply GENIBUS and XZ checksums.
//!
//! Use `hash` for whole slices. For input that arrives in pieces, start with `init()`, append with
//! `update`, and read the checksum so far with `final`. These operations allocate nothing. Each
//! input slice only needs to stay readable during the call.
//!
//! Use `combine` when you already have two finalized checksums of the same variant. Supply them in
//! stream order with the second sequence's byte length. `CombineOperator` reuses the length
//! calculation. When serializing the result, follow the format's byte order.

const portable = @import("crc/portable.zig");

pub const Crc32IsoHdlc = @import("crc/Crc32IsoHdlc.zig");

pub const Crc32Iscsi = @import("crc/Crc32Iscsi.zig");
pub const Crc16Genibus = @import("crc/Crc16Genibus.zig");
pub const Crc64Xz = @import("crc/Crc64Xz.zig");

test "named CRC checks" {
    const testing = @import("std").testing;
    try testing.expectEqual(@as(u32, 0xcbf43926), Crc32IsoHdlc.hash("123456789"));
    try testing.expectEqual(@as(u32, 0xe3069283), Crc32Iscsi.hash("123456789"));
    try testing.expectEqual(@as(u16, 0xd64e), Crc16Genibus.hash("123456789"));
    try testing.expectEqual(@as(u64, 0x995dc9bbdf1939fa), Crc64Xz.hash("123456789"));
}

test {
    _ = portable;
    _ = @import("crc/castagnoli.zig");
    _ = Crc32IsoHdlc;
    _ = Crc32Iscsi;
    _ = Crc16Genibus;
    _ = Crc64Xz;
}
