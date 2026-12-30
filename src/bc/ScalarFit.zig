//! Fit BC3 alpha or one BC4/BC5 component. Both endpoint orders participate. One order provides six
//! interpolants and the other provides four plus the component range's exact extrema.

const std = @import("std");
const bc = @import("../bc.zig");
const texelLanes = @import("texel_mask.zig").lanes;
const ScalarBlock = @import("ScalarBlock.zig");
const ScalarFit = @This();

first: i16,
second: i16,
selectors: u64,
squared_error: u32,

pub fn workUnits(effort: bc.Effort) u64 {
    // Bounds and regression setup, followed by at most 2, 19 or 181 scored palettes.
    const candidates: u64 = switch (effort) {
        .fast => 2,
        .balanced => 19,
        .refined => 181,
    };
    return 256 + 128 * candidates;
}

fn wire(self: ScalarFit, comptime Sample: type) u64 {
    const first_byte: u8 = @bitCast(@as(Sample, @intCast(self.first)));
    const second_byte: u8 = @bitCast(@as(Sample, @intCast(self.second)));
    return @as(u64, first_byte) | @as(u64, second_byte) << 8 | self.selectors << 16;
}

/// Fits one logical component from a tile of initialized byte texels. Sample is u8 or i8.
pub fn encode(
    comptime Sample: type,
    comptime components: usize,
    comptime channel: usize,
    texels: *const [16][components]u8,
    valid: u16,
    effort: bc.Effort,
) u64 {
    const minimum: i16 = ScalarBlock.minimumCode(Sample);
    const maximum: i16 = ScalarBlock.maximumCode(Sample);
    var samples: [16]Sample = undefined;
    inline for (0..16) |index| samples[index] = @bitCast(texels[index][channel]);
    const Values = @Vector(16, i16);
    const minimum_values: Values = @splat(minimum);
    const maximum_values: Values = @splat(maximum);
    // Both signed codes for -1 normalize to -127 before fitting.
    const normalized = @max(
        minimum_values,
        @as(Values, @intCast(@as(@Vector(16, Sample), samples))),
    );
    const values: [16]i16 = normalized;
    const included = texelLanes(valid);
    const low = @reduce(.Min, @select(i16, included, normalized, maximum_values));
    const high = @reduce(.Max, @select(i16, included, normalized, minimum_values));
    if (low == high) {
        // The clipped lanes replicate logical samples, so all selectors can use the same endpoint.
        const all_select_second = 0x249249249249;
        return (if (high == maximum) ScalarFit{
            .first = high,
            .second = high - 1,
            .selectors = 0,
            .squared_error = 0,
        } else ScalarFit{
            .first = high + 1,
            .second = high,
            .selectors = all_select_second,
            .squared_error = 0,
        }).wire(Sample);
    }
    if (valid == 0xffff and effort == .fast) {
        return fastSeed(Sample, values, low, high).wire(Sample);
    }
    const descending = score(Sample, &values, valid, high, low, .six_interpolants);
    if (descending.squared_error == 0) return descending.wire(Sample);
    var candidates = [2]ScalarFit{
        descending,
        score(Sample, &values, valid, low, high, .fixed_extrema),
    };
    if (effort != .fast) {
        // The fixed-extrema palette can fit just the interior samples with its endpoints.
        const empty: @Vector(16, bool) = @splat(false);
        const above_minimum = @select(bool, included, normalized > minimum_values, empty);
        const inner = @select(bool, above_minimum, normalized < maximum_values, empty);
        const inner_low = @reduce(.Min, @select(i16, inner, normalized, maximum_values));
        const inner_high = @reduce(.Max, @select(i16, inner, normalized, minimum_values));
        refineScalar(Sample, &values, valid, effort, inner_low, inner_high, &candidates);
    }
    const best = if (candidates[0].squared_error <= candidates[1].squared_error)
        candidates[0]
    else
        candidates[1];
    return best.wire(Sample);
}

