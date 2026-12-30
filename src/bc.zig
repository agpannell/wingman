//! Encode and decode BC1–BC7 GPU texture data on the CPU. Each stored block represents a 4×4 tile
//! of texels (texture pixels). Each texel selects a value from a palette built from the block's
//! stored endpoints.
//!
//! Choose a [Format](#wingman.bc.Format) for the stored blocks. The one-block functions use caller
//! buffers. BC1–BC3 and BC7 use RGBA8. BC4 and BC5 use one or two normalized bytes per texel. Use
//! [decodeBlockF32](#wingman.bc.decodeBlockF32) and [encodeBlockF32](#wingman.bc.encodeBlockF32)
//! for BC6H's native floating-point RGB.
//!
//! [EncodedImage](#wingman.bc.EncodedImage) borrows blocks for raster decoding.
//! [TexelImage](#wingman.bc.TexelImage) borrows samples for raster encoding. Both accept pitched
//! rows, write into caller storage or allocate tightly packed output, and can use a caller's
//! `std.Io` provider. The caller selects the BC1 alpha interpretation and applies any transfer
//! function using the container's metadata.

const std = @import("std");
const block = @import("bc/block.zig");

pub const EncodedImage = @import("bc/EncodedImage.zig");
pub const TexelImage = @import("bc/TexelImage.zig");
pub const DecodeError = block.DecodeError;
pub const decodeBlock = block.decodeBlock;
pub const decodeBlockF32 = block.decodeBlockF32;
pub const Effort = block.Effort;
pub const EncodeOptions = block.EncodeOptions;
pub const EncodeError = block.EncodeError;
pub const EncodeF32Error = block.EncodeF32Error;
pub const blockEncodeWorkUnits = block.blockEncodeWorkUnits;
pub const encodeBlock = block.encodeBlock;
pub const encodeBlockF32 = block.encodeBlockF32;

/// Wire encoding of one 4×4 BC block, including its channel interpretation.
pub const Format = enum {
    /// BC1 RGB. In three-color mode, selector 3 reconstructs opaque black.
    bc1_rgb,
    /// BC1 with one-bit alpha. In three-color mode, selector 3 reconstructs transparent black.
    bc1_rgba,
    /// BC2 color with an independent four-bit alpha value per texel.
    bc2,
    /// BC3 color with an independent interpolated alpha palette.
    bc3,
    /// BC4 with one unsigned normalized component.
    bc4_unorm,
    /// BC4 with one signed normalized component.
    bc4_snorm,
    /// BC5 with independent unsigned normalized red and green components.
    bc5_unorm,
    /// BC5 with independent signed normalized red and green components.
    bc5_snorm,
    /// BC6H unsigned floating-point RGB.
    bc6h_ufloat,
    /// BC6H signed floating-point RGB.
    bc6h_sfloat,
    /// BC7 RGB color and alpha with per-block modes.
    bc7,

    /// Number of encoded bytes for all sixteen texels.
    pub fn encodedBlockByteCount(self: Format) usize {
        return switch (self) {
            .bc1_rgb, .bc1_rgba, .bc4_unorm, .bc4_snorm => 8,
            .bc2, .bc3, .bc5_unorm, .bc5_snorm, .bc6h_ufloat, .bc6h_sfloat, .bc7 => 16,
        };
    }

    /// Native component layout used for input to the encoder and output from the decoder.
    pub fn decodedTexelLayout(self: Format) TexelLayout {
        return switch (self) {
            .bc1_rgb, .bc1_rgba, .bc2, .bc3, .bc7 => .rgba8,
            .bc4_unorm => .r8_unorm,
            .bc4_snorm => .r8_snorm,
            .bc5_unorm => .rg8_unorm,
            .bc5_snorm => .rg8_snorm,
            .bc6h_ufloat, .bc6h_sfloat => .rgb_f32,
        };
    }
};

/// Numeric representation and component order of native texels.
pub const TexelLayout = enum {
    /// Red, green, blue and alpha, each as an unsigned byte.
    rgba8,
    /// One unsigned normalized red byte in 0..255.
    r8_unorm,
    /// One signed normalized red byte stored as two's complement in -127..127.
    r8_snorm,
    /// Interleaved red and green, each an unsigned normalized byte in 0..255.
    rg8_unorm,
    /// Interleaved red and green, each a two's-complement normalized byte in -127..127.
    rg8_snorm,
    /// Interleaved red, green and blue in native `f32` values.
    rgb_f32,

    /// Number of components in one native texel.
    pub fn componentCount(self: TexelLayout) usize {
        return switch (self) {
            .r8_unorm, .r8_snorm => 1,
            .rg8_unorm, .rg8_snorm => 2,
            .rgba8 => 4,
            .rgb_f32 => 3,
        };
    }

    /// Number of bytes occupied by one native texel.
    pub fn byteCount(self: TexelLayout) usize {
        return self.componentCount() * if (self == .rgb_f32) @as(usize, @sizeOf(f32)) else 1;
    }
};

test "BC formats describe the stored block and the decoded texels" {
    const cases = [_]struct {
        format: Format,
        encoded_bytes: usize,
        layout: TexelLayout,
        texel_bytes: usize,
    }{
        .{ .format = .bc1_rgb, .encoded_bytes = 8, .layout = .rgba8, .texel_bytes = 4 },
        .{ .format = .bc1_rgba, .encoded_bytes = 8, .layout = .rgba8, .texel_bytes = 4 },
        .{ .format = .bc2, .encoded_bytes = 16, .layout = .rgba8, .texel_bytes = 4 },
        .{ .format = .bc3, .encoded_bytes = 16, .layout = .rgba8, .texel_bytes = 4 },
        .{ .format = .bc4_unorm, .encoded_bytes = 8, .layout = .r8_unorm, .texel_bytes = 1 },
        .{ .format = .bc4_snorm, .encoded_bytes = 8, .layout = .r8_snorm, .texel_bytes = 1 },
        .{ .format = .bc5_unorm, .encoded_bytes = 16, .layout = .rg8_unorm, .texel_bytes = 2 },
        .{ .format = .bc5_snorm, .encoded_bytes = 16, .layout = .rg8_snorm, .texel_bytes = 2 },
        .{ .format = .bc6h_ufloat, .encoded_bytes = 16, .layout = .rgb_f32, .texel_bytes = 12 },
        .{ .format = .bc6h_sfloat, .encoded_bytes = 16, .layout = .rgb_f32, .texel_bytes = 12 },
        .{ .format = .bc7, .encoded_bytes = 16, .layout = .rgba8, .texel_bytes = 4 },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.encoded_bytes, case.format.encodedBlockByteCount());
        try std.testing.expectEqual(case.layout, case.format.decodedTexelLayout());
        try std.testing.expectEqual(case.texel_bytes, case.layout.byteCount());
    }
}

test {
    _ = block;
    _ = EncodedImage;
    _ = TexelImage;
}
