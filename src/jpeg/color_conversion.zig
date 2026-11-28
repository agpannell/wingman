//! Converts interpolated JPEG component codes to RGB and writes packed RGBA8. T.871 defines the
//! YCbCr matrix. The packed paths use the same integer rounding and clipping as the scalar matrix.
//! Chroma may enter as a byte or as a signed word with a known offset that allows the packed matrix
//! to use high-word products. Sample placement belongs to RgbaRenderer.

const std = @import("std");
const builtin = @import("builtin");

/// Meaning and order of the components used to produce RGB.
pub const Model = enum {
    /// Use JFIF/Adobe declarations and the component identifiers where needed.
    automatic,
    /// One luminance plane, emitted in all three RGB channels.
    grayscale,
    /// Red, green and blue in frame order.
    rgb,
    /// Full-range luma, blue difference and red difference in frame order.
    ycbcr,
    /// Cyan, magenta, yellow and black ink amounts, with zero meaning no ink.
    cmyk,
    /// Adobe CMYK component codes, with zero meaning maximum ink.
    adobe_cmyk,
    /// Adobe YCCK, with the first three channels coded as YCbCr and black stored inverted.
    ycck,
};

/// Interprets interpolated sample codes and clips RGB in native precision.
pub inline fn toRgb(comptime model: Model, components: []const u32, maximum: u32) [3]u32 {
    switch (model) {
        .grayscale => return @splat(components[0]),
        .rgb => return components[0..3].*,
        .ycbcr => return ycbcr(components, maximum),
        .cmyk, .adobe_cmyk, .ycck => {
            const ink = if (model == .ycck) ycbcr(components, maximum) else components[0..3].*;
            const black = if (model == .cmyk) maximum - components[3] else components[3];
            var color: [3]u32 = undefined;
            for (&color, ink) |*channel, amount| {
                const light = if (model == .adobe_cmyk) amount else maximum - amount;
                channel.* = (light * black + maximum / 2) / maximum;
            }
            return color;
        },
        .automatic => unreachable,
    }
}

fn ycbcr(components: []const u32, maximum: u32) [3]u32 {
    // At 16 bits the blue difference times its matrix coefficient exceeds signed 32 bits.
    if (maximum > 32767) {
        const rgb = ycbcrMatrix(
            i64,
            components[0],
            components[1],
            components[2],
            @intCast(maximum),
        );
        return .{ @intCast(rgb[0]), @intCast(rgb[1]), @intCast(rgb[2]) };
    }
    const rgb = ycbcrMatrix(
        i32,
        @intCast(components[0]),
        @intCast(components[1]),
        @intCast(components[2]),
        @intCast(maximum),
    );
    return .{ @intCast(rgb[0]), @intCast(rgb[1]), @intCast(rgb[2]) };
}

// T.871 full-range YCbCr with 16 fractional bits in the conversion matrix.
const color_unit = 1 << 16;
const red_from_cr = 91_881;
const green_from_cb = -22_554;
const green_from_cr = -46_802;
const blue_from_cb = 116_130;

pub inline fn ycbcrMatrix(comptime T: type, y: T, blue: T, red: T, maximum: i32) [3]T {
    const center: T = @divExact(maximum + 1, 2);
    const cb = blue - center;
    const cr = red - center;
    const rounding = color_unit / 2;
    const r = y + ((red_from_cr * cr + rounding) >> 16);
    const g = y + ((green_from_cb * cb + green_from_cr * cr + rounding) >> 16);
    const b = y + ((blue_from_cb * cb + rounding) >> 16);
    return .{ @min(@max(r, 0), maximum), @min(@max(g, 0), maximum), @min(@max(b, 0), maximum) };
}

pub inline fn normalize(comptime Channel: type, value: u32, maximum: u32) Channel {
    if (maximum == 255) return if (Channel == u8) @intCast(value) else @intCast(value * 257);
    const scaled = value * std.math.maxInt(Channel);
    if (maximum == 4095) return @intCast((scaled + 2047) / 4095);
    return @intCast((scaled + maximum / 2) / maximum);
}

