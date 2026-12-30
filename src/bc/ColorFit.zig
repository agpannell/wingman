//! Fit RGB samples with two RGB565 endpoints and sixteen palette selectors. Fast fitting uses
//! component bounds and channel correlation to choose endpoint seeds. Wider fitting also starts
//! from the principal color axis and repeats refits against the chosen selectors.

const std = @import("std");
const bc = @import("../bc.zig");
const texelLanes = @import("texel_mask.zig").lanes;
const ColorBlock = @import("ColorBlock.zig");
const rgb565 = ColorBlock.rgb565;
const ColorFit = @This();

first: u16,
second: u16,
selectors: u32,
squared_error: u32,

pub fn workUnits(effort: bc.Effort) u64 {
    // Bounds and regression setup, followed by at most 3, 12 or 60 scored palettes.
    const candidates: u64 = switch (effort) {
        .fast => 3,
        .balanced => 12,
        .refined => 60,
    };
    return 2048 + 192 * candidates;
}

/// Fits one RGBA tile. The mask selects the logical texels, with edge samples already replicated
/// into the remaining lanes. BC1 RGBA excludes transparent RGB; BC2/BC3 fit RGB independently.
pub fn encode(
    comptime mode: ColorBlock.PaletteMode,
    texels: *const [16][4]u8,
    logical: u16,
    options: bc.EncodeOptions,
) u64 {
    const below_threshold: u16 = if (mode == .bc1_rgba and options.alpha_threshold != 0)
        transparentMask(
            texels,
            options.alpha_threshold,
        )
    else
        0;
    const opaque_mask = logical & ~below_threshold;
    if (opaque_mask == 0) return pack(0, 0, 0xffffffff);
    if (opaque_mask == 0xffff and uniformRgb(texels)) return solidColor(texels[0][0..3].*);

    const has_transparency = opaque_mask != logical;
    const source = Source.init(texels, opaque_mask, if (has_transparency) below_threshold else 0);
    const bounds = Bounds.init(&source);
    if (logical != 0xffff and !has_transparency and std.mem.eql(u8, &bounds.low, &bounds.high)) {
        // A single RGB value can use the best interpolated palette entry directly.
        return solidColor(bounds.low);
    }
    const endpoints = bounds.endpoints();
    const seed = source.score(mode, endpoints);
    if (seed.squared_error == 0) return seed.wire();

    var best = seed;
    const oriented = bounds.oriented(&source);
    if (!std.mem.eql(u16, &oriented, &endpoints)) best.keep(source.score(mode, oriented));
    if (best.squared_error == 0) return best.wire();
    if (fitEndpoints(&source, best.selectors, has_transparency)) |fitted| {
        best.keep(source.score(mode, fitted));
    }
    if (options.effort == .fast or best.squared_error == 0) return best.wire();

    // The selector refits depend on the seed. Preserve the wider search from the unrotated bounds.
    best.keep(source.refine(mode, texels, seed, options.effort));
    return best.wire();
}

fn keep(self: *ColorFit, candidate: ColorFit) void {
    if (candidate.squared_error < self.squared_error) self.* = candidate;
}

fn wire(self: ColorFit) u64 {
    return pack(self.first, self.second, self.selectors);
}

fn pack(first: u16, second: u16, selectors: u32) u64 {
    return @as(u64, first) | @as(u64, second) << 16 | @as(u64, selectors) << 32;
}

fn transparentMask(texels: *const [16][4]u8, threshold: u8) u16 {
    var mask: u16 = 0;
    for (texels, 0..) |texel, index| {
        if (texel[3] < threshold) mask |= @as(u16, 1) << @intCast(index);
    }
    return mask;
}

fn uniformRgb(texels: *const [16][4]u8) bool {
    const rgb_mask: u32 = @bitCast([4]u8{ 255, 255, 255, 0 });
    const packed_texels: @Vector(16, u32) = @bitCast(texels.*);
    const rgb = packed_texels & @as(@Vector(16, u32), @splat(rgb_mask));
    return @reduce(.And, rgb == @as(@Vector(16, u32), @splat(rgb[0])));
}

