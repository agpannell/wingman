//! Single-block admission and the shared dispatch for BC reconstruction and fitting.

const std = @import("std");
const byte_ranges = @import("../common/byte_ranges.zig");
const ColorBlock = @import("ColorBlock.zig");
const ColorFit = @import("ColorFit.zig");
const ScalarBlock = @import("ScalarBlock.zig");
const ScalarFit = @import("ScalarFit.zig");
const Bc6hFit = @import("Bc6hFit.zig");
const Bc7Fit = @import("Bc7Fit.zig");
const bc6h = @import("bc6h.zig");
const bc7 = @import("bc7.zig");
const bptc = @import("bptc.zig");
const Format = @import("../bc.zig").Format;

/// Format or storage failure before reconstructing one block.
pub const DecodeError = error{
    /// The format requires the other destination sample type.
    UnsupportedFormat,
    /// The input ends before the block is complete.
    TruncatedBlock,
    /// The destination cannot hold all sixteen reconstructed texels.
    DestinationTooSmall,
    /// The used input and destination prefixes overlap.
    OverlappingStorage,
};

/// Bounded search over palette endpoints. Wider searches retain earlier candidates under Wingman's
/// sum of squared component errors.
pub const Effort = enum {
    /// Uses a short search starting from texel bounds. BC6H and BC7 fit a single subset.
    fast,
    /// Adds or repeats endpoint refits. BC6H and BC7 also try ranked partitions.
    balanced,
    /// Tests nearby endpoint codes in BC1–BC5 and adds mode or partition choices in BC6H and BC7.
    refined,
};

/// Fitting policy shared by tile and raster encoding.
pub const EncodeOptions = struct {
    /// Search effort, with every choice retaining lower-effort candidates.
    effort: Effort = .balanced,
    /// Only BC1 RGBA uses this cutoff. Alpha below it becomes transparent. Zero keeps all opaque.
    alpha_threshold: u8 = 128,
    /// Maximum sum of [per-block reservations](#wingman.bc.blockEncodeWorkUnits), including edges.
    maximum_work_units: u64 = 1024 * 1024 * 1024,
};

/// Format, storage or work budget failure before encoding one block.
pub const EncodeError = error{
    /// The format requires the other source sample type.
    UnsupportedFormat,
    /// The input cannot supply all sixteen texels.
    SourceTooSmall,
    /// The destination cannot hold one encoded block.
    DestinationTooSmall,
    /// The used source and destination prefixes overlap.
    OverlappingStorage,
    /// The work reservation for this block exceeds the configured budget.
    WorkBudgetExceeded,
};

/// Block encoding errors, including nonfinite or out-of-range BC6H input samples.
pub const EncodeF32Error = EncodeError || Bc6hFit.SampleError;

/// Conservative work reservation for one stored block at the given effort. The reservation covers
/// setup and palette scoring and stays the same if fitting finishes early. Raster encoding checks
/// the sum against its budget, including blocks at clipped edges.
pub fn blockEncodeWorkUnits(format: Format, effort: Effort) u64 {
    const color = ColorFit.workUnits(effort);
    const scalar = ScalarFit.workUnits(effort);
    return switch (format) {
        .bc1_rgb, .bc1_rgba => color,
        .bc2 => color + 16,
        .bc3 => color + scalar,
        .bc4_unorm, .bc4_snorm => scalar,
        .bc5_unorm, .bc5_snorm => 2 * scalar,
        .bc6h_ufloat, .bc6h_sfloat => Bc6hFit.workUnits(effort),
        .bc7 => Bc7Fit.workUnits(effort),
    };
}

/// Fits the first sixteen row-major texels in the format's native byte layout into one block. BC4
/// and BC5 preserve the native component count. Signed input uses two's-complement bytes and treats
/// -128 as -127. Opaque BC1 ignores alpha. BC1 RGBA applies the threshold, BC2 rounds alpha to the
/// nearest multiple of 17, and BC3 fits alpha as a separate scalar palette. BC7 fits all four
/// components, including RGB at zero alpha. Use `encodeBlockF32` for BC6H.
///
/// The used prefixes must be disjoint. Every error preserves the destination, and success preserves
/// spare capacity. Allocates nothing.
pub fn encodeBlock(
    format: Format,
    texels: []const u8,
    destination: []u8,
    options: EncodeOptions,
) EncodeError!void {
    if (format.decodedTexelLayout() == .rgb_f32) return error.UnsupportedFormat;
    try admitEncodeStorage(format, texels, destination, options);
    switch (format) {
        .bc6h_ufloat, .bc6h_sfloat => unreachable,
        inline else => |stored| fitBlock(
            stored,
            @ptrCast(texels.ptr),
            0xffff,
            @ptrCast(destination.ptr),
            options,
        ),
    }
}