pub inline fn ycbcrPixel(y: u8, cb: u8, cr: u8) [4]u8 {
    const rgb = ycbcrMatrix(i32, y, cb, cr, 255);
    return .{ @intCast(rgb[0]), @intCast(rgb[1]), @intCast(rgb[2]), 255 };
}

pub const has_sse2 = switch (builtin.cpu.arch) {
    .x86, .x86_64 => std.Target.x86.featureSetHas(builtin.cpu.features, .sse2),
    else => false,
};

pub const use_avx512_color_words = builtin.cpu.has(
    .x86,
    .avx512bw,
) and std.simd.suggestVectorLength(i16) == 32;

pub const use_avx2_color_words = switch (builtin.cpu.arch) {
    .x86, .x86_64 => std.Target.x86.featureSetHas(
        builtin.cpu.features,
        .avx2,
    ) and !std.Target.x86.featureSetHas(builtin.cpu.features, .avx512bw),
    else => false,
};
pub const lane_count = @min(
    16,
    @max(8, std.simd.suggestVectorLength(if (use_avx2_color_words) i16 else i32) orelse 8),
);
pub const ByteLanes = @Vector(lane_count, u8);
pub const ColorWords = @Vector(lane_count, i16);
pub const ChromaWeights = @Vector(lane_count, u16);
pub const ColorProducts = @Vector(lane_count, i32);

pub inline fn writePairs(
    comptime copies: usize,
    row: []const u8,
    outputs: [copies][][4]u8,
    x: usize,
    cb: [2]ColorWords,
    cr: [2]ColorWords,
) void {
    writeBiasedPairs(copies, row, outputs, x, cb, cr, false);
}

/// Converts even and odd pixel groups using the matrix's packed chroma representation. Each chroma
/// word is the rounded sample subtracted from its matrix offset plus 128. The signed-product path
/// uses the negated representation.
pub inline fn writeBiasedPairs(
    comptime copies: usize,
    row: []const u8,
    outputs: [copies][][4]u8,
    x: usize,
    cb: [2]ColorWords,
    cr: [2]ColorWords,
    comptime sample_minus_bias: bool,
) void {
    const positions = lumaPhases(row, x);
    if (use_sse2_color_words and lane_count == 8) {
        writeClippedPhases(
            copies,
            outputs,
            x,
            ycbcrWordChannels(positions[0], cb[0], cr[0], 0, sample_minus_bias),
            ycbcrWordChannels(positions[1], cb[1], cr[1], 0, sample_minus_bias),
        );
        return;
    }
    if (use_avx512_color_words) {
        const even = ycbcrWords(positions[0], cb[0], cr[0], 0);
        const odd = ycbcrWords(positions[1], cb[1], cr[1], 0);
        writeWideColorPhases(copies, outputs, x, even, odd);
        return;
    }
    if (use_avx2_color_words and lane_count == 16) {
        writeAvx2ColorPhases(
            copies,
            outputs,
            x,
            ycbcrWords(positions[0], cb[0], cr[0], 0),
            ycbcrWords(positions[1], cb[1], cr[1], 0),
        );
        return;
    }
    const even = ycbcrPixels(positions[0], cb[0], cr[0]);
    const odd = ycbcrPixels(positions[1], cb[1], cr[1]);
    const PixelLanes = @Vector(lane_count, u32);
    // Interleave one 256-bit RGBA group at a time on AVX2.
    const pixels_per_write = if (use_avx2_color_words) 8 else 16;
    inline for (0..2 * lane_count / pixels_per_write) |group| {
        const mask = comptime interleave(pixels_per_write, group * pixels_per_write / 2);
        const pixels: [pixels_per_write][4]u8 = @bitCast(@shuffle(
            u32,
            @as(PixelLanes, @bitCast(even)),
            @as(PixelLanes, @bitCast(odd)),
            mask,
        ));
        inline for (
            outputs,
        ) |destination| destination[x + group * pixels_per_write ..][0..pixels_per_write].* =
            pixels;
    }
}

