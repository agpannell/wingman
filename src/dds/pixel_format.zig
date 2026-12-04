//! Concrete and interpreted format declarations carried by DDS headers.

const std = @import("std");
const dds = @import("../dds.zig");
const RowLayout = @import("RowLayout.zig");
const Format = dds.Format;
const TextureInfo = dds.TextureInfo;

/// A concrete DXGI declaration and the geometry of its stored texels or blocks.
pub const DxgiLayout = struct {
    format: Format,
    transfer: TextureInfo.Transfer,
    storage_unit: RowLayout.StorageUnit,
};

const DxgiDeclaration = struct {
    code: u32,
    format: Format,
    transfer: TextureInfo.Transfer = .unspecified,
};

// DXGI_FORMAT codes carry both storage and transfer. Typeless families are handled separately.
// https://learn.microsoft.com/en-us/windows/win32/api/dxgiformat/ne-dxgiformat-dxgi_format
const dxgi_declarations = [_]DxgiDeclaration{
    .{ .code = 2, .format = .rgba32_float },
    .{ .code = 6, .format = .rgb32_float },
    .{ .code = 10, .format = .rgba16_float },
    .{ .code = 11, .format = .rgba16 },
    .{ .code = 16, .format = .rg32_float },
    .{ .code = 24, .format = .rgba10a2 },
    .{ .code = 26, .format = .r11g11b10_float },
    .{ .code = 28, .format = .rgba8 },
    .{ .code = 29, .format = .rgba8, .transfer = .srgb },
    .{ .code = 34, .format = .rg16_float },
    .{ .code = 35, .format = .rg16 },
    .{ .code = 41, .format = .r32_float },
    .{ .code = 49, .format = .rg8 },
    .{ .code = 54, .format = .r16_float },
    .{ .code = 56, .format = .r16 },
    .{ .code = 61, .format = .r8 },
    .{ .code = 65, .format = .a8 },
    .{ .code = 67, .format = .rgb9e5 },
    .{ .code = 71, .format = .bc1 },
    .{ .code = 72, .format = .bc1, .transfer = .srgb },
    .{ .code = 74, .format = .bc2 },
    .{ .code = 75, .format = .bc2, .transfer = .srgb },
    .{ .code = 77, .format = .bc3 },
    .{ .code = 78, .format = .bc3, .transfer = .srgb },
    .{ .code = 80, .format = .bc4 },
    .{ .code = 81, .format = .bc4_snorm },
    .{ .code = 83, .format = .bc5 },
    .{ .code = 84, .format = .bc5_snorm },
    .{ .code = 85, .format = .rgb565 },
    .{ .code = 86, .format = .argb1555 },
    .{ .code = 87, .format = .bgra8 },
    .{ .code = 88, .format = .bgrx8 },
    .{ .code = 91, .format = .bgra8, .transfer = .srgb },
    .{ .code = 93, .format = .bgrx8, .transfer = .srgb },
    .{ .code = 95, .format = .bc6_unsigned },
    .{ .code = 96, .format = .bc6_signed },
    .{ .code = 98, .format = .bc7 },
    .{ .code = 99, .format = .bc7, .transfer = .srgb },
    .{ .code = 115, .format = .argb4444 },
};

// The wire declarations above supply both directions of lookup.
const DxgiEntry = packed struct(u16) {
    format_index: u7,
    srgb: bool,
    storage_unit: RowLayout.StorageUnit,
};

const dxgi_by_code = blk: {
    var last_code = 0;
    for (dxgi_declarations) |layout| last_code = @max(last_code, layout.code);
    // A stored unit always has bytes. Zero marks codes with no concrete declaration.
    const missing: DxgiEntry = @bitCast(@as(u16, 0));
    var by_code: [last_code + 1]DxgiEntry = @splat(missing);
    for (dxgi_declarations) |layout| {
        std.debug.assert(by_code[layout.code].storage_unit.byte_count == 0);
        by_code[layout.code] = .{
            .format_index = @backingInt(layout.format),
            .srgb = layout.transfer == .srgb,
            .storage_unit = RowLayout.storageUnit(layout.format),
        };
    }
    break :blk by_code;
};

const dxgi_by_format = blk: {
    const TransferCodes = std.enums.EnumArray(TextureInfo.Transfer, ?u32);
    const FormatCodes = std.enums.EnumArray(Format, TransferCodes);
    var by_format: FormatCodes = .initFill(.initFill(null));
    for (dxgi_declarations) |layout| {
        const transfer_codes = by_format.getPtr(layout.format);
        std.debug.assert(transfer_codes.get(layout.transfer) == null);
        transfer_codes.set(layout.transfer, layout.code);
    }
    break :blk by_format;
};

