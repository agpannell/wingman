//! Fit native HDR RGB to BC6H. BC6H interpolates integer coordinates derived from binary16 codes,
//! whose spacing in RGB varies with the exponent. Bounds, seeds and refits use continuous versions
//! of those coordinates. The fitter ranks candidates by squared RGB error after exact
//! reconstruction.

const std = @import("std");
const builtin = @import("builtin");
const float = @import("../common/float.zig");
const bc = @import("../bc.zig");
const bc6h = @import("bc6h.zig");
const bptc = @import("bptc.zig");
const texelLanes = @import("texel_mask.zig").lanes;
const Bc6hFit = @This();
const Mode = bc6h.Mode;
const quantization = @import("bc6h_quantization.zig");
const EndpointTarget = quantization.EndpointTarget;
const DeltaEndpointRanges = quantization.DeltaEndpointRanges;
const FastEndpoints = quantization.FastEndpoints;

// Index into the mode table. The wire prefix is stored in the mode's code.
mode_index: u4,
partition: u5,
// Quantized endpoint codes after resolving any delta, before unquantization.
endpoints: [4][3]i32,
indices: [16]u8,
error_sum: f64 = std.math.inf(f64),

/// Failure while checking native BC6H input samples.
pub const SampleError = error{
    /// A component is nonfinite or outside the selected BC6H variant's range.
    InvalidSample,
};

/// Check the finite binary16 range before fitting. Comparing binary32 bits keeps negative
/// subnormals distinct from negative zero, which both BC6H variants accept.
pub fn validateSamples(samples: []const f32, signed: bool) SampleError!void {
    const sign_bit: u32 = 1 << 31;
    const largest_half: u32 = @bitCast(@as(f32, 65504));
    for (samples) |sample| {
        const bits: u32 = @bitCast(sample);
        if ((bits & ~sign_bit) > largest_half or (!signed and bits > sign_bit)) {
            return error.InvalidSample;
        }
    }
}

pub fn workUnits(effort: bc.Effort) u64 {
    // At most 1, 20 or 164 mode/partition configurations. Each uses bounded endpoint orders, seeds
    // and refits. These reservations also cover logical input validation.
    return switch (effort) {
        .fast => 8192,
        .balanced => 1048576,
        .refined => 16777216,
    };
}

pub fn encode(
    output: *[16]u8,
    texels: *const [16][3]f32,
    valid: u16,
    signed: bool,
    effort: bc.Effort,
) void {
    @setFloatMode(.strict);
    std.debug.assert(valid != 0);
    if (uniformColor(texels, valid)) |value| {
        const fit = solidColor(value, signed);
        const mode = bc6h.modes[solid_mode_index];
        mode.writeBlock(&fit.endpoints, fit.partition, &fit.indices, output);
        return;
    }
    if (effort == .fast) {
        const small_edge = valid != 0xffff and @popCount(valid) <= fast_edge_texel_limit;
        const fit = if (small_edge) fitFastEdge(texels, valid, signed) else blk: {
            const source = SourceTile.prepare(texels, valid, signed, false);
            break :blk fitFast(&source, signed);
        };
        const mode = bc6h.modes[FastEndpoints.mode_index];
        mode.writeBlock(&fit.endpoints, fit.partition, &fit.indices, output);
        return;
    }
    const source = SourceTile.init(texels, valid, signed);
    const single = PartitionSeeds.init(&source, 1, 0, signed, effort);
    fitWider(&source, &single, signed, effort).write(output);
}

// Keep the wider search scratch space out of the fast path.
noinline fn fitWider(
    source: *const SourceTile,
    single: *const PartitionSeeds,
    signed: bool,
    effort: bc.Effort,
) Bc6hFit {
    var cache: PartitionCache = undefined;
    cache.reset(single, 1);
    var best = fitSingle(source, 10, single, signed, effort, &cache);
    if (best.error_sum == 0) return best;
    const extents = ColorExtents.init(source);
    var bounds = extents.withErrorLimit(best.error_sum, signed);
    for ([_]u4{ 11, 12, 13 }) |mode| {
        if (!bounds.coversExtrema(source, bc6h.modes[mode], signed)) continue;
        const candidate = fitSingle(source, mode, single, signed, effort, &cache);
        if (candidate.error_sum < best.error_sum) {
            best = candidate;
            if (best.error_sum == 0) return best;
            bounds = extents.withErrorLimit(best.error_sum, signed);
        }
    }

    // Try the balanced modes first at either effort to preserve their tie order.
    const balanced_modes = [_]u4{ 0, 1, 5, 9 };
    const all_modes = balanced_modes ++ [_]u4{ 2, 3, 4, 6, 7, 8 };
    const modes = all_modes[0..if (effort == .balanced) balanced_modes.len else all_modes.len];
    var tested_error = best.error_sum;
    var eligible = bounds.permittedModes(source, modes, signed, 0xffff);
    if (eligible == 0) return best;

    const count: usize = if (effort == .balanced) 4 else 16;
    var shapes = rankPartitions(source, count);
    const ranked = shapes[0..count];
    const distinct = if (source.valid == 0xffff) ranked else distinctVisiblePartitions(
        ranked,
        source.valid,
    );
    // Signed tiles can cross zero, where the bound uses the smallest half-code spacing.
    const check_line = !signed and @popCount(source.valid) > 4;
    var line_bound = if (check_line) LineErrorBound.init(
        &extents,
        best.error_sum,
        source.valid,
    ) else null;
    // Only the wider search on full tiles avoids enough fits to cover a separate range check.
    const check_first_palettes = effort == .refined and source.valid == 0xffff;
    var excluded_modes: [32]u16 = undefined;
    if (check_first_palettes) {
        excluded_modes = @splat(0);
        bounds.excludeFirstPaletteModes(source, modes, eligible, distinct, signed, &excluded_modes);
    }
    for (distinct) |shape| {
        // An improved incumbent can rule out more modes. Retest after a substantial drop.
        if (best.error_sum < tested_error * 0.75) {
            tested_error = best.error_sum;
            bounds = extents.withErrorLimit(tested_error, signed);
            eligible = bounds.permittedModes(source, modes, signed, eligible);
            if (eligible == 0) break;
            // These exclusions remain valid as the allowable error decreases.
            if (check_first_palettes) bounds.excludeFirstPaletteModes(
                source,
                modes,
                eligible,
                distinct,
                signed,
                &excluded_modes,
            );
            if (line_bound != null) {
                line_bound = LineErrorBound.init(&extents, tested_error, source.valid);
            }
        }

        const excluded = if (check_first_palettes) excluded_modes[shape] else 0;
        const shape_modes = eligible & ~excluded;
        if (shape_modes == 0) continue;

        const visible_second = PartitionMasks.splits[shape].subsetMask(1) & source.valid;
        const second_extents = SubsetExtents.init(source, visible_second);
        const line_check: ?LineErrorBound.Check = if (line_bound) |*bound| .{
            .bound = bound,
            .limit = best.error_sum,
            .second_minima = &second_extents.low,
        } else null;
        const partition = PartitionSeeds.prepare(
            source,
            2,
            shape,
            signed,
            effort,
            line_check,
        ) orelse continue;

        cache.reset(&partition, 2);
        for (balanced_modes) |mode| {
            if (shape_modes & (@as(u16, 1) << mode) == 0) continue;
            const candidate = fitPartition(
                source,
                mode,
                &partition,
                signed,
                effort,
                &cache,
                best.error_sum,
                &second_extents,
            );
            retain(&best, candidate);
            if (best.error_sum == 0) return best;
        }
        if (effort == .refined) {
            // Each group keeps the same endpoint precision and widens a different RGB delta.
            for (SharedModeSearch.group_starts) |first_mode| {
                const members: u3 = @truncate(shape_modes >> first_mode);
                if (members == 0) continue;
                if (@popCount(members) > 1 and source.valid == 0xffff) {
                    SharedModeSearch.fit(
                        source,
                        &partition,
                        signed,
                        &cache,
                        &best,
                        &second_extents,
                        first_mode,
                        members,
                    );
                } else {
                    var remaining = members;
                    while (remaining != 0) : (remaining &= remaining - 1) {
                        const mode = first_mode + @as(u4, @intCast(@ctz(remaining)));
                        retain(
                            &best,
                            fitPartition(
                                source,
                                mode,
                                &partition,
                                signed,
                                effort,
                                &cache,
                                best.error_sum,
                                &second_extents,
                            ),
                        );
                        if (best.error_sum == 0) return best;
                    }
                }
                if (best.error_sum == 0) return best;
            }
        }
    }
    return best;
}

// In half-code coordinates each subset reconstructs near a line. Weight the coordinates by the
// smallest RGB distance between adjacent half codes a winning candidate could reach.
const LineErrorBound = struct {
    const Rgb = @Vector(3, f64);

    weights: Rgb,
    rounding_distance: f64,
    rounding_distance_per_texel: f64,

    const Check = struct {
        bound: *const LineErrorBound,
        limit: f64,
        second_minima: ?*const [3]f64 = null,
    };

    fn init(extents: *const ColorExtents, limit: f64, valid: u16) LineErrorBound {
        const channels = extents.channels;
        return fromMinima(
            .{ channels[0].minimum, channels[1].minimum, channels[2].minimum },
            limit,
            valid,
        );
    }

    fn fromMinima(minima: [3]f64, limit: f64, valid: u16) LineErrorBound {
        const radius = @sqrt(limit) * (1 + 0x1p-40);
        const count: f64 = @floatFromInt(@popCount(valid));
        var steps: [3]f64 = undefined;
        for (minima, &steps) |minimum, *step| {
            const magnitude = @max(0x1p-14, (minimum - radius) * (1 - 0x1p-40));
            const bits: u64 = @bitCast(magnitude);
            const exponent = (bits >> 52) & 0x7ff;
            step.* = @bitCast((exponent - 10) << 52);
        }
        const step: Rgb = steps;
        return .{
            .weights = step * @as(Rgb, @splat(31.0 / 64.0)),
            // Decoder interpolation and scaling shift a reconstruction by less than 1 + 31/128
            // half-code steps. Another 9/128 covers rounding of the covariance.
            .rounding_distance = 1.3125 * @sqrt(count * @reduce(.Add, step * step)),
            .rounding_distance_per_texel = 1.3125 * @sqrt(@reduce(.Add, step * step)),
        };
    }

    fn errorFloor(self: *const LineErrorBound, scatter: f64, logical: u16) f64 {
        const count: f64 = @floatFromInt(@popCount(logical));
        const margin = 0x1p-40;
        const rounding = self.rounding_distance_per_texel * @sqrt(count);
        const distance = @max(0, @sqrt(scatter) * (1 - margin) - rounding * (1 + margin));
        return distance * distance;
    }

    fn scatterOutsideLine(self: *const LineErrorBound, covariance: *const [3]Rgb) f64 {
        var trace: f64 = 0;
        var norm_squared: f64 = 0;
        inline for (0..3) |channel| {
            const weights = self.weights * @as(Rgb, @splat(self.weights[channel]));
            const column = covariance[channel] * weights;
            trace += column[channel];
            norm_squared += @reduce(.Add, column * column);
        }
        // A best-fit line explains the largest eigenvalue. The Frobenius norm bounds it above.
        // Equal smaller eigenvalues minimize their sum of squares, giving a second upper bound from
        // the trace and norm. Round the radicand outward before taking the tighter bound.
        const trace_squared = trace * trace;
        const spread = @max(0, 6 * norm_squared - 2 * trace_squared);
        const largest = @min(
            @sqrt(norm_squared),
            (trace + @sqrt(spread + (norm_squared + trace_squared) * 0x1p-35)) * (1.0 / 3.0),
        );
        return @max(0, trace - largest);
    }

    fn excludes(self: *const LineErrorBound, scatter: f64, limit: f64) bool {
        // Subtract the decoder's rounding allowance in distance units before comparing errors.
        return @sqrt(scatter) > self.rounding_distance + @sqrt(limit) * (1 + 0x1p-40);
    }
};

const ColorExtents = struct {
    channels: [3]Channel,

    const Channel = struct {
        minimum: f64,
        maximum: f64,
        lower_group: SampleGroup,
        upper_group: SampleGroup,
    };

    const SampleGroup = struct {
        mean: f64,
        inverse_sqrt_count: f64,

        fn measure(values: ComponentVector, mask: u16, extreme: f64) SampleGroup {
            if (mask == 0) return .{ .mean = extreme, .inverse_sqrt_count = 1 };
            const count: f64 = @floatFromInt(@popCount(mask));
            return .{
                .mean = logicalError(values, mask) / count,
                .inverse_sqrt_count = 1 / @sqrt(count),
            };
        }
    };

    fn init(source: *const SourceTile) ColorExtents {
        const visible = texelLanes(source.valid);
        const infinity: ComponentVector = @splat(std.math.inf(f64));
        var result: ColorExtents = undefined;
        for (source.components, &result.channels) |values, *channel| {
            const low = @reduce(.Min, @select(f64, visible, values, infinity));
            const high = @reduce(.Max, @select(f64, visible, values, -infinity));
            const midpoint: ComponentVector = @splat((low + high) / 2);
            const lower = @as(u16, @bitCast(values <= midpoint)) & source.valid;
            channel.* = .{
                .minimum = low,
                .maximum = high,
                .lower_group = SampleGroup.measure(values, lower, low),
                .upper_group = SampleGroup.measure(values, source.valid ^ lower, high),
            };
        }
        return result;
    }

    fn withErrorLimit(self: *const ColorExtents, error_sum: f64, signed: bool) ModeBounds {
        // Allow for rounding in the squared errors, their sums and the sample means.
        const roundoff = 0x1p-40;
        const radius = @sqrt(error_sum) * (1 + roundoff);
        var result: ModeBounds = .{
            .radius = radius,
            .error_limit = error_sum,
            .channels = undefined,
        };
        for (self.channels, &result.channels) |channel, *limits| {
            const margin = @max(@abs(channel.minimum), @abs(channel.maximum)) * roundoff;
            // If an entire group falls outside an endpoint, its mean must be within sqrt(error /
            // count) of that endpoint.
            const low = @min(
                channel.minimum + radius,
                channel.lower_group.mean + radius * channel.lower_group.inverse_sqrt_count + margin,
            );
            const high = @max(
                channel.maximum - radius,
                channel.upper_group.mean - radius * channel.upper_group.inverse_sqrt_count - margin,
            );
            const value: f32 = @floatCast(@min(65504, low));
            const coordinate = quantization.interpolationCoordinate(
                value,
                float.widen32(value),
                signed,
            );
            const target = EndpointTarget.fromCoordinate(coordinate, signed);
            // One extra half code covers rounding through binary32 and back to half coordinates.
            limits.* = .{
                .low_ceiling = target.half_ceiling + 1,
                .required_high = high,
                .minimum = channel.minimum,
                .maximum = channel.maximum,
            };
        }
        return result;
    }
};

const ModeBounds = struct {
    // An encoding within the total error limit must come within this distance of every component.
    radius: f64,
    error_limit: f64,
    channels: [3]Channel,

    const Channel = struct { low_ceiling: i32, required_high: f64, minimum: f64, maximum: f64 };

    fn permittedModes(
        self: *const ModeBounds,
        source: *const SourceTile,
        modes: []const u4,
        signed: bool,
        eligible: u16,
    ) u16 {
        // Small mips have too few distinct subset fits to amortize the range check.
        const use_ranges = @popCount(source.valid) > 4;
        const high_codes = if (use_ranges) self.requiredHighCodes(signed) else undefined;
        var result: u16 = 0;
        for (modes) |index| {
            const bit = @as(u16, 1) << index;
            if (eligible & bit == 0) continue;
            const mode = bc6h.modes[index];
            const permits_mode = if (use_ranges) self.permitsSplitMode(
                source,
                mode,
                signed,
                high_codes,
            ) else self.coversExtrema(source, mode, signed);
            if (permits_mode) result |= bit;
        }
        return result;
    }

    // The two endpoints of the first palette differ by at most one delta unless they wrap. Mark
    // partitions that put two incompatible sample ranges in that palette.
    noinline fn excludeFirstPaletteModes(
        self: *const ModeBounds,
        source: *const SourceTile,
        modes: []const u4,
        eligible: u16,
        shapes: []const u5,
        signed: bool,
        excluded: *[32]u16,
    ) void {
        const transformed = (@as(u16, 1) << AbsoluteSplit.mode_index) - 1;
        if (eligible & transformed == 0) return;
        const smallest: f64 = if (signed) -65504 else 0;
        var lows: [3]i32 = undefined;
        var highs: [3]i32 = undefined;
        // One extra half code allows for rounding from the RGB limits toward the grid.
        for (self.channels, &lows, &highs) |channel, *low, *high| {
            low.* = signedHalfCode(@floatCast(@min(65504, channel.minimum + self.radius))) + 1;
            high.* = @max(
                -quantization.largest_half_code,
                signedHalfCode(@floatCast(@max(smallest, channel.maximum - self.radius))) - 1,
            );
        }

        for (modes) |mode_index| {
            const bit = @as(u16, 1) << mode_index;
            if (eligible & bit == 0) continue;
            const mode = bc6h.modes[mode_index];
            const deltas = mode.delta_precision orelse continue;
            for (lows, highs, deltas, source.components) |low, high, delta, samples| {
                if (low >= high) continue;
                const half = @as(i32, 1) << (delta - 1);
                const last_low = quantization.bracketCode(low, mode.precision, signed);
                const first_high = quantization.bracketCode(high, mode.precision, signed);
                const excess = first_high - last_low - half - 1;
                if (excess < 0) continue;
                const grid = quantization.codeRange(mode.precision, signed);
                const span = 2 * half - 1;
                const clusters: [4]i32 = .{
                    bc6h.unquantize(grid[0], mode.precision, signed),
                    bc6h.unquantize(grid[0] + span, mode.precision, signed),
                    bc6h.unquantize(grid[1] - span, mode.precision, signed),
                    bc6h.unquantize(grid[1], mode.precision, signed),
                };
                if (self.wrapCovers(3, samples, source.valid, signed, clusters)) continue;
                // Move the two code limits toward each other while keeping their gap one code wider
                // than a delta. Compare the neighboring colors to find all affected texels.
                const lower_code = last_low + @divTrunc(excess, 2);
                const upper_code = lower_code + half + 1;
                const low_end = quantization.endpointValue(lower_code + 1, mode.precision, signed);
                const high_end = quantization.endpointValue(upper_code - 1, mode.precision, signed);
                const margin = @max(@abs(low_end), @abs(high_end)) * 0x1p-40;
                const lower = @as(
                    u16,
                    @bitCast(
                        samples < @as(ComponentVector, @splat(low_end - self.radius - margin)),
                    ),
                );
                const upper = @as(
                    u16,
                    @bitCast(
                        samples > @as(ComponentVector, @splat(high_end + self.radius + margin)),
                    ),
                );
                for (shapes) |shape| {
                    const members = PartitionMasks.splits[shape].first_subset;
                    if (members & lower != 0 and members & upper != 0) excluded[shape] |= bit;
                }
            }
        }
    }

    // Use a signed magnitude so the integer codes are ordered by their numeric RGB values.
    fn signedHalfCode(value: f32) i32 {
        const bits: u16 = @bitCast(@as(f16, @floatCast(value)));
        const code: i32 = bits & 0x7fff;
        return if (bits & 0x8000 != 0) -code else code;
    }

    fn coversExtrema(
        self: *const ModeBounds,
        source: *const SourceTile,
        mode: Mode,
        signed: bool,
    ) bool {
        const delta = mode.delta_precision orelse return true;
        const grid = quantization.finiteCodeRange(mode.precision, signed);
        const finite_low = grid[0];
        for (delta, self.channels, source.components) |bits, channel, samples| {
            const half_delta = @as(i32, 1) << (bits - 1);
            // One pair includes the base code. In a partitioned mode, two stored deltas can lie at
            // opposite ends of the interval.
            const span = if (mode.subsets == 1) half_delta else 2 * half_delta - 1;
            const latest_low = quantization.bracketCode(
                channel.low_ceiling,
                mode.precision,
                signed,
            );
            const highest = @min(grid[1], latest_low + span);
            if (quantization.endpointValue(
                highest,
                mode.precision,
                signed,
            ) >= channel.required_high) continue;

            // Without wrapping, even the highest allowed endpoints cannot cover the source range.
            // If a delta wraps, all endpoints are within one span of a grid boundary.
            const clusters = [4]i32{
                bc6h.unquantize(finite_low, mode.precision, signed),
                bc6h.unquantize(@min(grid[1], finite_low + span), mode.precision, signed),
                bc6h.unquantize(@max(finite_low, grid[1] - span), mode.precision, signed),
                bc6h.unquantize(grid[1], mode.precision, signed),
            };
            const covered = if (mode.subsets == 2) self.wrapCovers(
                3,
                samples,
                source.valid,
                signed,
                clusters,
            ) else self.wrapCovers(4, samples, source.valid, signed, clusters);
            if (!covered) return false;
        }
        return true;
    }

    fn requiredHighCodes(self: *const ModeBounds, signed: bool) [3]i32 {
        const finite_low: f64 = if (signed) -65504 else 0;
        var codes: [3]i32 = undefined;
        for (self.channels, &codes) |channel, *code| {
            const value: f32 = @floatCast(std.math.clamp(channel.required_high, finite_low, 65504));
            const coordinate = quantization.interpolationCoordinate(
                value,
                float.widen32(value),
                signed,
            );
            const target = EndpointTarget.fromCoordinate(coordinate, signed);
            // Round toward feasibility when inverting the upper endpoint requirement.
            code.* = @max(-quantization.largest_half_code, target.half_ceiling - 1);
        }
        return codes;
    }

    // Bound all partitions at once. Each channel may pick its own base and every texel may pick its
    // own weight within that channel. Relaxing those shared choices can only lower the error.
    fn permitsSplitMode(
        self: *const ModeBounds,
        source: *const SourceTile,
        mode: Mode,
        signed: bool,
        high_codes: [3]i32,
    ) bool {
        const deltas = mode.delta_precision orelse return true;
        var bound: f64 = 0;
        const grid = quantization.codeRange(mode.precision, signed);
        for (
            deltas,
            self.channels,
            high_codes,
            source.components,
        ) |bits, channel, high_code, values| {
            const half = @as(i32, 1) << (bits - 1);
            const latest_low = quantization.bracketCode(
                channel.low_ceiling,
                mode.precision,
                signed,
            );
            const earliest_high = quantization.bracketCode(high_code, mode.precision, signed);
            // A base with no wrapping deltas must reach both source extent requirements.
            const first = @max(grid[0] + half, earliest_high - (half - 1));
            const last = @min(grid[1] - (half - 1), latest_low + half);
            const span = half * 2 - 1;
            const highest = @min(grid[1], latest_low + span);
            const reaches_high = quantization.endpointValue(
                highest,
                mode.precision,
                signed,
            ) >= channel.required_high;
            const unwrapped = if (reaches_high and first <= last) unwrappedErrorBound(
                values,
                source.valid,
                channel,
                mode.precision,
                signed,
                half,
                first,
                last,
            ) else std.math.inf(f64);
            if (unwrapped == 0) continue;

            const clusters: [4]i32 = .{
                bc6h.unquantize(grid[0], mode.precision, signed),
                bc6h.unquantize(grid[0] + span, mode.precision, signed),
                bc6h.unquantize(grid[1] - span, mode.precision, signed),
                bc6h.unquantize(grid[1], mode.precision, signed),
            };
            if (!reaches_high and !self.wrapCovers(
                3,
                values,
                source.valid,
                signed,
                clusters,
            )) return false;
            const wrapped = if (signed) self.signedWrappedErrorBound(
                values,
                source.valid,
                mode.precision,
                half,
                grid,
            ) else self.wrappedErrorBound(
                values,
                source.valid,
                mode.precision,
                signed,
                half,
                grid,
                clusters,
            );
            bound += @min(unwrapped, wrapped);
            // Allow for a different summation order from the candidate score.
            if (bound * (1 - 0x1p-40) > self.error_limit) return false;
        }
        return true;
    }

    fn intervalError(value: f64, low: f64, high: f64) f64 {
        const distance = value - @min(high, @max(low, value));
        return distance * distance;
    }

    fn intervalErrors(values: ComponentVector, low: f64, high: f64) ComponentVector {
        const enclosed = @min(
            @as(ComponentVector, @splat(high)),
            @max(@as(ComponentVector, @splat(low)), values),
        );
        const distance = values - enclosed;
        return distance * distance;
    }

    fn anchorValue(base: i32, other: i32, precision: u5, signed: bool) f64 {
        const a = bc6h.unquantize(base, precision, signed);
        const b = bc6h.unquantize(other, precision, signed);
        const weight: i32 = bptc.paletteWeights(3)[3];
        return bc6h.halfValue(bc6h.halfCode((a * (64 - weight) + b * weight + 32) >> 6, signed));
    }

    // Interpolation is monotonic in each endpoint. Within a band of adjacent base codes, the
    // outermost bases and deltas enclose every possible reconstruction.
    fn unwrappedErrorBound(
        values: ComponentVector,
        visible: u16,
        channel: Channel,
        precision: u5,
        signed: bool,
        half: i32,
        first: i32,
        last: i32,
    ) f64 {
        const pieces = 4;
        const width = @divTrunc(last - first + pieces, pieces);
        var lower = first;
        var best = std.math.inf(f64);
        while (lower <= last) {
            const upper = @min(last, lower + width - 1);
            const low = quantization.endpointValue(lower - half, precision, signed);
            const high = quantization.endpointValue(upper + half - 1, precision, signed);
            // Texel zero always uses the first palette, with the base as its first endpoint. Its
            // largest allowed weight still interpolates closer to the base.
            const anchor_error = if (visible & 1 != 0) intervalError(
                values[0],
                anchorValue(lower, lower - half, precision, signed),
                anchorValue(upper, upper + half - 1, precision, signed),
            ) else 0;
            if (low <= channel.minimum and high >= channel.maximum) {
                best = @min(best, anchor_error);
            } else {
                const errors = intervalErrors(values, low, high);
                best = @min(best, logicalError(errors, visible & ~@as(u16, 1)) + anchor_error);
            }
            if (best == 0) return 0;
            lower = upper + 1;
        }
        return best;
    }

    // A wrapping base is close to one grid boundary. Its opposite endpoint cluster is narrower than
    // the one at the base, so score the two cases separately.
    noinline fn signedWrappedErrorBound(
        self: *const ModeBounds,
        values: ComponentVector,
        visible: u16,
        precision: u5,
        half: i32,
        grid: [2]i32,
    ) f64 {
        const low, const high = grid;
        const span = 2 * half - 2;
        var best = std.math.inf(f64);
        for ([_]bool{ false, true }) |high_base| {
            const anchor = if (visible & 1 == 0) 0 else if (high_base) intervalError(
                values[0],
                anchorValue(high - half + 2, low, precision, true),
                quantization.endpointValue(high, precision, true),
            ) else intervalError(
                values[0],
                quantization.endpointValue(low, precision, true),
                anchorValue(low + half - 1, high, precision, true),
            );
            if (anchor >= best or anchor * (1 - 0x1p-40) > self.error_limit) continue;

            const limits: [4]i32 = if (high_base) .{
                low,
                low + half - 2,
                high - span,
                high,
            } else .{ low, low + span, high - half + 1, high };
            var clusters: [4]i32 = undefined;
            inline for (
                limits,
                &clusters,
            ) |code, *endpoint| endpoint.* = bc6h.unquantize(code, precision, true);

            const error_sum = wrappedPaletteError(values, visible, true, clusters);
            best = @min(best, anchor + error_sum);
            if (best == 0) return 0;
        }
        return best;
    }

    fn wrappedErrorBound(
        self: *const ModeBounds,
        values: ComponentVector,
        visible: u16,
        precision: u5,
        signed: bool,
        half: i32,
        grid: [2]i32,
        clusters: [4]i32,
    ) f64 {
        // A base that wraps must be near one end of the grid. Bound the anchor for each end.
        const anchor_error = if (visible & 1 != 0) @min(
            intervalError(
                values[0],
                quantization.endpointValue(grid[0], precision, signed),
                anchorValue(grid[0] + half - 1, grid[1], precision, signed),
            ),
            intervalError(
                values[0],
                anchorValue(grid[1] - half + 1, grid[0], precision, signed),
                quantization.endpointValue(grid[1], precision, signed),
            ),
        ) else 0;
        if (anchor_error * (1 - 0x1p-40) > self.error_limit) return std.math.inf(f64);
        return wrappedPaletteError(values, visible, signed, clusters) + anchor_error;
    }

    fn wrappedPaletteError(
        values: ComponentVector,
        visible: u16,
        signed: bool,
        clusters: [4]i32,
    ) f64 {
        // Endpoint pairs in one cluster use its entire interval. Pairs that cross the grid boundary
        // use one interval for each interpolation weight.
        const lows = paletteValues(3, clusters[0], clusters[2], signed);
        const highs = paletteValues(3, clusters[1], clusters[3], signed);
        const distance = distanceOutsidePaletteIntervals(values, lows, highs, null);
        return logicalError(distance * distance, visible & ~@as(u16, 1));
    }

    fn wrapCovers(
        self: *const ModeBounds,
        comptime width: u3,
        values: ComponentVector,
        visible: u16,
        signed: bool,
        clusters: [4]i32,
    ) bool {
        // Each selector interpolates monotonically in both endpoint codes. Pair the lower and upper
        // limits of the opposite clusters to enclose every crossing palette, in either endpoint
        // order. Also allow palettes with both endpoints in one cluster.
        const lows = paletteValues(width, clusters[0], clusters[2], signed);
        const highs = paletteValues(width, clusters[1], clusters[3], signed);
        // This feasibility check admits samples outside the two outer edges. Only a gap between
        // expanded intervals can exclude a sample.
        var missing: u16 = 0;
        for (highs[0 .. highs.len - 1], lows[1..]) |high, low| {
            const gap_start = high + self.radius;
            const gap_end = low - self.radius;
            const past_start = values > @as(ComponentVector, @splat(gap_start));
            const before_end = values < @as(ComponentVector, @splat(gap_end));
            const gap: u16 = @bitCast(past_start & before_end);
            missing |= gap;
        }
        return missing & visible == 0;
    }
};