pub inline fn lumaPhases(row: []const u8, x: usize) [2]ColorWords {
    // Retain the interpolation phases through the color matrix.
    const luma: @Vector(2 * lane_count, u8) = row[x..][0 .. 2 * lane_count].*;
    return if (use_avx2_color_words or use_sse2_color_words or use_avx512_color_words) words: {
        // On x86, each pair of luma bytes places the even pixel in the low byte.
        const pairs: ChromaWeights = @bitCast(luma);
        const low_byte: ChromaWeights = @splat(255);
        const shift: @Vector(lane_count, u4) = @splat(8);
        break :words .{ @bitCast(pairs & low_byte), @bitCast(pairs >> shift) };
    } else bytes: {
        const lanes = std.simd.deinterlace(2, luma);
        break :bytes .{ @intCast(lanes[0]), @intCast(lanes[1]) };
    };
}

pub inline fn addLuma(delta: WordChannels, luma: ColorWords) WordChannels {
    return .{ .red = luma + delta.red, .green = luma + delta.green, .blue = luma + delta.blue };
}

pub const ChromaChannel = enum { cb, cr };

pub inline fn signedPrimaryDelta(comptime plane: ChromaChannel, doubled: ColorWords) ColorWords {
    // For a nonintegral product, interpreting a negative value as unsigned gives multiplier - 1 -
    // the original high word. Fold the difference into the offset.
    const multiplier = if (plane == .cb) blue_multiplier_q16 else red_multiplier_q16;
    const correction = if (plane == .cb) blue_wrapped_correction else red_wrapped_correction;
    return unsignedProductHigh(doubled, multiplier) +% @as(ColorWords, @splat(correction));
}

// Convert the even-then-odd sample order within one packed 128-bit lane to pixel order.
const packed_phase_order: @Vector(
    16,
    i32,
) = .{ 0, 8, 1, 9, 2, 10, 3, 11, 4, 12, 5, 13, 6, 14, 7, 15 };

const avx2_phase_order = std.simd.join(
    packed_phase_order,
    packed_phase_order + @as(@Vector(16, i32), @splat(16)),
);
const avx2_unpack_low_bytes = avx2UnpackMask(32, false);
const avx2_unpack_high_bytes = avx2UnpackMask(32, true);
const avx2_unpack_low_words = avx2UnpackMask(16, false);
const avx2_unpack_high_words = avx2UnpackMask(16, true);

inline fn writeAvx2ColorPhases(
    comptime copies: usize,
    outputs: [copies][][4]u8,
    x: usize,
    even: WordChannels,
    odd: WordChannels,
) void {
    const Bytes = @Vector(32, u8);
    const Words = @Vector(16, u16);
    const red = @shuffle(u8, clipWideChannelPhases(even.red, odd.red), undefined, avx2_phase_order);
    const green = @shuffle(
        u8,
        clipWideChannelPhases(even.green, odd.green),
        undefined,
        avx2_phase_order,
    );
    const blue = @shuffle(
        u8,
        clipWideChannelPhases(even.blue, odd.blue),
        undefined,
        avx2_phase_order,
    );
    const alpha: Bytes = @splat(255);
    const rg = [2]Words{
        @bitCast(@shuffle(u8, red, green, avx2_unpack_low_bytes)),
        @bitCast(@shuffle(u8, red, green, avx2_unpack_high_bytes)),
    };
    const ba = [2]Words{
        @bitCast(@shuffle(u8, blue, alpha, avx2_unpack_low_bytes)),
        @bitCast(@shuffle(u8, blue, alpha, avx2_unpack_high_bytes)),
    };
    const Pixels = @Vector(8, u32);
    // Each unpack has four consecutive pixels in each lane. Join the corresponding lanes.
    inline for (0..2) |half| {
        const first: Pixels = @bitCast(@shuffle(u16, rg[half], ba[half], avx2_unpack_low_words));
        const second: Pixels = @bitCast(@shuffle(u16, rg[half], ba[half], avx2_unpack_high_words));
        inline for (0..2) |lane| {
            const start: i32 = @intCast(4 * lane);
            const fused = @shuffle(
                u32,
                first,
                second,
                [8]i32{
                    start,
                    start + 1,
                    start + 2,
                    start + 3,
                    ~start,
                    ~(start + 1),
                    ~(start + 2),
                    ~(start + 3),
                },
            );
            inline for (outputs) |destination| {
                const pixels: *align(1) Pixels = @ptrCast(
                    destination[x + 16 * lane + 8 * half ..][0..8],
                );
                pixels.* = fused;
            }
        }
    }
}