pub fn decodeDxgi(code: u32) ?DxgiLayout {
    if (code >= dxgi_by_code.len) return null;
    const entry = dxgi_by_code[code];
    if (entry.storage_unit.byte_count == 0) return null;
    return .{
        .format = @fromBackingInt(@intCast(entry.format_index)),
        .transfer = if (entry.srgb) .srgb else .unspecified,
        .storage_unit = entry.storage_unit,
    };
}

test "DDS DXGI codes retain their storage units and transfer declarations" {
    for (dxgi_declarations) |declaration| {
        const layout = decodeDxgi(declaration.code).?;
        try std.testing.expectEqual(declaration.format, layout.format);
        try std.testing.expectEqual(declaration.transfer, layout.transfer);
        try std.testing.expectEqual(RowLayout.storageUnit(declaration.format), layout.storage_unit);
    }
    for ([_]u32{ 0, 1, 70, 116, std.math.maxInt(u32) }) |code|
        try std.testing.expectEqual(null, decodeDxgi(code));
}

test "DDS DXGI declarations match independent format and transfer codes" {
    const codes = [_]DxgiDeclaration{
        .{ .code = 71, .format = .bc1 },
        .{ .code = 81, .format = .bc4_snorm },
        .{ .code = 95, .format = .bc6_unsigned },
        .{ .code = 96, .format = .bc6_signed },
        .{ .code = 99, .format = .bc7, .transfer = .srgb },
        .{ .code = 115, .format = .argb4444 },
    };
    for (codes) |entry| {
        const decoded = decodeDxgi(entry.code).?;
        try std.testing.expectEqual(entry.format, decoded.format);
        try std.testing.expectEqual(entry.transfer, decoded.transfer);
        try std.testing.expectEqual(entry.code, encodeDxgi(entry.format, entry.transfer).?);
    }
}

pub fn encodeDxgi(format: Format, transfer: TextureInfo.Transfer) ?u32 {
    return dxgi_by_format.get(format).get(transfer);
}

pub fn compatibleTypeless(code: u32, format: Format) bool {
    return switch (code) {
        1 => format == .rgba32_float,
        5 => format == .rgb32_float,
        9 => format == .rgba16 or format == .rgba16_float,
        15 => format == .rg32_float,
        23 => format == .rgba10a2,
        27 => format == .rgba8,
        33 => format == .rg16 or format == .rg16_float,
        39 => format == .r32_float,
        48 => format == .rg8,
        53 => format == .r16 or format == .r16_float,
        60 => format == .r8,
        70 => format == .bc1,
        73 => format == .bc2,
        76 => format == .bc3,
        79 => format == .bc4 or format == .bc4_snorm,
        82 => format == .bc5 or format == .bc5_snorm,
        90 => format == .bgra8,
        92 => format == .bgrx8,
        94 => format == .bc6_unsigned or format == .bc6_signed,
        97 => format == .bc7,
        else => false,
    };
}

/// The DDS_PIXELFORMAT wire fields in the common header, including the DX10 tag.
pub const PixelFormatFields = struct {
    flags: u32,
    four_cc: u32 = 0,
    bit_count: u32 = 0,
    masks: [4]u32 = @splat(0),

    pub const alpha_pixels: u32 = 0x1;
    pub const alpha: u32 = 0x2;
    pub const four_cc_flag: u32 = 0x4;
    pub const rgb: u32 = 0x40;
    pub const luminance: u32 = 0x20000;
    // Other DirectDraw storage declarations contradict the DDS formats we support.
    // https://learn.microsoft.com/windows/win32/api/ddraw/ns-ddraw-ddpixelformat
    const indexed = 0x8 | 0x10 | 0x20 | 0x800 | 0x1000;
    const yuv = 0x100 | 0x200;
    const depth_stencil = 0x400 | 0x2000 | 0x4000;
    const bump_map = 0x40000 | 0x80000;
    pub const storage_kinds = alpha | rgb | luminance | indexed | yuv | depth_stencil | bump_map;

    pub const dx10: PixelFormatFields = .{ .flags = four_cc_flag, .four_cc = fourCc("DX10") };
};

fn fourCc(tag: *const [4]u8) u32 {
    return std.mem.readInt(u32, tag, .little);
}

pub const LegacyLayout = struct {
    format: Format,
    alpha_mode: TextureInfo.AlphaMode = .unknown,
    numeric_four_cc: ?u32 = null,
};

const FourCcLayout = struct { code: u32, layout: LegacyLayout };