// Both edges move from the low cluster to the high cluster as the interpolation weight grows. The
// distance to their union comes from an outer edge or the nearer side of an interior gap. A
// subset's range can rule out gaps that contain none of its visible samples.
inline fn distanceOutsidePaletteIntervals(
    values: ComponentVector,
    lows: [8]f64,
    highs: [8]f64,
    sample_range: ?[2]f64,
) ComponentVector {
    const zero: ComponentVector = @splat(0);
    const first: ComponentVector = @splat(lows[0]);
    const last: ComponentVector = @splat(highs[highs.len - 1]);
    var outside = @max(zero, @max(first - values, values - last));
    for (highs[0 .. highs.len - 1], lows[1..]) |before, after| {
        if (sample_range) |range| {
            if (before >= after or before >= range[1] or after <= range[0]) continue;
        }
        const left: ComponentVector = @splat(before);
        const right: ComponentVector = @splat(after);
        // This term is positive only when a value falls inside a gap.
        outside = @max(outside, @min(values - left, right - values));
    }
    return outside;
}

fn uniformColor(texels: *const [16][3]f32, valid: u16) ?[3]f32 {
    if (valid == 0xffff) {
        const color = texels[0];
        if (@as(u96, @bitCast(texels[1])) != @as(u96, @bitCast(color))) return null;

        // After the first two texels agree, compare complete rows with the repeated color.
        const r, const g, const b = @as([3]u32, @bitCast(color));
        const Row = @Vector(12, u32);
        const expected: Row = .{ r, g, b, r, g, b, r, g, b, r, g, b };
        const rows: *const [4][12]u32 = @ptrCast(texels);
        inline for (rows) |row| {
            if (!@reduce(.And, @as(Row, row) == expected)) return null;
        }
        return color;
    }

    const color = texels[@ctz(valid)];
    const bits: u96 = @bitCast(color);
    var remaining = valid & (valid - 1);
    while (remaining != 0) : (remaining &= remaining - 1) {
        if (@as(u96, @bitCast(texels[@ctz(remaining)])) != bits) return null;
    }
    return color;
}

const solid_mode_index = 13;

// The 16-bit endpoint grid can reach every finite half value. Equal endpoints then give the nearest
// representable RGB to all logical texels with zero stored deltas.
fn solidColor(color: [3]f32, signed: bool) Bc6hFit {
    var result: Bc6hFit = .{
        .mode_index = solid_mode_index,
        .partition = 0,
        .endpoints = @splat(@splat(0)),
        .indices = @splat(0),
    };
    for (color, 0..) |value, channel| {
        result.endpoints[0][channel] = quantization.fullPrecisionCode(value, signed);
    }
    result.endpoints[1] = result.endpoints[0];
    return result;
}

const ComponentVector = @Vector(16, f64);
const IndexVector = @Vector(16, u8);
const Membership = @Vector(16, bool);

const SourceTile = struct {
    // Partition ranking uses the supplied RGB values.
    texels: *const [16][3]f32,
    // One lane per texel for scoring reconstructed values against the supplied RGB.
    components: [3]ComponentVector,
    // Some unsigned tiles can use exact integer distances for eligible palettes.
    grid: ?PaletteGrid = null,
    // Continuous half-code coordinates for estimating endpoints.
    coordinates: [16][3]f64,
    // Bit zero is the upper-left texel. Replicated edge texels do not contribute to the fit.
    valid: u16,

    fn init(texels: *const [16][3]f32, valid: u16, signed: bool) SourceTile {
        return prepare(texels, valid, signed, true);
    }

    // Fast fitting only needs the RGB lanes and their extrema. The wider search fills the per-texel
    // coordinates for principal-axis seeds and endpoint refits.
    fn prepare(
        texels: *const [16][3]f32,
        valid: u16,
        signed: bool,
        comptime estimate_coordinates: bool,
    ) SourceTile {
        var source: SourceTile = .{
            .texels = texels,
            .valid = valid,
            .components = undefined,
            .coordinates = undefined,
        };
        for (0..3) |channel| {
            var column: [16]f64 = undefined;
            for (texels, 0..) |texel, index| {
                const value = texel[channel];
                std.debug.assert(std.math.isFinite(value) and @abs(value) <= 65504);
                std.debug.assert(signed or value >= 0);
                const widened = float.widen32(value);
                column[index] = widened;
                if (estimate_coordinates) {
                    const coordinate = quantization.interpolationCoordinate(value, widened, signed);
                    source.coordinates[index][channel] = coordinate;
                }
            }
            source.components[channel] = column;
        }
        if (estimate_coordinates and !signed and valid == 0xffff) {
            source.grid = PaletteGrid.init(&source.components);
        }
        return source;
    }

    fn rgbRange(self: *const SourceTile) [2][3]f64 {
        const mask = texelLanes(self.valid);
        const infinity: ComponentVector = @splat(std.math.inf(f64));
        var range: [2][3]f64 = undefined;
        for (self.components, 0..) |values, channel| {
            const low = @reduce(
                .Min,
                if (self.valid == 0xffff) values else @select(f64, mask, values, infinity),
            );
            const high = @reduce(
                .Max,
                if (self.valid == 0xffff) values else @select(f64, mask, values, -infinity),
            );
            range[0][channel] = low;
            range[1][channel] = high;
        }
        return range;
    }
};

const PartitionMasks = struct {
    first_subset: u16,
    second_anchor_mask: u16,

    const single: PartitionMasks = .{ .first_subset = 0xffff, .second_anchor_mask = 0 };

    // The wire partition table stores an interleaved subset ID for each texel. Derive the masks
    // once for ranking, clipped assignment checks, and endpoint fitting.
    const splits: [32]PartitionMasks = masks: {
        var result: [32]PartitionMasks = undefined;
        for (&result, 0..) |*shape, index| {
            const partition = bptc.Partition.select(2, @intCast(index));
            shape.* = .{
                .first_subset = partition.subsetMask(0),
                .second_anchor_mask = @as(u16, 1) << partition.anchor(1),
            };
        }
        break :masks result;
    };

    fn subsetMask(self: PartitionMasks, subset: u1) u16 {
        return if (subset == 0) self.first_subset else ~self.first_subset;
    }
};

// The membership and endpoint seeds depend on the partition alone. Every mode on that partition
// starts from the same pairs and applies its own endpoint precision and delta bounds.
const PartitionSeeds = struct {
    pattern: u5,
    subsets: [2]Subset,
    // Every seed tries both endpoint orders. A second seed needs a different pair in some subset.
    distinct_principal: bool = false,
    // Applies to candidates within the error limit used to prepare these seeds.
    second_subset_error_floor: f64 = 0,

    const Subset = struct {
        members: u16,
        logical: u16,
        // Anchors can only use the lower half of a subset's palette.
        without_anchor: u16,
        bounds: [2][3]EndpointTarget,
        principal: [2][3]EndpointTarget,
    };

    fn init(
        source: *const SourceTile,
        count: u2,
        pattern: u5,
        signed: bool,
        effort: bc.Effort,
    ) PartitionSeeds {
        return prepare(source, count, pattern, signed, effort, null).?;
    }

    fn prepare(
        source: *const SourceTile,
        count: u2,
        pattern: u5,
        signed: bool,
        effort: bc.Effort,
        line_check: ?LineErrorBound.Check,
    ) ?PartitionSeeds {
        const masks = if (count == 2) PartitionMasks.splits[pattern] else PartitionMasks.single;
        var result: PartitionSeeds = .{ .pattern = pattern, .subsets = undefined };
        var covariance: [2]SubsetStatistics = undefined;
        for (result.subsets[0..count], 0..) |*subset, index| {
            const members = masks.subsetMask(@intCast(index));
            const anchor = if (index == 0) 1 else masks.second_anchor_mask;
            const logical = members & source.valid;
            subset.* = .{
                .members = members,
                .logical = logical,
                .without_anchor = ~anchor,
                .bounds = undefined,
                .principal = undefined,
            };
            if (effort != .fast) covariance[index] = SubsetStatistics.init(source, logical);
        }

        if (line_check) |check| {
            std.debug.assert(count == 2 and !signed and effort != .fast);
            // Each subset gets its own line. Their squared distance bounds add.
            const first_scatter = check.bound.scatterOutsideLine(&covariance[0].columns);
            const second_scatter = check.bound.scatterOutsideLine(&covariance[1].columns);
            if (check.bound.excludes(first_scatter + second_scatter, check.limit)) return null;
            const second = result.subsets[1].logical;
            result.second_subset_error_floor = check.bound.errorFloor(second_scatter, second);
            // A brighter subset can use a larger minimum half-code spacing. Both bounds apply to
            // candidates within the same error limit, so keep the stronger second-subset floor.
            if (check.second_minima) |minima| {
                const local = LineErrorBound.fromMinima(minima.*, check.limit, second);
                if (@popCount(
                    second,
                ) > 2 and !@reduce(.And, local.weights == check.bound.weights)) {
                    const scatter = local.scatterOutsideLine(&covariance[1].columns);
                    const floor = local.errorFloor(scatter, second);
                    if (floor > result.second_subset_error_floor) {
                        const first_floor = check.bound.errorFloor(
                            first_scatter,
                            result.subsets[0].logical,
                        );
                        if (first_floor + floor > check.limit * (1 + 0x1p-40)) return null;
                        result.second_subset_error_floor = floor;
                    }
                }
            }
        }

        for (result.subsets[0..count], 0..) |*subset, index| {
            const bounds = if (effort == .fast) boundingEndpoints(
                source,
                subset.logical,
            ) else covariance[index].bounds;
            subset.bounds = endpointTargets(bounds, signed);
            if (effort != .fast) {
                const pair = covariance[index].principalEndpoints(source, subset.logical, bounds);
                const reversed = [2][3]f64{ bounds[1], bounds[0] };
                if (std.meta.eql(pair, bounds)) {
                    subset.principal = subset.bounds;
                } else if (std.meta.eql(pair, reversed)) {
                    subset.principal = .{ subset.bounds[1], subset.bounds[0] };
                } else {
                    subset.principal = endpointTargets(pair, signed);
                    result.distinct_principal = true;
                }
            }
        }
        return result;
    }
};

fn endpointTargets(pair: [2][3]f64, signed: bool) [2][3]EndpointTarget {
    var targets: [2][3]EndpointTarget = undefined;
    for (pair, &targets) |endpoint, *components| {
        for (endpoint, components) |value, *target| {
            target.* = EndpointTarget.fromCoordinate(value, signed);
        }
    }
    return targets;
}

fn retain(best: *Bc6hFit, candidate: Bc6hFit) void {
    if (candidate.error_sum < best.error_sum) best.* = candidate;
}

// The first endpoint is unrestricted. In transformed modes it sets the second endpoint's range.
fn quantizeFirstPair(
    targets: *const [2][3]EndpointTarget,
    mode: Mode,
    signed: bool,
    comptime transformed_split: bool,
) [2][3]i32 {
    const first = quantizeSeedColor(targets[0], mode.precision, signed);
    const deltas = if (transformed_split) mode.delta_precision.? else mode.delta_precision orelse
        return .{
            first,
            quantizeSeedColor(targets[1], mode.precision, signed),
        };
    var second: [3]i32 = undefined;
    for (deltas, &second, 0..) |bits, *code, channel| {
        const range = DeltaEndpointRanges.init(
            first[channel],
            mode.precision,
            bits,
            signed,
            transformed_split,
        );
        code.* = range.nearest(targets[1][channel], mode.precision, signed);
    }
    return .{ first, second };
}

// Both moving endpoints use the same legal delta range in each channel.
fn quantizeSecondPair(
    targets: *const [2][3]EndpointTarget,
    base: [3]i32,
    mode: Mode,
    signed: bool,
    fixed: bool,
) [2][3]i32 {
    const precision = mode.precision;
    var pair: [2][3]i32 = undefined;
    if (mode.delta_precision) |deltas| {
        for (deltas, 0..) |bits, channel| {
            const range = DeltaEndpointRanges.init(base[channel], precision, bits, signed, true);
            const first = range.nearest(targets[0][channel], precision, signed);
            pair[0][channel] = first;
            pair[1][channel] = if (fixed) first else range.nearest(
                targets[1][channel],
                precision,
                signed,
            );
        }
        return pair;
    }
    if (!fixed) return quantizeSeed(targets.*, precision, signed);

    const limits = quantization.codeRange(precision, signed);
    for (targets[0], &pair[0]) |target, *code| {
        code.* = quantization.nearestCode(target, precision, signed, limits[0], limits[1]);
    }
    pair[1] = pair[0];
    return pair;
}

fn projectSecondSeed(
    targets: [2][3]EndpointTarget,
    absolute: [2][3]i32,
    base: [3]i32,
    mode: Mode,
    signed: bool,
    fixed: bool,
) [2][3]i32 {
    const deltas = mode.delta_precision orelse return absolute;
    var pair = absolute;
    const precision = mode.precision;
    for (deltas, 0..) |bits, channel| {
        const range = DeltaEndpointRanges.init(base[channel], precision, bits, signed, true);
        const first = range.constrainSeed(
            absolute[0][channel],
            targets[0][channel].value,
            precision,
            signed,
        );
        pair[0][channel] = first;
        pair[1][channel] = if (fixed) first else range.constrainSeed(
            absolute[1][channel],
            targets[1][channel].value,
            precision,
            signed,
        );
    }
    return pair;
}

fn quantizeSeedColor(targets: [3]EndpointTarget, precision: u5, signed: bool) [3]i32 {
    const bounds = quantization.finiteCodeRange(precision, signed);
    var codes: [3]i32 = undefined;
    for (targets, &codes) |target, *code| {
        code.* = quantization.nearestCode(target, precision, signed, bounds[0], bounds[1]);
    }
    return codes;
}

fn quantizeSeed(targets: [2][3]EndpointTarget, precision: u5, signed: bool) [2][3]i32 {
    return .{
        quantizeSeedColor(targets[0], precision, signed),
        quantizeSeedColor(targets[1], precision, signed),
    };
}

fn splitSeedOrders(
    targets: [2][3]EndpointTarget,
    absolute: [2][3]i32,
    mode: Mode,
    signed: bool,
) [2][2][3]i32 {
    std.debug.assert(mode.subsets == 2);
    var orders = [2][2][3]i32{ absolute, .{ absolute[1], absolute[0] } };
    const deltas = mode.delta_precision orelse return orders;
    for (&orders, 0..) |*pair, order| {
        for (deltas, 0..) |bits, channel| {
            const ranges = DeltaEndpointRanges.init(
                pair[0][channel],
                mode.precision,
                bits,
                signed,
                true,
            );
            pair[1][channel] = ranges.constrainSeed(
                pair[1][channel],
                targets[1 - order][channel].value,
                mode.precision,
                signed,
            );
        }
    }
    return orders;
}

// Both orders use the same unrestricted brackets. A delta range can exclude a bracket or change
// which of two numerically equal codes the quantizer selects.
fn singleSeedOrders(targets: [2][3]EndpointTarget, mode: Mode, signed: bool) [2][2][3]i32 {
    const precision = mode.precision;
    const range = quantization.finiteCodeRange(precision, signed);
    var absolute: [2][3]i32 = undefined;
    var brackets: [2][3]i32 = undefined;
    for (targets, &absolute, &brackets) |colors, *codes, *seed_brackets| {
        for (colors, codes, seed_brackets) |target, *code, *bracket| {
            bracket.* = quantization.bracketCode(target.half_ceiling, precision, signed);
            code.* = quantization.nearestInRange(target.value, bracket.*, precision, signed, range);
        }
    }
    var orders = [2][2][3]i32{ absolute, .{ absolute[1], absolute[0] } };
    const deltas = mode.delta_precision orelse return orders;
    for (&orders, 0..) |*pair, order| {
        for (deltas, 0..) |bits, channel| {
            const ranges = DeltaEndpointRanges.init(
                pair[0][channel],
                precision,
                bits,
                signed,
                false,
            );
            pair[1][channel] = ranges.nearestAtBracket(
                targets[1 - order][channel].value,
                brackets[1 - order][channel],
                precision,
                signed,
            );
        }
    }
    return orders;
}

fn paletteValues(comptime width: u3, first: i32, second: i32, signed: bool) [1 << width]f64 {
    return @as(
        @Vector(1 << width, f64),
        @floatCast(paletteFloatValues(width, first, second, signed)),
    );
}