fn avx2UnpackMask(comptime count: usize, comptime upper_half: bool) [count]i32 {
    var result: [count]i32 = undefined;
    const lane_width = count / 2;
    for (0..2) |lane| {
        for (0..lane_width / 2) |element| {
            const input: i32 = @intCast(
                lane * lane_width + @as(usize, if (upper_half) lane_width / 2 else 0) + element,
            );
            result[lane * lane_width + 2 * element] = input;
            result[lane * lane_width + 2 * element + 1] = ~input;
        }
    }
    return result;
}

inline fn writeWideColorPhases(
    comptime copies: usize,
    outputs: [copies][][4]u8,
    x: usize,
    even: WordChannels,
    odd: WordChannels,
) void {
    const red = clipWideChannelPhases(even.red, odd.red);
    const green = clipWideChannelPhases(even.green, odd.green);
    const blue = clipWideChannelPhases(even.blue, odd.blue);
    inline for (0..2) |half| {
        const mask = packed_phase_order + @as(
            @Vector(wide_store_pixels, i32),
            @splat(wide_store_pixels * half),
        );
        inline for (outputs) |destination| {
            const pixels = destination[x + half * wide_store_pixels ..][0..wide_store_pixels];
            writeColorRegister(
                pixels,
                @shuffle(u8, red, undefined, mask),
                @shuffle(u8, green, undefined, mask),
                @shuffle(u8, blue, undefined, mask),
            );
        }
    }
}

inline fn clipWideChannelPhases(even: ColorWords, odd: ColorWords) @Vector(32, u8) {
    return asm ("vpackuswb %[odd], %[even], %[result]"
        : [result] "=x" (-> @Vector(32, u8)),
        : [even] "x" (even),
          [odd] "x" (odd),
    );
}

const wide_store_pixels = 16;
const StoreChannels = @Vector(wide_store_pixels, u8);

inline fn writeColorRegister(
    destination: *[wide_store_pixels][4]u8,
    red: StoreChannels,
    green: StoreChannels,
    blue: StoreChannels,
) void {
    // Interleave channels within a single 512-bit RGBA store.
    const alpha: StoreChannels = @splat(255);
    const Words = @Vector(wide_store_pixels, u16);
    const rg: Words = @bitCast(std.simd.interlace(.{ red, green }));
    const ba: Words = @bitCast(std.simd.interlace(.{ blue, alpha }));
    const pixels: *align(1) @Vector(wide_store_pixels, u32) = @ptrCast(destination);
    pixels.* = @bitCast(std.simd.interlace(.{ rg, ba }));
}

pub inline fn writeRgb(
    pixels: *[lane_count][4]u8,
    red: ByteLanes,
    green: ByteLanes,
    blue: ByteLanes,
) void {
    if (use_avx512_color_words) {
        writeColorRegister(pixels, red, green, blue);
    } else pixels.* = packPixels(red, green, blue);
}

pub inline fn writeYcbcr(
    pixels: *[lane_count][4]u8,
    y: ByteLanes,
    cb: ByteLanes,
    cr: ByteLanes,
) void {
    const cb_bias: ColorWords = @splat(cb_matrix_offset + 128);
    const cr_bias: ColorWords = @splat(cr_matrix_offset + 128);
    const channels = ycbcrWords(
        @intCast(y),
        cb_bias - @as(ColorWords, @intCast(cb)),
        cr_bias - @as(ColorWords, @intCast(cr)),
        color_bias,
    );
    if (use_avx512_color_words) {
        writeColorRegister(
            pixels,
            narrowColorChannel(channels.red),
            narrowColorChannel(channels.green),
            narrowColorChannel(channels.blue),
        );
    } else pixels.* = packClippedPixels(channels.red, channels.green, channels.blue);
}