/// Fits the first 48 `f32` samples as sixteen row-major BC6H RGB texels. Samples must be finite
/// within ±65504, with nonnegative values for unsigned BC6H. Either zero sign is accepted. Fits
/// with equal weights for R, G and B in the supplied numeric domain. The used prefixes must be
/// disjoint. All errors preserve the destination. Success writes exactly 16 bytes, with finite
/// reconstructed values. Allocates nothing.
pub fn encodeBlockF32(
    format: Format,
    texels: []const f32,
    destination: []u8,
    options: EncodeOptions,
) EncodeF32Error!void {
    if (format.decodedTexelLayout() != .rgb_f32) return error.UnsupportedFormat;
    if (texels.len < 48) return error.SourceTooSmall;
    const source = texels[0..48];
    try admitEncodeStorage(format, std.mem.sliceAsBytes(source), destination, options);
    const signed = format == .bc6h_sfloat;
    try Bc6hFit.validateSamples(source, signed);
    Bc6hFit.encode(destination[0..16], @ptrCast(source.ptr), 0xffff, signed, options.effort);
}

fn admitEncodeStorage(
    format: Format,
    source: []const u8,
    destination: []u8,
    options: EncodeOptions,
) EncodeError!void {
    if (blockEncodeWorkUnits(format, options.effort) > options.maximum_work_units) {
        return error.WorkBudgetExceeded;
    }
    const source_bytes = 16 * format.decodedTexelLayout().byteCount();
    const block_bytes = format.encodedBlockByteCount();
    if (source.len < source_bytes) return error.SourceTooSmall;
    if (destination.len < block_bytes) return error.DestinationTooSmall;
    if (byte_ranges.overlaps(source[0..source_bytes], destination[0..block_bytes])) {
        return error.OverlappingStorage;
    }
}

pub fn sampleType(comptime format: Format) type {
    return if (format.decodedTexelLayout() == .rgb_f32) f32 else u8;
}

/// Fits an admitted tile. Replicated edge texels still receive selectors.
pub fn fitBlock(
    comptime format: Format,
    texels: *const [16][format.decodedTexelLayout().componentCount()]sampleType(format),
    logical: u16,
    destination: *[format.encodedBlockByteCount()]u8,
    options: EncodeOptions,
) void {
    const components = comptime format.decodedTexelLayout().componentCount();
    switch (format) {
        .bc1_rgb, .bc1_rgba => {
            const mode: ColorBlock.PaletteMode = if (format == .bc1_rgb) .bc1_rgb else .bc1_rgba;
            std.mem.writeInt(
                u64,
                destination,
                ColorFit.encode(mode, texels, logical, options),
                .little,
            );
        },
        .bc2, .bc3 => {
            const alpha = if (format == .bc2) explicitAlpha(
                texels,
            ) else ScalarFit.encode(u8, 4, 3, texels, logical, options.effort);
            fitWithAlpha(texels, logical, alpha, destination, options);
        },
        .bc4_unorm, .bc4_snorm, .bc5_unorm, .bc5_snorm => {
            const Component = if (format == .bc4_snorm or format == .bc5_snorm) i8 else u8;
            inline for (0..components) |channel| {
                const wire = ScalarFit.encode(
                    Component,
                    components,
                    channel,
                    texels,
                    logical,
                    options.effort,
                );
                std.mem.writeInt(u64, destination[channel * 8 ..][0..8], wire, .little);
            }
        },
        .bc6h_ufloat, .bc6h_sfloat => Bc6hFit.encode(
            destination,
            texels,
            logical,
            format == .bc6h_sfloat,
            options.effort,
        ),
        .bc7 => Bc7Fit.encode(destination, texels, logical, options.effort),
    }
}