const Source = struct {
    channels: [3]@Vector(16, i32),
    opaque_mask: u16,
    transparent: u16,

    fn init(texels: *const [16][4]u8, opaque_mask: u16, transparent: u16) Source {
        const pixels: @Vector(64, u8) = @bitCast(texels.*);
        const offsets = std.simd.iota(i32, 16) * @as(@Vector(16, i32), @splat(4));
        var colors: [3]@Vector(16, i32) = undefined;
        inline for (&colors, 0..) |*color, channel| {
            color.* = @intCast(@shuffle(
                u8,
                pixels,
                undefined,
                offsets + @as(@Vector(16, i32), @splat(channel)),
            ));
        }
        return .{ .channels = colors, .opaque_mask = opaque_mask, .transparent = transparent };
    }

    fn score(
        self: *const Source,
        comptime mode: ColorBlock.PaletteMode,
        endpoints: [2]u16,
    ) ColorFit {
        const has_transparency = mode == .bc1_rgba and self.transparent != 0;
        var first = @max(endpoints[0], endpoints[1]);
        var second = @min(endpoints[0], endpoints[1]);
        if (has_transparency) std.mem.swap(u16, &first, &second);
        if (mode != .four_colors and !has_transparency and first == second) {
            // Opaque BC1 uses the four-color order even when the endpoint codes round together.
            if (first < 0xffff) first += 1 else second -= 1;
        }
        const palette = ColorBlock.rgbaPalette(first, second, mode);
        var least: @Vector(16, u32) = @splat(std.math.maxInt(u32));
        var closest: @Vector(16, u32) = @splat(0);
        inline for (0..4) |entry| {
            if (entry != 3 or !has_transparency) {
                var distance: @Vector(16, u32) = @splat(0);
                inline for (0..3) |channel| {
                    const color: @Vector(16, i32) = @splat(palette[entry][channel]);
                    const delta = self.channels[channel] - color;
                    distance += @intCast(delta * delta);
                }
                closest = @select(
                    u32,
                    distance < least,
                    @as(@Vector(16, u32), @splat(entry)),
                    closest,
                );
                least = @min(least, distance);
            }
        }
        if (has_transparency) {
            closest = @select(
                u32,
                texelLanes(self.transparent),
                @as(@Vector(16, u32), @splat(3)),
                closest,
            );
        }
        const errors = @select(
            u32,
            texelLanes(self.opaque_mask),
            least,
            @as(@Vector(16, u32), @splat(0)),
        );
        const shifts = std.simd.iota(u5, 16) * @as(@Vector(16, u5), @splat(2));
        const selectors = @reduce(.Or, closest << shifts);
        return .{
            .first = first,
            .second = second,
            .selectors = selectors,
            .squared_error = @reduce(.Add, errors),
        };
    }

    noinline fn refine(
        self: *const Source,
        comptime mode: ColorBlock.PaletteMode,
        texels: *const [16][4]u8,
        seed: ColorFit,
        effort: bc.Effort,
    ) ColorFit {
        var best = seed;
        best.keep(self.score(mode, principalEndpoints(texels, self.opaque_mask)));
        for (0..8) |_| {
            if (best.squared_error == 0) break;
            const fitted = fitEndpoints(self, best.selectors, self.transparent != 0) orelse break;
            const candidate = self.score(mode, fitted);
            if (candidate.squared_error >= best.squared_error) break;
            best = candidate;
        }
        if (effort == .refined) {
            for (0..4) |_| {
                const initial_error = best.squared_error;
                if (initial_error == 0) break;
                for (0..2) |endpoint| {
                    for (0..3) |channel| {
                        for ([_]i16{ -1, 1 }) |delta| {
                            var adjacent = [2]u16{ best.first, best.second };
                            adjacent[endpoint] = perturb565(adjacent[endpoint], channel, delta);
                            best.keep(self.score(mode, adjacent));
                            if (best.squared_error == 0) return best;
                        }
                    }
                }
                if (best.squared_error == initial_error) break;
            }
        }
        return best;
    }
};