/// Number of complete blocks fitted together at fast effort.
pub const fast_batch_blocks = std.simd.suggestVectorLength(u32) orelse 4;

// With endpoints at the sample extrema, both palettes translate with the lower endpoint. The fixed
// extrema cannot beat the endpoints for samples in this interval. Store both choices for each span
// and relative sample, with three selector bits and five distance bits per choice.
const FastChoices = struct {
    const unsigned = table(u8);
    const signed = table(i8);

    fn forSample(comptime Sample: type) []const u16 {
        return if (Sample == i8) &signed else &unsigned;
    }

    // Spans run from zero through the distance between the two extreme codes.
    fn spanCount(comptime Sample: type) usize {
        return ScalarBlock.maximumCode(Sample) - ScalarBlock.minimumCode(Sample) + 1;
    }

    fn table(comptime Sample: type) [rowStart(spanCount(Sample))]u16 {
        @setEvalBranchQuota(12_000_000);
        const widths = comptime spanCount(Sample);
        const minimum: i16 = ScalarBlock.minimumCode(Sample);
        var result: [rowStart(widths)]u16 = undefined;
        for (0..widths) |span| {
            const low: Sample = @intCast(minimum);
            const high: Sample = @intCast(minimum + @as(i16, @intCast(span)));
            const descending: [8]Sample = @bitCast(ScalarBlock.scalarPalette(Sample, high, low));
            const fixed: [8]Sample = @bitCast(ScalarBlock.scalarPalette(Sample, low, high));
            for (0..span + 1) |offset| {
                const sample = minimum + @as(i16, @intCast(offset));
                const first = choice(Sample, sample, &descending);
                const second = choice(Sample, sample, &fixed);
                result[rowStart(span) + offset] = @as(u16, first) | @as(u16, second) << 8;
            }
        }
        return result;
    }

    fn rowStart(span: usize) usize {
        // Each preceding span has one entry for every integer offset, including both endpoints.
        return span * (span + 1) / 2;
    }

    fn choice(comptime Sample: type, sample: i16, palette: *const [8]Sample) u8 {
        var best: u16 = 256;
        var index: u8 = 0;
        for (palette, 0..) |value, selector| {
            const distance = @abs(sample - @as(i16, value));
            if (distance >= best) continue;
            best = distance;
            index = @intCast(selector);
        }
        return (@as(u8, @intCast(best)) << 3) | index;
    }

    fn narrowWords(comptime Sample: type) [8]u32 {
        const entries = forSample(Sample);
        var words: [8]u32 = @splat(0);
        for (0..8) |span| {
            const first = rowStart(span);
            for (0..span + 1) |offset| {
                words[span] |= @as(u32, entries[first + offset] & 7) << @intCast(3 * offset);
            }
        }
        return words;
    }
};

fn narrowIndices(
    comptime lanes: usize,
    words: @Vector(lanes, u32),
    offsets: @Vector(lanes, u32),
) @Vector(lanes, u32) {
    const V = @Vector(lanes, u32);
    const shifts: @Vector(lanes, u5) = @intCast(offsets * @as(V, @splat(3)));
    return (words >> shifts) & @as(V, @splat(7));
}