/// Fit the four-color palette and write a BC2 or BC3 block with its prepared alpha.
pub fn fitWithAlpha(
    texels: *const [16][4]u8,
    logical: u16,
    alpha: u64,
    destination: *[16]u8,
    options: EncodeOptions,
) void {
    const color = ColorFit.encode(.four_colors, texels, logical, options);
    std.mem.writeInt(u64, destination[0..8], alpha, .little);
    std.mem.writeInt(u64, destination[8..16], color, .little);
}

fn explicitAlpha(texels: *const [16][4]u8) u64 {
    var bits: u64 = 0;
    for (texels, 0..) |texel, index| {
        const nibble: u64 = (@as(u16, texel[3]) + 8) / 17;
        bits |= nibble << @intCast(index * 4);
    }
    return bits;
}

/// Decodes the first `format.encodedBlockByteCount()` bytes to sixteen tightly packed texels in
/// row-major order. Each texel occupies `format.decodedTexelLayout().byteCount()` bytes. RGB565
/// endpoints expand by bit replication. BC1–BC5 truncate unsigned interpolation and round signed
/// interpolation to the nearest code. Signed BC4/5 map endpoint -128 to -127 before choosing the
/// palette. BC7 preserves transparent RGB and reconstructs its reserved mode as transparent black.
/// BC6H requires `decodeBlockF32`.
///
/// The used input and output prefixes must be disjoint. Every error preserves the destination, and
/// success preserves any spare output bytes. Allocates nothing and retains no borrows.
pub fn decodeBlock(format: Format, encoded: []const u8, destination: []u8) DecodeError!void {
    const encoded_bytes = format.encodedBlockByteCount();
    const layout = format.decodedTexelLayout();
    if (layout == .rgb_f32) return error.UnsupportedFormat;
    const decoded_bytes = 16 * layout.byteCount();
    try admitDecodeStorage(u8, encoded, encoded_bytes, destination, decoded_bytes);
    switch (format) {
        .bc6h_ufloat, .bc6h_sfloat => unreachable,
        inline else => |stored| reconstructBytes(
            stored,
            encoded[0..encoded_bytes],
            destination[0..decoded_bytes],
        ),
    }
}

/// Reconstructs an admitted byte block. Raster callers have already checked both spans.
pub fn reconstructBytes(comptime format: Format, source: []const u8, output: []u8) void {
    switch (format) {
        .bc1_rgb, .bc1_rgba => ColorBlock.decodeBc1(
            source[0..8],
            @ptrCast(output.ptr),
            format == .bc1_rgba,
        ),
        .bc2 => ColorBlock.decodeBc2(source[0..16], @ptrCast(output.ptr)),
        .bc3 => ColorBlock.decodeBc3(source[0..16], @ptrCast(output.ptr)),
        .bc4_unorm => output[0..16].* = ScalarBlock.decode(u8, source[0..8]),
        .bc4_snorm => output[0..16].* = ScalarBlock.decode(i8, source[0..8]),
        .bc5_unorm => ScalarBlock.decodePair(u8, source[0..16], @ptrCast(output.ptr)),
        .bc5_snorm => ScalarBlock.decodePair(i8, source[0..16], @ptrCast(output.ptr)),
        .bc7 => bc7.decode(source[0..16], @ptrCast(output.ptr)),
        .bc6h_ufloat, .bc6h_sfloat => unreachable,
    }
}

/// Decodes one 16-byte BC6H block to 48 samples in row-major RGB order. Signed reconstruction
/// follows Direct3D 11.3. Small negative values that scale to zero produce positive zero, and
/// representable subnormals and negative infinity are preserved. Reserved modes return zero RGB.
/// Storage, allocation and failure guarantees match `decodeBlock`. Use `decodeBlock` for byte
/// formats.
pub fn decodeBlockF32(format: Format, encoded: []const u8, destination: []f32) DecodeError!void {
    if (format.decodedTexelLayout() != .rgb_f32) return error.UnsupportedFormat;
    try admitDecodeStorage(f32, encoded, 16, destination, 48);
    reconstructF32(format, encoded[0..16], destination.ptr, 4 * 3);
}

/// Reconstructs one admitted BC6H block into four rows of twelve RGB samples each.
pub fn reconstructF32(
    format: Format,
    encoded: *const [16]u8,
    output: [*]f32,
    row_pitch: usize,
) void {
    bc6h.decodeRows(encoded, output, row_pitch, format == .bc6h_sfloat);
}