inline fn paletteFloatValues(
    comptime width: u3,
    first: i32,
    second: i32,
    signed: bool,
) @Vector(1 << width, f32) {
    const count = 1 << width;
    const bits = bc6h.paletteHalfCodes(width, first, second, signed);
    if (bc6h.has_f16c) return @floatCast(@as(@Vector(count, f16), @bitCast(bits)));
    // The encoder uses finite codes. Rebase the normal exponent and handle subnormals with their
    // fixed quantum, which is normal in binary32.
    const Words = @Vector(count, u32);
    const Values = @Vector(count, f32);
    const codes: Words = @intCast(bits);
    const magnitude = codes & @as(Words, @splat(0x7fff));
    const sign = (codes & @as(Words, @splat(0x8000))) << @splat(16);
    const normal = (magnitude << @splat(13)) + @as(Words, @splat((127 - 15) << 23));
    const subnormal: Values = @as(Values, @floatFromInt(magnitude)) * @as(Values, @splat(0x1p-24));
    const words = @select(
        u32,
        magnitude < @as(Words, @splat(0x400)),
        @as(Words, @bitCast(subnormal)),
        normal,
    );
    return @bitCast(sign | words);
}

const PaletteScore = struct { indices: IndexVector, error_sum: f64 };

// Scale samples to a common power-of-two grid once per tile. The exact integer path requires
// palette colors on the same grid and leaves the search and tie order intact.
const PaletteGrid = struct {
    const Components = @Vector(16, i32);
    const max_color = 32767;

    scale: f32,
    squared_unit: f64,
    samples: [3]Components,

    fn init(components: *const [3]ComponentVector) ?PaletteGrid {
        const largest = @max(
            @reduce(.Max, components[0]),
            @reduce(.Max, components[1]),
            @reduce(.Max, components[2]),
        );
        if (largest == 0) return null;

        // Put the largest sample in [8192, 16384) so refitted colors have room to exceed it.
        const shift = 14 - std.math.frexp(largest).exponent;
        if (shift > std.math.floatExponentMax(f32)) return null;
        const scale = std.math.ldexp(@as(f32, 1), shift);
        const factor: ComponentVector = @splat(scale);
        var samples: [3]Components = undefined;
        for (components, &samples) |channel, *codes| {
            const values = channel * factor;
            codes.* = @intFromFloat(values);
            if (@reduce(.Or, @as(ComponentVector, @floatFromInt(codes.*)) != values)) {
                return null;
            }
        }
        return .{
            .scale = scale,
            .squared_unit = std.math.ldexp(@as(f64, 1), -2 * shift),
            .samples = samples,
        };
    }

    fn quantizePalette(
        self: *const PaletteGrid,
        comptime width: u3,
        reconstructed: *const [3]@Vector(1 << width, f32),
    ) ?Palette(width, i32) {
        const count = 1 << width;
        const Floats = @Vector(count, f32);
        const Codes = @Vector(count, i32);
        const scale: Floats = @splat(self.scale);
        const maximum: Floats = @splat(max_color);
        var colors: [3][count]i32 = undefined;
        inline for (0..3) |channel| {
            const scaled = reconstructed[channel] * scale;
            if (@reduce(.Or, scaled > maximum)) return null;
            const codes: Codes = @intFromFloat(scaled);
            if (@reduce(.Or, @as(Floats, @floatFromInt(codes)) != scaled)) return null;
            colors[channel] = codes;
        }
        return .{ .samples = &self.samples, .colors = colors, .squared_unit = self.squared_unit };
    }
};

fn Palette(comptime width: u3, comptime Component: type) type {
    const count = 1 << width;
    const on_grid = Component == i32;
    const Error = if (on_grid) u32 else f64;
    const Errors = @Vector(16, Error);
    const Components = @Vector(16, Component);

    return struct {
        const Self = @This();

        samples: *const [3]Components,
        colors: [3][count]Component,
        squared_unit: if (on_grid) f64 else void,

        inline fn errors(self: *const Self, index: usize) Errors {
            var result: Errors = @splat(0);
            inline for (0..3) |channel| {
                const color: Components = @splat(self.colors[channel][index]);
                const delta = self.samples[channel] - color;
                const squared = delta * delta;
                result += if (on_grid) @as(Errors, @intCast(squared)) else squared;
            }
            return result;
        }

        inline fn sum(self: *const Self, distances: Errors, logical: u16) f64 {
            if (!on_grid) return logicalError(distances, logical);

            // Each difference is at most 32767, so three squares fit in u32. The sum of 16 texels
            // fits in 36 bits and converts exactly to f64.
            const selected = @select(u32, texelLanes(logical), distances, @as(Errors, @splat(0)));
            const total = @reduce(.Add, @as(@Vector(16, u64), @intCast(selected)));
            return @as(f64, @floatFromInt(total)) * self.squared_unit;
        }

        inline fn match(self: *const Self, logical: u16, without_anchor: u16) PaletteScore {
            var best = self.errors(0);
            var indices: IndexVector = @splat(0);
            for (1..count / 2) |index| {
                const distances = self.errors(index);
                const better = distances < best;
                best = @select(Error, better, distances, best);
                indices = @select(u8, better, @as(IndexVector, @splat(@intCast(index))), indices);
            }
            // The anchor keeps its best lower-half color as the rest of the palette is searched.
            const lower_errors = best;
            const lower_indices = indices;
            for (count / 2..count) |index| {
                const distances = self.errors(index);
                const better = distances < best;
                best = @select(Error, better, distances, best);
                indices = @select(u8, better, @as(IndexVector, @splat(@intCast(index))), indices);
            }
            const unrestricted = texelLanes(without_anchor);
            return .{
                .indices = @select(u8, unrestricted, indices, lower_indices),
                .error_sum = self.sum(@select(Error, unrestricted, best, lower_errors), logical),
            };
        }

        const HalfMatch = struct { errors: Errors, lowest: IndexVector, highest: IndexVector };

        inline fn matchHalf(self: *const Self, comptime start: usize) HalfMatch {
            var best = self.errors(start);
            var lowest: IndexVector = @splat(@intCast(start));
            var highest = lowest;
            for (start + 1..start + count / 2) |index| {
                const errors_at_index = self.errors(index);
                const better = errors_at_index < best;
                const equal_or_better = errors_at_index <= best;
                const candidate: IndexVector = @splat(@intCast(index));
                best = @select(Error, better, errors_at_index, best);
                lowest = @select(u8, better, candidate, lowest);
                highest = @select(u8, equal_or_better, candidate, highest);
            }
            return .{ .errors = best, .lowest = lowest, .highest = highest };
        }

        inline fn matchOrders(
            self: *const Self,
            logical: u16,
            without_anchor: u16,
        ) [2]PaletteScore {
            const low = self.matchHalf(0);
            const high = self.matchHalf(count / 2);
            const unrestricted = texelLanes(without_anchor);
            // The anchor uses the lower selectors in wire order. Reverse order takes the upper half
            // of the original palette and prefers the higher original index on a tie.
            const forward_high = unrestricted & (high.errors < low.errors);
            const reverse_low = unrestricted & (low.errors < high.errors);
            const reverse_index: IndexVector = @splat(count - 1);
            return .{
                .{
                    .indices = @select(u8, forward_high, high.lowest, low.lowest),
                    .error_sum = self.sum(
                        @select(Error, forward_high, high.errors, low.errors),
                        logical,
                    ),
                },
                .{
                    .indices = reverse_index - @select(u8, reverse_low, low.highest, high.highest),
                    .error_sum = self.sum(
                        @select(Error, reverse_low, low.errors, high.errors),
                        logical,
                    ),
                },
            };
        }
    };
}

inline fn reconstructPalette(
    comptime width: u3,
    endpoints: *const [2][3]i32,
    precision: u5,
    signed: bool,
) [3]@Vector(1 << width, f32) {
    var colors: [3]@Vector(1 << width, f32) = undefined;
    inline for (0..3) |channel| {
        const first = bc6h.unquantize(endpoints[0][channel], precision, signed);
        const second = bc6h.unquantize(endpoints[1][channel], precision, signed);
        colors[channel] = paletteFloatValues(width, first, second, signed);
    }
    return colors;
}

inline fn widenPalette(
    comptime width: u3,
    components: *const [3]ComponentVector,
    reconstructed: *const [3]@Vector(1 << width, f32),
) Palette(width, f64) {
    var colors: [3][1 << width]f64 = undefined;
    inline for (0..3) |channel| {
        colors[channel] = @as(@Vector(1 << width, f64), @floatCast(reconstructed[channel]));
    }
    return .{ .samples = components, .colors = colors, .squared_unit = {} };
}

// With equal endpoints the palette is constant and selector zero wins each tie.
fn matchConstantSubset(
    source: *const SourceTile,
    endpoint: [3]i32,
    precision: u5,
    logical: u16,
    signed: bool,
) PaletteScore {
    std.debug.assert(@popCount(logical) <= 1);
    if (logical == 0) return .{ .indices = @splat(0), .error_sum = 0 };
    const texel = @ctz(logical);
    const samples: *const [3][16]f64 = @ptrCast(&source.components);
    var error_sum: f64 = 0;
    inline for (0..3) |channel| {
        const color = quantization.endpointValue(endpoint[channel], precision, signed);
        const difference = samples[channel][texel] - color;
        error_sum += difference * difference;
    }
    return .{ .indices = @splat(0), .error_sum = error_sum };
}

fn matchPalette(
    comptime width: u3,
    source: *const SourceTile,
    endpoints: *const [2][3]i32,
    precision: u5,
    subset: *const PartitionSeeds.Subset,
    signed: bool,
) PaletteScore {
    // A palette outside the integer grid can widen these same reconstructed colors.
    const colors = reconstructPalette(width, endpoints, precision, signed);
    if (source.grid) |*grid| {
        if (grid.quantizePalette(width, &colors)) |palette| {
            return palette.match(subset.logical, subset.without_anchor);
        }
    }
    const palette = widenPalette(width, &source.components, &colors);
    return palette.match(subset.logical, subset.without_anchor);
}

fn matchPaletteOrders(
    comptime width: u3,
    comptime use_grid: bool,
    source: *const SourceTile,
    endpoints: *const [2][3]i32,
    precision: u5,
    logical: u16,
    without_anchor: u16,
    signed: bool,
) [2]PaletteScore {
    const colors = reconstructPalette(width, endpoints, precision, signed);
    if (use_grid) {
        if (source.grid) |*grid| {
            if (grid.quantizePalette(width, &colors)) |palette| {
                return palette.matchOrders(logical, without_anchor);
            }
        }
    }
    const palette = widenPalette(width, &source.components, &colors);
    return palette.matchOrders(logical, without_anchor);
}

fn fitFast(source: *const SourceTile, signed: bool) Bc6hFit {
    const mode_index = FastEndpoints.mode_index;
    const precision = FastEndpoints.precision;
    const bounds = source.rgbRange();
    var candidate: Bc6hFit = .{
        .mode_index = mode_index,
        .partition = 0,
        .endpoints = @splat(@splat(0)),
        .indices = undefined,
    };
    const endpoints = candidate.endpoints[0..2];
    for (bounds, endpoints) |values, *out| {
        for (values, out) |value, *code| code.* = FastEndpoints.quantize(value, signed);
    }
    // A single subset always anchors its palette at the upper-left texel.
    const forward, const reversed = matchPaletteOrders(
        4,
        false,
        source,
        endpoints,
        precision,
        source.valid,
        ~@as(u16, 1),
        signed,
    );
    if (reversed.error_sum < forward.error_sum) {
        std.mem.swap([3]i32, &endpoints[0], &endpoints[1]);
        candidate.indices = reversed.indices;
        candidate.error_sum = reversed.error_sum;
    } else {
        candidate.indices = forward.indices;
        candidate.error_sum = forward.error_sum;
    }
    return candidate;
}

const f64_lanes = std.simd.suggestVectorLength(f64) orelse 2;

// Narrower x86-64 vectors favor scoring only visible texels on more clipped footprints.
const fast_edge_texel_limit = if (builtin.cpu.arch == .x86_64) switch (f64_lanes) {
    2 => 12,
    4 => 9,
    8 => 6,
    else => 4,
} else 4;

// Put palette entries in vector lanes and score each visible texel once. The raster gather has
// already replicated the last visible row and column into the padding.
noinline fn fitFastEdge(texels: *const [16][3]f32, valid: u16, signed: bool) Bc6hFit {
    const Rgb = @Vector(3, f64);
    const mode_index = FastEndpoints.mode_index;
    const precision = FastEndpoints.precision;
    var low: Rgb = @splat(std.math.inf(f64));
    var high: Rgb = @splat(-std.math.inf(f64));
    var samples: [fast_edge_texel_limit]Rgb = undefined;
    const count: usize = @popCount(valid);
    const columns: usize = @popCount(valid & 0x000f);
    const rows: usize = @popCount(valid & 0x1111);
    std.debug.assert(count <= samples.len and valid & 1 != 0 and count == columns * rows);
    var remaining = valid;
    for (samples[0..count]) |*sample| {
        const texel = texels[@ctz(remaining)];
        remaining &= remaining - 1;
        sample.* = .{ float.widen32(texel[0]), float.widen32(texel[1]), float.widen32(texel[2]) };
        low = @min(low, sample.*);
        high = @max(high, sample.*);
    }

    var candidate: Bc6hFit = .{
        .mode_index = mode_index,
        .partition = 0,
        .endpoints = @splat(@splat(0)),
        .indices = undefined,
    };
    const bounds = [2][3]f64{ low, high };
    const endpoints = candidate.endpoints[0..2];
    for (bounds, endpoints) |values, *out| {
        for (values, out) |value, *code| code.* = FastEndpoints.quantize(value, signed);
    }

    const reconstructed = reconstructPalette(4, endpoints, precision, signed);
    const colors = [3]ComponentVector{
        @floatCast(reconstructed[0]),
        @floatCast(reconstructed[1]),
        @floatCast(reconstructed[2]),
    };
    var forward: [16]u8 = undefined;
    var reverse: [16]u8 = undefined;
    var errors: [16]f64 = @splat(0);
    var reverse_anchor: f64 = undefined;
    var forward_anchor_index: u8 = undefined;
    var reverse_anchor_index: u8 = undefined;
    remaining = valid;
    for (samples[0..count]) |sample| {
        const texel = @ctz(remaining);
        remaining &= remaining - 1;
        var distances: ComponentVector = @splat(0);
        inline for (0..3) |channel| {
            const difference = @as(ComponentVector, @splat(sample[channel])) - colors[channel];
            distances += difference * difference;
        }
        if (texel == 0) {
            const left = @shuffle(
                f64,
                distances,
                undefined,
                @as([8]i32, .{ 0, 1, 2, 3, 4, 5, 6, 7 }),
            );
            const right = @shuffle(
                f64,
                distances,
                undefined,
                @as([8]i32, .{ 8, 9, 10, 11, 12, 13, 14, 15 }),
            );
            const min_left = @reduce(.Min, left);
            reverse_anchor = @reduce(.Min, right);
            forward_anchor_index = @ctz(@as(
                u8,
                @bitCast(left == @as(@Vector(8, f64), @splat(min_left))),
            ));
            reverse_anchor_index = @clz(@as(
                u8,
                @bitCast(right == @as(@Vector(8, f64), @splat(reverse_anchor))),
            ));
            errors[0] = min_left;
        }
        const minimum = @reduce(.Min, distances);
        const ties: u16 = @bitCast(distances == @as(ComponentVector, @splat(minimum)));
        forward[texel] = @ctz(ties);
        reverse[texel] = @clz(ties);
        if (texel != 0) errors[texel] = minimum;
    }

    // Preserve the full scorer's reduction order and forward orientation on a rounded tie.
    const forward_error = logicalError(errors, valid);
    errors[0] = reverse_anchor;
    const reverse_error = logicalError(errors, valid);
    const flipped = reverse_error < forward_error;
    if (flipped) std.mem.swap([3]i32, &endpoints[0], &endpoints[1]);
    candidate.error_sum = if (flipped) reverse_error else forward_error;

    const indices = if (flipped) &reverse else &forward;
    for (&candidate.indices, 0..) |*selector, lane| {
        const row = @min(lane / 4, rows - 1);
        const column = @min(lane % 4, columns - 1);
        selector.* = indices[row * 4 + column];
    }
    // Replicas of the first color can use the whole palette. Only texel zero is an anchor.
    candidate.indices[0] = if (flipped) reverse_anchor_index else forward_anchor_index;
    return candidate;
}

pub const fast_batch_blocks = f64_lanes;
pub const has_fast_row_batch = fast_batch_blocks >= 4 and bc6h.has_f16c;

const RowBatch = struct {
    const width = fast_batch_blocks;
    const Float = @Vector(width, f64);
    const Source = @Vector(width, f32);
    const Word = @Vector(width, u32);
    const Code = @Vector(width, i32);
    const Packed = @Vector(width, u64);
    const Mask = @Vector(width, bool);
    const Rgb = [3]Float;
    const Texels = [16]Rgb;

    // Each lane holds a separate block. Source rows must contain the entire group.
    fn load(source: []const f32, pitch: usize, texels: *Texels, bounds: *[2]Rgb) bool {
        const Row = @Vector(width * 12, f32);
        const positions = std.simd.iota(i32, width) * @as(@Vector(width, i32), @splat(12));
        var minimum: [3]Source = @splat(@splat(std.math.inf(f32)));
        var maximum: [3]Source = @splat(@splat(-std.math.inf(f32)));
        var tiny: Mask = @splat(false);
        inline for (0..4) |y| {
            const row: Row = source[y * pitch ..][0 .. width * 12].*;
            inline for (0..4) |x| {
                inline for (0..3) |channel| {
                    const offset = positions + @as(@Vector(width, i32), @splat(x * 3 + channel));
                    const values: Source = @shuffle(f32, row, undefined, offset);
                    const magnitude = @as(Word, @bitCast(values)) & @as(Word, @splat(0x7fff_ffff));
                    tiny |= (magnitude != @as(
                        Word,
                        @splat(0),
                    )) & (magnitude < @as(Word, @splat(0x0080_0000)));
                    texels[y * 4 + x][channel] = @floatCast(values);
                    minimum[channel] = @min(minimum[channel], values);
                    maximum[channel] = @max(maximum[channel], values);
                }
            }
        }
        // The individual path distinguishes both zero signs and preserves subnormal inputs.
        const same = (minimum[0] == maximum[0]) & (minimum[1] == maximum[1]) & (minimum[2] ==
            maximum[2]);
        if (@reduce(.Or, tiny | same)) return false;
        inline for (0..3) |channel| {
            bounds[0][channel] = @floatCast(minimum[channel]);
            bounds[1][channel] = @floatCast(maximum[channel]);
        }
        return true;
    }

    fn palette(ends: *const [2][3][width]i32, signed: bool) [16]Rgb {
        var colors: [16]Rgb = undefined;
        const weights = bptc.interpolationWeights(4);
        inline for (0..3) |channel| {
            const first: Code = ends[0][channel];
            const second: Code = ends[1][channel];
            const origin = first * @as(Code, @splat(64)) + @as(Code, @splat(32));
            const delta = second - first;
            inline for (weights, 0..) |weight, index| {
                const coordinates = (origin + delta * @as(Code, @splat(weight))) >> @splat(6);
                const bits = bc6h.halfCodes(width, coordinates, signed);
                const halves: @Vector(width, f16) = @bitCast(bits);
                const values: Source = @floatCast(halves);
                colors[index][channel] = @floatCast(values);
            }
        }
        return colors;
    }

    inline fn distance(color: Rgb, sample: Rgb) Float {
        const r = sample[0] - color[0];
        const g = sample[1] - color[1];
        const b = sample[2] - color[2];
        return (r * r + g * g) + b * b;
    }

    const Selection = struct {
        code: Packed,
        error_sum: Float,

        fn init() Selection {
            return .{ .code = @splat(0), .error_sum = @splat(std.math.inf(f64)) };
        }

        inline fn update(self: *Selection, errors: Float, index: usize) void {
            const better = errors < self.error_sum;
            self.error_sum = @min(self.error_sum, errors);
            self.code = @select(u64, better, @as(Packed, @splat(index)), self.code);
        }
    };

    const Fit = struct { selectors: Packed, flipped: Mask };

    fn score(texels: *const Texels, colors: *const [16]Rgb) Fit {
        var a = Selection.init();
        var b = Selection.init();
        // The anchor restricts each orientation to a different half of the palette. All other
        // texels contribute the same errors in the original summation order.
        inline for (0..8) |index| {
            a.update(distance(colors[index], texels[0]), index);
            b.update(distance(colors[15 - index], texels[0]), index);
        }
        var forward_bits = a.code;
        var reverse_bits = b.code;
        var forward_error = a.error_sum;
        var reverse_error = b.error_sum;
        for (1..16) |texel| {
            const sample = texels[texel];
            var best = Selection.init();
            // The reversed palette encounters equal-error selectors in the opposite order.
            var latest: Packed = @splat(0);
            inline for (colors, 0..) |color, index| {
                const errors = distance(color, sample);
                const no_worse = errors <= best.error_sum;
                latest = @select(u64, no_worse, @as(Packed, @splat(15 - index)), latest);
                best.update(errors, index);
            }
            const shift: @Vector(width, u6) = @splat(@intCast(texel * 4));
            forward_bits |= best.code << shift;
            reverse_bits |= latest << shift;
            forward_error += best.error_sum;
            reverse_error += best.error_sum;
        }
        const flipped = reverse_error < forward_error;
        return .{
            .selectors = @select(u64, flipped, reverse_bits, forward_bits),
            .flipped = flipped,
        };
    }
};

/// Fit adjacent complete blocks in four admitted sample rows. Return false before writing when a
/// block requires the individual fitter's handling of uniform or subnormal samples.
pub noinline fn fitFastRow(
    output: *[fast_batch_blocks][16]u8,
    source: []const f32,
    pitch: usize,
    signed: bool,
) bool {
    @setFloatMode(.strict);
    const Batch = RowBatch;
    const width = Batch.width;
    var texels: Batch.Texels = undefined;
    var bounds: [2]Batch.Rgb = undefined;
    if (!Batch.load(source, pitch, &texels, &bounds)) return false;
    const mode_index = FastEndpoints.mode_index;
    const mode = bc6h.modes[mode_index];
    var endpoints: [width][2][3]i32 = undefined;
    var unquantized: [2][3][width]i32 = undefined;
    for (&endpoints, 0..) |*pair, lane| {
        inline for (0..2) |edge| {
            inline for (0..3) |channel| {
                const values: [width]f64 = bounds[edge][channel];
                const code = FastEndpoints.quantize(values[lane], signed);
                pair[edge][channel] = code;
                unquantized[edge][channel][lane] = bc6h.unquantize(code, mode.precision, signed);
            }
        }
    }
    const colors = Batch.palette(&unquantized, signed);
    const best = Batch.score(&texels, &colors);
    const stored: [width]u64 = best.selectors;
    const flipped: [width]bool = best.flipped;
    for (output, endpoints, stored, flipped) |*wire, pair, selectors, reverse| {
        const encoded = if (reverse) [2][3]i32{ pair[1], pair[0] } else pair;
        const shifts = std.simd.iota(u6, 16) * @as(@Vector(16, u6), @splat(4));
        const indices: IndexVector = @truncate(@as(@Vector(16, u64), @splat(selectors)) >> shifts);
        const codes = [4][3]i32{ encoded[0], encoded[1], @splat(0), @splat(0) };
        const selectors_by_texel: [16]u8 = indices & @as(IndexVector, @splat(15));
        mode.writeBlock(&codes, 0, &selectors_by_texel, wire);
    }
    return true;
}

