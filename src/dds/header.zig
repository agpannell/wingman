//! DDS wire fields. The common prefix identifies a legacy header or a DX10 extension. Parsed
//! declarations supply the geometry for admission.

const std = @import("std");
const dds = @import("../dds.zig");
const pixel_format = @import("pixel_format.zig");
const PixelFormatFields = pixel_format.PixelFormatFields;
const RowLayout = @import("RowLayout.zig");
const TextureInfo = dds.TextureInfo;

const magic = "DDS ";
const legacy_size = 128;
pub const extended_size = 148;
const main_header_size = 124;
const pixel_format_size = 32;

// Little-endian word offsets in the file, including the four-byte signature.
// https://learn.microsoft.com/en-us/windows/win32/direct3ddds/dds-header
// https://learn.microsoft.com/en-us/windows/win32/direct3ddds/dds-header-dxt10
const Field = enum(usize) {
    header_size = 4,
    flags = 8,
    height = 12,
    width = 16,
    depth = 24,
    mip_count = 28,
    pixel_format_size = 76,
    pixel_flags = 80,
    four_cc = 84,
    pixel_bit_count = 88,
    red_mask = 92,
    green_mask = 96,
    blue_mask = 100,
    alpha_mask = 104,
    caps2 = 112,
    dxgi_format = 128,
    resource_dimension = 132,
    misc_flags = 136,
    array_size = 140,
    alpha_mode = 144,
};

const ResourceDimension = enum(u32) { texture_1d = 2, texture_2d = 3, texture_3d = 4 };

const height_flag = 0x2;
const depth_flag = 0x800000;
const cube_cap = 0x200;
const cube_face_shift = 10;
const volume_cap = 0x200000;
const dx10_cube_flag = 0x4;

/// The common prefix identifies which header fields follow.
pub const Prefix = struct {
    pixel_flags: u32,
    /// Meaningful when pixel_flags declares a FourCC. Format decoding rejects a declared zero.
    four_cc: u32,

    pub fn isDx10(self: Prefix) bool {
        return self.four_cc == PixelFormatFields.dx10.four_cc;
    }

    pub fn headerByteCount(self: Prefix) usize {
        return if (self.isDx10()) extended_size else legacy_size;
    }
};

pub fn readPrefix(bytes: []const u8) dds.Layout.HeaderSizeError!Prefix {
    if (bytes.len < legacy_size) return error.InvalidDds;
    const signature_and_size = std.mem.readInt(u64, bytes[0..8], .little);
    const signature = std.mem.readInt(u32, magic, .little);
    const size_word: u64 = main_header_size;
    const expected = (size_word << 32) | signature;
    if (signature_and_size != expected) return error.InvalidDds;
    if (readU32(bytes, .pixel_format_size) != pixel_format_size) return error.InvalidDds;
    const flags = readU32(bytes, .pixel_flags);
    return .{
        .pixel_flags = flags,
        .four_cc = if (flags & PixelFormatFields.four_cc_flag != 0) readU32(bytes, .four_cc) else 0,
    };
}

/// Decoded texture declarations, storage geometry, and the original code for an interpreted pixel
/// format.
pub const TextureDeclaration = struct {
    texture: TextureInfo,
    storage_unit: RowLayout.StorageUnit,
    interpretation: ?dds.Layout.Interpretation = null,
};

/// Decodes the header identified by the validated prefix and returns its byte count. Unused
/// dimensions and a zero mip count become one.
pub inline fn readTextureDeclaration(
    bytes: []const u8,
    prefix: Prefix,
    interpretation: ?dds.Format,
    declaration: *TextureDeclaration,
) dds.Error!usize {
    if (prefix.isDx10()) {
        if (bytes.len < extended_size) return error.InvalidDds;
        try readDx10TextureDeclaration(bytes, prefix.pixel_flags, interpretation, declaration);
        return extended_size;
    }
    try readLegacyTextureDeclaration(bytes, prefix, interpretation, declaration);
    return legacy_size;
}

inline fn readLegacyTextureDeclaration(
    bytes: []const u8,
    prefix: Prefix,
    interpretation: ?dds.Format,
    declaration: *TextureDeclaration,
) dds.Error!void {
    const resource_caps = readU32(bytes, .caps2);
    const cube = resource_caps & cube_cap != 0;
    const face_mask: u6 = @truncate(resource_caps >> cube_face_shift);
    if (cube != (face_mask != 0)) return error.InvalidDds;
    const volume = resource_caps & volume_cap != 0 or readU32(bytes, .flags) & depth_flag != 0;
    const pixel_flags = prefix.pixel_flags;
    if (pixel_flags & PixelFormatFields.four_cc_flag != 0) {
        const layout = try pixel_format.decodeLegacyFourCc(
            pixel_flags,
            prefix.four_cc,
            interpretation,
        );
        storeLegacyTextureDeclaration(bytes, volume, face_mask, layout, declaration);
    } else {
        try readLegacyMaskedTextureDeclaration(bytes, pixel_flags, volume, face_mask, declaration);
    }
}

