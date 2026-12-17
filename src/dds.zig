//! Inspect and write DirectDraw Surface (DDS) texture containers. DDS stores texels (texture
//! samples) or compressed blocks for textures, arrays, cube maps and volumes. Mips are smaller
//! resolutions of the same texture. A depth plane is one 2D layer of samples within a volume mip.
//!
//! [Container.open](#wingman.dds.Container.open) validates and borrows a complete file.
//! [Container.openSlice](#wingman.dds.Container.openSlice) borrows one plane after validation.
//! [Layout.inspect](#wingman.dds.Layout.inspect) derives file ranges from the header alone.
//! [MipTable.init](#wingman.dds.MipTable.init) prepares shared geometry for repeated lookups.
//!
//! [TextureInput](#wingman.dds.TextureInput) copies supplied bytes to caller storage or one
//! allocation. [TextureOutput](#wingman.dds.TextureOutput) prepares a DDS for producers that write
//! directly into the final buffer. Both preserve the stored sample representation. Sample
//! interpretation, block reconstruction and GPU upload belong to the caller.
//!
//! [DDS format guide](https://learn.microsoft.com/windows/win32/direct3ddds/dx-graphics-dds-pguide)

const std = @import("std");
const RowLayout = @import("dds/RowLayout.zig");
const pixel_format = @import("dds/pixel_format.zig");
const mip_chain_size = @import("dds/mip_chain_size.zig");

pub const Container = @import("dds/Container.zig");
pub const Layout = @import("dds/Layout.zig");
pub const MipTable = @import("dds/MipTable.zig");
pub const TextureInfo = @import("dds/TextureInfo.zig");
pub const TextureInput = @import("dds/TextureInput.zig");
pub const TextureOutput = @import("dds/TextureOutput.zig");