fn solidColor(rgb: [3]u8) u64 {
    var first: u16 = 0;
    var second: u16 = 0;
    inline for (rgb565, rgb) |field, value| {
        const pair = if (field.bits == 5) solid5[value] else solid6[value];
        first |= @as(u16, pair[0]) << field.shift;
        second |= @as(u16, pair[1]) << field.shift;
    }
    if (first == second) {
        // Keep the constant endpoint selected while preserving BC1's four-color order.
        return if (first == 0) pack(1, 0, 0x55555555) else pack(first, first - 1, 0);
    }
    // Swapping the endpoints also swaps selectors 2 and 3.
    return if (first > second) pack(first, second, 0xaaaaaaaa) else pack(second, first, 0xffffffff);
}

// Derive the tables from RGB565 expansion and BC1's (2*first + second)/3 interpolation. Every
// endpoint pair participates once. Unreachable bytes choose the nearest reachable value. Ties
// prefer a narrower span, then the earlier decoded value and endpoint codes.
const solid5 = solidTable(5);
const solid6 = solidTable(6);

fn solidTable(comptime bits: u4) [256][2]u8 {
    @setEvalBranchQuota(2_000_000);
    const count = @as(usize, 1) << bits;
    var seen: [256]bool = @splat(false);
    var exact: [256][2]u8 = undefined;
    var spans: [256]u16 = @splat(65535);
    for (0..count) |first| {
        const expanded_first: u16 = ColorBlock.expandComponent(bits, @intCast(first));
        for (0..count) |second| {
            const expanded_second: u16 = ColorBlock.expandComponent(bits, @intCast(second));
            const decoded = (expanded_first * 2 + expanded_second) / 3;
            const span = @max(
                expanded_first,
                expanded_second,
            ) - @min(expanded_first, expanded_second);
            if (span >= spans[decoded]) continue;
            seen[decoded] = true;
            spans[decoded] = @intCast(span);
            exact[decoded] = .{ @intCast(first), @intCast(second) };
        }
    }
    var table: [256][2]u8 = undefined;
    for (&table, 0..) |*entry, value| {
        var best_error: usize = 256;
        var best_span: u16 = 65535;
        for (0..256) |decoded| {
            if (!seen[decoded]) continue;
            const difference = @max(value, decoded) - @min(value, decoded);
            if (difference < best_error or (difference == best_error and spans[decoded] <
                best_span))
            {
                best_error = difference;
                best_span = spans[decoded];
                entry.* = exact[decoded];
            }
        }
    }
    return table;
}

const Bounds = struct {
    low: [3]u8 = @splat(255),
    high: [3]u8 = @splat(0),
    sums: [3]i32 = @splat(0),

    fn init(source: *const Source) Bounds {
        var bounds: Bounds = undefined;
        const V = @Vector(16, i32);
        const included = texelLanes(source.opaque_mask);
        inline for (0..3) |channel| {
            const colors = source.channels[channel];
            const logical = @select(i32, included, colors, @as(V, @splat(0)));
            bounds.low[channel] = @intCast(@reduce(
                .Min,
                @select(i32, included, colors, @as(V, @splat(255))),
            ));
            bounds.high[channel] = @intCast(@reduce(.Max, logical));
            bounds.sums[channel] = @reduce(.Add, logical);
        }
        return bounds;
    }

    fn endpoints(self: Bounds) [2]u16 {
        return .{ quantizeColor(self.high), quantizeColor(self.low) };
    }

    // Orient the bounds using correlation with the widest channel. Only covariance signs matter:
    // n*sum(x*y)-sum(x)*sum(y) avoids rounded means, division and floating-point cancellation.
    fn oriented(self: Bounds, source: *const Source) [2]u16 {
        if (std.mem.eql(u8, &self.low, &self.high)) {
            const encoded = solidColor(self.low);
            return .{ @truncate(encoded), @truncate(encoded >> 16) };
        }
        var dominant: usize = 0;
        for (1..3) |channel| {
            if (self.high[channel] - self.low[channel] > self.high[dominant] - self.low[dominant]) {
                dominant = channel;
            }
        }
        const count: i32 = @popCount(source.opaque_mask);
        const dominant_channel = @select(
            i32,
            texelLanes(source.opaque_mask),
            source.channels[dominant],
            @as(@Vector(16, i32), @splat(0)),
        );
        var first = self.high;
        var second = self.low;
        inline for (0..3) |channel| {
            const product = @reduce(.Add, source.channels[channel] * dominant_channel);
            const covariance = count * product - self.sums[dominant] * self.sums[channel];
            if (covariance < 0) std.mem.swap(u8, &first[channel], &second[channel]);
        }
        return .{ quantizeColor(first), quantizeColor(second) };
    }
};