inline fn storeLegacyTextureDeclaration(
    bytes: []const u8,
    volume: bool,
    face_mask: u6,
    layout: pixel_format.LegacyLayout,
    declaration: *TextureDeclaration,
) void {
    declaration.* = .{
        .texture = .{
            .width = readU32(bytes, .width),
            .height = readU32(bytes, .height),
            .depth = if (volume) declaredDepth(bytes) else 1,
            .dimension = if (volume) .three else .two,
            .face_mask = face_mask,
            .mip_count = @max(1, declaredMipCount(bytes)),
            .format = layout.format,
            .alpha_mode = layout.alpha_mode,
        },
        .storage_unit = RowLayout.storageUnit(layout.format),
        .interpretation = if (layout.numeric_four_cc) |code| .{ .numeric_four_cc = code } else null,
    };
}

noinline fn readLegacyMaskedTextureDeclaration(
    bytes: []const u8,
    pixel_flags: u32,
    volume: bool,
    face_mask: u6,
    declaration: *TextureDeclaration,
) dds.Error!void {
    const stored_format = try pixel_format.decodeLegacyMasks(.{
        .flags = pixel_flags,
        .bit_count = readU32(bytes, .pixel_bit_count),
        .masks = .{
            readU32(bytes, .red_mask),
            readU32(bytes, .green_mask),
            readU32(bytes, .blue_mask),
            readU32(bytes, .alpha_mask),
        },
    });
    storeLegacyTextureDeclaration(
        bytes,
        volume,
        face_mask,
        .{ .format = stored_format },
        declaration,
    );
}

inline fn readDx10TextureDeclaration(
    bytes: []const u8,
    pixel_flags: u32,
    interpretation: ?dds.Format,
    declaration: *TextureDeclaration,
) dds.Error!void {
    if (pixel_flags & PixelFormatFields.storage_kinds != 0) return error.UnsupportedFormat;
    const dimension: TextureInfo.Dimension = switch (readU32(bytes, .resource_dimension)) {
        @backingInt(ResourceDimension.texture_1d) => .one,
        @backingInt(ResourceDimension.texture_2d) => .two,
        @backingInt(ResourceDimension.texture_3d) => .three,
        else => return error.UnsupportedFormat,
    };
    const misc_flags = readU32(bytes, .misc_flags);
    // Only the cube flag and the five defined alpha mode values belong to this profile.
    if (misc_flags & ~@as(u32, dx10_cube_flag) != 0) return error.UnsupportedFormat;
    const height = readU32(bytes, .height);
    if (dimension == .one and readU32(bytes, .flags) & height_flag != 0 and height != 1) {
        return error.InvalidDds;
    }
    const alpha = std.enums.fromInt(
        TextureInfo.AlphaMode,
        readU32(bytes, .alpha_mode),
    ) orelse return error.UnsupportedFormat;
    const cube = misc_flags & dx10_cube_flag != 0;
    const format_code = readU32(bytes, .dxgi_format);
    const concrete = pixel_format.decodeDxgi(format_code);
    const stored_format = if (concrete) |layout| layout.format else blk: {
        const selected = interpretation orelse return error.UnsupportedFormat;
        if (!pixel_format.compatibleTypeless(format_code, selected)) {
            return error.UnsupportedFormat;
        }
        break :blk selected;
    };
    const unit = if (concrete) |entry| entry.storage_unit else RowLayout.storageUnit(stored_format);
    // The extension owns topology. A declared 1D height must agree. A 3D resource uses its depth
    // word even when the producer omits the redundant base depth flag.
    declaration.* = .{
        .texture = .{
            .width = readU32(bytes, .width),
            .height = if (dimension == .one) 1 else height,
            .depth = if (dimension == .three) declaredDepth(bytes) else 1,
            .dimension = dimension,
            .array_count = readU32(bytes, .array_size),
            .face_mask = if (cube) TextureInfo.all_faces else 0,
            .mip_count = @max(1, declaredMipCount(bytes)),
            .format = stored_format,
            .transfer = if (concrete) |layout| layout.transfer else .unspecified,
            .alpha_mode = alpha,
        },
        .storage_unit = unit,
        .interpretation = if (concrete == null) .{ .typeless_dxgi = format_code } else null,
    };
}

fn readU32(bytes: []const u8, field: Field) u32 {
    return std.mem.readInt(u32, bytes[@backingInt(field)..][0..4], .little);
}

// Read after validating the common prefix. These words may be normalized during decoding.
pub inline fn declaredMipCount(bytes: []const u8) u32 {
    return readU32(bytes, .mip_count);
}

pub inline fn declaredDepth(bytes: []const u8) u32 {
    return readU32(bytes, .depth);
}
