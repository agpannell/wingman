//! RGB565 color blocks for BC1–BC3. BC1's stored endpoint order selects four colors or three colors
//! plus black. BC2 and BC3 always use four colors and store alpha in a separate block.

const std = @import("std");
const ScalarBlock = @import("ScalarBlock.zig");

const ColorBlock = @This();

pub const PaletteMode = enum { bc1_rgb, bc1_rgba, four_colors };

/// RGB565 fields in red, green, blue order. Fitting and reconstruction use the same endpoint grid.
pub const rgb565 = [_]struct {
    shift: u4,
    bits: u4,

    pub fn maximum(self: @This()) u16 {
        return (@as(u16, 1) << self.bits) - 1;
    }
}{ .{ .shift = 11, .bits = 5 }, .{ .shift = 5, .bits = 6 }, .{ .shift = 0, .bits = 5 } };

// Each word stores red in the low byte, followed by green, blue and alpha.
palette: [4]u32,
selectors: u32,

pub fn decodeBc1(encoded: *const [8]u8, output: *[16][4]u8, one_bit_alpha: bool) void {
    var color = init(encoded, if (one_bit_alpha) .bc1_rgba else .bc1_rgb);
    for (output) |*texel|
        std.mem.writeInt(u32, texel, color.next(), .little);
}

pub fn decodeBc2(encoded: *const [16]u8, output: *[16][4]u8) void {
    var color = init(encoded[8..16], .four_colors);
    var nibbles = std.mem.readInt(u64, encoded[0..8], .little);
    for (output) |*texel| {
        const nibble: u4 = @truncate(nibbles);
        std.mem.writeInt(u32, texel, color.nextWithAlpha(@as(u8, nibble) * 17), .little);
        nibbles >>= 4;
    }
}

pub fn decodeBc3(encoded: *const [16]u8, output: *[16][4]u8) void {
    var color = init(encoded[8..16], .four_colors);
    var alpha = ScalarBlock.init(u8, encoded[0..8]);
    for (output) |*texel|
        std.mem.writeInt(u32, texel, color.nextWithAlpha(alpha.next()), .little);
}

fn init(encoded: *const [8]u8, mode: PaletteMode) ColorBlock {
    const first = std.mem.readInt(u16, encoded[0..2], .little);
    const second = std.mem.readInt(u16, encoded[2..4], .little);
    const rgba = rgbaPalette(first, second, mode);
    var words: [4]u32 = undefined;
    for (&words, rgba) |*word, entry| word.* = std.mem.readInt(u32, &entry, .little);
    return .{ .palette = words, .selectors = std.mem.readInt(u32, encoded[4..8], .little) };
}

fn next(self: *ColorBlock) u32 {
    const code: u2 = @truncate(self.selectors);
    self.selectors >>= 2;
    return self.palette[code];
}

fn nextWithAlpha(self: *ColorBlock, alpha: u8) u32 {
    return (self.next() & 0x00ff_ffff) | (@as(u32, alpha) << 24);
}

pub fn rgbaPalette(first: u16, second: u16, mode: PaletteMode) [4][4]u8 {
    const start = expandRgb565(first);
    const end = expandRgb565(second);
    const opaque_black = [4]u8{ 0, 0, 0, 255 };
    var palette = [4][4]u8{ start, end, opaque_black, opaque_black };
    if (mode == .four_colors or first > second) {
        for (0..3) |channel| {
            const a: u16 = start[channel];
            const b: u16 = end[channel];
            palette[2][channel] = @intCast((2 * a + b) / 3);
            palette[3][channel] = @intCast((a + 2 * b) / 3);
        }
    } else {
        for (0..3) |channel| {
            palette[2][channel] = @intCast((@as(u16, start[channel]) + end[channel]) / 2);
        }
        if (mode == .bc1_rgba) palette[3][3] = 0;
    }
    return palette;
}