fn fastSeed(comptime Sample: type, values: [16]i16, low: i16, high: i16) ScalarFit {
    const V = @Vector(16, u16);
    const span: usize = @intCast(high - low);
    if (span <= 7) {
        const words = comptime FastChoices.narrowWords(Sample);
        const offsets: @Vector(
            16,
            u32,
        ) = @intCast(@as(@Vector(16, i16), values) - @as(@Vector(16, i16), @splat(low)));
        const indices = narrowIndices(16, @splat(words[span]), offsets);
        return .{
            .first = high,
            .second = low,
            .selectors = packSeedIndices(@intCast(indices)),
            .squared_error = 0,
        };
    }
    const start = FastChoices.rowStart(span);
    const row = FastChoices.forSample(Sample)[start..][0 .. span + 1];
    var pairs: [16]u16 = undefined;
    inline for (values, &pairs) |value, *pair| pair.* = row[@intCast(value - low)];
    const packed_choices: V = pairs;
    const mask: V = @splat(31);
    const a = (packed_choices >> @splat(3)) & mask;
    const b = packed_choices >> @splat(11);
    const first = @reduce(.Add, a * a);
    const second = @reduce(.Add, b * b);
    const flip = second < first;
    const choices = if (flip) packed_choices >> @splat(8) else packed_choices;
    const indices: @Vector(16, u8) = @intCast(choices & @as(V, @splat(7)));
    return .{
        .first = if (flip) low else high,
        .second = if (flip) high else low,
        .selectors = packSeedIndices(indices),
        .squared_error = @min(first, second),
    };
}

fn packSeedIndices(indices: @Vector(16, u8)) u64 {
    const V = @Vector(8, u32);
    const shifts: @Vector(8, u5) = comptime std.simd.iota(u5, 8) * @as(@Vector(8, u5), @splat(3));
    const first: V = @intCast(std.simd.extract(indices, 0, 8));
    const second: V = @intCast(std.simd.extract(indices, 8, 8));
    return @as(u64, @reduce(.Or, first << shifts)) | @as(u64, @reduce(.Or, second << shifts)) << 24;
}

const Batch = struct {
    const width = fast_batch_blocks;
    const row_texels = width * 4;
    const Codes = @Vector(width, u32);
    const Signed = @Vector(width, i32);
    const Shift = @Vector(width, u5);
    const selections = std.simd.iota(i32, width) * @as(@Vector(width, i32), @splat(4));
    const neighboring_columns = std.simd.iota(
        i32,
        row_texels,
    ) ^ @as(@Vector(row_texels, i32), @splat(1));
    const opposite_columns = std.simd.iota(
        i32,
        row_texels,
    ) ^ @as(@Vector(row_texels, i32), @splat(2));

    fn loadRows(
        comptime Sample: type,
        comptime components: usize,
        comptime channel: usize,
        source: []const u8,
        pitch: usize,
    ) [4]@Vector(row_texels, Sample) {
        const Raw = @Vector(row_texels * components, u8);
        const Row = @Vector(row_texels, Sample);
        const minimum: Row = @splat(ScalarBlock.minimumCode(Sample));
        const indices = std.simd.iota(
            i32,
            row_texels,
        ) * @as(
            @Vector(row_texels, i32),
            @splat(components),
        ) + @as(@Vector(row_texels, i32), @splat(channel));
        var out: [4]Row = undefined;
        inline for (&out, 0..) |*row, index| {
            const raw: Raw = source[index * pitch ..][0 .. row_texels * components].*;
            row.* = @max(minimum, @as(Row, @bitCast(@shuffle(u8, raw, undefined, indices))));
        }
        return out;
    }

    fn bounds(
        comptime Sample: type,
        pixels: [4]@Vector(row_texels, Sample),
    ) struct { Signed, Signed } {
        const min_rows = @min(@min(pixels[0], pixels[1]), @min(pixels[2], pixels[3]));
        const max_rows = @max(@max(pixels[0], pixels[1]), @max(pixels[2], pixels[3]));
        // Reduce the four columns within each block after reducing its rows.
        const min_pairs = @min(
            min_rows,
            @shuffle(Sample, min_rows, undefined, neighboring_columns),
        );
        const max_pairs = @max(
            max_rows,
            @shuffle(Sample, max_rows, undefined, neighboring_columns),
        );
        const low = @min(min_pairs, @shuffle(Sample, min_pairs, undefined, opposite_columns));
        const high = @max(max_pairs, @shuffle(Sample, max_pairs, undefined, opposite_columns));
        return .{
            @intCast(@shuffle(Sample, low, undefined, selections)),
            @intCast(@shuffle(Sample, high, undefined, selections)),
        };
    }

    fn narrow(
        comptime Sample: type,
        pixels: [4]@Vector(row_texels, Sample),
        low: Signed,
        spans: Codes,
    ) [2]Codes {
        const table = comptime FastChoices.narrowWords(Sample);
        var words: [width]u32 = undefined;
        inline for (@as([width]u32, spans), &words) |span, *word| word.* = table[span];

        var selectors: [2]Codes = @splat(@splat(0));
        for (pixels, 0..) |row, y| {
            inline for (0..4) |x| {
                const codes = texels(Sample, row, x);
                const indices = narrowIndices(width, words, @intCast(codes - low));
                selectors[y / 2] |= indices << @as(Shift, @splat(@intCast((y % 2 * 4 + x) * 3)));
            }
        }
        return selectors;
    }

    const Scored = struct { error_sum: Codes = @splat(0), selectors: [2]Codes = @splat(@splat(0)) };

    fn score(
        comptime Sample: type,
        pixels: [4]@Vector(row_texels, Sample),
        low: Signed,
        spans: Codes,
    ) [2]Scored {
        const table = FastChoices.forSample(Sample);
        // The triangular table starts each span at span * (span + 1) / 2.
        const starts = (spans * (spans + @as(Codes, @splat(1)))) >> @splat(1);
        const distance_mask: Codes = @splat(31);
        const selector_mask: Codes = @splat(7);
        var modes: [2]Scored = @splat(.{});
        for (pixels, 0..) |row, y| {
            inline for (0..4) |x| {
                const relative: Codes = @intCast(texels(Sample, row, x) - low);
                const positions: [width]u32 = starts + relative;
                var entries: [width]u32 = undefined;
                inline for (positions, &entries) |index, *entry| entry.* = table[index];
                const choices: Codes = entries;
                const shift: Shift = @splat(@intCast((y % 2 * 4 + x) * 3));
                inline for (&modes, 0..) |*mode, i| {
                    const choice = choices >> @splat(i * 8);
                    const distance = (choice >> @splat(3)) & distance_mask;
                    mode.error_sum += distance * distance;
                    mode.selectors[y / 2] |= (choice & selector_mask) << shift;
                }
            }
        }
        return modes;
    }

    fn texels(comptime Sample: type, row: @Vector(row_texels, Sample), comptime x: usize) Signed {
        return @intCast(@shuffle(
            Sample,
            row,
            undefined,
            selections + @as(@Vector(width, i32), @splat(x)),
        ));
    }
};