/// Rounds stored RGB bytes onto the RGB565 endpoint grid.
fn quantizeColor(color: [3]u8) u16 {
    var result: u16 = 0;
    inline for (rgb565, color) |field, value| {
        const code = (@as(u16, value) * field.maximum() + 127) / 255;
        result |= code << field.shift;
    }
    return result;
}

fn quantizeFloatColor(color: [3]f64) u16 {
    var result: u16 = 0;
    inline for (rgb565, 0..) |field, channel| {
        const maximum: f64 = @floatFromInt(field.maximum());
        const value = @floor(std.math.clamp(color[channel], 0, 255) * maximum / 255 + 0.5);
        const bits: u16 = @intFromFloat(value);
        const shift = field.shift;
        result |= bits << shift;
    }
    return result;
}

fn perturb565(value: u16, channel: usize, delta: i16) u16 {
    const shift = rgb565[channel].shift;
    const maximum = rgb565[channel].maximum();
    const old: i16 = @intCast((value >> shift) & maximum);
    const changed: u16 = @intCast(std.math.clamp(old + delta, 0, @as(i16, @intCast(maximum))));
    return (value & ~(maximum << shift)) | changed << shift;
}

// Project the colors onto the dominant covariance axis to seed the wider search.
fn principalEndpoints(texels: *const [16][4]u8, opaque_mask: u16) [2]u16 {
    @setFloatMode(.strict);
    var mean: [3]f64 = @splat(0);
    const count: f64 = @floatFromInt(@popCount(opaque_mask));
    for (texels, 0..) |texel, index| {
        if (opaque_mask & (@as(u16, 1) << @intCast(index)) == 0) continue;
        for (0..3) |channel| mean[channel] += @floatFromInt(texel[channel]);
    }
    for (&mean) |*component| component.* /= count;
    var covariance: [3][3]f64 = @splat(@splat(0));
    for (texels, 0..) |texel, index| {
        if (opaque_mask & (@as(u16, 1) << @intCast(index)) == 0) continue;
        var centered: [3]f64 = undefined;
        for (&centered, texel[0..3], mean) |*value, code, average| {
            value.* = @as(f64, @floatFromInt(code)) - average;
        }
        for (0..3) |a| {
            for (0..3) |b| covariance[a][b] += centered[a] * centered[b];
        }
    }
    var dominant: usize = 0;
    for (1..3) |channel| if (covariance[channel][channel] > covariance[dominant][dominant]) {
        dominant = channel;
    };
    if (covariance[dominant][dominant] == 0) {
        // A constant block has no principal axis and its one selected index makes endpoint
        // regression singular. Span its quantization cell so interpolation can retain detail that a
        // single rounded RGB565 endpoint would discard. This still uses one axis seed.
        var endpoints: [2]u16 = @splat(0);
        inline for (rgb565, 0..) |field, channel| {
            const maximum: f64 = @floatFromInt(field.maximum());
            const code = mean[channel] * maximum / 255;
            const low: u16 = @intFromFloat(@floor(code));
            const high: u16 = @intFromFloat(@ceil(code));
            const shift = field.shift;
            endpoints[0] |= high << shift;
            endpoints[1] |= low << shift;
        }
        return endpoints;
    }
    var direction: [3]f64 = @splat(0);
    direction[dominant] = 1;
    for (0..8) |_| {
        var next: [3]f64 = @splat(0);
        for (0..3) |a| {
            for (0..3) |b| next[a] += covariance[a][b] * direction[b];
        }
        const scale = @max(@abs(next[0]), @max(@abs(next[1]), @abs(next[2])));
        if (scale == 0) break;
        for (&direction, next) |*component, value| component.* = value / scale;
    }
    var low = std.math.inf(f64);
    var high = -std.math.inf(f64);
    var endpoints: [2]u16 = undefined;
    for (texels, 0..) |texel, index| {
        if (opaque_mask & (@as(u16, 1) << @intCast(index)) == 0) continue;
        var projection: f64 = 0;
        for (
            0..3,
        ) |channel| projection += @as(f64, @floatFromInt(texel[channel])) * direction[channel];
        if (projection < low) {
            low = projection;
            endpoints[1] = quantizeColor(texel[0..3].*);
        }
        if (projection > high) {
            high = projection;
            endpoints[0] = quantizeColor(texel[0..3].*);
        }
    }
    return endpoints;
}