fn logicalError(errors: ComponentVector, mask: u16) f64 {
    return @reduce(.Add, @select(f64, texelLanes(mask), errors, @as(ComponentVector, @splat(0))));
}

fn boundingEndpoints(source: *const SourceTile, mask: u16) [2][3]f64 {
    const Rgb = @Vector(3, f64);
    if (mask == 0) return .{ @splat(0), @splat(0) };
    var first: Rgb = @splat(std.math.inf(f64));
    var second: Rgb = @splat(-std.math.inf(f64));
    var remaining = mask;
    while (remaining != 0) : (remaining &= remaining - 1) {
        const texel: Rgb = source.coordinates[@ctz(remaining)];
        first = @min(first, texel);
        second = @max(second, texel);
    }
    return .{ first, second };
}

const SubsetStatistics = struct {
    const Rgb = @Vector(3, f64);

    mean: Rgb,
    bounds: [2][3]f64,
    // Column-major so one multiply adds a color's contribution to all three components.
    columns: [3]Rgb,

    fn init(source: *const SourceTile, mask: u16) SubsetStatistics {
        if (mask == 0) return .{
            .mean = @splat(0),
            .bounds = @splat(@splat(0)),
            .columns = @splat(@splat(0)),
        };
        const count: Rgb = @splat(@floatFromInt(@popCount(mask)));
        var mean: Rgb = @splat(0);
        var low: Rgb = @splat(std.math.inf(f64));
        var high: Rgb = @splat(-std.math.inf(f64));
        var remaining = mask;
        while (remaining != 0) : (remaining &= remaining - 1) {
            const texel: Rgb = source.coordinates[@ctz(remaining)];
            mean += texel / count;
            low = @min(low, texel);
            high = @max(high, texel);
        }

        // A covariance column contains the contribution to all three color channels.
        var covariance: [3]Rgb = @splat(@splat(0));
        remaining = mask;
        while (remaining != 0) : (remaining &= remaining - 1) {
            const difference = @as(Rgb, source.coordinates[@ctz(remaining)]) - mean;
            inline for (0..3) |channel| {
                covariance[channel] += difference * @as(Rgb, @splat(difference[channel]));
            }
        }
        return .{ .mean = mean, .bounds = .{ low, high }, .columns = covariance };
    }

    fn rangeCornersArePrincipal(
        self: *const SubsetStatistics,
        source: *const SourceTile,
        mask: u16,
        bounds: [2][3]f64,
    ) bool {
        var smallest: Rgb = @splat(std.math.inf(f64));
        var largest: Rgb = @splat(0);
        for (self.columns) |column| {
            smallest = @min(smallest, column);
            largest = @max(largest, column);
        }
        // Each normalized power iterate has a component of magnitude one. With this entry ratio,
        // every component after the first iteration stays positive and exceeds 2^-10.
        if (@reduce(.Min, smallest) <= @reduce(.Max, largest) * 0x1p-8) return false;

        const low: Rgb = bounds[0];
        const high: Rgb = bounds[1];
        var found_low = false;
        var found_high = false;
        var remaining = mask;
        while (remaining != 0) : (remaining &= remaining - 1) {
            const texel: Rgb = source.coordinates[@ctz(remaining)];
            // Positive weights make the range corners the projection extrema when both are actual
            // texels. An earlier near-corner texel could tie after rounding. Require its projection
            // to differ by at least 2^-16 * 2^-10, well above binary64 rounding error.
            if (!found_low) {
                const gap = @reduce(.Max, texel - low);
                if (gap == 0) found_low = true else if (gap < 0x1p-16) return false;
            }
            if (!found_high) {
                const gap = @reduce(.Max, high - texel);
                if (gap == 0) found_high = true else if (gap < 0x1p-16) return false;
            }
            if (found_low and found_high) return true;
        }
        return false;
    }

    fn sharedProjectionExtrema(
        self: *const SubsetStatistics,
        source: *const SourceTile,
        mask: u16,
        start_channel: usize,
    ) ?[2][3]f64 {
        const positive: Rgb = @splat(1);
        const negative: Rgb = @splat(-1);
        const flipped = self.columns[start_channel] < @as(Rgb, @splat(0));
        const orientation = @select(f64, flipped, negative, positive);
        const red_green = self.columns[0][1];
        const red_blue = self.columns[0][2];
        const green_blue = self.columns[1][2];
        if (red_green == 0 or red_blue == 0 or green_blue == 0) return null;
        // An even number of negative correlations lets the starting signs make the matrix positive.
        const opposite_signs = (red_green < 0) != (red_blue < 0);
        if (opposite_signs != (green_blue < 0)) return null;
        const start_column: [3]f64 = self.columns[start_channel];
        const largest_variance = start_column[start_channel];

        // After the sign change, the last axis update is a nonnegative combination of these
        // columns. If every column chooses the same two texels, the final axis does too.
        const Lanes = @Vector(3, u16);
        var low: Rgb = @splat(std.math.inf(f64));
        var high: Rgb = @splat(-std.math.inf(f64));
        var next_low = low;
        var next_high = high;
        var lows: Lanes = undefined;
        var highs: Lanes = undefined;
        var remaining = mask;
        while (remaining != 0) : (remaining &= remaining - 1) {
            const texel = @ctz(remaining);
            const sample: [3]f64 = @as(Rgb, source.coordinates[texel]) - self.mean;
            // The covariance is symmetric, so projecting onto three columns is one matrix multiply.
            const projections = self.columns[0] * @as(
                Rgb,
                @splat(sample[0]),
            ) + self.columns[1] * @as(
                Rgb,
                @splat(sample[1]),
            ) + self.columns[2] * @as(Rgb, @splat(sample[2]));
            const scores = projections * orientation;
            next_low = @min(next_low, @max(low, scores));
            next_high = @max(next_high, @min(high, scores));
            lows = @select(u16, scores < low, @as(Lanes, @splat(texel)), lows);
            highs = @select(u16, scores > high, @as(Lanes, @splat(texel)), highs);
            low = @min(low, scores);
            high = @max(high, scores);
        }
        if (!@reduce(
            .And,
            lows == @as(Lanes, @splat(lows[0])),
        ) or !@reduce(.And, highs == @as(Lanes, @splat(highs[0])))) return null;
        // The other entries are bounded by the largest variance. Leave room for rounding in the
        // projections and the final normalized axis before deciding their order.
        const margin: Rgb = @splat(largest_variance * 0x1p-20);
        if (@reduce(
            .Or,
            next_low - low <= margin,
        ) or @reduce(.Or, high - next_high <= margin)) return null;
        return .{ source.coordinates[lows[0]], source.coordinates[highs[0]] };
    }

    fn principalEndpoints(
        self: *const SubsetStatistics,
        source: *const SourceTile,
        mask: u16,
        bounds: [2][3]f64,
    ) [2][3]f64 {
        if (self.rangeCornersArePrincipal(source, mask, bounds)) return bounds;
        const covariance = &self.columns;
        const mean = self.mean;
        var largest: usize = 0;
        const diagonal = [3]f64{ covariance[0][0], covariance[1][1], covariance[2][2] };
        for (1..3) |channel| {
            if (diagonal[channel] > diagonal[largest]) largest = channel;
        }
        // Checking three projections costs more than it saves on small clipped subsets.
        if (source.valid != 0xffff and @popCount(mask) < 4) {
            if (@popCount(mask) == 2 and diagonal[largest] > 0) {
                // Two samples define their principal line. Orient it along the positive direction
                // of the same channel that starts the power iteration.
                const first = source.coordinates[@ctz(mask)];
                const second = source.coordinates[@ctz(mask & (mask - 1))];
                return if (first[largest] <= second[largest]) .{
                    first, second,
                } else .{ second, first };
            }
        } else if (self.sharedProjectionExtrema(source, mask, largest)) |endpoints| {
            return endpoints;
        }
        var initial: [3]f64 = @splat(0);
        initial[largest] = 1;
        var axis: Rgb = initial;
        for (0..8) |_| {
            var next: Rgb = @splat(0);
            inline for (0..3) |channel| {
                next += covariance[channel] * @as(Rgb, @splat(axis[channel]));
            }
            const scale = @reduce(.Max, @abs(next));
            if (scale == 0) return .{ mean, mean };
            axis = next / @as(Rgb, @splat(scale));
        }

        var minimum = std.math.inf(f64);
        var maximum = -std.math.inf(f64);
        var endpoints: [2][3]f64 = undefined;
        var remaining = mask;
        while (remaining != 0) : (remaining &= remaining - 1) {
            const texel = source.coordinates[@ctz(remaining)];
            const across = (@as(Rgb, texel) - mean) * axis;
            const projection = (across[0] + across[1]) + across[2];
            if (projection < minimum) {
                minimum = projection;
                endpoints[0] = texel;
            }
            if (projection > maximum) {
                maximum = projection;
                endpoints[1] = texel;
            }
        }
        return endpoints;
    }
};

// Refit a subset by least squares in continuous half-code coordinates.
fn fitSubset(
    source: *const SourceTile,
    indices: *const [16]u8,
    logical: u16,
    weights: []const u8,
    signed: bool,
) [2][3]EndpointTarget {
    const Rgb = @Vector(3, f64);
    const count: f64 = @floatFromInt(@popCount(logical));
    var sum: u32 = 0;
    var squares: u32 = 0;
    var ax: Rgb = @splat(0);
    var bx: Rgb = @splat(0);
    var remaining = logical;
    while (remaining != 0) : (remaining &= remaining - 1) {
        const texel = @ctz(remaining);
        const weight: u32 = weights[indices[texel]];
        sum += weight;
        squares += weight * weight;
        const b = @as(f64, @floatFromInt(weight)) * (1.0 / 64.0);
        const coordinate: Rgb = source.coordinates[texel];
        ax += @as(Rgb, @splat(1 - b)) * coordinate;
        bx += @as(Rgb, @splat(b)) * coordinate;
    }
    // Each texel contributes weights a = 1 - b and b. Both are multiples of 1/64. Their sums and
    // products are exact, so derive the matrix from sum(b) and sum(b²).
    const weighted_sum = @as(f64, @floatFromInt(sum)) * (1.0 / 64.0);
    const bb = @as(f64, @floatFromInt(squares)) * (1.0 / 4096.0);
    const ab = weighted_sum - bb;
    const aa = count - (2 * weighted_sum) + bb;
    const determinant = aa * bb - ab * ab;
    const left, const right = if (determinant > 0) endpoints: {
        const det: Rgb = @splat(determinant);
        break :endpoints .{
            (ax * @as(Rgb, @splat(bb)) - bx * @as(Rgb, @splat(ab))) / det,
            (bx * @as(Rgb, @splat(aa)) - ax * @as(Rgb, @splat(ab))) / det,
        };
    } else endpoints: {
        // With a single weight the two endpoints are underdetermined. Use the subset mean.
        var total: Rgb = @splat(0);
        remaining = logical;
        while (remaining != 0) : (remaining &= remaining - 1) {
            total += @as(Rgb, source.coordinates[@ctz(remaining)]);
        }
        const mean: Rgb = if (count == 0) total else total / @as(Rgb, @splat(count));
        break :endpoints .{ mean, mean };
    };
    return endpointTargets(.{ left, right }, signed);
}

fn cacheSlot(key: u128) u5 {
    const low: u64 = @truncate(key);
    const high: u64 = @truncate(key >> 64);
    const fold = low ^ std.math.rotl(u64, high, 11);
    return @truncate((fold *% 0x9e37_79b9_7f4a_7c15) >> 59);
}

// Fit results depend on the partition's visible samples and anchors. Each mode applies its own
// endpoint quantization after a refit, while palette scores also depend on endpoint precision.
const PartitionCache = struct {
    const Pair = [2][3]EndpointTarget;
    const Entry = struct { selectors: u128, endpoints: Pair };
    const Subset = struct {
        logical: u16,
        selector_mask: u128,
        present: u32,
        entries: [32]Entry,

        fn fit(
            self: *Subset,
            source: *const SourceTile,
            indices: IndexVector,
            weights: []const u8,
            signed: bool,
        ) *const Pair {
            const selectors = @as(u128, @bitCast(indices)) & self.selector_mask;
            const slot = cacheSlot(selectors);
            const bit = @as(u32, 1) << slot;
            const entry = &self.entries[slot];
            if (self.present & bit != 0 and entry.selectors == selectors) return &entry.endpoints;
            return self.store(entry, bit, selectors, source, weights, signed);
        }

        noinline fn store(
            self: *Subset,
            entry: *Entry,
            bit: u32,
            selectors: u128,
            source: *const SourceTile,
            weights: []const u8,
            signed: bool,
        ) *const Pair {
            const selected: [16]u8 = @as(IndexVector, @bitCast(selectors));
            entry.* = .{
                .selectors = selectors,
                .endpoints = fitSubset(source, &selected, self.logical, weights, signed),
            };
            self.present |= bit;
            return &entry.endpoints;
        }
    };

    subsets: [2]Subset,
    palettes: PaletteCache,
    weights: []const u8,

    fn reset(self: *PartitionCache, partition: *const PartitionSeeds, count: u2) void {
        if (count == 2) {
            self.palettes.present = .{ 0, 0 };
        }
        self.weights = bptc.paletteWeights(if (count == 2) 3 else 4);
        const all: IndexVector = @splat(0xff);
        const zero: IndexVector = @splat(0);
        for (self.subsets[0..count], partition.subsets[0..count]) |*cache, *subset| {
            cache.logical = subset.logical;
            cache.selector_mask = @bitCast(@select(u8, texelLanes(subset.logical), all, zero));
            cache.present = 0;
        }
    }

    // The targets stay valid until another refit replaces their entry or the partition resets.
    noinline fn refit(
        self: *PartitionCache,
        source: *const SourceTile,
        indices: IndexVector,
        subset: u1,
        signed: bool,
    ) *const Pair {
        return self.subsets[subset].fit(source, indices, self.weights, signed);
    }
};

// A subset's selector assignment and error are independent of the other subset's palette.
const PaletteCache = struct {
    const Entry = struct { key: u128, match: PaletteScore };

    present: [2]u32,
    entries: [2][32]Entry,

    fn keyFor(codes: [2][3]i32, precision: u5) u128 {
        const a, const b = codes;
        // The two-subset modes use at most eleven bits per endpoint component.
        const signed_codes: @Vector(8, i32) = .{ a[0], a[1], a[2], precision, b[0], b[1], b[2], 0 };
        const bits: @Vector(8, u16) = @truncate(@as(@Vector(8, u32), @bitCast(signed_codes)));
        return @bitCast(bits);
    }

    noinline fn scoreSubset(
        self: *PaletteCache,
        source: *const SourceTile,
        codes: [2][3]i32,
        precision: u5,
        subset: *const PartitionSeeds.Subset,
        side: u1,
        signed: bool,
    ) PaletteScore {
        const key = keyFor(codes, precision);
        const slot = cacheSlot(key);
        const bit = @as(u32, 1) << slot;
        const entry = &self.entries[side][slot];
        if (self.present[side] & bit == 0 or entry.key != key) {
            entry.* = .{
                .key = key,
                .match = matchPalette(3, source, &codes, precision, subset, signed),
            };
            self.present[side] |= bit;
        }
        return entry.match;
    }
};

const max_refits = 8;

fn refitLimit(effort: bc.Effort) usize {
    return switch (effort) {
        .fast => 0,
        .balanced => 4,
        .refined => max_refits,
    };
}

fn fitSingle(
    source: *const SourceTile,
    mode_index: u4,
    partition: *const PartitionSeeds,
    signed: bool,
    effort: bc.Effort,
    cache: *PartitionCache,
) Bc6hFit {
    const subset = &partition.subsets[0];
    const mode = bc6h.modes[mode_index];
    const precision = mode.precision;
    var best: Bc6hFit = .{
        .mode_index = mode_index,
        .partition = 0,
        .endpoints = @splat(@splat(0)),
        .indices = @splat(0),
    };
    var starting_endpoints: [4][2][3]i32 = undefined;
    var starts: usize = 0;
    const seed_count: usize = if (partition.distinct_principal) 2 else 1;
    for (0..seed_count) |seed_index| {
        const seed = if (seed_index == 0) subset.bounds else subset.principal;
        const pairs = singleSeedOrders(seed, mode, signed);
        const forward, const reversed = pairs;
        // When both orders use the same colors, share distances and keep each anchor's rule.
        const mirrors = std.meta.eql(
            reversed,
            [2][3]i32{ forward[1], forward[0] },
        ) and !std.meta.eql(forward, reversed);
        var reversed_score: ?PaletteScore = null;
        orders: for (0..2) |order| {
            var candidate = best;
            candidate.endpoints[0..2].* = pairs[order];
            const pair = candidate.endpoints[0..2];
            // Equal quantized starts take the same refit path.
            for (starting_endpoints[0..starts]) |*earlier| {
                if (std.meta.eql(earlier.*, pair.*)) continue :orders;
            }
            starting_endpoints[starts] = pair.*;
            starts += 1;
            const score = if (order == 0 and mirrors) both: {
                const scores = matchPaletteOrders(
                    4,
                    true,
                    source,
                    pair,
                    precision,
                    subset.logical,
                    subset.without_anchor,
                    signed,
                );
                reversed_score = scores[1];
                break :both scores[0];
            } else reversed_score orelse matchPalette(4, source, pair, precision, subset, signed);
            candidate.error_sum = score.error_sum;
            candidate.indices = score.indices;
            retain(&best, candidate);
            if (best.error_sum == 0) return best;
            for (0..refitLimit(effort)) |_| {
                const targets = cache.refit(source, candidate.indices, 0, signed);
                var next = candidate;
                next.endpoints[0..2].* = quantizeFirstPair(targets, mode, signed, false);
                if (std.meta.eql(candidate.endpoints[0..2].*, next.endpoints[0..2].*)) break;
                const next_score = matchPalette(
                    4,
                    source,
                    next.endpoints[0..2],
                    precision,
                    subset,
                    signed,
                );
                if (next_score.error_sum >= candidate.error_sum) break;
                next.error_sum = next_score.error_sum;
                next.indices = next_score.indices;
                const same_selectors = @as(
                    u128,
                    @bitCast(candidate.indices),
                ) == @as(u128, @bitCast(next.indices));
                candidate = next;
                retain(&best, candidate);
                if (best.error_sum == 0) return best;
                // Refitting the same selectors would reproduce these endpoints.
                if (same_selectors) break;
            }
        }
    }
    return best;
}

const SubsetExtents = struct {
    components: *const [3]ComponentVector,
    logical: u16,
    low: [3]f64,
    high: [3]f64,

    fn init(source: *const SourceTile, logical: u16) SubsetExtents {
        const visible = texelLanes(logical);
        const infinity: ComponentVector = @splat(std.math.inf(f64));
        var self: SubsetExtents = .{
            .components = &source.components,
            .logical = logical,
            .low = undefined,
            .high = undefined,
        };
        for (source.components, &self.low, &self.high) |values, *low, *high| {
            low.* = @reduce(.Min, @select(f64, visible, values, infinity));
            high.* = @reduce(.Max, @select(f64, visible, values, -infinity));
        }
        return self;
    }

    fn wrappedDistances(
        self: *const SubsetExtents,
        channel: usize,
        precision: u5,
        signed: bool,
        clusters: [4]i32,
    ) ComponentVector {
        const left_low = quantization.endpointValue(clusters[0], precision, signed);
        const left_high = quantization.endpointValue(clusters[1], precision, signed);
        const right_low = quantization.endpointValue(clusters[2], precision, signed);
        const right_high = quantization.endpointValue(clusters[3], precision, signed);
        if ((self.low[channel] >= left_low and self.high[channel] <= left_high) or (self
            .low[channel] >= right_low and self.high[channel] <= right_high)) return @splat(
            0,
        );
        // Each selector interpolates monotonically between the endpoints. Reversing the endpoints
        // reverses the weights, so these intervals include both orders and both single clusters.
        const low = paletteValues(
            3,
            bc6h.unquantize(clusters[0], precision, signed),
            bc6h.unquantize(clusters[2], precision, signed),
            signed,
        );
        const high = paletteValues(
            3,
            bc6h.unquantize(clusters[1], precision, signed),
            bc6h.unquantize(clusters[3], precision, signed),
            signed,
        );
        return distanceOutsidePaletteIntervals(
            self.components[channel],
            low,
            high,
            .{ self.low[channel], self.high[channel] },
        );
    }

    fn errorLowerBound(self: *const SubsetExtents, base: [3]i32, mode: Mode, signed: bool) f64 {
        const deltas = mode.delta_precision orelse return 0;
        const zero: ComponentVector = @splat(0);
        var error_sum: ComponentVector = zero;
        var outside_interval = false;
        inline for (0..3) |channel| {
            const ranges = DeltaEndpointRanges.init(
                base[channel],
                mode.precision,
                deltas[channel],
                signed,
                true,
            );
            if (ranges.upper) |upper| {
                const outside = self.wrappedDistances(
                    channel,
                    mode.precision,
                    signed,
                    ranges.lower ++ upper,
                );
                error_sum += outside * outside;
                outside_interval = true;
            } else {
                const low_edge = quantization.endpointValue(
                    ranges.lower[0],
                    mode.precision,
                    signed,
                );
                const high_edge = quantization.endpointValue(
                    ranges.lower[1],
                    mode.precision,
                    signed,
                );
                if (low_edge > self.low[channel] or high_edge < self.high[channel]) {
                    outside_interval = true;
                    const lo: ComponentVector = @splat(low_edge);
                    const hi: ComponentVector = @splat(high_edge);
                    const samples = self.components[channel];
                    const outside = @max(zero, @max(lo - samples, samples - hi));
                    error_sum += outside * outside;
                }
            }
        }
        // Sum component and texel distances in the same order as the palette scorer.
        return if (outside_interval) logicalError(error_sum, self.logical) else 0;
    }
};