inline fn narrowColorChannel(channel: ColorWords) ByteLanes {
    return @intCast(@min(@max(channel, @as(ColorWords, @splat(0))), @as(ColorWords, @splat(255))));
}

pub inline fn writeClippedPhases(
    comptime copies: usize,
    outputs: [copies][][4]u8,
    x: usize,
    even: WordChannels,
    odd: WordChannels,
) void {
    // Pack each channel, then interleave the red-green and blue-alpha words of each pixel.
    const byte_shuffle = builtin.cpu.has(.x86, .ssse3);
    const red = clipChannelPhases(even.red, odd.red);
    const green = clipChannelPhases(even.green, odd.green);
    const blue = clipChannelPhases(even.blue, odd.blue);
    const alpha: @Vector(16, u8) = @splat(255);
    const Words = @Vector(lane_count, u16);
    const low_bytes = comptime interleave(2 * lane_count, 0);
    const high_bytes = comptime interleave(2 * lane_count, lane_count);
    const red_bytes = if (byte_shuffle) interleaveChannelPhases(red) else red;
    const green_bytes = if (byte_shuffle) interleaveChannelPhases(green) else green;
    const blue_bytes = if (byte_shuffle) interleaveChannelPhases(blue) else blue;
    const rg: [2]Words = .{
        @bitCast(@shuffle(u8, red_bytes, green_bytes, low_bytes)),
        @bitCast(@shuffle(u8, red_bytes, green_bytes, high_bytes)),
    };
    const ba: [2]Words = .{
        @bitCast(@shuffle(u8, blue_bytes, alpha, low_bytes)),
        @bitCast(@shuffle(u8, blue_bytes, alpha, high_bytes)),
    };
    inline for (0..2) |half| {
        const order = comptime interleave(lane_count, half * lane_count / 2);
        const rg_pixels = if (byte_shuffle) rg[half] else @shuffle(u16, rg[0], rg[1], order);
        const ba_pixels = if (byte_shuffle) ba[half] else @shuffle(u16, ba[0], ba[1], order);
        inline for (0..2) |part| {
            const rgba = @shuffle(u16, rg_pixels, ba_pixels, interleave(8, part * 4));
            inline for (outputs) |destination| {
                const pixels: *align(1) @Vector(
                    4,
                    u32,
                ) = @ptrCast(destination[x + half * lane_count + part * 4 ..][0..4]);
                pixels.* = @bitCast(rgba);
            }
        }
    }
}

// A byte shuffle puts the even and odd samples in pixel order before pairing the channels.
inline fn interleaveChannelPhases(bytes: @Vector(16, u8)) @Vector(16, u8) {
    const mask: @Vector(16, u8) = @intCast(packed_phase_order);
    return asm ("pshufb %[mask], %[result]"
        : [result] "=x" (-> @Vector(16, u8)),
        : [bytes] "0" (bytes),
          [mask] "x" (mask),
    );
}

inline fn clipChannelPhases(even: ColorWords, odd: ColorWords) @Vector(16, u8) {
    // Clip signed words to the unsigned byte range before interleaving channels.
    return asm ("packuswb %[odd], %[result]"
        : [result] "=x" (-> @Vector(16, u8)),
        : [even] "0" (even),
          [odd] "x" (odd),
    );
}

pub const use_sse2_color_words = has_sse2 and !builtin.cpu.has(.x86, .avx);

// Center channels for signed saturating packing on the SSE2 path.
const color_bias: i16 = if (use_sse2_color_words) 128 else 0;

inline fn ycbcrPixels(
    y: ColorWords,
    cb_complement: ColorWords,
    cr_complement: ColorWords,
) [lane_count][4]u8 {
    const channels = ycbcrWords(y, cb_complement, cr_complement, color_bias);
    return packClippedPixels(channels.red, channels.green, channels.blue);
}