fn admitDecodeStorage(
    comptime Sample: type,
    encoded: []const u8,
    encoded_bytes: usize,
    destination: []Sample,
    samples: usize,
) DecodeError!void {
    if (encoded.len < encoded_bytes) return error.TruncatedBlock;
    if (destination.len < samples) return error.DestinationTooSmall;
    if (byte_ranges.overlaps(
        encoded[0..encoded_bytes],
        std.mem.sliceAsBytes(destination[0..samples]),
    )) {
        return error.OverlappingStorage;
    }
}

test decodeBlock {
    // Red and blue endpoints followed by a row using all four selectors, repeated four times.
    const block = [8]u8{ 0, 0xf8, 0x1f, 0, 0xe4, 0xe4, 0xe4, 0xe4 };
    var texels: [64]u8 = undefined;
    try decodeBlock(.bc1_rgb, &block, &texels);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 0, 255, 255 }, texels[0..8]);
}

test decodeBlockF32 {
    // Unsigned BC6H with a maximum red endpoint and zero green and blue.
    const block = [16]u8{ 0xe3, 0x7f, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    var rgb: [48]f32 = undefined;
    try decodeBlockF32(.bc6h_ufloat, &block, &rgb);
    try std.testing.expectEqual([3]f32{ 65504, 0, 0 }, rgb[0..3].*);
}

test encodeBlockF32 {
    const color = [3]f32{ -65504, 0, 65504 };
    const tile: [16][3]f32 = @splat(color);
    const samples: [48]f32 = @bitCast(tile);
    var wire: [17]u8 = @splat(0xa5);
    try encodeBlockF32(.bc6h_sfloat, &samples, &wire, .{ .effort = .fast });
    var reconstructed: [48]f32 = undefined;
    try decodeBlockF32(.bc6h_sfloat, &wire, &reconstructed);
    try std.testing.expectEqual(samples, reconstructed);
    try std.testing.expectEqual(@as(u8, 0xa5), wire[16]);
}

test "BC6H block admission checks the sample domain before writing" {
    var samples: [48]f32 = @splat(0);
    var output: [17]u8 = @splat(0xa5);
    for ([_]f32{
        std.math.nan(f32),
        std.math.inf(f32),
        -std.math.inf(f32),
        -65536,
        65536,
    }) |value| {
        samples[47] = value;
        try std.testing.expectError(
            error.InvalidSample,
            encodeBlockF32(.bc6h_sfloat, &samples, &output, .{}),
        );
    }
    samples[47] = -0x1p-149;
    try std.testing.expectError(
        error.InvalidSample,
        encodeBlockF32(.bc6h_ufloat, &samples, &output, .{}),
    );
    try std.testing.expectError(
        error.SourceTooSmall,
        encodeBlockF32(.bc6h_ufloat, samples[0..47], &output, .{}),
    );
    try std.testing.expectError(
        error.DestinationTooSmall,
        encodeBlockF32(.bc6h_sfloat, &samples, output[0..15], .{}),
    );
    try std.testing.expectError(
        error.UnsupportedFormat,
        encodeBlockF32(.bc7, &samples, &output, .{}),
    );
    const bytes = std.mem.asBytes(&samples);
    try std.testing.expectError(
        error.OverlappingStorage,
        encodeBlockF32(.bc6h_sfloat, &samples, bytes[4..], .{}),
    );
    try std.testing.expectEqual(@as([17]u8, @splat(0xa5)), output);

    // Signed zero is valid for unsigned BC6H.
    samples[47] = -0.0;
    try encodeBlockF32(.bc6h_ufloat, &samples, &output, .{});
    try std.testing.expectEqual(@as(u8, 0xa5), output[16]);
}

test "BC7 encoding preserves the color under zero alpha" {
    const texel = [4]u8{ 254, 40, 78, 0 };
    const tile: [16][4]u8 = @splat(texel);
    var output: [16]u8 = undefined;
    var decoded: [16][4]u8 = undefined;
    for ([_]Effort{ .fast, .balanced, .refined }) |effort| {
        try encodeBlock(
            .bc7,
            std.mem.asBytes(&tile),
            &output,
            .{ .effort = effort, .alpha_threshold = 255 },
        );
        try decodeBlock(.bc7, &output, std.mem.asBytes(&decoded));
        try std.testing.expectEqual(tile, decoded);
    }
}

test encodeBlock {
    var pixels: [16][4]u8 = @splat(.{ 128, 128, 128, 255 });
    pixels[0][3] = 127;
    pixels[1][3] = 128;
    var wire: [8]u8 = undefined;
    var decoded: [16][4]u8 = undefined;
    try encodeBlock(.bc1_rgba, std.mem.asBytes(&pixels), &wire, .{ .alpha_threshold = 128 });
    try decodeBlock(.bc1_rgba, &wire, std.mem.asBytes(&decoded));
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, decoded[0]);
    try std.testing.expectEqual(@as(u8, 255), decoded[1][3]);
    const gray = [4]u8{ 128, 128, 128, 255 };
    for ([_]Effort{ .fast, .balanced, .refined }) |effort| {
        try encodeBlock(
            .bc1_rgb,
            std.mem.asBytes(&pixels),
            &wire,
            .{ .alpha_threshold = 255, .effort = effort },
        );
        try decodeBlock(.bc1_rgb, &wire, std.mem.asBytes(&decoded));
        try std.testing.expectEqual(@as([16][4]u8, @splat(gray)), decoded);
    }
    try encodeBlock(.bc1_rgba, std.mem.asBytes(&pixels), &wire, .{ .alpha_threshold = 0 });
    try decodeBlock(.bc1_rgba, &wire, std.mem.asBytes(&decoded));
    try std.testing.expectEqual(@as([16][4]u8, @splat(gray)), decoded);
}