/// Fit one component of a group of complete blocks in a block row.
pub fn fitFullRow(
    comptime Sample: type,
    comptime components: usize,
    comptime channel: usize,
    source: []const u8,
    pitch: usize,
) [fast_batch_blocks]u64 {
    const V = Batch.Codes;
    const I = Batch.Signed;
    const maximum: I = @splat(ScalarBlock.maximumCode(Sample));
    const pixels = Batch.loadRows(Sample, components, channel, source, pitch);
    const low, const high = Batch.bounds(Sample, pixels);
    const spans: V = @intCast(high - low);
    const uniform = spans == @as(V, @splat(0));
    const use_high = high == maximum;
    const one: I = @splat(1);
    var first = high;
    var second = low;
    var selectors: [2]V = @splat(@splat(0));

    // Every relative value in a span of at most seven is represented in the eight-entry palette.
    if (!@reduce(.And, uniform)) {
        if (@reduce(.And, spans <= @as(V, @splat(7)))) {
            selectors = Batch.narrow(Sample, pixels, low, spans);
        } else {
            const modes = Batch.score(Sample, pixels, low, spans);
            const fixed = modes[1].error_sum < modes[0].error_sum;
            first = @select(i32, fixed, low, high);
            second = @select(i32, fixed, high, low);
            inline for (&selectors, 0..) |*half, i| {
                half.* = @select(u32, fixed, modes[1].selectors[i], modes[0].selectors[i]);
            }
        }
    }
    first = @select(i32, uniform, @select(i32, use_high, high, high + one), first);
    second = @select(i32, uniform, @select(i32, use_high, high - one, high), second);
    const repeated = @select(u32, use_high, @as(V, @splat(0)), @as(V, @splat(0x249249)));
    inline for (&selectors) |*half| half.* = @select(u32, uniform, repeated, half.*);

    const Wide = @Vector(fast_batch_blocks, u64);
    const mask: V = @splat(255);
    const a: Wide = @intCast(@as(V, @bitCast(first)) & mask);
    const b: Wide = @intCast(@as(V, @bitCast(second)) & mask);
    const c: Wide = @intCast(selectors[0]);
    const d: Wide = @intCast(selectors[1]);
    return a | (b << @splat(8)) | (c << @splat(16)) | (d << @splat(40));
}