pub const WordChannels = struct { red: ColorWords, green: ColorWords, blue: ColorWords };

inline fn ycbcrWords(
    y: ColorWords,
    cb_complement: ColorWords,
    cr_complement: ColorWords,
    comptime bias: i16,
) WordChannels {
    return ycbcrWordChannels(y, cb_complement, cr_complement, bias, false);
}

pub inline fn ycbcrWordChannels(
    y: ColorWords,
    cb_complement: ColorWords,
    cr_complement: ColorWords,
    comptime bias: i16,
    comptime sample_minus_bias: bool,
) WordChannels {
    const luma = y - @as(ColorWords, @splat(bias));

    // The doubled samples share the same inputs for the two high products and the green sum.
    const doubled_cb = cb_complement * @as(ColorWords, @splat(2));
    const doubled_cr = cr_complement * @as(ColorWords, @splat(2));
    if (sample_minus_bias) {
        return addLuma(
            .{
                .red = signedPrimaryDelta(.cr, doubled_cr),
                .green = greenDelta(doubled_cb, doubled_cr, true),
                .blue = signedPrimaryDelta(.cb, doubled_cb),
            },
            luma,
        );
    }
    const red_delta = unsignedProductHigh(doubled_cr, red_multiplier_q16);
    const blue_delta = unsignedProductHigh(doubled_cb, blue_multiplier_q16);
    const r = luma + @as(ColorWords, @splat(red_correction)) - red_delta;
    const b = luma + @as(ColorWords, @splat(blue_correction)) - blue_delta;
    const green_product = greenChromaProduct(doubled_cb, doubled_cr, false);
    const g = luma + @as(
        ColorWords,
        @truncate(green_product >> @splat(16)),
    ) + @as(ColorWords, @splat(green_correction));
    return .{ .red = r, .green = g, .blue = b };
}

pub inline fn greenDelta(
    doubled_cb: ColorWords,
    doubled_cr: ColorWords,
    comptime sample_minus_bias: bool,
) ColorWords {
    const product = greenChromaProduct(doubled_cb, doubled_cr, sample_minus_bias);
    return @as(
        ColorWords,
        @truncate(product >> @splat(16)),
    ) + @as(ColorWords, @splat(green_correction));
}

inline fn greenChromaProduct(
    doubled_cb: ColorWords,
    doubled_cr: ColorWords,
    comptime sample_minus_bias: bool,
) ColorProducts {
    const sign: i16 = if (sample_minus_bias) -1 else 1;
    if (use_sse2_color_words or use_avx2_color_words or use_avx512_color_words) {
        // Adjacent signed words let the packed multiply-add combine each chroma pair.
        const WideProducts = @Vector(2 * lane_count, i32);
        const chroma = std.simd.interlace(.{ doubled_cr, doubled_cb });
        const factors: @Vector(
            2,
            i16,
        ) = .{ sign * green_from_doubled_cr, sign * green_from_doubled_cb };
        const weights: WideProducts = @intCast(std.simd.repeat(2 * lane_count, factors));
        const products = @as(WideProducts, @intCast(chroma)) * weights;
        const terms = std.simd.deinterlace(2, products);
        return terms[0] + terms[1];
    }
    return @as(
        ColorProducts,
        @intCast(doubled_cr),
    ) * @as(
        ColorProducts,
        @splat(sign * green_from_doubled_cr),
    ) + @as(
        ColorProducts,
        @intCast(doubled_cb),
    ) * @as(ColorProducts, @splat(sign * green_from_doubled_cb));
}