// Each group of three split modes shares one endpoint grid. A different RGB channel gets one extra
// delta bit in each mode. Reuse a fit only while the receiving mode would choose the same endpoints
// in both subsets, including every refit as the base changes.
const SharedModeSearch = struct {
    const Pair = FirstSubsetPath.Pair;
    // In each consecutive triplet the first mode widens red, the next green, the last blue.
    const group_starts = [_]u4{ 2, 6 };

    // Each bit names the mode by the RGB channel with the wider delta.
    const ModeBits = u3;
    const Preparation = enum { independent, prepared, shared };
    const Seed = struct {
        narrow: Pair,
        wider: [3]i32,
        matching: ModeBits,

        fn endpoints(self: Seed, channel: u2) Pair {
            var pair = self.narrow;
            pair[1][channel] = self.wider[channel];
            return pair;
        }
    };

    const Plan = struct {
        seeds: [2][2]Seed = undefined,
        candidates: ModeBits = 0,

        fn prepare(
            self: *Plan,
            partition: *const PartitionSeeds,
            precision: u5,
            modes: ModeBits,
            signed: bool,
        ) void {
            self.candidates = 0;
            const subset = &partition.subsets[0];
            const narrow = narrowDeltaBits(precision);
            const seed_count: usize = if (partition.distinct_principal) 2 else 1;
            for (0..seed_count) |seed| {
                const targets = if (seed == 0) subset.bounds else subset.principal;
                const absolute = quantizeSeed(targets, precision, signed);
                for (&self.seeds[seed], 0..) |*order, index| {
                    const base = absolute[index];
                    const other = absolute[1 - index];
                    order.narrow[0] = base;
                    order.matching = 0;
                    // A widened channel that keeps its narrow projection starts the same path.
                    inline for (0..3) |channel| {
                        const range = DeltaEndpointRanges.init(
                            base[channel],
                            precision,
                            narrow,
                            signed,
                            true,
                        );
                        order.narrow[1][channel] = range.constrainSeed(
                            other[channel],
                            targets[1 - index][channel].value,
                            precision,
                            signed,
                        );
                    }
                    var remaining = modes;
                    while (remaining != 0) : (remaining &= remaining - 1) {
                        const channel: u2 = @intCast(@ctz(remaining));
                        const range = DeltaEndpointRanges.init(
                            base[channel],
                            precision,
                            narrow + 1,
                            signed,
                            true,
                        );
                        const code = range.constrainSeed(
                            other[channel],
                            targets[1 - index][channel].value,
                            precision,
                            signed,
                        );
                        order.wider[channel] = code;
                        if (code == order.narrow[1][channel]) {
                            order.matching |= @as(ModeBits, 1) << channel;
                        }
                    }
                    if (@popCount(order.matching) > 1) self.candidates |= order.matching;
                }
            }
        }
    };
    const Entry = struct { admissible: ModeBits, path: FirstSubsetPath };

    entries: [4]Entry = undefined,
    next: usize = 0,
    count: usize = 0,
    current: ModeBits = 0,
    later: ModeBits,
    plan: Plan = .{},
    // One mode mask per seed and pair of endpoint orders. Mark a fit when it follows a path already
    // searched to convergence or to a bound valid for every marked mode.
    completed: [2][4]ModeBits = @splat(@splat(0)),
    second_seeds: [2]?Pair = @splat(null),

    fn narrowDeltaBits(precision: u5) u5 {
        return switch (precision) {
            8 => 5,
            11 => 4,
            else => unreachable,
        };
    }

    fn matchingLaterModes(self: *const SharedModeSearch, matching: ModeBits) ModeBits {
        return if (matching & self.current != 0) matching & self.later else 0;
    }

    fn completedOrders(self: *const SharedModeSearch, seed: usize) u4 {
        var orders: u4 = 0;
        inline for (0..4) |order| {
            if (self.completed[seed][order] & self.current != 0) orders |= @as(u4, 1) << order;
        }
        return orders;
    }

    fn enter(self: *SharedModeSearch, channel: u2) void {
        self.current = @as(ModeBits, 1) << channel;
        self.later &= ~self.current;
    }

    fn lookup(self: *const SharedModeSearch, pair: Pair) ?*const Entry {
        for (self.entries[0..self.count]) |*entry| {
            if (entry.admissible & self.current != 0 and std.meta.eql(
                entry.path.steps[0].endpoints,
                pair,
            )) return entry;
        }
        return null;
    }

    fn remember(self: *SharedModeSearch, path: *const FirstSubsetPath, admissible: ModeBits) void {
        if (admissible == 0) return;
        const entry = &self.entries[self.next];
        entry.admissible = admissible;
        entry.path.len = path.len;
        @memcpy(entry.path.steps[0..path.len], path.steps[0..path.len]);
        self.next = (self.next + 1) % self.entries.len;
        self.count = @min(self.count + 1, self.entries.len);
    }

    noinline fn fit(
        source: *const SourceTile,
        partition: *const PartitionSeeds,
        signed: bool,
        cache: *PartitionCache,
        best: *Bc6hFit,
        second_extents: *const SubsetExtents,
        first_mode: u4,
        members: ModeBits,
    ) void {
        var group: SharedModeSearch = .{ .later = members };
        group.plan.prepare(partition, bc6h.modes[first_mode].precision, members, signed);
        var remaining = members;
        while (remaining != 0) : (remaining &= remaining - 1) {
            const wide_channel: u2 = @intCast(@ctz(remaining));
            group.enter(wide_channel);
            const mode = first_mode + wide_channel;
            const share = group.plan.candidates & group.current != 0;
            const candidate = switch (share) {
                inline else => |reuse| fitTransformedPartition(
                    source,
                    mode,
                    partition,
                    signed,
                    .refined,
                    cache,
                    best.error_sum,
                    second_extents,
                    &group,
                    if (reuse) .shared else .prepared,
                    false,
                ),
            };
            retain(best, candidate);
            if (best.error_sum == 0) return;
        }
    }

    // If this mode widens the channel, every later mode narrows it. Otherwise only the mode that
    // widens this channel can disagree. The other modes use identical limits.
    fn differentWidths(channel: usize, wide: bool) ModeBits {
        const bit = @as(ModeBits, 1) << @as(u2, @intCast(channel));
        return if (wide) ~bit else bit;
    }

    // A refit can be shared when both modes compare the same neighboring codes. Keep only the modes
    // whose changed channel has both neighbors in its narrower modular delta interval.
    noinline fn quantizeFirst(
        targets: *const [2][3]EndpointTarget,
        mode: Mode,
        signed: bool,
        admissible: *ModeBits,
    ) [2][3]i32 {
        const precision = mode.precision;
        const widths = mode.delta_precision.?;
        const narrow_bits = narrowDeltaBits(precision);
        const half: i32 = @as(i32, 1) << (narrow_bits - 1);
        const mask: i32 = (@as(i32, 1) << precision) - 1;
        const lowest = quantization.codeRange(precision, signed)[0];
        const first = quantizeSeedColor(targets[0], precision, signed);
        var second: [3]i32 = undefined;
        for (widths, 0..) |bits, channel| {
            const base = first[channel];
            const value = targets[1][channel].value;
            const bracket = quantization.bracketCode(
                targets[1][channel].half_ceiling,
                precision,
                signed,
            );
            const range = DeltaEndpointRanges.init(base, precision, bits, signed, true);
            const code = range.nearestAtBracket(value, bracket, precision, signed);
            second[channel] = code;
            const affected = differentWidths(channel, bits != narrow_bits);
            if (admissible.* & affected == 0) continue;
            if (DeltaEndpointRanges.containsBracket(base, bracket, lowest, half, mask)) continue;

            admissible.* &= ~affected;
        }
        return .{ first, second };
    }

    // The first path supplies the base for this step. Certify both second endpoints for any later
    // mode that can follow that same first path.
    noinline fn quantizeSecond(
        targets: *const [2][3]EndpointTarget,
        base: [3]i32,
        mode: Mode,
        signed: bool,
        admissible: *ModeBits,
    ) [2][3]i32 {
        const precision = mode.precision;
        const narrow_bits = narrowDeltaBits(precision);
        const half: i32 = @as(i32, 1) << (narrow_bits - 1);
        const mask: i32 = (@as(i32, 1) << precision) - 1;
        const lowest = quantization.codeRange(precision, signed)[0];
        var pair: [2][3]i32 = undefined;
        for (mode.delta_precision.?, 0..) |bits, channel| {
            const range = DeltaEndpointRanges.init(base[channel], precision, bits, signed, true);
            const choices = [2]i32{
                quantization.bracketCode(targets[0][channel].half_ceiling, precision, signed),
                quantization.bracketCode(targets[1][channel].half_ceiling, precision, signed),
            };
            pair[0][channel] = range.nearestAtBracket(
                targets[0][channel].value,
                choices[0],
                precision,
                signed,
            );
            pair[1][channel] = range.nearestAtBracket(
                targets[1][channel].value,
                choices[1],
                precision,
                signed,
            );
            const affected = differentWidths(channel, bits != narrow_bits);
            if (admissible.* & affected == 0) continue;
            for (choices) |bracket| {
                if (DeltaEndpointRanges.containsBracket(
                    base[channel],
                    bracket,
                    lowest,
                    half,
                    mask,
                )) continue;
                admissible.* &= ~affected;
                break;
            }
        }
        return pair;
    }

    noinline fn matchingSecondSeed(
        targets: *const [2][3]EndpointTarget,
        absolute: *const [2][3]i32,
        projected: *const [2][3]i32,
        base: [3]i32,
        mode: Mode,
        signed: bool,
        later: ModeBits,
    ) ModeBits {
        const precision = mode.precision;
        const narrow = narrowDeltaBits(precision);
        const half: i32 = @as(i32, 1) << (narrow - 1);
        const grid_mask: i32 = (@as(i32, 1) << precision) - 1;
        const lowest = quantization.codeRange(precision, signed)[0];
        var matching = later;
        for (mode.delta_precision.?, 0..) |bits, channel| {
            const affected = differentWidths(channel, bits != narrow);
            if (matching & affected == 0) continue;
            const a = absolute[0][channel];
            const b = absolute[1][channel];
            const low_a = (a - base[channel] + half) & grid_mask;
            const low_b = (b - base[channel] + half) & grid_mask;
            // Near the signed saturation tie, constrainSeed may pick the lower duplicate code.
            const near_tie = signed and @min(a, b) <= lowest + 1;
            if (!near_tie and low_a < 2 * half and low_b < 2 * half) continue;
            const other = DeltaEndpointRanges.init(
                base[channel],
                precision,
                if (bits == narrow) narrow + 1 else narrow,
                signed,
                true,
            );
            if (other.constrainSeed(
                a,
                targets[0][channel].value,
                precision,
                signed,
            ) == projected[0][channel] and other.constrainSeed(
                b,
                targets[1][channel].value,
                precision,
                signed,
            ) == projected[1][channel]) continue;
            matching &= ~affected;
            if (matching == 0) return 0;
        }
        return matching;
    }
};

// The first subset determines the shared base endpoint. None of its quantization, selectors or
// refits depends on the second subset, so both orientations of the second subset use this path.
const FirstSubsetPath = struct {
    const Pair = [2][3]i32;

    const Step = struct {
        endpoints: Pair,
        score: PaletteScore,
        // Lowest total error bound from this step through the end of the path.
        remaining_error_bound: f64,
    };

    // First-palette paths can meet after refitting. For this mode and subset, the same visible
    // selectors lead to the same next pair. Reuse its score when that pair has already been tried.
    const RefitHistory = struct {
        const Entry = struct { previous: *const Step, next: *const Step };
        entries: [32]Entry = undefined,
        present: u32 = 0,

        inline fn key(score: PaletteScore, visible: u128) u128 {
            return @as(u128, @bitCast(score.indices)) & visible;
        }

        inline fn remember(
            self: *RefitHistory,
            previous: *const Step,
            next: *const Step,
            visible: u128,
        ) void {
            const slot = cacheSlot(key(previous.score, visible));
            self.entries[slot] = .{ .previous = previous, .next = next };
            self.present |= @as(u32, 1) << slot;
        }

        inline fn findNext(
            self: *const RefitHistory,
            score: PaletteScore,
            visible: u128,
        ) ?*const Step {
            const selectors = key(score, visible);
            const slot = cacheSlot(selectors);
            if (self.present & (@as(u32, 1) << slot) == 0) return null;
            const entry = &self.entries[slot];
            return if (key(entry.previous.score, visible) == selectors) entry.next else null;
        }
    };

    const Search = struct {
        source: *const SourceTile,
        subset: *const PartitionSeeds.Subset,
        cache: *PartitionCache,
        mode: Mode,
        signed: bool,
        updates: usize,
        second_extents: *const SubsetExtents,
        second_error_floor: f64,
        history: ?*RefitHistory,

        // Each orientation advances to its own convergence or refit limit.
        noinline fn build(
            self: *const Search,
            comptime count: usize,
            paths: *[count]FirstSubsetPath,
            initial: [count]Pair,
            initial_scores: [count]?PaletteScore,
            limit: f64,
            comptime use_constant_subset: bool,
            admissible: [count]SharedModeSearch.ModeBits,
            comptime track_shared: bool,
        ) if (track_shared) [count]SharedModeSearch.ModeBits else void {
            comptime std.debug.assert(count == 1 or count == 2);
            const fixed = use_constant_subset and @popCount(self.subset.logical) <= 1;
            const visible = self.cache.subsets[0].selector_mask;
            // A complete path is reusable if every refit retained the receiving mode.
            var reusable = admissible;
            var pairs = initial;
            var known_scores = initial_scores;
            var previous: [count]IndexVector = undefined;
            var active: u2 = if (count == 2) 3 else 1;
            for (0..self.updates + 1) |index| {
                var scores: [count]PaletteScore = undefined;
                inline for (0..count) |lane| {
                    const bit = @as(u2, 1) << lane;
                    if (active & bit != 0) {
                        const known = known_scores[lane];
                        const pair = pairs[lane];
                        const score = if (fixed) matchConstantSubset(
                            self.source,
                            pair[0],
                            self.mode.precision,
                            self.subset.logical,
                            self.signed,
                        ) else known orelse self.cache.palettes.scoreSubset(
                            self.source,
                            pair,
                            self.mode.precision,
                            self.subset,
                            0,
                            self.signed,
                        );
                        paths[lane].steps[index] = .{
                            .endpoints = pair,
                            .score = score,
                            .remaining_error_bound = self.stepBound(
                                pair[0],
                                score.error_sum,
                                limit,
                            ),
                        };
                        if (index != 0) {
                            if (self.history) |history| history.remember(
                                &paths[lane].steps[index - 1],
                                &paths[lane].steps[index],
                                visible,
                            );
                        }
                        paths[lane].len = index + 1;
                        const same_selectors = index != 0 and (@as(
                            u128,
                            @bitCast(score.indices ^ previous[lane]),
                        ) & visible) == 0;
                        if (fixed or same_selectors) active &= ~bit;
                        previous[lane] = score.indices;
                        scores[lane] = score;
                    }
                }
                if (active == 0 or index == self.updates) break;
                inline for (0..count) |lane| {
                    const bit = @as(u2, 1) << lane;
                    if (active & bit != 0) {
                        const next = if (self.history) |history| history.findNext(
                            scores[lane],
                            visible,
                        ) else null;
                        known_scores[lane] = null;
                        if (next) |step| {
                            if (std.meta.eql(pairs[lane], step.endpoints)) {
                                active &= ~bit;
                            } else {
                                pairs[lane] = step.endpoints;
                                known_scores[lane] = step.score;
                            }
                        } else if (!self.advance(
                            &pairs[lane],
                            scores[lane],
                            if (track_shared) &reusable[lane] else null,
                        )) {
                            active &= ~bit;
                        }
                    }
                }
                if (active == 0) break;
            }

            for (paths) |*path|
                path.boundSuffix();
            if (track_shared) return reusable;
        }

        noinline fn restore(
            self: *const Search,
            path: *FirstSubsetPath,
            reference: *const FirstSubsetPath,
            limit: f64,
        ) void {
            // The second-palette bounds depend on the receiving mode and its incumbent.
            path.len = reference.len;
            for (reference.steps[0..reference.len], path.steps[0..reference.len]) |*step, *dest| {
                dest.* = .{
                    .endpoints = step.endpoints,
                    .score = step.score,
                    .remaining_error_bound = self.stepBound(
                        step.endpoints[0],
                        step.score.error_sum,
                        limit,
                    ),
                };
            }
            path.boundSuffix();
        }

        inline fn stepBound(self: *const Search, base: [3]i32, error_sum: f64, limit: f64) f64 {
            const minimum = error_sum + self.second_error_floor;
            // Both bounds constrain the same second-palette error.
            return if (minimum >= limit) minimum else error_sum + @max(
                self.second_error_floor,
                self.second_extents.errorLowerBound(base, self.mode, self.signed),
            );
        }

        fn advance(
            self: *const Search,
            pair: *Pair,
            score: PaletteScore,
            admissible: ?*SharedModeSearch.ModeBits,
        ) bool {
            const targets = self.cache.refit(self.source, score.indices, 0, self.signed);
            const check_reuse = admissible != null and admissible.?.* != 0;
            const next = if (check_reuse) SharedModeSearch.quantizeFirst(
                targets,
                self.mode,
                self.signed,
                admissible.?,
            ) else quantizeFirstPair(targets, self.mode, self.signed, true);
            if (std.meta.eql(next, pair.*)) return false;
            pair.* = next;
            return true;
        }
    };

    steps: [max_refits + 1]Step,
    len: usize,

    fn boundSuffix(self: *FirstSubsetPath) void {
        var bound = std.math.inf(f64);
        var index = self.len;
        while (index > 0) {
            index -= 1;
            bound = @min(bound, self.steps[index].remaining_error_bound);
            self.steps[index].remaining_error_bound = bound;
        }
    }

    // Both terms apply to every mode that follows this first path.
    fn excludesRemaining(
        self: *const FirstSubsetPath,
        index: usize,
        second: f64,
        cutoff: f64,
    ) bool {
        for (self.steps[@min(index, self.len - 1)..self.len]) |*step| {
            if (step.score.error_sum + second < cutoff) return false;
        }
        return true;
    }

    fn stepAt(self: *const FirstSubsetPath, index: usize) *const Step {
        // A converged first subset keeps the same endpoints while the second subset continues.
        return &self.steps[@min(index, self.len - 1)];
    }
};

fn fitPartition(
    source: *const SourceTile,
    mode_index: u4,
    partition: *const PartitionSeeds,
    signed: bool,
    effort: bc.Effort,
    cache: *PartitionCache,
    limit: f64,
    second_extents: *const SubsetExtents,
) Bc6hFit {
    const clipped = source.valid != 0xffff;
    const first_constant = clipped and @popCount(partition.subsets[0].logical) <= 1;
    const second_constant = clipped and @popCount(partition.subsets[1].logical) <= 1;
    if (first_constant and second_constant) {
        return fitConstantSplit(source, mode_index, partition, signed);
    }
    if (mode_index == AbsoluteSplit.mode_index) {
        return AbsoluteSplit.fit(source, partition, signed, refitLimit(effort), cache, limit);
    }
    // Specialize the candidate loop so dense subsets can score and refit directly.
    return switch (first_constant or second_constant) {
        inline else => |use_constant_subsets| fitTransformedPartition(
            source,
            mode_index,
            partition,
            signed,
            effort,
            cache,
            limit,
            second_extents,
            null,
            .independent,
            use_constant_subsets,
        ),
    };
}

// A singleton or empty subset keeps the same target under every refit.
noinline fn fitConstantSplit(
    source: *const SourceTile,
    mode_index: u4,
    partition: *const PartitionSeeds,
    signed: bool,
) Bc6hFit {
    const mode = bc6h.modes[mode_index];
    const first, const second = partition.subsets;
    const base = quantizeSeedColor(first.bounds[0], mode.precision, signed);
    const second_color = quantizeSecondPair(&second.bounds, base, mode, signed, true)[0];
    const first_score = matchConstantSubset(source, base, mode.precision, first.logical, signed);
    const second_score = matchConstantSubset(
        source,
        second_color,
        mode.precision,
        second.logical,
        signed,
    );
    return .{
        .mode_index = mode_index,
        .partition = partition.pattern,
        .endpoints = .{ base, base, second_color, second_color },
        .indices = @splat(0),
        .error_sum = first_score.error_sum + second_score.error_sum,
    };
}

// The absolute split mode stores both pairs directly. Each subset can visit its refit sequence
// independently, then contribute its best palette to the block.
const AbsoluteSplit = struct {
    const mode_index: u4 = 9;
    const precision = bc6h.modes[mode_index].precision;
    const Pair = [2][3]i32;
    const Fit = struct { endpoints: Pair, score: PaletteScore };

    noinline fn fit(
        source: *const SourceTile,
        seeds: *const PartitionSeeds,
        signed: bool,
        updates: usize,
        cache: *PartitionCache,
        limit: f64,
    ) Bc6hFit {
        var result: Bc6hFit = .{
            .mode_index = mode_index,
            .partition = seeds.pattern,
            .endpoints = @splat(@splat(0)),
            .indices = @splat(0),
        };
        const seed_count: usize = if (seeds.distinct_principal) 2 else 1;
        const first = fitPalette(source, &seeds.subsets[0], signed, seed_count, updates, cache, 0);
        if (first.score.error_sum + seeds.second_subset_error_floor >= limit) return result;
        const second = fitPalette(source, &seeds.subsets[1], signed, seed_count, updates, cache, 1);
        result.error_sum = first.score.error_sum + second.score.error_sum;
        result.endpoints = first.endpoints ++ second.endpoints;
        result.indices = @select(
            u8,
            texelLanes(seeds.subsets[0].members),
            first.score.indices,
            second.score.indices,
        );
        return result;
    }

    fn fitPalette(
        source: *const SourceTile,
        subset: *const PartitionSeeds.Subset,
        signed: bool,
        seed_count: usize,
        updates: usize,
        cache: *PartitionCache,
        side: u1,
    ) Fit {
        if (@popCount(subset.logical) <= 1) {
            const endpoint = quantizeSeedColor(subset.bounds[0], precision, signed);
            return .{
                .endpoints = @splat(endpoint),
                .score = matchConstantSubset(source, endpoint, precision, subset.logical, signed),
            };
        }

        var best: Fit = .{
            .endpoints = @splat(@splat(0)),
            .score = .{ .indices = @splat(0), .error_sum = std.math.inf(f64) },
        };
        const Continuation = struct { selectors: u128, remaining_updates: usize };
        var seen: [32]Continuation = undefined;
        var known: u32 = 0;
        const visible = cache.subsets[side].selector_mask;
        var visited: [4]Pair = undefined;
        var visited_count: usize = 0;
        const seeds = [_][2][3]EndpointTarget{ subset.bounds, subset.principal };
        for (seeds[0..seed_count]) |seed| {
            const forward = quantizeSeed(seed, precision, signed);
            const reverse = Pair{ forward[1], forward[0] };
            var initial_scores: ?[2]PaletteScore = null;
            // The two endpoint orders give the same palette with opposite anchor restrictions.
            orientations: for ([_]Pair{ forward, reverse }, 0..) |endpoints, order| {
                for (visited[0..visited_count]) |earlier| {
                    if (std.meta.eql(earlier, endpoints)) continue :orientations;
                }
                visited[visited_count] = endpoints;
                visited_count += 1;
                if (initial_scores == null) {
                    initial_scores = matchPaletteOrders(
                        3,
                        true,
                        source,
                        &forward,
                        precision,
                        subset.logical,
                        subset.without_anchor,
                        signed,
                    );
                }
                var candidate: Fit = .{ .endpoints = endpoints, .score = initial_scores.?[order] };
                // The other subset may improve while this palette worsens. Visit the full
                // continuation so its later candidates remain available to the independent fit.
                for (0..updates + 1) |step| {
                    if (candidate.score.error_sum < best.score.error_sum) {
                        best = candidate;
                        if (best.score.error_sum == 0) return best;
                    }
                    if (step == updates) break;
                    const remaining = updates - step;
                    const key = @as(u128, @bitCast(candidate.score.indices)) & visible;
                    const slot = cacheSlot(key);
                    const bit = @as(u32, 1) << slot;
                    const entry = &seen[slot];
                    // Equal visible selectors determine the same subsequent endpoint targets.
                    if (known & bit != 0 and entry.selectors == key and entry.remaining_updates >=
                        remaining) break;
                    entry.* = .{ .selectors = key, .remaining_updates = remaining };
                    known |= bit;

                    const targets = cache.refit(source, candidate.score.indices, side, signed);
                    const codes = quantizeSeed(targets.*, precision, signed);
                    if (std.meta.eql(codes, candidate.endpoints)) break;
                    const next = cache.palettes.scoreSubset(
                        source,
                        codes,
                        precision,
                        subset,
                        side,
                        signed,
                    );
                    const selectors_changed = @as(
                        u128,
                        @bitCast(next.indices ^ candidate.score.indices),
                    ) & visible != 0;
                    candidate = .{ .endpoints = codes, .score = next };
                    if (!selectors_changed) {
                        if (candidate.score.error_sum < best.score.error_sum) best = candidate;
                        break;
                    }
                }
            }
        }
        return best;
    }
};