// Solve the two-endpoint least-squares problem while holding the selectors fixed.
fn fitEndpoints(source: *const Source, indices: u32, transparent: bool) ?[2]u16 {
    @setFloatMode(.strict);
    const V = @Vector(16, i32);
    const divisor: i32 = if (transparent) 2 else 3;
    const full: V = @splat(divisor);
    const one: V = @splat(1);
    const zero: V = @splat(0);
    const shifts = std.simd.iota(u5, 16) * @as(@Vector(16, u5), @splat(2));
    const packed_indices: @Vector(16, u32) = @splat(indices);
    const selectors = @as(
        V,
        @intCast((packed_indices >> shifts) & @as(@Vector(16, u32), @splat(3))),
    );
    const weight = @select(
        i32,
        selectors == zero,
        full,
        @select(
            i32,
            selectors == one,
            zero,
            @select(i32, selectors == @as(V, @splat(2)), full - one, one),
        ),
    );
    const active = texelLanes(source.opaque_mask);
    const a = @select(i32, active, weight, zero);
    const b = @select(i32, active, full - weight, zero);
    const aa = @reduce(.Add, a * a);
    const ab = @reduce(.Add, a * b);
    const bb = @reduce(.Add, b * b);
    const determinant = aa * bb - ab * ab;
    if (determinant == 0) return null;
    const det: f64 = @floatFromInt(determinant);
    var first: [3]f64 = undefined;
    var second: [3]f64 = undefined;
    inline for (0..3) |channel| {
        const ay = @reduce(.Add, a * source.channels[channel]) * divisor;
        const by = @reduce(.Add, b * source.channels[channel]) * divisor;
        first[channel] = @as(f64, @floatFromInt(ay * bb - by * ab)) / det;
        second[channel] = @as(f64, @floatFromInt(by * aa - ay * ab)) / det;
    }
    return .{ quantizeFloatColor(first), quantizeFloatColor(second) };
}

/// Number of complete color blocks fitted together.
pub const fast_batch_blocks = std.simd.suggestVectorLength(f64) orelse 2;
// Palette and refit setup pays off from four double-precision lanes onward.
pub const has_fast_row_batch = fast_batch_blocks >= 4;