/// Storage of one texel or four-by-four BC block. Unpacked layouts such as `rgba8` name channels in
/// storage order. Multi-byte components and packed texel words use little-endian byte order.
/// Integer color and alpha samples describe normalized values, with signed normalization identified
/// by the `_snorm` suffix. `TextureInfo` carries the separate transfer and alpha declarations.
/// Callers interpret the samples and perform any color conversion.
pub const Format = enum {
    bc1,
    bc2,
    bc3,
    bc4,
    bc5,
    bc4_snorm,
    bc5_snorm,
    /// BC6H with unsigned floating-point RGB.
    bc6_unsigned,
    /// BC6H with signed floating-point RGB.
    bc6_signed,
    bc7,
    r8,
    rg8,
    r16,
    rg16,
    rgba8,
    rgba16,
    r16_float,
    rg16_float,
    rgba16_float,
    r32_float,
    rg32_float,
    rgb32_float,
    rgba32_float,
    /// Three unsigned floating-point channels packed into one 32-bit word.
    r11g11b10_float,
    /// Three nine-bit mantissas and one shared five-bit exponent.
    rgb9e5,
    /// Red in the low ten bits, then green and blue. Alpha occupies the high two bits.
    rgba10a2,
    /// RGBA8 byte order with an unused fourth byte.
    rgbx8,
    bgra8,
    /// Blue in the low ten bits, then green and red. Alpha occupies the high two bits.
    bgra10a2,
    /// BGRA8 byte order with an unused fourth byte.
    bgrx8,
    bgr8,
    /// Red in the high five bits, green in the middle and blue in the low five bits.
    rgb565,
    /// Alpha in the high bit, followed by five bits each of red, green and blue.
    argb1555,
    /// ARGB1555 bit order with the high bit unused.
    xrgb1555,
    /// Alpha in the high four bits, followed by four bits each of red, green and blue.
    argb4444,
    /// ARGB4444 bit order with the high four bits unused.
    xrgb4444,
    /// Eight bits of luminance.
    l8,
    /// Sixteen bits of luminance.
    l16,
    /// Eight bits of luminance below eight bits of alpha.
    a8l8,
    /// Four bits of luminance below four bits of alpha.
    a4l4,
    /// Eight bits of alpha.
    a8,

    /// A zero extent or an encoded size that cannot be represented on this target.
    pub const SizeError = error{ InvalidDds, SizeOverflow };

    /// Whether storage uses four-by-four texel blocks.
    pub fn isBlockCompressed(self: Format) bool {
        return switch (self) {
            .bc1,
            .bc2,
            .bc3,
            .bc4,
            .bc5,
            .bc4_snorm,
            .bc5_snorm,
            .bc6_unsigned,
            .bc6_signed,
            .bc7,
            => true,
            else => false,
        };
    }

    /// Bytes in one stored block for a BC format, or one stored texel for a raw format.
    pub fn unitByteCount(self: Format) usize {
        return switch (self) {
            .bc1, .bc4, .bc4_snorm => 8,
            .bc2, .bc3, .bc5, .bc5_snorm, .bc6_unsigned, .bc6_signed, .bc7 => 16,
            .r8, .l8, .a4l4, .a8 => 1,
            .rg8,
            .r16,
            .r16_float,
            .rgb565,
            .argb1555,
            .xrgb1555,
            .argb4444,
            .xrgb4444,
            .l16,
            .a8l8,
            => 2,
            .bgr8 => 3,
            .rgba8,
            .rgba10a2,
            .rgbx8,
            .bgra8,
            .bgra10a2,
            .bgrx8,
            .rg16,
            .rg16_float,
            .r32_float,
            .r11g11b10_float,
            .rgb9e5,
            => 4,
            .rgba16, .rgba16_float, .rg32_float => 8,
            .rgb32_float => 12,
            .rgba32_float => 16,
        };
    }

    /// Number of stored units covering a width or height in texels. Zero returns zero. A partial BC
    /// block takes one unit. Depth is already a plane count and uses no block rounding.
    pub fn axisUnitCount(self: Format, extent: u32) usize {
        if (extent == 0) return 0;
        return RowLayout.coveringUnits(extent, if (self.isBlockCompressed()) 2 else 0);
    }

    /// Exact unpadded bytes in one texel row or BC block row of a nonzero width.
    pub fn rowByteCount(self: Format, width: u32) SizeError!usize {
        if (width == 0) return error.InvalidDds;
        return std.math.mul(
            usize,
            self.axisUnitCount(width),
            self.unitByteCount(),
        ) catch error.SizeOverflow;
    }

    /// Exact unpadded bytes in one plane of nonzero width and height. Applies no resource limit.
    pub fn sliceByteCount(self: Format, width: u32, height: u32) SizeError!usize {
        if (height == 0) return error.InvalidDds;
        const row = try self.rowByteCount(width);
        return std.math.mul(usize, row, self.axisUnitCount(height)) catch error.SizeOverflow;
    }
};

/// Failures shared by DDS readers and writers.
pub const Error = error{
    /// The framing, dimensions, file length, source layout or read alignment is invalid.
    InvalidDds,
    /// Wingman cannot interpret the declaration or express it with the requested header and rows.
    UnsupportedFormat,
    /// At least one bound in Limits would be exceeded.
    LimitExceeded,
    /// A required size does not fit the target integer type or a DDS header field.
    SizeOverflow,
};

/// The caller buffer is too short or its file prefix overlaps the source or prepared output plan.
pub const OutputStorageError = error{ DestinationTooSmall, OverlappingStorage };

/// Inclusive bounds on the entire texture, even when opening just one plane. Set the same limits in
/// [OpenOptions](#wingman.dds.OpenOptions) and [WriteOptions](#wingman.dds.WriteOptions) to apply
/// one budget in both directions. These bounds describe stored data. A decoded image may need more
/// memory.
pub const Limits = struct {
    /// Maximum complete file size, including header and any row padding.
    maximum_encoded_bytes: usize = 256 * 1024 * 1024,
    /// Maximum base width and height in texels and maximum base depth in planes.
    maximum_extent: u32 = 4096,
    /// Maximum levels per element or face, including mip zero. Geometry also bounds this count.
    /// Halving the default maximum extent of 4096 down to one allows 13 levels.
    maximum_mip_count: u32 = @bitSizeOf(u32),
    /// Maximum total planes across all layers, stored faces and mips. For a volume, add the depths
    /// of all levels. A depth of four followed by two and one counts as seven planes.
    maximum_slices: usize = 1024 * 1024,
};