noinline fn fitTransformedPartition(
    source: *const SourceTile,
    mode_index: u4,
    partition: *const PartitionSeeds,
    signed: bool,
    effort: bc.Effort,
    cache: *PartitionCache,
    limit: f64,
    second_extents: *const SubsetExtents,
    group: ?*SharedModeSearch,
    comptime preparation: SharedModeSearch.Preparation,
    comptime use_constant_subsets: bool,
) Bc6hFit {
    var best: Bc6hFit = .{
        .mode_index = mode_index,
        .partition = partition.pattern,
        .endpoints = @splat(@splat(0)),
        .indices = @splat(0),
    };
    const track_shared = preparation == .shared;
    const wide_channel: u2 = if (preparation == .independent) 0 else @intCast(
        @ctz(group.?.current),
    );
    const mode = bc6h.modes[mode_index];
    const precision = mode.precision;
    const updates = refitLimit(effort);
    const first = &partition.subsets[0];
    const second = &partition.subsets[1];
    const first_members = texelLanes(first.members);
    // Both endpoints have the same target. A first-subset refit can change their legal range.
    const fixed_second = use_constant_subsets and @popCount(second.logical) <= 1;
    var starting_endpoints: [8][4][3]i32 = undefined;
    var first_paths: [4]FirstSubsetPath = undefined;
    var matching_paths: [4]SharedModeSearch.ModeBits = @splat(0);
    var first_history: FirstSubsetPath.RefitHistory = .{};
    const first_search: FirstSubsetPath.Search = .{
        .source = source,
        .subset = first,
        .cache = cache,
        .mode = mode,
        .signed = signed,
        .updates = updates,
        .second_extents = second_extents,
        .second_error_floor = partition.second_subset_error_floor,
        .history = if (!track_shared and !use_constant_subsets and source.valid == 0xffff)
            &first_history
        else
            null,
    };
    var path_count: usize = 0;
    var starts: usize = 0;
    const SecondSubsetStart = struct {
        endpoints: [2][3]i32,
        matching: ?SharedModeSearch.ModeBits = null,
        scores: ?[2]PaletteScore = null,
    };
    const seed_count: usize = if (partition.distinct_principal) 2 else 1;
    for (0..seed_count) |seed| {
        const completed: u4 = if (track_shared) group.?.completedOrders(seed) else 0;
        if (completed == 0xf) continue;
        const first_seed = if (seed == 0) first.bounds else first.principal;
        const second_seed = if (seed == 0) second.bounds else second.principal;

        const planned = if (preparation == .independent) undefined else &group.?.plan.seeds[seed];
        const first_starts = if (preparation == .independent) splitSeedOrders(
            first_seed,
            quantizeSeed(first_seed, precision, signed),
            mode,
            signed,
        ) else [2]FirstSubsetPath.Pair{
            planned[0].endpoints(wide_channel),
            planned[1].endpoints(wide_channel),
        };
        const later: [2]SharedModeSearch.ModeBits = if (track_shared) .{
            group.?.matchingLaterModes(planned[0].matching),
            group.?.matchingLaterModes(planned[1].matching),
        } else @splat(0);

        const forward = first_starts[0];
        const reverse = [2][3]i32{ forward[1], forward[0] };
        // A transformed first pair can change when an endpoint becomes the base. Share the score
        // only when the two quantized pairs contain the same colors in reverse order.
        const can_mirror = std.meta.eql(
            first_starts[1],
            reverse,
        ) and !std.meta.eql(forward, reverse);
        // The second subset's starting palette depends on the first order only through its base.
        const distinct_second_bases = !std.meta.eql(first_starts[0][0], first_starts[1][0]);
        // Both orders use the same samples. Prepare their distinct paths together up front.
        var path_for_order: [2]usize = @splat(std.math.maxInt(usize));
        const earlier_count = path_count;
        for (first_starts, &path_for_order, 0..) |start, *index, order| {
            const paired = @as(u4, 0b0101) << @as(u1, @intCast(order));
            // This first palette is only needed if either orientation of the second can win.
            if (completed & paired == paired) continue;
            index.* = found: {
                for (first_paths[0..path_count], 0..) |*earlier, slot| {
                    if (std.meta.eql(earlier.steps[0].endpoints, start)) break :found slot;
                }
                first_paths[path_count].steps[0].endpoints = start;
                path_count += 1;
                break :found path_count - 1;
            };
        }
        const first_limit = @min(limit, best.error_sum);
        var restored: u2 = 0;
        if (track_shared) {
            for (earlier_count..path_count) |path_index| {
                const bit = @as(u2, 1) << @as(u1, @intCast(path_index - earlier_count));
                const path = &first_paths[path_index];
                if (group.?.lookup(path.steps[0].endpoints)) |previous| {
                    first_search.restore(path, &previous.path, first_limit);
                    matching_paths[path_index] = previous.admissible & group.?.later;
                    restored |= bit;
                }
            }
        }
        const first_scores = if (path_count - earlier_count > @popCount(
            restored,
        ) and can_mirror) matchPaletteOrders(
            3,
            true,
            source,
            &first_starts[0],
            precision,
            first.logical,
            first.without_anchor,
            signed,
        ) else null;
        // A stronger incumbent during the second search can still use these bounds.
        if (path_count - earlier_count == 2 and restored == 0 and !use_constant_subsets) {
            const scores: [2]?PaletteScore = if (first_scores) |pair| .{
                pair[0],
                pair[1],
            } else .{ null, null };
            const certified = first_search.build(
                2,
                first_paths[earlier_count..][0..2],
                first_starts,
                scores,
                first_limit,
                false,
                later,
                track_shared,
            );
            if (track_shared) {
                for (certified, earlier_count..) |modes, path_index| {
                    matching_paths[path_index] = modes;
                    group.?.remember(&first_paths[path_index], modes);
                }
            }
        } else {
            for (earlier_count..path_count) |path_index| {
                if (restored & (@as(
                    u2,
                    1,
                ) << @as(u1, @intCast(path_index - earlier_count))) != 0) continue;
                const first_order = @intFromBool(path_index != path_for_order[0]);
                const certified = first_search.build(
                    1,
                    first_paths[path_index..][0..1],
                    .{first_starts[first_order]},
                    .{if (first_scores) |scores| scores[first_order] else null},
                    first_limit,
                    use_constant_subsets,
                    .{later[first_order]},
                    track_shared,
                );
                if (track_shared) {
                    matching_paths[path_index] = certified[0];
                    group.?.remember(&first_paths[path_index], certified[0]);
                }
            }
        }
        var second_starts: [2]?SecondSubsetStart = @splat(null);
        // Each first-subset base projects the same unrestricted second seed.
        var second_absolute: ?[2][3]i32 = null;
        // Reversing a constant second palette repeats the fit. Keep the original order of distinct
        // starts so equal-error candidates retain the first wire.
        const order_count: usize = if (fixed_second) 2 else 4;
        orders: for (0..order_count) |order| {
            if (completed & (@as(u4, 1) << @as(u2, @intCast(order))) != 0) continue;
            const first_order = order & 1;
            const second_order = order >> 1;
            const path_index = path_for_order[first_order];
            const first_path = &first_paths[path_index];
            var reuse: SharedModeSearch.ModeBits = if (track_shared) matching_paths[path_index] &
                later[first_order] else 0;
            // The first path already stores its state. Carry the previous second pair for the
            // convergence check and assemble the endpoints only when a block improves.
            var previous_second_pair: FirstSubsetPath.Pair = undefined;
            var previous_error_sum: f64 = undefined;
            var previous_selectors: IndexVector = undefined;

            for (0..updates + 1) |index| {
                const step = first_path.stepAt(index);
                // The remaining steps cannot replace the incumbent, which wins ties.
                const cutoff = @min(limit, best.error_sum);
                if (step.remaining_error_bound >= cutoff) {
                    if (track_shared and reuse != 0 and !first_path.excludesRemaining(
                        index,
                        partition.second_subset_error_floor,
                        cutoff,
                    )) reuse = 0;
                    break;
                }
                var second_pair: FirstSubsetPath.Pair = undefined;
                const second_score = if (index == 0) starting: {
                    const slot = if (distinct_second_bases) first_order else 0;
                    if (second_starts[slot] == null) {
                        if (second_absolute == null) {
                            if (preparation == .independent) {
                                second_absolute = quantizeSeed(second_seed, precision, signed);
                            } else {
                                const entry = &group.?.second_seeds[seed];
                                if (entry.* == null) entry.* = quantizeSeed(
                                    second_seed,
                                    precision,
                                    signed,
                                );
                                second_absolute = entry.*;
                            }
                        }
                        const projected = projectSecondSeed(
                            second_seed,
                            second_absolute.?,
                            step.endpoints[0],
                            mode,
                            signed,
                            fixed_second,
                        );
                        second_starts[slot] = .{ .endpoints = projected };
                    }
                    const start = &second_starts[slot].?;
                    const pair = start.endpoints;
                    second_pair = .{ pair[second_order], pair[1 - second_order] };
                    for (starting_endpoints[0..starts]) |*earlier| {
                        if (std.meta.eql(
                            earlier.*,
                            step.endpoints ++ second_pair,
                        )) continue :orders;
                    }
                    starting_endpoints[starts] = step.endpoints ++ second_pair;
                    starts += 1;
                    if (track_shared and reuse != 0) {
                        if (start.matching == null) {
                            start.matching = SharedModeSearch.matchingSecondSeed(
                                &second_seed,
                                &second_absolute.?,
                                &start.endpoints,
                                step.endpoints[0],
                                mode,
                                signed,
                                group.?.later,
                            );
                        }
                        reuse &= start.matching.?;
                    }
                    if (start.scores == null) {
                        start.scores = if (fixed_second) @splat(matchConstantSubset(
                            source,
                            pair[0],
                            precision,
                            second.logical,
                            signed,
                        )) else matchPaletteOrders(
                            3,
                            true,
                            source,
                            &start.endpoints,
                            precision,
                            second.logical,
                            second.without_anchor,
                            signed,
                        );
                    }
                    break :starting start.scores.?[second_order];
                } else refit: {
                    const second_targets = if (fixed_second) &second_seed else cache.refit(
                        source,
                        previous_selectors,
                        1,
                        signed,
                    );
                    second_pair = if (track_shared and reuse != 0) SharedModeSearch.quantizeSecond(
                        second_targets,
                        step.endpoints[0],
                        mode,
                        signed,
                        &reuse,
                    ) else quantizeSecondPair(
                        second_targets,
                        step.endpoints[0],
                        mode,
                        signed,
                        fixed_second,
                    );
                    // Each stored first step changes its pair. Once that path ends, only the second
                    // pair can move.
                    if (index >= first_path.len and std.meta.eql(
                        second_pair,
                        previous_second_pair,
                    )) break;
                    break :refit if (fixed_second) matchConstantSubset(
                        source,
                        second_pair[0],
                        precision,
                        second.logical,
                        signed,
                    ) else cache.palettes.scoreSubset(
                        source,
                        second_pair,
                        precision,
                        second,
                        1,
                        signed,
                    );
                };
                const error_sum = step.score.error_sum + second_score.error_sum;
                if (index != 0 and error_sum >= previous_error_sum) break;
                const selectors = @select(
                    u8,
                    first_members,
                    step.score.indices,
                    second_score.indices,
                );
                if (error_sum < best.error_sum) {
                    best.endpoints = step.endpoints ++ second_pair;
                    best.indices = selectors;
                    best.error_sum = error_sum;
                    if (error_sum == 0) return best;
                }
                const same_selectors = index != 0 and @as(
                    u128,
                    @bitCast(selectors),
                ) == @as(u128, @bitCast(previous_selectors));
                if (same_selectors or index == updates) break;
                previous_error_sum = error_sum;
                previous_second_pair = second_pair;
                previous_selectors = selectors;
            }
            // Earlier modes already submitted every fit that could beat this cutoff.
            if (track_shared and reuse != 0) group.?.completed[seed][order] |= reuse;
        }
    }
    return best;
}

const RowColorSums = struct {
    const Rgb = @Vector(4, f64);
    rows: [4][16]Rgb,
    largest: f64,

    fn init(source: *const SourceTile) RowColorSums {
        var result: RowColorSums = .{ .rows = undefined, .largest = 0 };
        const components: *const [3][16]f64 = @ptrCast(&source.components);
        for (&result.rows, 0..) |*row, index| {
            const offset = 4 * index;
            var texels: [4]Rgb = undefined;
            inline for (0..4) |col| {
                const pixel = offset + col;
                texels[col] = .{
                    components[0][pixel],
                    components[1][pixel],
                    components[2][pixel],
                    0,
                };
                result.largest = @max(result.largest, @reduce(.Max, @abs(texels[col])));
            }
            row[0] = @splat(0);
            // Each four-bit column mask adds one texel to a previously computed row sum.
            for (1..16) |mask| row[mask] = texels[@ctz(mask)] + row[mask & (mask - 1)];
        }
        return result;
    }

    fn sum(self: *const RowColorSums, members: u16) Rgb {
        var result: Rgb = @splat(0);
        inline for (0..4) |row| {
            const columns: u4 = @truncate(members >> (4 * row));
            result += self.rows[row][columns];
        }
        return result;
    }
};

const PartitionRanking = struct {
    const Cutoff = struct { score: f64, margin: f64, estimates: *const [32]f64 };

    const capacity = 16;
    // The extra shape lets the ranker also check ties at the cutoff.
    shapes: [capacity + 1]u5 = @splat(0),
    scores: [capacity + 1]f64 = @splat(-std.math.inf(f64)),

    fn insert(self: *PartitionRanking, length: usize, shape: u5, score: f64) void {
        var index = length - 1;
        if (score <= self.scores[index]) return;
        while (index > 0 and score > self.scores[index - 1]) : (index -= 1) {
            self.shapes[index] = self.shapes[index - 1];
            self.scores[index] = self.scores[index - 1];
        }
        self.shapes[index] = shape;
        self.scores[index] = score;
    }
};

fn rankPartitions(source: *const SourceTile, count: usize) [PartitionRanking.capacity]u5 {
    const sample_count: u32 = @popCount(source.valid);
    // Small clipped tiles have few distinct visible assignments, so their exact scores are cheap.
    if (sample_count <= 4) return rankPartitionsByError(source, count, null);
    const sample_count_f: f64 = @floatFromInt(sample_count);
    const row_sums = RowColorSums.init(source);
    const mean = row_sums.sum(source.valid) / @as(RowColorSums.Rgb, @splat(sample_count_f));
    // Adding the between-subset variance to the within-subset error recovers the same total
    // variance for every partition. Rank the larger between-subset terms first.
    var estimates: [32]f64 = undefined;
    var ranking: PartitionRanking = .{};
    for (PartitionMasks.splits, 0..) |partition, shape| {
        const first = partition.first_subset & source.valid;
        const samples: u32 = @popCount(first);
        const count_f: f64 = @floatFromInt(samples);
        const difference = row_sums.sum(first) - mean * @as(RowColorSums.Rgb, @splat(count_f));
        const moment = @reduce(.Add, difference * difference);
        const other_samples = sample_count - samples;
        const denominator: f64 = @floatFromInt(samples * other_samples);
        const score = if (denominator == 0) 0 else moment * sample_count_f / denominator;
        estimates[shape] = score;
        ranking.insert(count + 1, @intCast(shape), score);
    }

    // Allow for rounding while summing up to sixteen samples per channel and 48 square terms. The
    // linear term also covers binary32 subnormal conversion in the direct calculation. An ambiguous
    // gap at the cutoff can change the shortlist as readily as an internal tie.
    const magnitude = row_sums.largest;
    const margin = magnitude * (magnitude * 0x1p-35 + 0x1p-115);
    const cutoff: PartitionRanking.Cutoff = .{
        .score = ranking.scores[count - 1],
        .margin = margin,
        .estimates = &estimates,
    };
    for (0..count) |index| {
        if (ranking.scores[index] - ranking.scores[index + 1] > margin) continue;
        // The first omitted shape might duplicate the cutoff shape. A later shape can still tie.
        if (index + 1 == count) return rankPartitionsByError(source, count, &cutoff);
        const earlier = PartitionMasks.splits[ranking.shapes[index]].first_subset & source.valid;
        const later = PartitionMasks.splits[ranking.shapes[index + 1]].first_subset & source.valid;
        // Equal visible assignments have the same means and the same direct squared error.
        if (earlier != later) return rankPartitionsByError(source, count, &cutoff);
    }
    return ranking.shapes[0..PartitionRanking.capacity].*;
}

noinline fn rankPartitionsByError(
    source: *const SourceTile,
    count: usize,
    cutoff: ?*const PartitionRanking.Cutoff,
) [PartitionRanking.capacity]u5 {
    const Assignment = struct { first: u16, error_sum: f64 };
    var seen: [16]Assignment = undefined;
    var seen_count: usize = 0;
    const share_assignments = @popCount(source.valid) <= 4;
    var ranking: PartitionRanking = .{};
    for (PartitionMasks.splits, 0..) |partition, shape| {
        if (cutoff) |limit| {
            // Every shortlisted shape outscores a shape beyond the rounding margin, even when
            // recomputed. Shapes that can still reach the cutoff get their exact error.
            if (limit.score - limit.estimates[shape] > limit.margin) continue;
        }
        const first = partition.first_subset & source.valid;
        const distance = if (share_assignments) cached: {
            for (seen[0..seen_count]) |prior| {
                if (prior.first == first) break :cached prior.error_sum;
            }
            const error_sum = partitionError(source, first);
            seen[seen_count] = .{ .first = first, .error_sum = error_sum };
            seen_count += 1;
            break :cached error_sum;
        } else partitionError(source, first);
        ranking.insert(count, @intCast(shape), -distance);
    }
    return ranking.shapes[0..PartitionRanking.capacity].*;
}

fn partitionError(source: *const SourceTile, first: u16) f64 {
    var distance: f64 = 0;
    for ([_]u16{ first, source.valid ^ first }) |mask| {
        if (mask == 0) continue;
        var mean: [3]f64 = @splat(0);
        const count: f64 = @floatFromInt(@popCount(mask));
        var remaining = mask;
        while (remaining != 0) : (remaining &= remaining - 1) {
            const texel = source.texels[@ctz(remaining)];
            for (0..3) |channel| mean[channel] += @as(f64, texel[channel]) / count;
        }
        remaining = mask;
        while (remaining != 0) : (remaining &= remaining - 1) {
            const texel = source.texels[@ctz(remaining)];
            for (0..3) |channel| {
                const difference = texel[channel] - mean[channel];
                distance += difference * difference;
            }
        }
    }
    return distance;
}

// Two partitions produce the same fit when they assign the same visible texels to each subset and
// constrain the same visible anchors. The first anchor is always texel zero. Keep the earliest
// ranked partition for each assignment so tied fits keep their original wire.
fn distinctVisiblePartitions(ranked: []u5, valid: u16) []const u5 {
    const Assignment = struct { first_subset: u16, second_anchor: u16 };
    var seen: [16]Assignment = undefined;
    var count: usize = 0;
    shapes: for (ranked) |shape| {
        const partition = PartitionMasks.splits[shape];
        const assignment: Assignment = .{
            .first_subset = partition.first_subset & valid,
            .second_anchor = partition.second_anchor_mask & valid,
        };
        for (seen[0..count]) |earlier| {
            if (std.meta.eql(earlier, assignment)) continue :shapes;
        }
        seen[count] = assignment;
        ranked[count] = shape;
        count += 1;
    }
    return ranked[0..count];
}

fn write(self: *const Bc6hFit, output: *[16]u8) void {
    switch (self.mode_index) {
        inline 0...bc6h.modes.len - 1 => |number| {
            const mode = bc6h.modes[number];
            mode.writeBlock(&self.endpoints, self.partition, &self.indices, output);
        },
        else => unreachable,
    }
}

test "BC6H palette lanes match scalar reconstruction at binary16 boundaries" {
    const cases = [_]struct {
        first: i32,
        second: i32,
        signed: bool,
    }{
        .{ .first = 0, .second = 2120, .signed = false },
        .{ .first = 65535, .second = 0, .signed = false },
        .{ .first = -1060, .second = 1060, .signed = true },
        .{ .first = -32767, .second = 32767, .signed = true },
        .{ .first = -1, .second = 1, .signed = true },
    };
    for (cases) |endpoints| {
        // Keep the inputs at runtime to exercise the selected half-widening instructions.
        var first = endpoints.first;
        var second = endpoints.second;
        std.mem.doNotOptimizeAway(&first);
        std.mem.doNotOptimizeAway(&second);
        inline for ([_]u3{ 3, 4 }) |width| {
            const colors = paletteValues(width, first, second, endpoints.signed);
            for (colors, bptc.interpolationWeights(width)) |color, weight| {
                const w: i32 = weight;
                const coordinate = (first * (64 - w) + second * w + 32) >> 6;
                const code = bc6h.halfCode(coordinate, endpoints.signed);
                const expected: f64 = float.widen16(@bitCast(code));
                try std.testing.expectEqual(
                    @as(u64, @bitCast(expected)),
                    @as(u64, @bitCast(color)),
                );
                try std.testing.expectEqual(expected, bc6h.halfValue(code));
            }
        }
    }
}

test "BC6H grid scoring preserves numeric error and anchored selector ties" {
    var texels: [16][3]f32 = @splat(.{ 8192, 1024, 0 });
    texels[0] = .{ 0, 0, 0 };
    const source = SourceTile.init(&texels, 0xffff, false);
    const grid = source.grid orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(1, grid.squared_unit);

    // Pick 16-bit endpoint codes for the half values 1024, 32752 and 32768. All decoded colors
    // above 1024 are integral. The last palette exceeds the grid.
    const low = (0x6400 * 64 + 30) / 31;
    const high = (0x77ff * 64 + 30) / 31;
    const overflow = (0x7800 * 64 + 30) / 31;
    const expected: [2][3]i32 = .{ @splat(low), @splat(high) };
    const constant: [2][3]i32 = .{ @splat(low), @splat(low) };
    const too_large: [2][3]i32 = .{ @splat(low), @splat(overflow) };
    const fractional: [2][3]i32 = .{ @splat(3), @splat(low) };

    inline for (.{ 3, 4 }) |width| {
        for ([_][2][3]i32{ expected, constant }) |endpoints| {
            const colors = reconstructPalette(width, &endpoints, 16, false);
            const exact = grid.quantizePalette(
                width,
                &colors,
            ) orelse return error.TestUnexpectedResult;
            const rgb = widenPalette(width, &source.components, &colors);
            try std.testing.expectEqual(rgb.match(0xa5ff, 0xa5fb), exact.match(0xa5ff, 0xa5fb));
            try std.testing.expectEqual(
                rgb.matchOrders(0xa5ff, 0xa5fb),
                exact.matchOrders(0xa5ff, 0xa5fb),
            );
        }
        try std.testing.expect(
            grid.quantizePalette(width, &reconstructPalette(width, &too_large, 16, false)) == null,
        );
        try std.testing.expect(
            grid.quantizePalette(width, &reconstructPalette(width, &fractional, 16, false)) == null,
        );
    }

    texels[0][0] = 0.5;
    try std.testing.expect(SourceTile.init(&texels, 0xffff, false).grid == null);

    const tiny: [16][3]f32 = @splat(.{ 0x1p-114, 0, 0 });
    const tiny_source = SourceTile.init(&tiny, 0xffff, false);
    const tiny_grid = tiny_source.grid orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(0x1p-254, tiny_grid.squared_unit);
    try std.testing.expect(
        tiny_grid.quantizePalette(3, &reconstructPalette(3, &expected, 16, false)) == null,
    );
    const smaller: [16][3]f32 = @splat(.{ 0x1p-115, 0, 0 });
    try std.testing.expect(SourceTile.init(&smaller, 0xffff, false).grid == null);
}