test "BC2 stores alpha nibbles and BC3 fits an independent alpha palette" {
    var pixels: [16][4]u8 = @splat(.{ 255, 0, 0, 0 });
    for (&pixels, 0..) |*texel, index| texel[3] = @intCast(17 * index);
    var wire: [16]u8 = undefined;
    var decoded: [16][4]u8 = undefined;
    try encodeBlock(.bc2, std.mem.asBytes(&pixels), &wire, .{ .alpha_threshold = 255 });
    try std.testing.expectEqual(
        [8]u8{ 0x10, 0x32, 0x54, 0x76, 0x98, 0xba, 0xdc, 0xfe },
        wire[0..8].*,
    );
    try decodeBlock(.bc2, &wire, std.mem.asBytes(&decoded));
    try std.testing.expectEqual(pixels, decoded);

    for (&pixels, 0..) |*texel, index| texel[3] = if (index % 2 == 0) 37 else 223;
    try encodeBlock(.bc3, std.mem.asBytes(&pixels), &wire, .{ .alpha_threshold = 255 });
    try decodeBlock(.bc3, &wire, std.mem.asBytes(&decoded));
    try std.testing.expectEqual(pixels, decoded);
}

test "BC5 encodes the two native components and canonicalizes signed minus one" {
    const unsigned: [16][2]u8 = @splat(.{ 23, 197 });
    var signed: [16][2]u8 = @splat(.{ 0x80, 18 });
    signed[5][0] = 0x81;
    var wire: [16]u8 = undefined;
    var decoded: [16][2]u8 = undefined;
    try encodeBlock(.bc5_unorm, std.mem.asBytes(&unsigned), &wire, .{});
    try decodeBlock(.bc5_unorm, &wire, std.mem.asBytes(&decoded));
    try std.testing.expectEqual(unsigned, decoded);
    try encodeBlock(.bc5_snorm, std.mem.asBytes(&signed), &wire, .{});
    try decodeBlock(.bc5_snorm, &wire, std.mem.asBytes(&decoded));
    try std.testing.expectEqual(@as([16][2]u8, @splat(.{ 0x81, 18 })), decoded);
}