/// How to read a DDS header and check the resulting layout. Start with the defaults. Supply missing
/// storage details only when you know how the file was produced.
pub const OpenOptions = struct {
    /// Independent limits on file bytes, base extents, mips per chain and total stored planes.
    limits: Limits = .{},
    /// Explicit power-of-two alignment in bytes for raw rows, including DX10 files. Compressed rows
    /// require one. Null prefers tight rows and infers DWORD padding only for legacy files. If
    /// header-only inspection finds different tight and padded sizes, pass the file size or
    /// alignment.
    row_alignment: ?u32 = null,
    /// Concrete storage for an ambiguous format. Wingman checks a typeless DXGI code against its
    /// family. For a legacy numeric FourCC (1 through 255), the caller must verify the producer's
    /// convention. Concrete declarations take precedence. This choice neither converts samples nor
    /// declares sRGB. [Layout](#wingman.dds.Layout) records the original code when used.
    interpretation: ?Format = null,
};

/// How to write a DDS file. The defaults choose a header that can represent the texture and pack
/// rows tightly. Use the same options for sizing and writing.
pub const WriteOptions = struct {
    /// Header policy. The selected header must express every supplied declaration.
    header: HeaderPolicy = .automatic,
    /// Output row spacing. For individual planes this is independent of the source pitch. A
    /// complete payload must already include the selected padding.
    row_alignment: RowAlignment = .tight,
    /// Bounds on the complete file and its dimensions, checked before allocating or writing.
    limits: Limits = .{},

    /// Selects the header that describes the samples. An incompatible choice gives
    /// UnsupportedFormat. The writer never converts samples to fit a header.
    pub const HeaderPolicy = enum {
        /// Prefer legacy when possible, except for tight RGBA10A2 and signed or unsigned BC4 and
        /// BC5, which favor DX10. Partial cubes and DWORD rows always require legacy.
        automatic,
        /// Require legacy masks or FourCC. Permits partial cubes and legacy-only storage layouts.
        legacy,
        /// Require a concrete DXGI format. A cube must include all six faces. Supports arrays, 1D
        /// textures and sRGB.
        dx10,
    };

    /// Row storage in the resulting file.
    pub const RowAlignment = enum {
        /// Start each row immediately after the preceding row's sample bytes.
        tight,
        /// Round each uncompressed legacy row up to a multiple of four bytes. The slice writer
        /// fills the extra bytes with zeros. A packed payload preserves those bytes.
        dword,
    };
};

test "DDS encoded size includes complete blocks and checks the full extent range" {
    try std.testing.expectEqual(16, try Format.bc1.sliceByteCount(5, 3));
    try std.testing.expectEqual(64, try Format.bc7.sliceByteCount(7, 5));
    try std.testing.expectEqual(60, try Format.rgba8.sliceByteCount(5, 3));
    try std.testing.expectEqual(1073741824, Format.bc1.axisUnitCount(0xffffffff));
    try std.testing.expectEqual(0xffffffff, Format.r8.axisUnitCount(0xffffffff));
    try std.testing.expectError(error.InvalidDds, Format.bc1.sliceByteCount(0, 1));
    try std.testing.expectError(error.InvalidDds, Format.bc1.sliceByteCount(1, 0));
    try std.testing.expectError(
        error.SizeOverflow,
        Format.rgba32_float.sliceByteCount(0xffffffff, 0xffffffff),
    );
}

test {
    _ = Container;
    _ = Layout;
    _ = MipTable;
    _ = TextureInfo;
    _ = TextureInput;
    _ = TextureOutput;
    _ = pixel_format;
    _ = mip_chain_size;
}