// Each lane represents one 4×4 block. The fast path uses the same two seeds and one least-squares
// update as the individual opaque fitter.
const RowBatch = struct {
    const width = fast_batch_blocks;
    const V = @Vector(width, i32);
    const U = @Vector(width, u32);
    const RGB = [3]V;
    const Texels = [16]RGB;

    const Fit = struct {
        first: V,
        second: V,
        error_sum: V,
        selectors: U,

        fn retain(self: *Fit, candidate: Fit) void {
            const better = candidate.error_sum < self.error_sum;
            self.first = @select(i32, better, candidate.first, self.first);
            self.second = @select(i32, better, candidate.second, self.second);
            self.error_sum = @min(self.error_sum, candidate.error_sum);
            self.selectors = @select(u32, better, candidate.selectors, self.selectors);
        }
    };

    fn load(source: []const u8, pitch: usize) Texels {
        const Row = @Vector(16 * width, u8);
        const lanes = std.simd.iota(i32, width) * @as(@Vector(width, i32), @splat(16));
        var texels: Texels = undefined;
        inline for (0..4) |y| {
            const row: Row = source[y * pitch ..][0 .. 16 * width].*;
            inline for (0..4) |x| {
                inline for (0..3) |c| {
                    const positions = lanes + @as(@Vector(width, i32), @splat(x * 4 + c));
                    texels[y * 4 + x][c] = @intCast(@shuffle(u8, row, undefined, positions));
                }
            }
        }
        return texels;
    }

    fn component(comptime channel: usize, packed565: V) V {
        const field = rgb565[channel];
        const code = (packed565 >> @splat(field.shift)) & @as(V, @splat(field.maximum()));
        return (code << @splat(8 - field.bits)) | (code >> @splat(2 * field.bits - 8));
    }

    fn score(comptime mode: ColorBlock.PaletteMode, texels: *const Texels, ends: [2]V) Fit {
        var first = @max(ends[0], ends[1]);
        var second = @min(ends[0], ends[1]);
        if (mode == .bc1_rgb) {
            const same = first == second;
            const can_raise = first != @as(V, @splat(65535));
            const one: V = @splat(1);
            const zero: V = @splat(0);
            first += @select(i32, same, @select(i32, can_raise, one, zero), zero);
            second -= @select(i32, same, @select(i32, can_raise, zero, one), zero);
        }
        var palettes: [4]RGB = undefined;
        inline for (0..3) |c| {
            const a = component(c, first);
            const b = component(c, second);
            const au: U = @intCast(a);
            const bu: U = @intCast(b);
            palettes[0][c] = a;
            palettes[1][c] = b;
            palettes[2][c] = @intCast((au + au + bu) / @as(U, @splat(3)));
            palettes[3][c] = @intCast((au + bu + bu) / @as(U, @splat(3)));
        }
        var selectors: U = @splat(0);
        var error_sum: V = @splat(0);
        for (texels, 0..) |rgb, index| {
            var least: V = @splat(std.math.maxInt(i32));
            var selected: U = @splat(0);
            inline for (palettes, 0..) |palette, entry| {
                var sum: V = @splat(0);
                inline for (rgb, palette) |x, y| {
                    const diff = x - y;
                    sum += diff * diff;
                }
                selected = @select(u32, sum < least, @as(U, @splat(entry)), selected);
                least = @min(least, sum);
            }
            selectors |= selected << @as(@Vector(width, u5), @splat(@intCast(index * 2)));
            error_sum += least;
        }
        return .{
            .first = first,
            .second = second,
            .error_sum = error_sum,
            .selectors = selectors,
        };
    }

    fn quantize(rgb: RGB) V {
        var result: V = @splat(0);
        inline for (0..3) |c| {
            const n: U = @intCast(rgb[c]);
            const scale: U = @splat(rgb565[c].maximum());
            const value = (n * scale + @as(U, @splat(127))) / @as(U, @splat(255));
            result |= @as(V, @intCast(value)) << @splat(rgb565[c].shift);
        }
        return result;
    }

    fn refit(comptime mode: ColorBlock.PaletteMode, texels: *const Texels, current: *Fit) void {
        @setFloatMode(.strict);
        const zero: V = @splat(0);
        const one: V = @splat(1);
        const three: V = @splat(3);
        const selector_mask: U = @splat(3);
        var aa = zero;
        var ab = zero;
        var bb = zero;
        var ay: RGB = @splat(zero);
        var by: RGB = @splat(zero);
        for (texels, 0..) |rgb, index| {
            const shift: @Vector(width, u5) = @splat(@intCast(index * 2));
            const selector: V = @intCast((current.selectors >> shift) & selector_mask);
            const a = @select(
                i32,
                selector > one,
                @as(V, @splat(4)) - selector,
                @select(i32, selector == zero, three, zero),
            );
            const b = three - a;
            aa += a * a;
            ab += a * b;
            bb += b * b;
            inline for (rgb, 0..) |color, c| {
                ay[c] += a * color;
                by[c] += b * color;
            }
        }
        const det = aa * bb - ab * ab;
        if (@reduce(.And, det == zero)) return;
        const F = @Vector(width, f64);
        const divisor: F = @floatFromInt(@max(det, one));
        var first = zero;
        var second = zero;
        const min_sample: F = @splat(0);
        const max_sample: F = @splat(255);
        const rounding: F = @splat(0.5);
        inline for (0..3) |c| {
            const a: F = @floatFromInt(three * (ay[c] * bb - by[c] * ab));
            const b: F = @floatFromInt(three * (by[c] * aa - ay[c] * ab));
            const scale: F = @splat(@floatFromInt(rgb565[c].maximum()));
            const first_fit = std.math.clamp(a / divisor, min_sample, max_sample);
            const second_fit = std.math.clamp(b / divisor, min_sample, max_sample);
            const endpoint_a: V = @intFromFloat(@floor(first_fit * scale / max_sample + rounding));
            const endpoint_b: V = @intFromFloat(@floor(second_fit * scale / max_sample + rounding));
            first |= endpoint_a << @splat(rgb565[c].shift);
            second |= endpoint_b << @splat(rgb565[c].shift);
        }
        var candidate = score(mode, texels, .{ first, second });
        candidate.error_sum = @select(i32, det != zero, candidate.error_sum, current.error_sum);
        current.retain(candidate);
    }
};

