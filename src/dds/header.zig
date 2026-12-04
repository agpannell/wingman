//! DDS wire fields. The common prefix identifies a legacy header or a DX10 extension. Parsed
//! declarations supply the geometry for admission. Output carries the fields needed to serialize a
//! concrete header.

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
    pitch_or_linear_size = 20,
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
    caps = 108,
    caps2 = 112,
    dxgi_format = 128,
    resource_dimension = 132,
    misc_flags = 136,
    array_size = 140,
    alpha_mode = 144,
};

const ResourceDimension = enum(u32) { texture_1d = 2, texture_2d = 3, texture_3d = 4 };

const height_flag = 0x2;
const pitch_flag = 0x8;
const mip_count_flag = 0x20000;
const linear_size_flag = 0x80000;
const depth_flag = 0x800000;
const required_flags = 0x1007;
const texture_cap = 0x1000;
const complex_cap = 0x8;
const mip_cap = 0x400000;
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

const OutputFormat = union(enum) { legacy: *const PixelFormatFields, dxgi: u32 };

/// Selected wire declaration. Output sizing supplies the pitch word before serialization.
pub const Output = struct {
    declaration: OutputFormat,
    // Zero until the writer supplies the base mip's row pitch or compressed plane size.
    pitch_or_linear_size: u32 = 0,

    pub fn byteCount(self: Output) usize {
        return if (self.isDx10()) extended_size else legacy_size;
    }

    pub fn isDx10(self: Output) bool {
        return self.declaration == .dxgi;
    }

    /// Writes into a buffer of byteCount() bytes using the checked texture measured by the writer.
    /// Requires the base mip's checked pitch word.
    pub inline fn write(self: Output, texture: TextureInfo, bytes: []u8) void {
        std.debug.assert(self.pitch_or_linear_size != 0);
        const cube = texture.face_mask != 0;
        const volume = texture.dimension == .three;
        const mipmapped = texture.mip_count > 1;
        var flags: u32 = required_flags | mip_count_flag;
        flags |= if (texture.format.isBlockCompressed()) linear_size_flag else pitch_flag;
        if (volume) flags |= depth_flag;
        var caps: u32 = texture_cap;
        if (mipmapped) caps |= mip_cap;
        if (mipmapped or cube or volume or texture.array_count > 1) caps |= complex_cap;
        const face_bits: u32 = texture.face_mask;
        const cube_caps = cube_cap | (face_bits << cube_face_shift);
        const resource_caps = if (volume) volume_cap else if (cube) cube_caps else 0;
        const pixels = switch (self.declaration) {
            .legacy => |pixel| pixel,
            .dxgi => &PixelFormatFields.dx10,
        };
        // Reserved words before the pixel format and after the capabilities.
        @memset(bytes[32..76], 0);
        @memset(bytes[116..128], 0);
        @memcpy(bytes[0..4], magic);
        writeU32(bytes, .header_size, main_header_size);
        writeU32(bytes, .flags, flags);
        writeU32(bytes, .height, texture.height);
        writeU32(bytes, .width, texture.width);
        writeU32(bytes, .pitch_or_linear_size, self.pitch_or_linear_size);
        writeU32(bytes, .depth, texture.depth);
        writeU32(bytes, .mip_count, texture.mip_count);
        writeU32(bytes, .pixel_format_size, pixel_format_size);
        writeU32(bytes, .pixel_flags, pixels.flags);
        writeU32(bytes, .four_cc, pixels.four_cc);
        writeU32(bytes, .pixel_bit_count, pixels.bit_count);
        const mask_fields = [_]Field{ .red_mask, .green_mask, .blue_mask, .alpha_mask };
        inline for (mask_fields, 0..) |field, index| writeU32(bytes, field, pixels.masks[index]);
        writeU32(bytes, .caps, caps);
        writeU32(bytes, .caps2, resource_caps);
        if (self.declaration == .dxgi) {
            writeU32(bytes, .dxgi_format, self.declaration.dxgi);
            const dimension: ResourceDimension = switch (texture.dimension) {
                .one => .texture_1d,
                .two => .texture_2d,
                .three => .texture_3d,
            };
            writeU32(bytes, .resource_dimension, @backingInt(dimension));
            writeU32(bytes, .misc_flags, if (cube) dx10_cube_flag else 0);
            writeU32(bytes, .array_size, texture.array_count);
            writeU32(bytes, .alpha_mode, @backingInt(texture.alpha_mode));
        }
    }
};

/// Chooses a concrete header declaration for a checked texture and its output policy.
pub fn selectOutput(texture: TextureInfo, policy: dds.WriteOptions.HeaderPolicy) dds.Error!Output {
    // Prefer DXGI for BC4/5 aliases and the historically ambiguous 10:10:10:2 legacy masks.
    const prefer_dx10 = switch (texture.format) {
        .bc4, .bc4_snorm, .bc5, .bc5_snorm, .rgba10a2 => true,
        else => false,
    };
    const partial_cube = texture.face_mask != 0 and texture.face_mask != TextureInfo.all_faces;
    const try_legacy = switch (policy) {
        .legacy => true,
        .automatic => partial_cube or !prefer_dx10,
        .dx10 => false,
    };
    const legacy_topology = texture.dimension != .one and texture.array_count == 1;
    if (try_legacy and legacy_topology and texture.transfer == .unspecified) {
        if (pixel_format.legacyPixelFields(texture.format, texture.alpha_mode)) |pixel| {
            return .{ .declaration = .{ .legacy = pixel } };
        }
    }
    if (policy == .legacy or partial_cube) return error.UnsupportedFormat;
    const dxgi = pixel_format.encodeDxgi(
        texture.format,
        texture.transfer,
    ) orelse return error.UnsupportedFormat;
    return .{ .declaration = .{ .dxgi = dxgi } };
}

fn readU32(bytes: []const u8, field: Field) u32 {
    return std.mem.readInt(u32, bytes[@backingInt(field)..][0..4], .little);
}

fn writeU32(bytes: []u8, field: Field, value: u32) void {
    std.mem.writeInt(u32, bytes[@backingInt(field)..][0..4], value, .little);
}

// Read after validating the common prefix. These words may be normalized during decoding.
pub inline fn declaredMipCount(bytes: []const u8) u32 {
    return readU32(bytes, .mip_count);
}

pub inline fn declaredDepth(bytes: []const u8) u32 {
    return readU32(bytes, .depth);
}