// The first FourCC for a given layout is used when writing; later aliases are also readable.
const four_cc_layouts = [_]FourCcLayout{
    .{ .code = fourCc("DXT1"), .layout = .{ .format = .bc1 } },
    .{ .code = fourCc("DXT2"), .layout = .{ .format = .bc2, .alpha_mode = .premultiplied } },
    .{ .code = fourCc("DXT3"), .layout = .{ .format = .bc2 } },
    .{ .code = fourCc("DXT4"), .layout = .{ .format = .bc3, .alpha_mode = .premultiplied } },
    .{ .code = fourCc("DXT5"), .layout = .{ .format = .bc3 } },
    .{ .code = fourCc("BC4U"), .layout = .{ .format = .bc4 } },
    .{ .code = fourCc("ATI1"), .layout = .{ .format = .bc4 } },
    .{ .code = fourCc("BC4S"), .layout = .{ .format = .bc4_snorm } },
    .{ .code = fourCc("ATI2"), .layout = .{ .format = .bc5 } },
    .{ .code = fourCc("BC5U"), .layout = .{ .format = .bc5 } },
    .{ .code = fourCc("BC5S"), .layout = .{ .format = .bc5_snorm } },
};

const MaskLayout = struct { format: Format, pixel_fields: PixelFormatFields };

// Masks are in red, green, blue, alpha order. Legacy luminance occupies the red mask.
const mask_layouts = [_]MaskLayout{
    masks(.rgba8, PixelFormatFields.rgb, 32, .{ 0xff, 0xff00, 0xff0000, 0xff000000 }),
    masks(.rgbx8, PixelFormatFields.rgb, 32, .{ 0xff, 0xff00, 0xff0000, 0 }),
    masks(.bgra8, PixelFormatFields.rgb, 32, .{ 0xff0000, 0xff00, 0xff, 0xff000000 }),
    masks(.bgrx8, PixelFormatFields.rgb, 32, .{ 0xff0000, 0xff00, 0xff, 0 }),
    masks(.bgr8, PixelFormatFields.rgb, 24, .{ 0xff0000, 0xff00, 0xff, 0 }),
    masks(.rgba10a2, PixelFormatFields.rgb, 32, .{ 0x3ff, 0xffc00, 0x3ff00000, 0xc0000000 }),
    masks(.bgra10a2, PixelFormatFields.rgb, 32, .{ 0x3ff00000, 0xffc00, 0x3ff, 0xc0000000 }),
    masks(.rgb565, PixelFormatFields.rgb, 16, .{ 0xf800, 0x7e0, 0x1f, 0 }),
    masks(.argb1555, PixelFormatFields.rgb, 16, .{ 0x7c00, 0x3e0, 0x1f, 0x8000 }),
    masks(.xrgb1555, PixelFormatFields.rgb, 16, .{ 0x7c00, 0x3e0, 0x1f, 0 }),
    masks(.argb4444, PixelFormatFields.rgb, 16, .{ 0xf00, 0xf0, 0xf, 0xf000 }),
    masks(.xrgb4444, PixelFormatFields.rgb, 16, .{ 0xf00, 0xf0, 0xf, 0 }),
    masks(.l8, PixelFormatFields.luminance, 8, .{ 0xff, 0, 0, 0 }),
    masks(.l16, PixelFormatFields.luminance, 16, .{ 0xffff, 0, 0, 0 }),
    masks(.a8l8, PixelFormatFields.luminance, 16, .{ 0xff, 0, 0, 0xff00 }),
    masks(.a4l4, PixelFormatFields.luminance, 8, .{ 0xf, 0, 0, 0xf0 }),
    masks(.a8, PixelFormatFields.alpha, 8, .{ 0, 0, 0, 0xff }),
};

fn masks(format: Format, kind: u32, bit_count: u32, channel_masks: [4]u32) MaskLayout {
    const has_alpha_mask = kind != PixelFormatFields.alpha and channel_masks[3] != 0;
    const alpha_modifier = if (has_alpha_mask) PixelFormatFields.alpha_pixels else 0;
    return .{
        .format = format,
        .pixel_fields = .{
            .flags = kind | alpha_modifier,
            .bit_count = bit_count,
            .masks = channel_masks,
        },
    };
}

pub inline fn decodeLegacyFourCc(
    flags: u32,
    code: u32,
    interpretation: ?Format,
) dds.Error!LegacyLayout {
    // Alpha presence can modify a FourCC. A second storage kind contradicts it.
    if (flags & PixelFormatFields.storage_kinds != 0) return error.UnsupportedFormat;
    for (four_cc_layouts) |entry| {
        if (code == entry.code) return entry.layout;
    }
    if (code >= 1 and code <= 255) {
        const selected = interpretation orelse return error.UnsupportedFormat;
        return .{ .format = selected, .numeric_four_cc = code };
    }
    return error.UnsupportedFormat;
}