test "BC6H clipped partitions keep the first shape for each visible anchor assignment" {
    // These four shapes all assign the third texel to the second subset. Only the last two anchor
    // that texel, restricting it to the first half of the palette.
    var ranked = [_]u5{ 5, 0, 24, 20 };
    const unique = distinctVisiblePartitions(&ranked, 0x0007);
    try std.testing.expectEqualSlices(u5, &.{ 5, 24 }, unique);
}

test "BC6H partition moments retain the direct error ranking" {
    for ([_]bool{ false, true }) |signed| {
        var texels: [16][3]f32 = undefined;
        for (&texels, 0..) |*texel, index| {
            const x: f32 = @floatFromInt(index % 4);
            const y: f32 = @floatFromInt(index / 4);
            texel.* = .{ 1 + x * 0x1p-20, 512 + y * 0x1p-12, x * 0.25 + y * 0.5 };
            if (signed) texel[2] -= 1;
        }
        for ([_]u16{ 0xffff, 0x0777, 0x0333, 0x0007 }) |valid| {
            const source = SourceTile.init(&texels, valid, signed);
            for ([_]usize{ 4, 16 }) |count| {
                const direct = rankPartitionsByError(&source, count, null);
                const ranked = rankPartitions(&source, count);
                try std.testing.expectEqualSlices(u5, direct[0..count], ranked[0..count]);
            }
        }
    }
}

test "BC6H fitting admits every mode and full-coordinate anchor with finite palettes" {
    var texels: [16][3]f32 = undefined;
    for ([_]bool{ false, true }) |signed| {
        for (&texels, 0..) |*texel, index| {
            const x: f32 = @floatFromInt(index % 4);
            const y: f32 = @floatFromInt(index / 4);
            texel.* = .{ x * 17.5 + y * 2, y * 129.25 + 0.000001, (x + y) * 4096 };
            if (signed) texel[0] -= 48;
        }
        for ([_]u16{ 0xffff, 0x333, 1 }) |valid| {
            const source = SourceTile.init(&texels, valid, signed);
            for (0..14) |mode| {
                for (0..if (mode < 10) @as(usize, 32) else 1) |pattern| {
                    const subsets = bc6h.modes[mode].subsets;
                    const partition = PartitionSeeds.init(
                        &source,
                        subsets,
                        @intCast(pattern),
                        signed,
                        .balanced,
                    );
                    var cache: PartitionCache = undefined;
                    cache.reset(&partition, subsets);
                    const candidate = if (subsets == 1) fitSingle(
                        &source,
                        @intCast(mode),
                        &partition,
                        signed,
                        .balanced,
                        &cache,
                    ) else fitPartition(
                        &source,
                        @intCast(mode),
                        &partition,
                        signed,
                        .balanced,
                        &cache,
                        std.math.inf(f64),
                        &SubsetExtents.init(&source, partition.subsets[1].logical),
                    );
                    var encoded: [16]u8 = undefined;
                    candidate.write(&encoded);
                    var decoded: [16][3]f32 = undefined;
                    bc6h.decode(&encoded, &decoded, signed);
                    var distance: f64 = 0;
                    for (decoded, 0..) |texel, index| {
                        for (texel, 0..) |bits, channel| {
                            try std.testing.expect(std.math.isFinite(bits));
                            if (valid & (@as(u16, 1) << @intCast(index)) == 0) continue;
                            const difference = @as(f64, texels[index][channel]) - bits;
                            distance += difference * difference;
                        }
                    }
                    try std.testing.expectApproxEqAbs(
                        distance,
                        candidate.error_sum,
                        @max(distance * 1e-14, 1e-20),
                    );
                }
            }
        }
    }
}

test "BC6H packs split endpoint fields and modular deltas into known blocks" {
    const partitioned: Bc6hFit = .{
        .mode_index = 0,
        .partition = 17,
        .endpoints = .{
            .{ 1020, 5, 511 },
            .{ 11, 1013, 510 },
            .{ 11, 1013, 511 },
            .{ 11, 1013, 512 },
        },
        .indices = .{ 3, 0, 1, 2, 7, 4, 1, 6, 3, 0, 5, 2, 7, 4, 1, 6 },
    };
    const reversed: Bc6hFit = .{
        .mode_index = 13,
        .partition = 0,
        .endpoints = .{ .{ 32764, -32763, -3 }, .{ -32765, 32765, -4 }, @splat(0), @splat(0) },
        .indices = .{ 3, 8, 13, 2, 7, 12, 1, 6, 11, 0, 5, 10, 15, 4, 9, 14 },
    };
    var wire: [16]u8 = undefined;
    partitioned.write(&wire);
    try std.testing.expectEqual(
        [16]u8{ 132, 255, 2, 254, 123, 1, 134, 15, 158, 39, 142, 116, 198, 67, 117, 198 },
        wire,
    );
    reversed.write(&wire);
    try std.testing.expectEqual(
        [16]u8{ 143, 255, 2, 250, 63, 31, 131, 255, 135, 45, 199, 97, 11, 165, 79, 233 },
        wire,
    );
}

test "BC6H mode bounds reject a narrow grid and admit modular endpoint pairs" {
    var texels: [16][3]f32 = @splat(.{ 0.25, 0.25, 0.25 });
    texels[1] = .{ 0.46, 0.46, 0.46 };
    const narrow_mode = bc6h.modes[13];
    const source = SourceTile.init(&texels, 0xffff, false);
    const bounds = ColorExtents.init(&source).withErrorLimit(0.000001, false);
    try std.testing.expect(!bounds.coversExtrema(&source, narrow_mode, false));
    try std.testing.expect(bounds.coversExtrema(&source, bc6h.modes[10], false));

    const crossing: Bc6hFit = .{
        .mode_index = 13,
        .partition = 0,
        .endpoints = .{ .{ 32764, -32763, -3 }, .{ -32765, 32765, -4 }, @splat(0), @splat(0) },
        .indices = .{ 3, 8, 13, 2, 7, 12, 1, 6, 3, 8, 13, 2, 7, 12, 1, 6 },
    };
    var wire: [16]u8 = undefined;
    crossing.write(&wire);
    bc6h.decode(&wire, &texels, true);
    const wrapped_source = SourceTile.init(&texels, 0xffff, true);
    const wrapped_bounds = ColorExtents.init(&wrapped_source).withErrorLimit(0, true);
    try std.testing.expect(wrapped_bounds.coversExtrema(&wrapped_source, narrow_mode, true));
}

test "BC6H split mode bound retains wrapped endpoints" {
    const crossing: Bc6hFit = .{
        .mode_index = 0,
        .partition = 0,
        .endpoints = .{
            .{ -507, 506, -3 },
            .{ 508, -509, -4 },
            .{ 504, 497, 0 },
            .{ -504, 511, -10 },
        },
        .indices = .{ 3, 0, 3, 2, 7, 4, 1, 6, 3, 0, 5, 2, 7, 4, 5, 1 },
    };
    var wire: [16]u8 = undefined;
    crossing.write(&wire);
    var texels: [16][3]f32 = undefined;
    bc6h.decode(&wire, &texels, true);
    const source = SourceTile.init(&texels, 0xffff, true);
    const bounds = ColorExtents.init(&source).withErrorLimit(0, true);
    try std.testing.expect(bounds.permitsSplitMode(
        &source,
        bc6h.modes[crossing.mode_index],
        true,
        bounds.requiredHighCodes(true),
    ));
    const mode_bit = @as(u16, 1) << crossing.mode_index;
    var excluded: [32]u16 = @splat(0);
    bounds.excludeFirstPaletteModes(
        &source,
        &.{crossing.mode_index},
        mode_bit,
        &.{crossing.partition},
        true,
        &excluded,
    );
    try std.testing.expectEqual(@as(u16, 0), excluded[crossing.partition]);
}

test "BC6H split mode bound keeps the two wrapping bases separate" {
    const mode = bc6h.modes[0];
    const low: f32 = @floatCast(quantization.endpointValue(-485, mode.precision, true));
    const high: f32 = @floatCast(quantization.endpointValue(485, mode.precision, true));
    var texels: [16][3]f32 = @splat(@splat(low));
    texels[1] = @splat(high);

    const source = SourceTile.init(&texels, 0xffff, true);
    const bounds = ColorExtents.init(&source).withErrorLimit(0, true);
    // Either far cluster alone misses one of these colors, even though a loose envelope covers
    // both. No unwrapped base can span them either.
    const grid = quantization.codeRange(mode.precision, true);
    const clusters = [4]i32{
        bc6h.unquantize(grid[0], mode.precision, true),
        bc6h.unquantize(grid[0] + 31, mode.precision, true),
        bc6h.unquantize(grid[1] - 31, mode.precision, true),
        bc6h.unquantize(grid[1], mode.precision, true),
    };
    try std.testing.expect(bounds.wrapCovers(
        3,
        source.components[0],
        source.valid,
        true,
        clusters,
    ));
    try std.testing.expect(!bounds.permitsSplitMode(
        &source,
        mode,
        true,
        bounds.requiredHighCodes(true),
    ));
}

test "BC6H first palette rejects a spread that needs both subsets" {
    const precision = bc6h.modes[0].precision;
    const dark: f32 = @floatCast(quantization.endpointValue(500, precision, false));
    const light: f32 = @floatCast(quantization.endpointValue(524, precision, false));
    var texels: [16][3]f32 = @splat(@splat(dark));
    texels[1] = @splat(light);
    const source = SourceTile.init(&texels, 0xffff, false);
    const extents = ColorExtents.init(&source);
    const bounds = extents.withErrorLimit(0, false);

    var shapes: [32]u5 = undefined;
    for (&shapes, 0..) |*shape, index| shape.* = @intCast(index);
    var excluded: [32]u16 = @splat(0);
    bounds.excludeFirstPaletteModes(&source, &.{0}, 1, &shapes, false, &excluded);
    for (PartitionMasks.splits, excluded) |shape, mask|
        try std.testing.expectEqual(@as(u16, @intFromBool(shape.first_subset & 2 != 0)), mask);
}

test "BC6H fixed-base bounds allow wrap and use realizable RGB extremes" {
    var texels: [16][3]f32 = @splat(@splat(0));
    texels[0] = .{ 65000, 0.5, 65000 };
    texels[1] = .{ 65004, 32, 65004 };
    const source = SourceTile.init(&texels, 0b11, false);
    const extents = SubsetExtents.init(&source, 0b11);
    const mode = bc6h.modes[0];
    const below = quantization.endpointValue(496, mode.precision, false) - 0.5;
    const above = 32 - quantization.endpointValue(527, mode.precision, false);
    try std.testing.expect(below > 0 and above > 0);
    try std.testing.expectEqual(
        below * below + above * above,
        extents.errorLowerBound(.{ 0, 512, 1023 }, mode, false),
    );
    try std.testing.expectEqual(0, extents.errorLowerBound(.{ 0, 32, 63 }, bc6h.modes[9], false));
}

test "BC6H wrapped palette distance covers overlapping intervals and gaps" {
    const lows = [8]f64{ -24, -17, -16, -8, 1, 5, 12, 20 };
    const highs = [8]f64{ -20, -14, -10, -3, 5, 9, 16, 26 };
    const samples: ComponentVector = .{
        -27, -24, -20, -18, -17, -15, -10, -9, -3, 0, 5, 10, 12, 18, 23, 28,
    };
    const expected: ComponentVector = .{ 3, 0, 0, 1, 0, 0, 0, 1, 0, 1, 0, 1, 0, 2, 0, 2 };
    try std.testing.expectEqual(
        expected,
        distanceOutsidePaletteIntervals(samples, lows, highs, null),
    );

    const visible: u16 = 0x07f0;
    const subset = distanceOutsidePaletteIntervals(samples, lows, highs, .{ -17, 5 });
    try std.testing.expectEqual(@as(u16, 0), @as(u16, @bitCast(subset != expected)) & visible);
}

test "BC6H wrapped endpoint bands bound the second subset" {
    const mode = bc6h.modes[0];
    const valid = bptc.Partition.select(2, 0).subsetMask(1);
    var texels: [16][3]f32 = @splat(@splat(1));
    const source = SourceTile.init(&texels, valid, false);
    const extents = SubsetExtents.init(&source, valid);
    try std.testing.expect(extents.errorLowerBound(@splat(0), mode, false) > 0);

    const fit: Bc6hFit = .{
        .mode_index = 0,
        .partition = 0,
        .endpoints = .{ @splat(0), @splat(1), @splat(0), @splat(1023) },
        .indices = .{ 0, 1, 2, 3, 4, 5, 6, 7, 0, 1, 2, 3, 4, 5, 6, 3 },
    };
    var wire: [16]u8 = undefined;
    fit.write(&wire);
    bc6h.decode(&wire, &texels, false);
    const decoded = SourceTile.init(&texels, valid, false);
    const decoded_extents = SubsetExtents.init(&decoded, valid);
    try std.testing.expectEqual(0, decoded_extents.errorLowerBound(@splat(0), mode, false));
}

test "BC6H refit cache uses visible selectors and resets with the partition" {
    var texels: [16][3]f32 = @splat(.{ 1, 2, 3 });
    texels[1] = .{ 8, 16, 32 };
    texels[2] = .{ 64, 128, 256 };
    const source = SourceTile.init(&texels, 0x0007, false);
    var partition = PartitionSeeds.init(&source, 1, 0, false, .fast);
    partition.subsets[0].logical = 0x0003;
    var cache: PartitionCache = undefined;
    cache.reset(&partition, 1);
    const weights = bptc.paletteWeights(4);
    var indices: [16]u8 = @splat(0);
    indices[1] = 15;
    const earlier = cache.refit(&source, indices, 0, false).*;
    const occupied = cache.subsets[0].present;

    indices[15] = 7;
    try std.testing.expectEqualDeep(earlier, cache.refit(&source, indices, 0, false).*);
    try std.testing.expectEqual(occupied, cache.subsets[0].present);

    // Texel two changes the refit even though including its zero selector leaves the key equal.
    partition.subsets[0].logical = 0x0007;
    cache.reset(&partition, 1);
    const current = cache.refit(&source, indices, 0, false).*;
    try std.testing.expect(!std.meta.eql(earlier, current));
    try std.testing.expectEqualDeep(fitSubset(&source, &indices, 0x0007, weights, false), current);
}

test "BC6H line bound rejects noncollinear samples and keeps a decoded palette" {
    var texels: [16][3]f32 = @splat(@splat(1));
    texels[1] = .{ 2, 1, 1 };
    texels[4] = .{ 1, 2, 1 };
    texels[5] = .{ 1, 1, 2 };
    const valid = 0xffff;
    const source = SourceTile.init(&texels, valid, false);
    const bound = LineErrorBound.init(&ColorExtents.init(&source), 0.001, valid);
    const check: LineErrorBound.Check = .{ .bound = &bound, .limit = 0.001 };
    try std.testing.expect(PartitionSeeds.prepare(&source, 2, 0, false, .balanced, check) == null);

    const candidate: Bc6hFit = .{
        .mode_index = 9,
        .partition = 17,
        .endpoints = .{ .{ 38, 40, 42 }, .{ 45, 41, 47 }, .{ 37, 42, 40 }, .{ 42, 48, 45 } },
        .indices = .{ 3, 1, 2, 7, 4, 5, 6, 7, 0, 1, 2, 3, 4, 5, 6, 7 },
    };
    var wire: [16]u8 = undefined;
    candidate.write(&wire);
    bc6h.decode(&wire, &texels, false);
    const decoded = SourceTile.init(&texels, valid, false);
    const exact = LineErrorBound.init(&ColorExtents.init(&decoded), 0, valid);
    const other = SubsetExtents.init(
        &decoded,
        PartitionMasks.splits[candidate.partition].subsetMask(1) & decoded.valid,
    );
    const exact_check: LineErrorBound.Check = .{
        .bound = &exact,
        .limit = 0,
        .second_minima = &other.low,
    };
    try std.testing.expect(
        PartitionSeeds.prepare(
            &decoded,
            2,
            candidate.partition,
            false,
            .balanced,
            exact_check,
        ) != null,
    );
}

test "BC6H uniform detection compares every visible color bit" {
    const color = [3]f32{ 1.5, 0.0, 2 };
    var texels: [16][3]f32 = @splat(color);
    try std.testing.expectEqual(color, uniformColor(&texels, 0xffff).?);

    texels[14][1] = -0.0;
    try std.testing.expect(uniformColor(&texels, 0xffff) == null);
    try std.testing.expectEqual(color, uniformColor(&texels, 0xbfff).?);
}

test "BC6H uniform RGB uses full half precision at fast effort" {
    for ([_]bool{ false, true }) |signed| {
        const direction: f32 = if (signed) -1 else 1;
        const color = [3]f32{ direction * 0x1p-24, direction * (1 + 0x1p-14), direction * 65504 };
        var texels: [16][3]f32 = @splat(color);
        texels[15] = @splat(0);
        var wire: [16]u8 = undefined;
        encode(&wire, &texels, 0x0777, signed, .fast);
        var decoded: [16][3]f32 = undefined;
        bc6h.decode(&wire, &decoded, signed);
        const nearest = [3]f32{ color[0], direction, color[2] };
        try std.testing.expectEqual(@as([16][3]f32, @splat(nearest)), decoded);
    }
}

test "BC6H fast fitting matches separate palette scores in both endpoint orders" {
    const valid = 0x0777;
    for ([_]bool{ false, true }) |signed| {
        const low = [3]f32{ if (signed) -2 else 1, 0.25, 4 };
        const high = [3]f32{ 4, 8, 32 };
        for ([_]bool{ false, true }) |reverse| {
            var texels: [16][3]f32 = @splat(low);
            texels[0] = if (reverse) high else low;
            texels[1] = high;
            const source = SourceTile.init(&texels, valid, signed);
            const partition = PartitionSeeds.init(&source, 1, 0, signed, .fast);
            const subset = &partition.subsets[0];
            const fit = fitFast(&source, signed);
            const order = fit.endpoints[0..2].*;
            const opposite = [2][3]i32{ order[1], order[0] };
            const score = matchPalette(4, &source, &order, 10, subset, signed);
            const alternative = matchPalette(4, &source, &opposite, 10, subset, signed);
            try std.testing.expectEqual(
                @as(i32, if (reverse) 1 else -1),
                std.math.sign(order[0][0] - order[1][0]),
            );
            try std.testing.expect(score.error_sum < alternative.error_sum);
            try std.testing.expectEqual(score.error_sum, fit.error_sum);
            try std.testing.expectEqual(score.indices, fit.indices);
        }
    }
}

test "BC6H small clipped fits preserve the anchor and replicated selectors" {
    const footprints = [_][2]usize{
        .{ 2, 1 },
        .{ 3, 1 },
        .{ 1, 3 },
        .{ 1, 4 },
        .{ 2, 2 },
        .{ 2, 3 },
        .{ 3, 2 },
        .{ 2, 4 },
        .{ 4, 2 },
        .{ 3, 3 },
        .{ 3, 4 },
        .{ 4, 3 },
    };
    for ([_]bool{ false, true }) |signed| {
        const colors = [4][3]f32{
            .{ 0x1p-24, 35, 0.875 },
            .{ 27, 7, 65504 },
            .{ 1.25, 256, 0 },
            .{ if (signed) -752 else 752, 4, 1.25 },
        };
        for (footprints) |size| {
            const columns, const rows = size;
            if (columns * rows > fast_edge_texel_limit) continue;
            for (0..colors.len) |offset| {
                var texels: [16][3]f32 = undefined;
                var valid: u16 = 0;
                for (&texels, 0..) |*texel, lane| {
                    const x = lane % 4;
                    const y = lane / 4;
                    if (x < columns and y < rows) valid |= @as(u16, 1) << @intCast(lane);
                    const color = @min(y, rows - 1) * columns + @min(x, columns - 1);
                    texel.* = colors[(offset + color) % colors.len];
                }
                const source = SourceTile.prepare(&texels, valid, signed, false);
                try std.testing.expectEqualDeep(
                    fitFast(&source, signed),
                    fitFastEdge(&texels, valid, signed),
                );
            }
        }
    }
}

test "BC6H paired first paths converge independently" {
    var texels: [16][3]f32 = undefined;
    for (&texels, 0..) |*texel, index| {
        const value: f32 = @floatFromInt(index + 1);
        texel.* = .{ value, 2 * value, 3 * value };
    }
    const source = SourceTile.init(&texels, 0xffff, false);
    const partition = PartitionSeeds.init(&source, 2, 17, false, .balanced);
    const second_extents = SubsetExtents.init(&source, partition.subsets[1].logical);
    var cache: PartitionCache = undefined;
    cache.reset(&partition, 2);

    // An equal pair at the subset mean keeps selector zero. A second start can keep refitting.
    const zero: [16]u8 = @splat(0);
    const mode = bc6h.modes[0];
    const first = &partition.subsets[0];
    const mean = fitSubset(&source, &zero, first.logical, cache.weights, false);
    const pairs: [2]FirstSubsetPath.Pair = .{
        quantizeFirstPair(&mean, mode, false, true),
        .{ @splat(0), @splat(1) },
    };
    const search: FirstSubsetPath.Search = .{
        .source = &source,
        .subset = first,
        .cache = &cache,
        .mode = mode,
        .signed = false,
        .updates = refitLimit(.balanced),
        .second_extents = &second_extents,
        .second_error_floor = 0,
        .history = null,
    };
    const limit = std.math.inf(f64);
    var history: FirstSubsetPath.RefitHistory = .{};
    var paired_search = search;
    paired_search.history = &history;
    var paths: [2]FirstSubsetPath = undefined;
    paired_search.build(2, &paths, pairs, .{ null, null }, limit, false, @splat(0), false);
    try std.testing.expectEqual(1, paths[0].len);
    try std.testing.expect(paths[1].len > 1);
    for (&paths, pairs) |*paired, pair| {
        cache.reset(&partition, 2);
        var single: [1]FirstSubsetPath = undefined;
        search.build(1, &single, .{pair}, .{null}, limit, false, @splat(0), false);
        try std.testing.expectEqualDeep(
            single[0].steps[0..single[0].len],
            paired.steps[0..paired.len],
        );
    }

    // A replay can use the transitions left by the second path of the paired search.
    var replayed: [1]FirstSubsetPath = undefined;
    paired_search.build(1, &replayed, .{pairs[1]}, .{null}, limit, false, @splat(0), false);
    try std.testing.expectEqualDeep(
        paths[1].steps[0..paths[1].len],
        replayed[0].steps[0..replayed[0].len],
    );
}