fn expandRgb565(endpoint: u16) [4]u8 {
    var rgba: [4]u8 = undefined;
    inline for (rgb565, 0..) |field, channel| {
        const code: u8 = @intCast((endpoint >> field.shift) & field.maximum());
        rgba[channel] = expandComponent(field.bits, code);
    }
    rgba[3] = 255;
    return rgba;
}

/// Expand one RGB565 component by repeating its high bits.
pub fn expandComponent(comptime bits: u4, code: u8) u8 {
    return (code << (8 - bits)) | (code >> (2 * bits - 8));
}

test "BC1 selects four colors when the first endpoint is greater" {
    const block = [8]u8{ 0, 0xf8, 0x1f, 0, 0xe4, 0xe4, 0xe4, 0xe4 };
    const row = [4][4]u8{
        .{ 255, 0, 0, 255 },
        .{ 0, 0, 255, 255 },
        .{ 170, 0, 85, 255 },
        .{ 85, 0, 170, 255 },
    };
    for ([_]bool{ false, true }) |one_bit_alpha| {
        var texels: [16][4]u8 = undefined;
        decodeBc1(&block, &texels, one_bit_alpha);
        for (0..4) |y|
            try std.testing.expectEqual(row, texels[y * 4 ..][0..4].*);
    }
}

test "BC1 RGB and RGBA interpret the black selector according to the format" {
    const block = [8]u8{ 0x1f, 0, 0, 0xf8, 0xe4, 0xe4, 0xe4, 0xe4 };
    var texels: [16][4]u8 = undefined;
    var row = [4][4]u8{
        .{ 0, 0, 255, 255 },
        .{ 255, 0, 0, 255 },
        .{ 127, 0, 127, 255 },
        .{ 0, 0, 0, 255 },
    };
    decodeBc1(&block, &texels, false);
    for (0..4) |y|
        try std.testing.expectEqual(row, texels[y * 4 ..][0..4].*);
    row[3][3] = 0;
    decodeBc1(&block, &texels, true);
    for (0..4) |y|
        try std.testing.expectEqual(row, texels[y * 4 ..][0..4].*);

    // Equal green endpoints also select the three-color palette.
    const equal = [8]u8{ 0xe0, 7, 0xe0, 7, 0xff, 0xff, 0xff, 0xff };
    decodeBc1(&equal, &texels, true);
    try std.testing.expectEqual(@as([16][4]u8, @splat(.{ 0, 0, 0, 0 })), texels);
}

test "BC2 expands all alpha nibbles and retains four colors for ascending endpoints" {
    const block = [16]u8{
        0x10, 0x32, 0x54, 0x76, 0x98, 0xba, 0xdc, 0xfe, 0, 0, 0xff, 0xff, 0xe4, 0xe4, 0xe4, 0xe4,
    };
    const grays = [4]u8{ 0, 255, 85, 170 };
    var texels: [16][4]u8 = undefined;
    decodeBc2(&block, &texels);
    for (texels, 0..) |texel, index| {
        const gray = grays[index % 4];
        try std.testing.expectEqual([4]u8{ gray, gray, gray, @intCast(index * 17) }, texel);
    }
}

test "BC3 combines the alpha palette with the four-color block" {
    const block = [16]u8{
        19, 211, 0x88, 0xc6, 0xfa, 0x88, 0xc6, 0xfa, 0x1f, 0, 0, 0xf8, 0xe4, 0xe4, 0xe4, 0xe4,
    };
    const colors = [4][3]u8{ .{ 0, 0, 255 }, .{ 255, 0, 0 }, .{ 85, 0, 170 }, .{ 170, 0, 85 } };
    const alpha = [8]u8{ 19, 211, 57, 95, 134, 172, 0, 255 };
    var texels: [16][4]u8 = undefined;
    decodeBc3(&block, &texels);
    for (texels, 0..) |texel, index| {
        try std.testing.expectEqual(colors[index % 4], texel[0..3].*);
        try std.testing.expectEqual(alpha[index % 8], texel[3]);
    }
}

test "RGB565 repeats the high channel bits when expanding endpoints" {
    try std.testing.expectEqual([4]u8{ 24, 93, 222, 255 }, expandRgb565(0x1afb));
}