// Store each chroma sample as offset + 128 - sample. These offsets put the rounding for red and
// blue in the unsigned high products. For green, the shared bias and the rounding correction differ
// from a half unit by two fixed-point steps. The exhaustive matrix test checks that no byte chroma
// pair falls across that rounding boundary.
pub const cb_matrix_offset = 261;
pub const cr_matrix_offset = 2240;
const blue_multiplier_q16 = 58066;
const red_multiplier_q16 = 45941;
const green_from_doubled_cb = @divExact(-green_from_cb, 2);
const green_from_doubled_cr = @divExact(-green_from_cr, 2);
const green_product_offset = cb_matrix_offset * green_from_cb + cr_matrix_offset * green_from_cr;
const red_correction = @divFloor(2 * cr_matrix_offset * red_multiplier_q16, color_unit);
const blue_correction = @divFloor(2 * cb_matrix_offset * blue_multiplier_q16, color_unit);
const red_wrapped_correction: i16 = @truncate(@as(i32, red_correction + 1 - red_multiplier_q16));
const blue_wrapped_correction: i16 = @truncate(@as(i32, blue_correction + 1 - blue_multiplier_q16));
const green_rounded_offset = green_product_offset + color_unit / 2;
const green_correction = -@divFloor(-green_rounded_offset, color_unit);

comptime {
    @setEvalBranchQuota(4096);
    for ([_]i16{ cb_matrix_offset, cr_matrix_offset }) |offset| {
        std.debug.assert(offset + 128 >= 255);
        std.debug.assert(2 * (offset + 128) <= std.math.maxInt(i16));
    }
    for (0..256) |sample| {
        const difference: i32 = @as(i32, @intCast(sample)) - 128;
        const red_product = 2 * (cr_matrix_offset - difference) * red_multiplier_q16;
        const blue_product = 2 * (cb_matrix_offset - difference) * blue_multiplier_q16;
        std.debug.assert(@rem(red_product, color_unit) != 0);
        std.debug.assert(@rem(blue_product, color_unit) != 0);
        const red = red_correction - (red_product >> 16);
        const blue = blue_correction - (blue_product >> 16);
        std.debug.assert(red == (difference * red_from_cr + color_unit / 2) >> 16);
        std.debug.assert(blue == (difference * blue_from_cb + color_unit / 2) >> 16);
    }
}

inline fn unsignedProductHigh(value: ColorWords, comptime multiplier: u16) ColorWords {
    const unsigned: ChromaWeights = @bitCast(value);
    const wide = @as(
        @Vector(lane_count, u32),
        @intCast(unsigned),
    ) * @as(@Vector(lane_count, u32), @splat(multiplier));
    const high: ChromaWeights = @truncate(wide >> @splat(16));
    return @bitCast(high);
}

inline fn packClippedPixels(
    red: ColorWords,
    green: ColorWords,
    blue: ColorWords,
) [lane_count][4]u8 {
    // Arrange the signed words in pixel order so saturating narrowing can pack the whole result.
    const pairs = comptime interleave(2 * lane_count, 0);
    const rg = @shuffle(i16, red, green, pairs);
    const ba = @shuffle(i16, blue, @as(ColorWords, @splat(255 - color_bias)), pairs);
    const WordPairs = @Vector(lane_count, u32);
    const rgba = @shuffle(u32, @as(WordPairs, @bitCast(rg)), @as(WordPairs, @bitCast(ba)), pairs);
    const PixelWords = @Vector(4 * lane_count, i16);
    const clipped: PixelWords = @min(
        @max(@as(PixelWords, @bitCast(rgba)), @as(PixelWords, @splat(-color_bias))),
        @as(PixelWords, @splat(255 - color_bias)),
    );
    const words: @Vector(4 * lane_count, u16) = @bitCast(clipped);
    const pixels: @Vector(4 * lane_count, u8) = @truncate(words);
    return @bitCast(pixels ^ @as(@Vector(4 * lane_count, u8), @splat(color_bias)));
}

inline fn packPixels(red: ByteLanes, green: ByteLanes, blue: ByteLanes) [lane_count][4]u8 {
    const alpha: ByteLanes = @splat(255);
    const pairs = comptime interleave(2 * lane_count, 0);
    const rg = @shuffle(u8, red, green, pairs);
    const ba = @shuffle(u8, blue, alpha, pairs);
    const indices = comptime indices: {
        var mask: [4 * lane_count]i32 = undefined;
        for (0..lane_count) |i| {
            const pair = 2 * @as(i32, @intCast(i));
            mask[4 * i ..][0..4].* = .{ pair, pair + 1, ~pair, ~(pair + 1) };
        }
        break :indices mask;
    };
    const pixels = @shuffle(u8, rg, ba, indices);
    return @bitCast(pixels);
}