pub fn decodeLegacyMasks(pixel: PixelFormatFields) dds.Error!Format {
    // All mask formats compare the recognized layout bits and ignore unrelated modifiers.
    const recognized = PixelFormatFields.storage_kinds | PixelFormatFields.alpha_pixels;
    const layout_flags = pixel.flags & recognized;
    const matched = switch (layout_flags) {
        inline PixelFormatFields.alpha,
        PixelFormatFields.luminance,
        PixelFormatFields.luminance | PixelFormatFields.alpha_pixels,
        PixelFormatFields.rgb,
        PixelFormatFields.rgb | PixelFormatFields.alpha_pixels,
        => |flags| matchLegacyMasks(
            flags,
            pixel,
        ),
        else => null,
    } orelse return error.UnsupportedFormat;
    return matched;
}

inline fn matchLegacyMasks(comptime flags: u32, pixel: PixelFormatFields) ?Format {
    inline for (mask_layouts) |entry| {
        const mask = entry.pixel_fields;
        if (comptime mask.flags != flags) continue;
        const bits_match = pixel.bit_count == mask.bit_count;
        if (bits_match and std.mem.eql(u32, &pixel.masks, &mask.masks)) return entry.format;
    }
    return null;
}

const LegacyEncodings = struct {
    unknown_alpha: ?*const PixelFormatFields = null,
    premultiplied_alpha: ?*const PixelFormatFields = null,
};

// Point to immutable declarations so sizing and writing can share the same wire fields.
const legacy_encodings = encodings: {
    var result: std.enums.EnumArray(Format, LegacyEncodings) = .initFill(.{});
    for (four_cc_layouts) |entry| {
        const encodings = result.getPtr(entry.layout.format);
        const selected = switch (entry.layout.alpha_mode) {
            .unknown => &encodings.unknown_alpha,
            .premultiplied => &encodings.premultiplied_alpha,
            else => unreachable,
        };
        if (selected.* == null) {
            selected.* = &PixelFormatFields{
                .flags = PixelFormatFields.four_cc_flag,
                .four_cc = entry.code,
            };
        }
    }
    for (&mask_layouts) |*entry| {
        const encodings = result.getPtr(entry.format);
        if (encodings.unknown_alpha == null) encodings.unknown_alpha = &entry.pixel_fields;
    }
    break :encodings result;
};

pub fn legacyPixelFields(format: Format, alpha: TextureInfo.AlphaMode) ?*const PixelFormatFields {
    const encodings = legacy_encodings.get(format);
    return switch (alpha) {
        .unknown => encodings.unknown_alpha,
        .premultiplied => encodings.premultiplied_alpha,
        else => null,
    };
}

test "DDS legacy mask declarations round trip through their storage flags" {
    for (mask_layouts) |entry| {
        const pixel = legacyPixelFields(entry.format, .unknown).?;
        try std.testing.expectEqual(entry.format, try decodeLegacyMasks(pixel.*));
    }
}

test "DDS alpha-only masks ignore unrelated flags and require the alpha-only layout bits" {
    const pixel: PixelFormatFields = .{
        .flags = 0x80000002,
        .bit_count = 8,
        .masks = .{ 0, 0, 0, 0xff },
    };
    try std.testing.expectEqual(.a8, try decodeLegacyMasks(pixel));
    var conflicting = pixel;
    conflicting.flags |= 0x40;
    try std.testing.expectError(error.UnsupportedFormat, decodeLegacyMasks(conflicting));
    conflicting.flags = pixel.flags | 0x1;
    try std.testing.expectError(error.UnsupportedFormat, decodeLegacyMasks(conflicting));
}

test "DDS legacy FourCC writer selects the first alias for a layout" {
    try std.testing.expectEqual(fourCc("BC4U"), legacyPixelFields(.bc4, .unknown).?.four_cc);
    try std.testing.expectEqual(fourCc("ATI2"), legacyPixelFields(.bc5, .unknown).?.four_cc);
    try std.testing.expectEqual(fourCc("DXT2"), legacyPixelFields(.bc2, .premultiplied).?.four_cc);
    try std.testing.expectEqual(fourCc("DXT4"), legacyPixelFields(.bc3, .premultiplied).?.four_cc);
    try std.testing.expectEqual(null, legacyPixelFields(.bc1, .premultiplied));
}