test "BC3 retains earlier color and alpha candidates at wider efforts" {
    const pixels = [16][4]u8{
        .{ 0xd1, 0xe6, 0x45, 0x9d },
        .{ 0x40, 0x50, 0x9c, 0x96 },
        .{ 0x2c, 0xdc, 0xcb, 0xf2 },
        .{ 0xd5, 0xa7, 0x2e, 0x4c },
        .{ 0x73, 0xd8, 0x3b, 0xdf },
        .{ 0x9b, 0xcf, 0xe2, 0x3f },
        .{ 0x75, 0x8c, 0x18, 0x53 },
        .{ 0x71, 0xf5, 0x17, 0xee },
        .{ 0x25, 0x3f, 0xaf, 0xdf },
        .{ 0x11, 0xf8, 0xc7, 0xfd },
        .{ 0xdd, 0x09, 0x5d, 0x5a },
        .{ 0x3d, 0x1a, 0x43, 0x20 },
        .{ 0xbc, 0xd5, 0xd2, 0xf5 },
        .{ 0xf2, 0xc8, 0x89, 0x30 },
        .{ 0xe8, 0xd6, 0x1d, 0x04 },
        .{ 0x82, 0x6e, 0xb5, 0x43 },
    };
    var wire: [16]u8 = undefined;
    var decoded: [16][4]u8 = undefined;
    var previous: u32 = std.math.maxInt(u32);
    // Independent reconstruction of this tile establishes a ceiling for each search effort.
    for (
        [_]Effort{ .fast, .balanced, .refined },
        [_]u32{ 182260, 158268, 158131 },
    ) |effort, ceiling| {
        try encodeBlock(.bc3, std.mem.asBytes(&pixels), &wire, .{ .effort = effort });
        try decodeBlock(.bc3, &wire, std.mem.asBytes(&decoded));
        var squared_error: u32 = 0;
        for (std.mem.asBytes(&pixels), std.mem.asBytes(&decoded)) |source, result| {
            const delta = @as(i32, source) - result;
            squared_error += @intCast(delta * delta);
        }
        try std.testing.expect(squared_error <= @min(previous, ceiling));
        previous = squared_error;
    }
}

test "BC byte encoders check storage and work before writing" {
    for (std.enums.values(Format)) |format| {
        // Leave one spare byte even for a full RGBA tile and a 16-byte block.
        const original: [64 + 16 + 1]u8 = @splat(0xa5);
        var storage = original;
        const layout = format.decodedTexelLayout();
        if (layout == .rgb_f32) {
            try std.testing.expectError(
                error.UnsupportedFormat,
                encodeBlock(format, &.{}, &storage, .{}),
            );
            try std.testing.expectEqual(original, storage);
            continue;
        }

        const source_bytes = 16 * layout.byteCount();
        const block_bytes = format.encodedBlockByteCount();
        const source = storage[0..source_bytes];
        const output = storage[source_bytes..];
        const work = blockEncodeWorkUnits(format, .fast);
        var options: EncodeOptions = .{ .effort = .fast, .maximum_work_units = work - 1 };
        try std.testing.expectError(
            error.WorkBudgetExceeded,
            encodeBlock(format, source, output, options),
        );
        options.maximum_work_units = work;
        try std.testing.expectError(
            error.SourceTooSmall,
            encodeBlock(format, source[0 .. source_bytes - 1], output, options),
        );
        try std.testing.expectError(
            error.DestinationTooSmall,
            encodeBlock(format, source, output[0 .. block_bytes - 1], options),
        );
        try std.testing.expectError(
            error.OverlappingStorage,
            encodeBlock(format, source, storage[source_bytes - 1 ..], options),
        );
        try std.testing.expectEqual(original, storage);

        // Only the used prefixes must be disjoint. Spare input capacity can hold the result.
        try encodeBlock(format, &storage, output, options);
        try std.testing.expectEqualSlices(u8, original[0..source_bytes], source);
        try std.testing.expect(std.mem.allEqual(u8, output[block_bytes..], 0xa5));
    }
}

test "BC6H accepts an exact work budget and ignores spare source samples" {
    var samples: [49]f32 = @splat(0);
    samples[48] = std.math.nan(f32);
    for ([_]Format{ .bc6h_ufloat, .bc6h_sfloat }) |format| {
        var output: [17]u8 = @splat(0xa5);
        const work = blockEncodeWorkUnits(format, .balanced);
        var options: EncodeOptions = .{ .maximum_work_units = work - 1 };
        try std.testing.expectError(
            error.WorkBudgetExceeded,
            encodeBlockF32(format, &samples, &output, options),
        );
        try std.testing.expect(std.mem.allEqual(u8, &output, 0xa5));
        options.maximum_work_units = work;
        try encodeBlockF32(format, &samples, &output, options);
        try std.testing.expectEqual(0xa5, output[16]);
    }
}