test "BC6H paired palette scoring preserves the second subset's anchor and ties" {
    const pattern = bptc.Partition.select(2, 17);
    const anchor = pattern.anchor(1);
    for ([_]bool{ false, true }) |signed| {
        const low = [3]f32{ if (signed) -2 else 0.25, 1, 2 };
        const high = [3]f32{ 8, 16, 32 };
        var texels: [16][3]f32 = @splat(low);
        texels[anchor] = high;
        const valid = pattern.subsetMask(1) | 1;
        const source = SourceTile.init(&texels, valid, signed);
        const partition = PartitionSeeds.init(&source, 2, 17, signed, .fast);
        const subset = &partition.subsets[1];
        const mode = bc6h.modes[1];
        const base = quantizeFirstPair(&subset.bounds, mode, signed, true)[0];
        const first, const second = quantizeSecondPair(&subset.bounds, base, mode, signed, false);
        for ([_][2][3]i32{ .{ first, second }, .{ first, first } }) |endpoints| {
            const reverse = [2][3]i32{ endpoints[1], endpoints[0] };
            const forward_score = matchPalette(
                3,
                &source,
                &endpoints,
                mode.precision,
                subset,
                signed,
            );
            const reverse_score = matchPalette(
                3,
                &source,
                &reverse,
                mode.precision,
                subset,
                signed,
            );
            const scores = matchPaletteOrders(
                3,
                true,
                &source,
                &endpoints,
                mode.precision,
                subset.logical,
                subset.without_anchor,
                signed,
            );
            try std.testing.expectEqualDeep(
                [2]PaletteScore{ forward_score, reverse_score },
                scores,
            );
        }
    }
}

test "BC6H constant subset refits keep the seed color and first selector" {
    var texels: [16][3]f32 = @splat(.{ 0.125, 32, 0x1p-24 });
    texels[5] = .{ 7.75, 1024, 65504 };
    for ([_]bool{ false, true }) |signed| {
        if (signed) texels[5][1] = -1024;
        const source = SourceTile.init(&texels, 0xffff, signed);
        for ([_]u16{ 0, 1, 1 << 5 }) |logical| {
            const targets = endpointTargets(boundingEndpoints(&source, logical), signed);
            const subset: PartitionSeeds.Subset = .{
                .members = logical | 0x8000,
                .logical = logical,
                .without_anchor = ~logical,
                .bounds = targets,
                .principal = targets,
            };
            for (0..8) |selector| {
                const indices: [16]u8 = @splat(@intCast(selector));
                const fitted = fitSubset(
                    &source,
                    &indices,
                    logical,
                    bptc.paletteWeights(3),
                    signed,
                );
                try std.testing.expectEqualDeep(targets, fitted);
            }
            for ([_]u5{ 6, 7, 8, 9, 10, 11 }) |precision| {
                const pair = quantizeSeed(targets, precision, signed);
                const expected = matchPalette(3, &source, &pair, precision, &subset, signed);
                const actual = matchConstantSubset(&source, pair[0], precision, logical, signed);
                try std.testing.expectEqualDeep(expected, actual);
                try std.testing.expectEqual(@as(IndexVector, @splat(0)), actual.indices);
            }
        }
    }
}

test "BC6H repeated endpoint pairs produce the same split fit" {
    var texels: [16][3]f32 = undefined;
    for (&texels, 0..) |*texel, index| {
        const level: f32 = @floatFromInt(index + 1);
        texel.* = @splat(level);
    }
    const source = SourceTile.init(&texels, 0xffff, false);
    const seeds = PartitionSeeds.init(&source, 2, 0, false, .balanced);
    try std.testing.expect(!seeds.distinct_principal);
    var repeated = seeds;
    repeated.distinct_principal = true;
    const extent = SubsetExtents.init(&source, seeds.subsets[1].logical);
    const limit = std.math.inf(f64);
    var cache: PartitionCache = undefined;
    cache.reset(&seeds, 2);
    const once = fitPartition(&source, 9, &seeds, false, .balanced, &cache, limit, &extent);
    cache.reset(&repeated, 2);
    const twice = fitPartition(&source, 9, &repeated, false, .balanced, &cache, limit, &extent);
    try std.testing.expectEqualDeep(once, twice);
}

test "BC6H absolute split combines the best palette from each subset" {
    var texels: [16][3]f32 = undefined;
    for (&texels, 0..) |*texel, index| {
        const x = 24 + index % 4;
        const y = 12 + index / 4;
        for (texel, [_]f32{ 16, 32, 64 }, 0..) |*component, scale, channel| {
            const fraction = (x * (9 + 7 * channel) + y * (21 - 3 * channel)) % 256;
            const magnitude = scale * (1 + @as(f32, @floatFromInt(fraction)) / 256);
            component.* = if ((x + y + channel) % 5 < 2) -magnitude else magnitude;
        }
    }

    const source = SourceTile.init(&texels, 0xffff, true);
    const seeds = PartitionSeeds.init(&source, 2, 7, true, .balanced);
    var cache: PartitionCache = undefined;
    cache.reset(&seeds, 2);
    const result = AbsoluteSplit.fit(&source, &seeds, true, refitLimit(.balanced), &cache, 65536);
    try std.testing.expect(result.error_sum < 32768);
}

test "BC6H wider search retains numeric error and never encodes negative infinity" {
    for ([_]bool{ false, true }) |signed| {
        for ([_]f32{ 0, 0.0000001, 1, 65504 }) |magnitude| {
            const value = if (signed) -magnitude else magnitude;
            const texels: [16][3]f32 = @splat(@splat(value));
            var previous = std.math.inf(f64);
            for ([_]bc.Effort{ .fast, .balanced, .refined }) |search| {
                var encoded: [16]u8 = undefined;
                encode(&encoded, &texels, 0xffff, signed, search);
                var decoded: [16][3]f32 = undefined;
                bc6h.decode(&encoded, &decoded, signed);
                var distance: f64 = 0;
                for (decoded) |texel| {
                    for (texel) |reconstructed| {
                        try std.testing.expect(std.math.isFinite(reconstructed));
                        const difference = @as(f64, value) - reconstructed;
                        distance += difference * difference;
                    }
                }
                try std.testing.expect(distance <= previous);
                previous = distance;
            }
        }
    }
}

test "BC6H fast endpoint targets preserve the logical range in interpolation coordinates" {
    const subnormal: f32 = @bitCast(@as(u32, 1));
    for ([_]bool{ false, true }) |signed| {
        const sign: f32 = if (signed) -1 else 1;
        var texels: [16][3]f32 = @splat(.{ 65504, 0x1p-14, 0 });
        texels[0] = .{ sign * subnormal, -0.0, sign * 0x1p-23 };
        texels[1] = .{ 2 * subnormal, subnormal, sign * 2 };
        texels[2] = .{ 3 * subnormal, 0.0, 1 + 0x1p-23 };
        for ([_]u16{ 0xffff, 0x0777, 0x0007 }) |valid| {
            const source = SourceTile.init(&texels, valid, signed);
            const fast_source = SourceTile.prepare(&texels, valid, signed, false);
            const expected = endpointTargets(boundingEndpoints(&source, valid), signed);
            const observed = fast_source.rgbRange();
            const grid = quantization.codeRange(FastEndpoints.precision, signed);
            for (observed, expected) |endpoint, reference| {
                for (endpoint, reference) |value, target|
                    try std.testing.expectEqual(
                        quantization.nearestCode(
                            target,
                            FastEndpoints.precision,
                            signed,
                            grid[0],
                            grid[1],
                        ),
                        FastEndpoints.quantize(value, signed),
                    );
            }
        }
    }
}

test "BC6H two-sample principal line starts along the first channel on a variance tie" {
    var texels: [16][3]f32 = @splat(@splat(0));
    texels[0] = .{ 4, 1, 2 };
    texels[9] = .{ 1, 4, 2 };
    const visible = 0x0201;
    const source = SourceTile.init(&texels, visible, false);
    const statistics = SubsetStatistics.init(&source, visible);
    try std.testing.expectEqual(
        [2][3]f64{ source.coordinates[9], source.coordinates[0] },
        statistics.principalEndpoints(&source, visible, statistics.bounds),
    );
}

test "BC6H shared projections certify opposite color directions" {
    var texels: [16][3]f32 = @splat(.{ 1, 1, 1 });
    texels[0..4].* = .{
        .{ 1.125, 1.875, 1.125 },
        .{ 1.25, 1.625, 1.25 },
        .{ 1.375, 1.375, 1.375 },
        .{ 1.5, 1.125, 1.5 },
    };
    const visible = 0x000f;
    const source = SourceTile.init(&texels, visible, true);
    const statistics = SubsetStatistics.init(&source, visible);
    const expected: [2][3]f64 = .{ source.coordinates[3], source.coordinates[0] };
    try std.testing.expectEqual(
        expected,
        statistics.sharedProjectionExtrema(&source, visible, 1).?,
    );
}

test "BC6H principal endpoints use covered range corners with separated projections" {
    const valid = 0x0007;
    var texels: [16][3]f32 = @splat(@splat(0));
    texels[0] = .{ 0.5, 1, 1.5 };
    texels[2] = .{ 1, 2, 3 };

    const source = SourceTile.init(&texels, valid, false);
    const range = boundingEndpoints(&source, valid);
    const covariance = SubsetStatistics.init(&source, valid);
    try std.testing.expect(covariance.rangeCornersArePrincipal(&source, valid, range));
    try std.testing.expectEqual(range, covariance.principalEndpoints(&source, valid, range));

    // An earlier texel can differ from the lower corner by less than projection roundoff.
    texels[0] = .{ @bitCast(@as(u32, 1)), 0, 0 };
    const near = SourceTile.init(&texels, valid, false);
    const near_range = boundingEndpoints(&near, valid);
    const near_covariance = SubsetStatistics.init(&near, valid);
    try std.testing.expect(!near_covariance.rangeCornersArePrincipal(&near, valid, near_range));
}

test "BC6H shared single seed brackets preserve constrained endpoint ties" {
    const mode = bc6h.modes[13];
    const low: EndpointTarget = .{ .value = bc6h.halfValue(16452), .half_ceiling = 16452 };
    const high: EndpointTarget = .{ .value = bc6h.halfValue(16456), .half_ceiling = 16456 };
    const targets: [2][3]EndpointTarget = .{ @splat(low), @splat(high) };
    const orders = singleSeedOrders(targets, mode, false);
    // The 16-bit grid decodes 33972 and 33973 to the same color. Both are below the target and the
    // delta range stops at 33973. The constrained quantizer selects the lower code.
    try std.testing.expectEqual(@as([3]i32, @splat(33966)), orders[0][0]);
    try std.testing.expectEqual(@as([3]i32, @splat(33972)), orders[0][1]);
    for (orders, 0..) |pair, order| {
        const ordered: [2][3]EndpointTarget = .{ targets[order], targets[1 - order] };
        try std.testing.expectEqual(quantizeFirstPair(&ordered, mode, false, false), pair);
    }
}

test "BC6H split seeds keep the lower signed code at a wrapping saturation tie" {
    const mode = bc6h.modes[0];
    const base_code = 498;
    const base = quantization.endpointValue(base_code, mode.precision, true);
    const target: f32 = -65496;
    const targets = [2][3]EndpointTarget{
        @splat(EndpointTarget.fromCoordinate(
            quantization.interpolationCoordinate(@floatCast(base), base, true),
            true,
        )),
        @splat(EndpointTarget.fromCoordinate(
            quantization.interpolationCoordinate(target, float.widen32(target), true),
            true,
        )),
    };
    const absolute = quantizeSeed(targets, mode.precision, true);
    try std.testing.expectEqual(@as([3]i32, @splat(base_code)), absolute[0]);
    try std.testing.expectEqual(@as([3]i32, @splat(-511)), absolute[1]);

    // The positive base wraps to a two-code interval at the bottom of the grid.
    const orders = splitSeedOrders(targets, absolute, mode, true);
    try std.testing.expectEqual(@as([3]i32, @splat(-512)), orders[0][1]);
    for (orders, 0..) |pair, order| {
        const ordered = [2][3]EndpointTarget{ targets[order], targets[1 - order] };
        try std.testing.expectEqual(quantizeFirstPair(&ordered, mode, true, true), pair);
    }
}

test "BC6H shared searches cover the RGB delta variants in mode order" {
    for (SharedModeSearch.group_starts) |start| {
        const precision = bc6h.modes[start].precision;
        const narrow = SharedModeSearch.narrowDeltaBits(precision);
        for (0..3) |wide| {
            const mode = bc6h.modes[start + wide];
            try std.testing.expectEqual(precision, mode.precision);
            try std.testing.expectEqual(2, mode.subsets);
            for (mode.delta_precision.?, 0..) |width, channel|
                try std.testing.expectEqual(narrow + @as(u5, @intFromBool(channel == wide)), width);
        }
    }
}

test "BC6H refined pruning and shared refits preserve the independent search winner" {
    for ([_]bool{ false, true }) |signed| {
        for ([_]f32{ 0.002, 0.125, 2 }) |spread| {
            var texels: [16][3]f32 = undefined;
            for (&texels, 0..) |*texel, index| {
                const x: f32 = @floatFromInt(index % 4);
                const y: f32 = @floatFromInt(index / 4);
                const green = 2 + (x + y) * spread;
                texel.* = .{ 1 + x * spread, if (signed) -green else green, 4 + y * spread };
            }
            const source = SourceTile.init(&texels, 0xffff, signed);
            const single = PartitionSeeds.init(&source, 1, 0, signed, .refined);
            const actual = fitWider(&source, &single, signed, .refined);

            // Keep the same shortlist and tie order. Give each mode its own cache and allow it to
            // finish without a score to beat from any other mode or partition.
            var cache: PartitionCache = undefined;
            cache.reset(&single, 1);
            var expected = fitSingle(&source, 10, &single, signed, .refined, &cache);
            for ([_]u4{ 11, 12, 13 }) |mode| {
                cache.reset(&single, 1);
                retain(&expected, fitSingle(&source, mode, &single, signed, .refined, &cache));
            }
            const shapes = rankPartitions(&source, 16);
            for (shapes[0..16]) |shape| {
                const partition = PartitionSeeds.init(&source, 2, shape, signed, .refined);
                const extents = SubsetExtents.init(&source, partition.subsets[1].logical);
                for ([_]u4{ 0, 1, 5, 9, 2, 3, 4, 6, 7, 8 }) |mode| {
                    cache.reset(&partition, 2);
                    const candidate = fitPartition(
                        &source,
                        mode,
                        &partition,
                        signed,
                        .refined,
                        &cache,
                        std.math.inf(f64),
                        &extents,
                    );
                    retain(&expected, candidate);
                }
            }
            var reference: [16]u8 = undefined;
            var encoded: [16]u8 = undefined;
            expected.write(&reference);
            actual.write(&encoded);
            try std.testing.expectEqual(reference, encoded);
        }
    }
}

test "BC6H shared first refits preserve legal endpoints at wrapping delta boundaries" {
    const ModeBits = SharedModeSearch.ModeBits;
    for ([_]bool{ false, true }) |signed| {
        for (SharedModeSearch.group_starts) |first_mode| {
            const precision = bc6h.modes[first_mode].precision;
            const low, const high = quantization.codeRange(precision, signed);
            const bases = [_]i32{ low, low + 1, low + 8, 0, high - 16, high - 2, high };
            var admitted: usize = 0;
            var rejected: usize = 0;
            for (bases) |base| {
                const value = quantization.endpointValue(base, precision, signed);
                const first = EndpointTarget.fromCoordinate(
                    quantization.interpolationCoordinate(@floatCast(value), value, signed),
                    signed,
                );
                for (0..@as(usize, 1) << precision) |index| {
                    const code = low + @as(i32, @intCast(index));
                    const next = @min(code + 1, high);
                    const left = quantization.endpointValue(code, precision, signed);
                    const right = quantization.endpointValue(next, precision, signed);
                    const midpoint = (left + right) * 0.5;
                    const second = EndpointTarget.fromCoordinate(
                        quantization.interpolationCoordinate(
                            @floatCast(midpoint),
                            midpoint,
                            signed,
                        ),
                        signed,
                    );
                    const pair: [2][3]EndpointTarget = .{ @splat(first), @splat(second) };
                    for (0..3) |channel| {
                        const mode = bc6h.modes[first_mode + channel];
                        var reusable: ModeBits = ~(@as(ModeBits, 1) << @as(u2, @intCast(channel)));
                        const shared = SharedModeSearch.quantizeFirst(
                            &pair,
                            mode,
                            signed,
                            &reusable,
                        );
                        try std.testing.expectEqual(
                            quantizeFirstPair(&pair, mode, signed, true),
                            shared,
                        );
                        for (0..3) |other| {
                            if (other == channel) continue;
                            if (reusable & (@as(ModeBits, 1) << @as(u2, @intCast(other))) != 0) {
                                const receiving = bc6h.modes[first_mode + other];
                                try std.testing.expectEqual(
                                    quantizeFirstPair(&pair, receiving, signed, true),
                                    shared,
                                );
                                admitted += 1;
                            } else {
                                rejected += 1;
                            }
                        }
                    }
                }
            }
            try std.testing.expect(admitted != 0 and rejected != 0);
        }
    }
}

test "BC6H shared second palettes preserve the projected codes of each certified mode" {
    const ModeBits = SharedModeSearch.ModeBits;
    for ([_]bool{ false, true }) |signed| {
        for (SharedModeSearch.group_starts) |first_mode| {
            const precision = bc6h.modes[first_mode].precision;
            const low, const high = quantization.codeRange(precision, signed);
            const bases = [_][3]i32{
                .{ high, high - 3, low },
                .{ low, low + 3, high },
                .{ 0, 1, 2 },
            };
            for (bases) |base| {
                for (0..@as(usize, 1) << precision) |offset| {
                    const code = low + @as(i32, @intCast(offset));
                    const a = quantization.endpointValue(code, precision, signed);
                    const b = quantization.endpointValue(@min(code + 1, high), precision, signed);
                    const midpoint = (a + b) * 0.5;
                    const first = EndpointTarget.fromCoordinate(
                        quantization.interpolationCoordinate(@floatCast(a), a, signed),
                        signed,
                    );
                    const second = EndpointTarget.fromCoordinate(
                        quantization.interpolationCoordinate(
                            @floatCast(midpoint),
                            midpoint,
                            signed,
                        ),
                        signed,
                    );
                    const targets: [2][3]EndpointTarget = .{
                        .{ first, second, first },
                        .{ second, first, second },
                    };
                    const absolute = quantizeSeed(targets, precision, signed);
                    for (0..3) |channel| {
                        const mode = bc6h.modes[first_mode + channel];
                        const other_modes = ~(@as(ModeBits, 1) << @as(u2, @intCast(channel)));
                        const seed = projectSecondSeed(
                            targets,
                            absolute,
                            base,
                            mode,
                            signed,
                            false,
                        );
                        const seed_modes = SharedModeSearch.matchingSecondSeed(
                            &targets,
                            &absolute,
                            &seed,
                            base,
                            mode,
                            signed,
                            other_modes,
                        );
                        var refit_modes = other_modes;
                        const refit = SharedModeSearch.quantizeSecond(
                            &targets,
                            base,
                            mode,
                            signed,
                            &refit_modes,
                        );
                        try std.testing.expectEqual(
                            quantizeSecondPair(&targets, base, mode, signed, false),
                            refit,
                        );
                        for (0..3) |receiver| {
                            const bit = @as(ModeBits, 1) << @as(u2, @intCast(receiver));
                            const receiving_mode = bc6h.modes[first_mode + receiver];
                            if (seed_modes & bit != 0) try std.testing.expectEqual(
                                projectSecondSeed(
                                    targets,
                                    absolute,
                                    base,
                                    receiving_mode,
                                    signed,
                                    false,
                                ),
                                seed,
                            );
                            if (refit_modes & bit != 0) try std.testing.expectEqual(
                                quantizeSecondPair(&targets, base, receiving_mode, signed, false),
                                refit,
                            );
                        }
                    }
                }
            }
        }
    }
}

test "BC6H endpoint pairs use the per-endpoint quantizer's signed range and tie rules" {
    const Reference = struct {
        fn deltaColor(targets: [3]EndpointTarget, base: [3]i32, mode: Mode, signed: bool) [3]i32 {
            const deltas = mode.delta_precision orelse return quantizeSeedColor(
                targets,
                mode.precision,
                signed,
            );
            var result: [3]i32 = undefined;
            for (targets, base, deltas, &result) |target, code, bits, *endpoint| {
                const range = DeltaEndpointRanges.init(code, mode.precision, bits, signed, false);
                endpoint.* = range.nearest(target, mode.precision, signed);
            }
            return result;
        }
    };
    const magnitudes = [_]f32{ 0, 0x1p-22, 0x1p-14, 1.625, 72.5, 65496, 65504 };
    for ([_]bool{ false, true }) |signed| {
        for (bc6h.modes) |mode| {
            const low, const high = quantization.codeRange(mode.precision, signed);
            const bases = [_]i32{ low, low + 1, low + 2, 0, high - 1, high };
            for (magnitudes, 0..) |magnitude, first| {
                const negative = if (signed) -magnitude else magnitude;
                const other = magnitudes[magnitudes.len - 1 - first];
                const colors: [2][3]f32 = .{
                    .{ negative, other, magnitude },
                    .{ other, negative, 0 },
                };
                var coordinates: [2][3]f64 = undefined;
                for (colors, &coordinates) |endpoint, *desired| {
                    for (endpoint, desired) |value, *coordinate| {
                        coordinate.* = quantization.interpolationCoordinate(
                            value,
                            float.widen32(value),
                            signed,
                        );
                    }
                }
                const seed = endpointTargets(coordinates, signed);
                const unrestricted = quantizeSeedColor(seed[0], mode.precision, signed);
                const first_pair = if (mode.subsets == 2 and mode.delta_precision != null)
                    quantizeFirstPair(
                        &seed,
                        mode,
                        signed,
                        true,
                    )
                else
                    quantizeFirstPair(&seed, mode, signed, false);
                try std.testing.expectEqual(
                    [2][3]i32{
                        unrestricted,
                        Reference.deltaColor(seed[1], unrestricted, mode, signed),
                    },
                    first_pair,
                );
                if (mode.subsets != 2) continue;
                for (bases, 0..) |code, index| {
                    const base = [3]i32{
                        code,
                        bases[(index + 3) % bases.len],
                        bases[bases.len - 1 - index],
                    };
                    for ([_]bool{ false, true }) |fixed| {
                        const pair = if (fixed) [2][3]EndpointTarget{ seed[0], seed[0] } else seed;
                        const expected = [2][3]i32{
                            Reference.deltaColor(pair[0], base, mode, signed),
                            Reference.deltaColor(pair[1], base, mode, signed),
                        };
                        const absolute = quantizeSeed(pair, mode.precision, signed);
                        try std.testing.expectEqual(
                            expected,
                            projectSecondSeed(pair, absolute, base, mode, signed, fixed),
                        );
                        try std.testing.expectEqual(
                            expected,
                            quantizeSecondPair(&pair, base, mode, signed, fixed),
                        );
                    }
                }
            }
        }
    }
}

test {
    _ = quantization;
}