// Both modes interpolate between endpoints. Only the ascending order reserves two selectors for the
// minimum and maximum sample codes.
const Mode = enum { six_interpolants, fixed_extrema };

noinline fn refineScalar(
    comptime Sample: type,
    values: *const [16]i16,
    valid: u16,
    effort: bc.Effort,
    inner_low: i16,
    inner_high: i16,
    candidates: *[2]ScalarFit,
) void {
    if (inner_low <= inner_high) {
        const inner = score(Sample, values, valid, inner_low, inner_high, .fixed_extrema);
        if (inner.squared_error < candidates[1].squared_error) candidates[1] = inner;
    }
    for (candidates, [_]Mode{ .six_interpolants, .fixed_extrema }) |*candidate, mode| {
        for (0..8) |_| {
            if (candidate.squared_error == 0) break;
            const fitted = fitEndpoints(values, valid, candidate.*, mode) orelse break;
            const improved = score(Sample, values, valid, fitted[0], fitted[1], mode);
            if (improved.squared_error >= candidate.squared_error) break;
            candidate.* = improved;
            // Ties favor descending endpoints. An exact fixed-extrema fit must still allow the
            // descending palette to try its refined candidates.
            if (mode == .six_interpolants and candidate.squared_error == 0) return;
        }
    }
    if (effort == .refined) {
        for (candidates, [_]Mode{ .six_interpolants, .fixed_extrema }) |*candidate, mode| {
            // Earlier modes have finished; no later mode can beat this exact candidate.
            if (candidate.squared_error == 0) return;
            const center = candidate.*;
            for (0..9) |a| {
                for (0..9) |b| {
                    const first = center.first + @as(i16, @intCast(a)) - 4;
                    const second = center.second + @as(i16, @intCast(b)) - 4;
                    const improved = score(Sample, values, valid, first, second, mode);
                    if (improved.squared_error < candidate.squared_error) candidate.* = improved;
                    if (candidate.squared_error == 0) return;
                }
            }
        }
    }
}

fn score(
    comptime Sample: type,
    values: *const [16]i16,
    valid: u16,
    first: i16,
    second: i16,
    mode: Mode,
) ScalarFit {
    const minimum: i16 = ScalarBlock.minimumCode(Sample);
    const maximum: i16 = ScalarBlock.maximumCode(Sample);
    const clamped_first = std.math.clamp(first, minimum, maximum);
    const clamped_second = std.math.clamp(second, minimum, maximum);
    var a = @min(clamped_first, clamped_second);
    var b = @max(clamped_first, clamped_second);
    if (mode == .six_interpolants) {
        std.mem.swap(i16, &a, &b);
        if (a == b) {
            if (a < maximum) a += 1 else b -= 1;
        }
    }
    const palette: [8]Sample = @bitCast(ScalarBlock.scalarPalette(
        Sample,
        @intCast(a),
        @intCast(b),
    ));
    // Absolute and squared differences choose the same selector. Square only the winners.
    const samples: @Vector(16, i16) = values.*;
    var distance: @Vector(16, u16) = @splat(std.math.maxInt(u16));
    var closest: @Vector(16, u8) = @splat(0);
    for (palette, 0..) |entry, palette_index| {
        const delta = @abs(samples - @as(@Vector(16, i16), @splat(entry)));
        const better = delta < distance;
        distance = @min(distance, delta);
        const selected: @Vector(16, u8) = @splat(@intCast(palette_index));
        closest = @select(u8, better, selected, closest);
    }
    const included = @select(u16, texelLanes(valid), distance, @as(@Vector(16, u16), @splat(0)));
    // Each squared byte difference fits u16. Widen before summing the sixteen lanes.
    const squared = included * included;
    const squared_error = @reduce(.Add, @as(@Vector(16, u32), squared));
    const selected: [16]u8 = closest;
    var selectors: u64 = 0;
    for (selected, 0..) |index, pixel| selectors |= @as(u64, index) << @as(u6, @intCast(pixel * 3));
    return .{ .first = a, .second = b, .selectors = selectors, .squared_error = squared_error };
}