test "BC decode refuses short or overlapping used storage before writing" {
    for (std.enums.values(Format)) |format| {
        if (format.decodedTexelLayout() == .rgb_f32) continue;
        const encoded_bytes = format.encodedBlockByteCount();
        const decoded_bytes = 16 * format.decodedTexelLayout().byteCount();
        const original: [81]u8 = @splat(0xa5);
        var storage = original;
        const block: [16]u8 = @splat(0);
        for (0..encoded_bytes) |len|
            try std.testing.expectError(
                error.TruncatedBlock,
                decodeBlock(format, block[0..len], &storage),
            );
        for (0..decoded_bytes) |len|
            try std.testing.expectError(
                error.DestinationTooSmall,
                decodeBlock(format, &block, storage[0..len]),
            );
        try std.testing.expectError(
            error.OverlappingStorage,
            decodeBlock(format, storage[0..encoded_bytes], storage[encoded_bytes - 1 ..]),
        );
        try std.testing.expectError(
            error.OverlappingStorage,
            decodeBlock(format, storage[decoded_bytes - 1 ..], storage[0..decoded_bytes]),
        );
        try std.testing.expectEqual(original, storage);
    }
}

test "BC decode accepts unaligned prefixes whose spare capacity touches used storage" {
    const block = [8]u8{ 0xff, 0xff, 0, 0, 0, 0, 0, 0 };
    var storage: [75]u8 = @splat(0xa5);
    storage[1..9].* = block;
    try decodeBlock(.bc1_rgb, storage[1..], storage[9..]);
    try std.testing.expectEqual(block, storage[1..9].*);
    try std.testing.expect(std.mem.allEqual(u8, storage[9..73], 255));
    try std.testing.expectEqual(0xa5, storage[0]);
    try std.testing.expectEqualSlices(u8, &.{ 0xa5, 0xa5 }, storage[73..]);

    storage[65..73].* = block;
    try decodeBlock(.bc1_rgb, storage[65..], storage[1..]);
    try std.testing.expect(std.mem.allEqual(u8, storage[1..65], 255));
    try std.testing.expectEqual(block, storage[65..73].*);
    try std.testing.expectEqualSlices(u8, &.{ 0xa5, 0xa5 }, storage[73..]);
}

test "BC6H validates used byte spans and counts output capacity in samples" {
    const original: [56]f32 = @splat(45);
    var output = original;
    const block = [1]u8{0x13} ++ @as([15]u8, @splat(0));
    const bytes = std.mem.asBytes(&output);
    try std.testing.expectError(error.UnsupportedFormat, decodeBlock(.bc6h_ufloat, &block, bytes));
    try std.testing.expectError(error.UnsupportedFormat, decodeBlockF32(.bc7, &block, &output));
    for (0..block.len) |len|
        try std.testing.expectError(
            error.TruncatedBlock,
            decodeBlockF32(.bc6h_ufloat, block[0..len], &output),
        );
    for (0..48) |len|
        try std.testing.expectError(
            error.DestinationTooSmall,
            decodeBlockF32(.bc6h_sfloat, &block, output[0..len]),
        );
    const used_bytes = 48 * @sizeOf(f32);
    try std.testing.expectError(
        error.OverlappingStorage,
        decodeBlockF32(.bc6h_sfloat, bytes[used_bytes - 1 ..], &output),
    );
    try std.testing.expectEqual(original, output);

    // The unaligned block lives in the spare output capacity and is outside the used span.
    bytes[used_bytes + 1 ..][0..block.len].* = block;
    const tail = bytes[used_bytes..].*;
    try decodeBlockF32(.bc6h_sfloat, bytes[used_bytes + 1 ..], &output);
    try std.testing.expectEqual(@as([48]f32, @splat(0)), output[0..48].*);
    try std.testing.expectEqual(tail, bytes[used_bytes..].*);
}

test {
    _ = ColorBlock;
    _ = ColorFit;
    _ = ScalarBlock;
    _ = ScalarFit;
    _ = Bc6hFit;
    _ = Bc7Fit;
    _ = bc6h;
    _ = bc7;
    _ = bptc;
}