fn interleave(comptime count: usize, comptime start: usize) [count]i32 {
    var mask: [count]i32 = undefined;
    for (0..count / 2) |i| {
        const index: i32 = @intCast(start + i);
        mask[2 * i ..][0..2].* = .{ index, ~index };
    }
    return mask;
}

test "sixteen-bit chroma and normalization preserve their full integer ranges" {
    try std.testing.expectEqual([3]u32{ 0, 44892, 65535 }, ycbcr(&.{ 32768, 65535, 0 }, 65535));
    try std.testing.expectEqual(65535, normalize(u16, 65535, 65535));
    try std.testing.expectEqual(32896, normalize(u16, 128, 255));
}

test "packed color conversion matches the scalar matrix at every chroma pair" {
    for ([_]u8{ 0, 128, 255 }) |y| {
        for (0..256) |blue| {
            const cb: u8 = @intCast(blue);
            var first: usize = 0;
            while (first < 256) : (first += lane_count) {
                var cr: [lane_count]u8 = undefined;
                for (&cr, 0..) |*value, lane| value.* = @truncate(first + lane);
                var pixels: [lane_count][4]u8 = undefined;
                writeYcbcr(&pixels, @splat(y), @splat(cb), cr);
                if (use_sse2_color_words and lane_count == 8) {
                    const blue_words: ColorWords = @splat(@as(i16, cb) - (cb_matrix_offset + 128));
                    const red = @as(
                        ColorWords,
                        @intCast(@as(ByteLanes, cr)),
                    ) - @as(ColorWords, @splat(cr_matrix_offset + 128));
                    const channels = ycbcrWordChannels(
                        @splat(y),
                        blue_words,
                        red,
                        color_bias,
                        true,
                    );
                    const alternate = packClippedPixels(
                        channels.red,
                        channels.green,
                        channels.blue,
                    );
                    try std.testing.expectEqual(pixels, alternate);
                }
                for (pixels, 0..) |pixel, lane| {
                    const rgb = ycbcrMatrix(i32, y, cb, cr[lane], 255);
                    try std.testing.expectEqual(
                        [4]u8{ @intCast(rgb[0]), @intCast(rgb[1]), @intCast(rgb[2]), 255 },
                        pixel,
                    );
                }
            }
        }
    }
}

test "interleaved color phases write cropped rows and their copies" {
    const start = 1;
    const count = 2 * lane_count;
    const marker: [4]u8 = .{ 11, 22, 33, 44 };
    var luma: [count + 2]u8 = undefined;
    var expected: [count + 2][4]u8 = @splat(marker);
    var first: [count + 2][4]u8 align(16) = @splat(marker);
    var second: [count + 2][4]u8 align(16) = @splat(marker);
    var cb: [2]ColorWords = undefined;
    var cr: [2]ColorWords = undefined;
    inline for (0..count) |index| {
        const gray: u8 = @truncate(index * 113 + 255);
        const blue: u8 = @truncate(index * 37);
        const red: u8 = @truncate(index * 79 + 255);
        luma[start + index] = gray;
        cb[index % 2][index / 2] = cb_matrix_offset + 128 - @as(i16, blue);
        cr[index % 2][index / 2] = cr_matrix_offset + 128 - @as(i16, red);
        const rgb = ycbcrMatrix(i32, gray, blue, red, 255);
        expected[start + index] = .{ @intCast(rgb[0]), @intCast(rgb[1]), @intCast(rgb[2]), 255 };
    }
    writePairs(2, &luma, .{ &first, &second }, start, cb, cr);
    try std.testing.expectEqualSlices([4]u8, &expected, &first);
    try std.testing.expectEqualSlices([4]u8, &expected, &second);
}