/// Fit complete blocks in an opaque BC1 or BC3 row group. The individual fitter handles groups
/// containing a constant RGB block so they can use its constant-color lookup.
pub noinline fn fitFastRow(
    comptime mode: ColorBlock.PaletteMode,
    source: []const u8,
    pitch: usize,
) ?[fast_batch_blocks]u64 {
    comptime std.debug.assert(mode != .bc1_rgba);
    const Batch = RowBatch;
    const V = Batch.V;
    const texels = Batch.load(source, pitch);
    var low: Batch.RGB = @splat(@splat(255));
    var high: Batch.RGB = @splat(@splat(0));
    var sum: Batch.RGB = @splat(@splat(0));
    for (texels) |rgb| {
        inline for (rgb, 0..) |value, c| {
            low[c] = @min(low[c], value);
            high[c] = @max(high[c], value);
            sum[c] += value;
        }
    }
    const r = high[0] - low[0];
    const g = high[1] - low[1];
    const b = high[2] - low[2];
    if (@reduce(.Or, @max(@max(r, g), b) == @as(V, @splat(0)))) return null;
    var best = Batch.score(mode, &texels, .{ Batch.quantize(high), Batch.quantize(low) });
    if (@reduce(.Or, best.error_sum != @as(V, @splat(0)))) {
        const green_wider_than_red = g > r;
        const blue_widest = b > @max(r, g);
        var products: Batch.RGB = @splat(@splat(0));
        for (texels) |rgb| {
            const dominant = @select(
                i32,
                blue_widest,
                rgb[2],
                @select(i32, green_wider_than_red, rgb[1], rgb[0]),
            );
            inline for (rgb, 0..) |color, c| products[c] += dominant * color;
        }
        const dominant_sum = @select(
            i32,
            blue_widest,
            sum[2],
            @select(i32, green_wider_than_red, sum[1], sum[0]),
        );
        var oriented_a: Batch.RGB = undefined;
        var oriented_b: Batch.RGB = undefined;
        inline for (0..3) |c| {
            const reverse = products[c] * @as(V, @splat(16)) < dominant_sum * sum[c];
            oriented_a[c] = @select(i32, reverse, low[c], high[c]);
            oriented_b[c] = @select(i32, reverse, high[c], low[c]);
        }
        const a = Batch.quantize(oriented_a);
        const z = Batch.quantize(oriented_b);
        if (@reduce(.Or, a != best.first) or @reduce(.Or, z != best.second)) {
            best.retain(Batch.score(mode, &texels, .{ a, z }));
        }
        if (@reduce(.Or, best.error_sum != @as(V, @splat(0)))) {
            Batch.refit(mode, &texels, &best);
        }
    }
    const Wide = @Vector(fast_batch_blocks, u64);
    const a: Wide = @intCast(best.first);
    const z: Wide = @intCast(best.second);
    const codes: Wide = @intCast(best.selectors);
    return a | (z << @splat(16)) | (codes << @splat(32));
}

