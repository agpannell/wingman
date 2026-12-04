//! Independent DDS test headers built from the wire field positions and numeric values.
//!
//! https://learn.microsoft.com/en-us/windows/win32/direct3ddds/dds-header
//! https://learn.microsoft.com/en-us/windows/win32/direct3ddds/dds-header-dxt10

const std = @import("std");

const Extents = struct { width: u32, height: u32, mips: u32 = 1 };
const PixelFields = struct { flags: u32, four_cc: u32 = 0 };
const Extension = struct { format_code: u32, dimension: u32 = 3, layers: u32 = 1 };

pub fn legacyHeader(extents: Extents, pixel: PixelFields) [128]u8 {
    var bytes: [128]u8 = @splat(0);
    @memcpy(bytes[0..4], "DDS ");
    put(&bytes, 4, 124);
    put(&bytes, 8, 0x1007);
    put(&bytes, 12, extents.height);
    put(&bytes, 16, extents.width);
    put(&bytes, 28, extents.mips);
    put(&bytes, 76, 32);
    put(&bytes, 80, pixel.flags);
    put(&bytes, 84, pixel.four_cc);
    put(&bytes, 108, 0x1000);
    return bytes;
}

pub fn l8Header(extents: Extents) [128]u8 {
    var header = legacyHeader(extents, .{ .flags = 0x20000 });
    put(&header, 88, 8);
    put(&header, 92, 0xff);
    return header;
}

pub fn bc1Header(extents: Extents) [128]u8 {
    return legacyHeader(extents, .{ .flags = 4, .four_cc = 0x31545844 });
}

pub fn dx10Header(extents: Extents, dx10: Extension) [148]u8 {
    const prefix = legacyHeader(extents, .{ .flags = 4, .four_cc = 0x30315844 });
    var bytes = prefix ++ @as([20]u8, @splat(0));
    put(&bytes, 128, dx10.format_code);
    put(&bytes, 132, dx10.dimension);
    put(&bytes, 140, dx10.layers);
    return bytes;
}

pub fn put(bytes: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, .little);
}