// Refit the endpoints with the selectors fixed.
fn fitEndpoints(values: *const [16]i16, valid: u16, candidate: ScalarFit, mode: Mode) ?[2]i16 {
    @setFloatMode(.strict);
    const divisor: f64 = if (mode == .six_interpolants) 7 else 5;
    var aa: f64 = 0;
    var ab: f64 = 0;
    var bb: f64 = 0;
    var ay: f64 = 0;
    var by: f64 = 0;
    for (values, 0..) |value, index| {
        if (valid & (@as(u16, 1) << @intCast(index)) == 0) continue;
        const selected = (candidate.selectors >> @as(u6, @intCast(index * 3))) & 7;
        // Fixed extrema contribute error without depending on either endpoint.
        if (mode == .fixed_extrema and selected >= 6) continue;
        const a: f64 = if (selected == 0) divisor else if (selected == 1) 0 else divisor + 1 - @as(
            f64,
            @floatFromInt(selected),
        );
        const b = divisor - a;
        aa += a * a;
        ab += a * b;
        bb += b * b;
        ay += a * @as(f64, @floatFromInt(value)) * divisor;
        by += b * @as(f64, @floatFromInt(value)) * divisor;
    }
    const determinant = aa * bb - ab * ab;
    if (determinant == 0) return null;
    // Bound the conversion to i16 here. Scoring clamps to the narrower signed or unsigned range.
    const first = std.math.clamp((ay * bb - by * ab) / determinant, -127, 255);
    const second = std.math.clamp((by * aa - ay * ab) / determinant, -127, 255);
    return .{ @intFromFloat(@floor(first + 0.5)), @intFromFloat(@floor(second + 0.5)) };
}

test "BC scalar extrema tables retain the wire-order tie rule after translation" {
    inline for (.{ u8, i8 }) |Sample| {
        const minimum: i16 = if (Sample == i8) -127 else 0;
        const maximum: i16 = if (Sample == i8) 127 else 255;
        const table = FastChoices.forSample(Sample);
        for (1..@as(usize, @intCast(maximum - minimum)) + 1) |span| {
            const low: i16 = maximum - @as(i16, @intCast(span));
            const high: Sample = @intCast(maximum);
            const corners: Sample = @intCast(low);
            const palettes: [2][8]Sample = .{
                @bitCast(ScalarBlock.scalarPalette(Sample, high, corners)),
                @bitCast(ScalarBlock.scalarPalette(Sample, corners, high)),
            };
            for (0..span + 1) |offset| {
                const sample = low + @as(i16, @intCast(offset));
                const entry = table[FastChoices.rowStart(span) + offset];
                inline for (&palettes, 0..) |*palette, mode| {
                    const actual: u8 = @truncate(entry >> (8 * mode));
                    try std.testing.expectEqual(
                        FastChoices.choice(Sample, sample, palette),
                        actual,
                    );
                }
            }
        }
    }
}