test "both RGB565 quantizers recover every expanded endpoint" {
    for (0..65536) |raw| {
        const code: u16 = @intCast(raw);
        const rgb = ColorBlock.rgbaPalette(code, code, .four_colors)[0][0..3].*;
        try std.testing.expectEqual(code, quantizeColor(rgb));
        const floating: @Vector(3, f64) = @floatFromInt(@as(@Vector(3, u8), rgb));
        try std.testing.expectEqual(code, quantizeFloatColor(floating));
    }
}

test "BC fast RGB fitting preserves an independently specified opposite-channel palette" {
    // RGB565 endpoints F81F/07E0 and indices 0/1/2/3 reconstruct this exact palette using the
    // established truncating byte interpolation. Repeat it across all four rows.
    const colors = [4][4]u8{
        .{ 255, 0, 255, 255 },
        .{ 0, 255, 0, 255 },
        .{ 170, 85, 170, 255 },
        .{ 85, 170, 85, 255 },
    };
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*texel, index| texel.* = colors[index % 4];
    for ([_]bc.Effort{ .fast, .balanced, .refined }) |effort| {
        inline for (.{ .four_colors, .bc1_rgb, .bc1_rgba }) |mode| {
            const encoded = encode(mode, &texels, 0xffff, .{ .effort = effort });
            try std.testing.expectEqual(0xe4e4e4e407e0f81f, encoded);
        }
    }
}

test "BC color fitting excludes invalid and transparent samples from every fast candidate" {
    var texels: [16][4]u8 = @splat(.{ 255, 255, 255, 255 });
    texels[0..4].* = .{
        .{ 255, 0, 255, 0 },
        .{ 0, 255, 0, 255 },
        .{ 170, 85, 170, 255 },
        .{ 85, 170, 85, 255 },
    };
    for ([_]bc.Effort{ .fast, .balanced, .refined }) |effort| {
        const first = encode(.bc1_rgba, &texels, 15, .{ .effort = effort });
        var other = texels;
        other[0] = .{ 3, 91, 22, 0 };
        for (other[4..], 0..) |*texel, index| texel.* = .{ @intCast(index * 17), 0, 255, 0 };
        const second = encode(.bc1_rgba, &other, 15, .{ .effort = effort });
        // Only invalid selectors may change; endpoints and the four logical selectors agree.
        try std.testing.expectEqual(first & 0xffffffffff, second & 0xffffffffff);
        try std.testing.expectEqual(3, (first >> 32) & 3);
        try std.testing.expect(@as(u16, @truncate(first)) <= @as(u16, @truncate(first >> 16)));
        const transparent: [16][4]u8 = @splat(.{ 255, 17, 193, 0 });
        try std.testing.expectEqual(
            0xffffffff00000000,
            encode(.bc1_rgba, &transparent, 15, .{ .effort = effort }),
        );
    }
}
