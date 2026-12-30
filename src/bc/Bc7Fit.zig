//! Fit BC7 endpoints and selectors against the stored RGBA bytes. Fast uses mode 6 for nonuniform
//! blocks. Balanced and refined also try separate-channel palettes and ranked partitions. Each fit
//! pairs a candidate encoding with its squared error over the visible texels.

const std = @import("std");
const builtin = @import("builtin");
const bc = @import("../bc.zig");
const bc7 = @import("bc7.zig");
const bptc = @import("bptc.zig");
const texelLanes = @import("texel_mask.zig").lanes;
const Endpoint = @import("Bc7Endpoint.zig");
const Bc7Fit = @This();
const Mode = bc7.Mode;

encoding: bc7.Encoding,
error_sum: u32,

pub fn workUnits(effort: bc.Effort) u64 {
    // At most 1, 21 or 93 fitted configurations. Balanced can substitute one mode 0 fit for the
    // four mode 7 fits when their error bounds rule them all out.
    return switch (effort) {
        .fast => 8192,
        .balanced => 524288,
        .refined => 4194304,
    };
}

// Test the gathered rows in the raster loop. Only nonuniform tiles need the fitter's stack frame.
pub inline fn encode(
    output: *[16]u8,
    texels: *const [16][4]u8,
    valid: u16,
    effort: bc.Effort,
) void {
    std.debug.assert(valid != 0);
    if (encodeSolid(output, texels, valid)) return;
    encodeNonuniform(output, texels, valid, effort);
}

pub inline fn encodeSolid(output: *[16]u8, texels: *const [16][4]u8, valid: u16) bool {
    if (uniformColor(texels, valid)) |color| {
        bc7.writeSolid(output, color);
        return true;
    }
    return false;
}

pub noinline fn encodeNonuniform(
    output: *[16]u8,
    texels: *const [16][4]u8,
    valid: u16,
    effort: bc.Effort,
) void {
    @setFloatMode(.strict);
    if (effort == .fast) {
        // A full tile needs no masking in the range, projection or error reductions.
        const pair = if (valid == 0xffff) fastMode6(texels, 0xffff) else fastMode6(texels, valid);
        // Inlining the writer lets the compiler omit unused subsets and the second stream.
        const fitted = mode6Encoding(pair);
        @call(.always_inline, bc7.Encoding.writeMode, .{ &fitted, 6, output });
        return;
    }
    search(texels, valid, effort).write(output);
}

inline fn fastMode6(texels: *const [16][4]u8, valid: u16) Pair {
    const source = @call(.always_inline, SourceTile.init, .{texels});
    const bounds = source.bounds(valid);
    const low: Endpoint.Bytes = bounds[0];
    const high: Endpoint.Bytes = bounds[1];
    const span = @reduce(.Max, high - low);
    const included = texelLanes(valid);

    // In an exact fit spanning at least 25, the first and last interior colors are at least two
    // levels from the endpoints (4/64 of the span). Quantization moves each extreme by at most one,
    // so both endpoints must occur in the block. Their bytes determine the precision bits unless a
    // channel runs backwards. Only the range 0–1 can reverse because the nearest odd choice for
    // zero rounds up. Consider both precision bits at each end in these ambiguous cases.
    const at_zero: u4 = @bitCast(low == @as(Endpoint.Bytes, @splat(0)));
    const at_one: u4 = @bitCast(high == @as(Endpoint.Bytes, @splat(1)));
    const can_reverse = at_zero & at_one != 0;
    if (span < 25 or can_reverse) {
        const choices = [2][2][4]u8{ Endpoint.mode6Choices(low), Endpoint.mode6Choices(high) };
        var trial: EndpointTrial = .{
            .source = &source,
            .included = included,
            .selection = 0,
            .codes = choices,
            .colors = choices,
            .previous = null,
        };
        // An even endpoint stores alpha 254 instead of 255. An exact opaque fit would then use at
        // most half the palette. Its last weight is 30/64, too little to cover a span of four or
        // more even if quantization widens the range by one. Try both odd endpoints first and allow
        // up to one squared byte of error per component on average before searching on.
        if (low[3] == 255 and span >= 4) {
            const ends = [2][4]u8{ choices[0][1], choices[1][1] };
            const odd = score(&source, included, bc7.modes[6], 0, ends, ends);
            if (odd.error_sum <= 4 * @as(u32, @popCount(valid))) return odd;
            trial.previous = &odd;
            return trial.stopAtExactFit(bc7.modes[6]);
        }
        return trial.stopAtExactFit(bc7.modes[6]);
    }

    // The range endpoints combine channel extremes that may never occur together. If the sums of
    // the actual RGB values span less than about 15/16 of that range, try the principal line first.
    // This threshold only chooses the search order.
    if (valid == 0xffff and low[3] == 255) {
        const sums = source.components[0] + source.components[1] + source.components[2];
        const actual = @reduce(.Max, sums) - @reduce(.Min, sums);
        const possible = (@as(
            i16,
            high[0],
        ) + high[1] + high[2]) - (@as(i16, low[0]) + low[1] + low[2]);
        if (actual < possible - (possible >> 4)) return fitOpaqueLineFirst(&source, bounds);
    }

    // Keep the range fit within one squared byte per component.
    const range = scoreMode6Estimate(&source, included, bounds);
    if (range.error_sum <= 4 * @as(u32, @popCount(valid))) return range;

    // Constant opaque alpha contributes nothing to the projection.
    return if (low[3] == 255) fitMode6Axis(
        &source,
        valid,
        3,
        range,
    ) else fitMode6Axis(&source, valid, 4, range);
}

// Full opaque blocks only. Start with the projected endpoints so their error can rule out both
// other palettes. Visit the remaining pairs in reverse order and replace on ties to preserve the
// range-first result, including its early exit at one squared byte per component.
noinline fn fitOpaqueLineFirst(source: *const SourceTile, bounds: [2][4]u8) Pair {
    const included = texelLanes(0xffff);
    const geometry = SampleCovariance.init(source.texels, 0xffff, 3);
    const projection = projectSamples(source, 0xffff, 3, geometry);
    const line = scoreMode6Estimate(source, included, projection.lineEndpoints(geometry.mean));
    const range = mode6Endpoints(bounds);
    const extremes = mode6Endpoints(projection.extremes(source));

    // Rounding 48 RGB components by at most half a byte moves the block by at most sqrt(12). Expand
    // (sqrt(limit) + sqrt(12))², rounding 2*sqrt(12) up to 7 and allowing another 20 squared bytes
    // for floating-point error in the distance calculation.
    const range_threshold = 16 * 4;
    const limit: f32 = @floatFromInt(@max(range_threshold, line.error_sum));
    const cutoff = limit + 7 * @sqrt(limit) + 32;
    const try_range = geometry.rgbLineWithin(range, cutoff);
    const try_extremes = geometry.rgbLineWithin(extremes, cutoff);
    if (!try_range and !try_extremes) return line;

    var best = line;
    if (try_extremes) {
        const axis = score(source, included, bc7.modes[6], 0, extremes, extremes);
        if (axis.error_sum <= best.error_sum) best = axis;
    }
    if (try_range) {
        const trial = score(source, included, bc7.modes[6], 0, range, range);
        if (trial.error_sum <= range_threshold or trial.error_sum <= best.error_sum) return trial;
    }
    return best;
}

noinline fn fitMode6Axis(
    source: *const SourceTile,
    valid: u16,
    comptime channels: usize,
    range: Pair,
) Pair {
    const geometry = if (valid == 0xffff) SampleCovariance.init(
        source.texels,
        0xffff,
        channels,
    ) else SampleCovariance.init(source.texels, valid, channels);
    const projection = projectSamples(source, valid, channels, geometry);
    const included = texelLanes(valid);
    const extremes = projection.extremes(source);
    const ends = mode6Endpoints(extremes);
    var best = range;
    if (!std.meta.eql(ends, range.endpoints)) {
        const axis = score(source, included, bc7.modes[6], 0, ends, ends);
        if (axis.error_sum < best.error_sum) best = axis;
    }
    if (channels == 3 and best.error_sum != 0) {
        const line = scoreMode6Estimate(source, included, projection.lineEndpoints(geometry.mean));
        if (line.error_sum < best.error_sum) best = line;
    }
    return best;
}

inline fn scoreMode6Estimate(
    source: *const SourceTile,
    included: @Vector(16, bool),
    estimate: [2][4]u8,
) Pair {
    const endpoints = mode6Endpoints(estimate);
    return score(source, included, bc7.modes[6], 0, endpoints, endpoints);
}

fn mode6Endpoints(estimate: [2][4]u8) [2][4]u8 {
    var endpoints: [2][4]u8 = undefined;
    for (&endpoints, estimate) |*dst, values| {
        // Each channel of the opposite parity costs one squared byte. Prefer odd on ties so an
        // opaque endpoint keeps alpha 255.
        const color: Endpoint.Bytes = values;
        const odd = @reduce(.Add, color & @as(Endpoint.Bytes, @splat(1))) >= 2;
        dst.* = Endpoint.mode6Choices(color)[@intFromBool(odd)];
    }
    return endpoints;
}

fn uniformColor(texels: *const [16][4]u8, valid: u16) ?[4]u8 {
    const color = texels[@ctz(valid)];
    const samples: @Vector(16, u32) = @bitCast(texels.*);
    const selected: @Vector(16, u32) = @splat(@bitCast(color));
    const differences = @select(
        bool,
        texelLanes(valid),
        samples != selected,
        @as(@Vector(16, bool), @splat(false)),
    );
    return if (@reduce(.Or, differences)) null else color;
}

// Mode 6 stores all four channels in one palette.
fn mode6Encoding(pair: Pair) bc7.Encoding {
    var encoding: bc7.Encoding = .{ .mode = 6, .indices = pair.indices };
    encoding.endpoints[0..2].* = pair.endpoints;
    return encoding;
}

noinline fn search(texels: *const [16][4]u8, valid: u16, effort: bc.Effort) bc7.Encoding {
    const iterations: u8 = switch (effort) {
        .fast => unreachable,
        .balanced => 4,
        .refined => 8,
    };
    var source = SourceTile.init(texels);
    var tile_estimates: TileEstimates = .{ .texels = texels, .valid = valid };
    source.tile_estimates = &tile_estimates;
    var candidates: Search = .{
        .valid = valid,
        .iterations = iterations,
        .best = .{ .encoding = .{ .mode = 6 }, .error_sum = no_error_limit },
    };

    if (!candidates.fitSingleSubsetModes(&source, effort)) {
        // Only the presence masks need clearing. A full cache initializer also clears several
        // kilobytes of unused entries on every block.
        var palette_scores: PaletteScores = undefined;
        // Refined opaque partitions repeatedly offer the same palettes for the same source tile.
        if (effort == .refined and opaqueAlphaError(&source, valid) == 0) {
            palette_scores.used = 0;
            source.palette_scores = &palette_scores;
        }
        candidates.fitPartitions(&source, effort);
        source.palette_scores = null;
    }
    // Keep the fast opaque candidate without changing the cutoffs used to rank partitions.
    if (candidates.best.error_sum == 0) return candidates.best.encoding;
    if (tile_estimates.opaque_line) |ends| {
        // The RGB line bound allows 0.45 rounding error per component for eight colors. Mode 6
        // needs 0.475. Allow the extra distance across at most 48 RGB components before ruling out
        // its sixteen-color palette.
        const limit = candidates.best.error_sum;
        if (candidates.rgb_line_floor > mode6LineLimit(limit)) return candidates.best.encoding;
        const line = scoreMode6Estimate(&source, texelLanes(valid), ends);
        if (line.error_sum < limit) return mode6Encoding(line);
    }
    return candidates.best.encoding;
}

const no_error_limit = std.math.maxInt(u32);

const ModeOptions = struct {
    partition: u6 = 0,
    rotation: u2 = 0,
    selection: u1 = 0,
    scalar_refit_limit: u32 = no_error_limit,
    color_error_limit: u32 = no_error_limit,
    screen_second_region: bool = false,
    mode7_spacing: Mode7Spacing = .skip,
};

// A balanced mode 1 fit must be able to save more than one squared unit per remaining RGB
// component. Cap the margin at a quarter of the current error so an exact fit always gets through.
fn mode1Margin(limit: u32, remaining_texels: u32) u32 {
    return @min(limit / 4, 3 * remaining_texels);
}

const Search = struct {
    valid: u16,
    iterations: u8,
    best: Bc7Fit,
    rgb_line_floor: u32 = 0,
    squared_range: u32 = 0,

    // The caller sets the exclusive cutoff from the current error and tie precedence.
    fn consider(
        self: *Search,
        source: *const SourceTile,
        comptime mode: u3,
        options: ModeOptions,
        shared_seeds: ?*PartitionSeeds,
        floors: SubsetFloors,
        cached_subsets: ?*SubsetFits,
        error_limit: u32,
    ) bool {
        self.best = fit(
            source,
            self.valid,
            mode,
            options,
            self.iterations,
            shared_seeds,
            floors,
            error_limit,
            cached_subsets,
        ) orelse return false;
        return self.best.error_sum == 0;
    }

    // Return true when the block needs no partition search.
    fn fitSingleSubsetModes(self: *Search, source: *const SourceTile, effort: bc.Effort) bool {
        var joint_seeds = Seeds.init(source, self.valid);
        const bounds = joint_seeds.bounds;
        const spans = @as(@Vector(4, f32), bounds[1]) - @as(@Vector(4, f32), bounds[0]);
        const variable: u4 = @bitCast(spans != @as(@Vector(4, f32), @splat(0)));
        // A single varying channel already lies on a line. With two or more, a separate-channel fit
        // can rule out mode 6 before we score its sixteen-color palettes.
        const check_joint_floor = @popCount(variable) >= 2;
        if (!check_joint_floor and self.fitJointPalette(source, &joint_seeds)) return true;

        const floors_by_rotation = singleSubsetErrorFloors(source, self.valid, check_joint_floor);
        self.rgb_line_floor = floors_by_rotation.color[0];
        const defer_joint = floors_by_rotation.joint != 0;
        if (check_joint_floor and !defer_joint) {
            if (self.fitJointPalette(source, &joint_seeds)) return true;
        }
        const preferred = preferredRotation(floors_by_rotation.color, spans, self.valid);
        const full_opaque = self.valid == 0xffff and bounds[0][3] == 255;
        const balanced_opaque = full_opaque and effort == .balanced;
        const squared_range = @reduce(.Add, spans * spans);
        self.squared_range = @intFromFloat(squared_range);
        const policy = RotationPolicy.init(
            balanced_opaque,
            bounds,
            variable,
            self.rgb_line_floor,
            squared_range,
        );
        const four_levels = FourLevelBounds.init(source, bounds, full_opaque, self.best.error_sum);
        for (0..4) |step| {
            // Try the lowest estimated rotation first. A joint palette still wins equal errors.
            if (step == 1 and defer_joint and floors_by_rotation.joint <= self.best.error_sum) {
                if (self.fitJointPalette(source, &joint_seeds)) return true;
            }
            const rotation: u2 = @intCast(
                if (step == 0) preferred else step - @intFromBool(step <= preferred),
            );
            const color_floor = floors_by_rotation.color[rotation];
            if (rotation == 0 and policy.skip_unrotated) continue;
            // Each rotation can try three palette layouts. Screen them against the error on entry
            // so one improvement cannot compound the margin for the remaining layouts.
            const entry_limit = self.rotationErrorLimit(rotation);
            const trial_limit = policy.trialLimit(step, entry_limit, self.best.encoding.mode);
            if (color_floor >= trial_limit) continue;
            const scalar_channel = separate_channels[rotation];
            const scalar = four_levels.channels[scalar_channel];
            const colors = four_levels.total.subtract(scalar);
            const scalar_floor = scalar.general;
            const four_level_color_floor = @max(
                floors_by_rotation.four_colors[rotation],
                colors.general,
            );
            if (four_level_color_floor >= trial_limit and color_floor + scalar_floor >= trial_limit)
                continue;
            // The trial margin already favors the preferred rotation. Check the tighter spacing and
            // group bounds against the actual cutoff so they only remove fits that cannot win.
            const scalar_minimum = scalar.groups;
            const group_color_floor = colors.groups;
            const color_spacing = @max(four_level_color_floor, colors.with_spacing);
            const minimum_color_error = @max(color_spacing, group_color_floor);
            if (minimum_color_error >= entry_limit and color_floor + scalar_minimum >= entry_limit)
                continue;

            var rotated = source.*;
            rotated.rotate(rotation);
            var rotated_bounds = bounds;
            if (rotation != 0) {
                for (&rotated_bounds) |*endpoint|
                    std.mem.swap(f32, &endpoint[rotation - 1], &endpoint[3]);
            }
            // Constant alpha adds no variance on a full opaque block. Without a rotation the RGB
            // projection therefore picks the same extreme texels as mode 6.
            const color_seeds: Seeds = if (rotation == 0 and full_opaque) joint_seeds else .{
                .bounds = rotated_bounds,
            };
            var seeds: PartitionSeeds = .{ .subsets = .{ color_seeds, null, null } };
            // Mode 4 gives eight entries to one stream and four to the other. Only its four-entry
            // color stream uses five-bit endpoints.
            const mode4_color_floor = @max(four_level_color_floor, colors.mode4_color);
            const mode4_limit = policy.mode4Limit(entry_limit, trial_limit);
            // The preferred rotation runs out of order. Earlier rotations can still win a tie.
            const exact_is_final = step != 0 or preferred == 0;
            for (0..2) |index| {
                const color = if (index == 0) mode4_color_floor else color_floor;
                const scalar_cost = if (index == 0) 0 else scalar_floor;
                if (color + scalar_cost >= mode4_limit) continue;
                const required_color = if (index == 0) @max(color, color_spacing) else color;
                const required_scalar = if (index == 0) 0 else scalar_minimum;
                if (self.fitSeparatePalettes(
                    &rotated,
                    4,
                    .{ .rotation = rotation, .selection = @intCast(index) },
                    &seeds,
                    .{
                        .color = required_color,
                        .groups = if (index == 0) group_color_floor else 0,
                        .scalar = required_scalar,
                    },
                    balanced_opaque,
                ) and exact_is_final) return true;
            }
            // Mode 5 gives four entries to both streams.
            if (four_level_color_floor + scalar_floor >= trial_limit) continue;
            if (self.fitSeparatePalettes(
                &rotated,
                5,
                .{ .rotation = rotation },
                &seeds,
                .{ .color = color_spacing, .groups = group_color_floor, .scalar = scalar_minimum },
                balanced_opaque,
            ) and exact_is_final) return true;
        }

        const error_sum = self.best.error_sum;
        if (error_sum == 0) return true;
        // At this error level, balanced effort can only improve the block with mode 1 or 7. The
        // optional mode 0 trial requires at least 64 squared units per texel. Check both remaining
        // modes before ranking any partitions.
        if (!balanced_opaque or error_sum > 16 * 4) return false;
        if (error_sum <= fullContrastErrorFloor(source)) return true;
        if (error_sum > mode1ConstantError(bounds)) return false;
        return error_sum <= OpaqueMode7Floor.blockError(source, self.valid);
    }

    fn fitJointPalette(self: *Search, source: *const SourceTile, seeds: *Seeds) bool {
        const pair = fitPair(source, self.valid, 6, .{}, self.iterations, seeds, no_error_limit).?;
        // Mode 6 takes precedence over separate-channel palettes at equal error.
        if (pair.error_sum > self.best.error_sum) return false;
        self.best = .{ .encoding = mode6Encoding(pair), .error_sum = pair.error_sum };
        return pair.error_sum == 0;
    }

    fn fitSeparatePalettes(
        self: *Search,
        source: *const SourceTile,
        comptime mode: u3,
        layout: ModeOptions,
        seeds: *PartitionSeeds,
        bounds: SeparatePaletteFloors,
        balanced_opaque: bool,
    ) bool {
        const cutoff = self.rotationErrorLimit(layout.rotation);
        const minimum_color_error = @max(bounds.groups, bounds.color);
        if (minimum_color_error + bounds.scalar >= cutoff) return false;

        // When mode 6 leads, skip large scalar errors that would have to fall by more than two
        // thirds. Use the spacing estimate here. The tighter group bound above can rule out
        // impossible fits, but applying the same margin to it also loses useful scalar refits.
        var options = layout;
        options.color_error_limit = cutoff - bounds.scalar;
        const screen = balanced_opaque and self.best.encoding.mode == 6 and bounds.color > 0;
        if (screen and cutoff > 16 * 8) {
            // The initial cutoff is unlimited if the joint palette has been deferred.
            options.scalar_refit_limit = 3 *| (cutoff - bounds.color);
        }
        const floors: SubsetFloors = .{ .errors = .{ minimum_color_error, 0, 0 } };
        return self.consider(source, mode, options, seeds, floors, null, cutoff);
    }

    fn rotationErrorLimit(self: *const Search, rotation: u2) u32 {
        const best = self.best.encoding;
        // Only a rotation that originally came earlier can replace an equal-error fit.
        const earlier = best.mode != 6 and rotation < best.rotation;
        return self.best.error_sum + @intFromBool(earlier);
    }

    fn fitPartitions(self: *Search, source: *const SourceTile, effort: bc.Effort) void {
        // RGB-only modes reconstruct alpha as 255. Its error alone can rule out the family.
        const alpha_error = opaqueAlphaError(source, self.valid);
        const consider_rgb = alpha_error < self.best.error_sum;
        const share_opaque_seeds = consider_rgb and alpha_error == 0;
        const count: usize = if (effort == .refined) 16 else 4;
        const texel_count: u32 = @popCount(self.valid);
        const sums = SubsetSums.init(source);
        // Opaque alpha contributes the same amount to every shape's rank.
        const two_subsets = if (share_opaque_seeds) rankPartitions(
            &sums,
            self.valid,
            2,
            count,
            true,
            .rgb,
        ) else rankPartitions(&sums, self.valid, 2, count, consider_rgb, .rgba);
        const balanced_opaque = effort == .balanced and share_opaque_seeds and self.valid == 0xffff;
        // If one eight-color RGB line cannot beat the current fit, check each split even on
        // low-error blocks. Only the bounds for its two regions can rule out the split.
        const check_all = balanced_opaque and self.rgb_line_floor >= self.best.error_sum;
        const separate = self.best.encoding.mode != 6;
        const minimum_per_texel: u32 = if (!consider_rgb and separate) 2 else PartitionLineBounds
            .minimum_error_per_texel;
        var bounds: PartitionLineBounds = .{
            .source = source,
            .sums = &sums,
            .valid = self.valid,
            .opaque_alpha_error = alpha_error,
            .minimum_error = if (check_all) 0 else texel_count * minimum_per_texel,
        };
        const screen = if (balanced_opaque) Mode1Screen.init(
            source,
            two_subsets.rgb[0..4],
            self.best.error_sum,
            self.squared_range,
        ) else null;
        // Each new fit can only lower the error. Below the cutoff no split will need a bound. When
        // channel conflicts can rule out shapes, wait until each is visited. Otherwise most splits
        // need bounds, so evaluate all eight regions together on wide targets.
        const lanes = std.simd.suggestVectorLength(f64) orelse 1;
        const use_bounds = self.best.error_sum >= bounds.minimum_error;
        if (lanes >= 8 and balanced_opaque and use_bounds and screen == null) {
            bounds.prepareShortlist(two_subsets.rgb[0..4]);
        }

        // A small improvement can still matter on a smooth gradient. Keep both region fits when a
        // single RGB line could reproduce the tile exactly.
        const screen_second_region = balanced_opaque and self.rgb_line_floor > 0;
        var rgb_seeds: [16]PartitionSeeds = undefined;
        var visited: VisiblePartitions = .{};
        if (consider_rgb) {
            for (two_subsets.rgb[0..count], 0..) |partition, index| {
                const shared = if (effort == .refined or share_opaque_seeds) seeds: {
                    rgb_seeds[index] = .{};
                    break :seeds &rgb_seeds[index];
                } else null;
                // Mode 7 can still visit this partition, so initialize its seed cache first.
                if (screen) |policy| {
                    if (policy.skip(index, self.best.error_sum)) continue;
                }
                if (self.considerPartition(
                    1,
                    .{ .partition = partition, .screen_second_region = screen_second_region },
                    shared,
                    &bounds,
                    &visited,
                    null,
                    self.best.error_sum,
                )) return;
            }
        }
        // On a full opaque tile, mode 7 uses the same four shapes and line bounds as mode 1. When
        // none can win, spend the unused fits on one three-region palette if the remaining squared
        // error averages at least 64 per texel.
        if (balanced_opaque and self.best.error_sum >= 16 * 64 and !bounds.canFitMode7(
            two_subsets.rgb[0..count],
            self.best.error_sum,
        )) {
            self.tryThirdRegion(&bounds, two_subsets.rgb[0]);
            return;
        }
        visited.count = 0;
        const maximum_mode7_floor = texel_count * OpaqueMode7Floor.maximum_texel_error;
        const mode7_floor = if (share_opaque_seeds and self.best.error_sum <= maximum_mode7_floor)
            OpaqueMode7Floor.blockError(
                source,
                self.valid,
            )
        else
            0;
        const shapes = if (balanced_opaque) opaqueMode7Shapes(
            source,
            &sums,
            two_subsets.rgb[0],
            mode7_floor,
            self.best.error_sum,
        ) else Mode7Shapes.all;
        if (shapes == .none) return;
        // Save the mode 1 winner before a mode 7 trial can replace it.
        const best = self.best.encoding;
        const rgb_split = if (best.mode == 1) best.partition else two_subsets.rgb[0];
        // Check pairs only on low-error blocks where a few mismatches can exhaust the budget.
        const check_pairs = balanced_opaque and self.best.error_sum <= 64;
        const pair_floors = if (check_pairs) OpaqueMode7Floor.partitionErrors(
            source,
            two_subsets.rgba[0..4],
        ) else @as([4]u16, @splat(0));
        for (two_subsets.rgba[0..count], 0..) |partition, index| {
            if (self.best.error_sum <= mode7_floor) break;
            if (shapes == .leading_and_rgb and index != 0 and partition != rgb_split) continue;
            if (effort == .balanced and self.best.error_sum <= pair_floors[index]) continue;
            // Constant alpha adds no covariance, so mode 7 can use mode 1's endpoint estimates.
            const shared = if (share_opaque_seeds) &rgb_seeds[index] else null;
            // When the tile lies near one RGB line, check whether the channels agree on selector
            // spacing. On distinct lines, one outlier can shift a region's range enough to make a
            // good palette look poor.
            const near_line = self.rgb_line_floor <= 2 * self.best.error_sum;
            const spacing: Mode7Spacing = if (near_line) .shared else .independent;
            if (self.considerPartition(
                7,
                .{
                    .partition = partition,
                    .mode7_spacing = if (balanced_opaque) spacing else .skip,
                },
                shared,
                &bounds,
                &visited,
                null,
                self.best.error_sum,
            )) return;
        }
        if (effort == .refined and consider_rgb) {
            self.fitRefinedPartitions(&bounds, &two_subsets.rgb, &rgb_seeds);
        }
    }

    const mode0_shapes: [16]u6 = std.simd.iota(u6, 16);

    noinline fn tryThirdRegion(self: *Search, bounds: *PartitionLineBounds, best_split: u6) void {
        // A split that explains several times the remaining error suggests distinct regions. Above
        // 256 squared units per texel, require stronger separation to avoid searching three-region
        // shapes on noise.
        const separation: u32 = if (self.best.error_sum <= 16 * 256) 4 else 16;
        if (!TwoSubsetRank.explainsAtLeast(
            bounds.sums,
            best_split,
            separation * self.best.error_sum,
        )) return;
        const index = bounds.lowestFloorIndex(0, &mode0_shapes, self.best.error_sum);
        var visited: VisiblePartitions = .{};
        _ = self.considerPartition(
            0,
            .{ .partition = mode0_shapes[index] },
            null,
            bounds,
            &visited,
            null,
            self.best.error_sum,
        );
    }

    noinline fn fitRefinedPartitions(
        self: *Search,
        bounds: *PartitionLineBounds,
        rgb_shapes: *const [16]u6,
        rgb_seeds: *[16]PartitionSeeds,
    ) void {
        var subset_seeds: SharedSubsetSeeds = undefined;
        subset_seeds.used = 0;
        const subset_seed_cache = if (self.valid == 0xffff) &subset_seeds else null;
        if (self.fitThreeSubsetMode(0, &mode0_shapes, bounds, subset_seed_cache)) return;
        const three_subsets = rankPartitions(bounds.sums, self.valid, 3, 16, true, .rgb);
        if (self.fitThreeSubsetMode(2, &three_subsets.rgb, bounds, subset_seed_cache)) return;
        var visited: VisiblePartitions = .{};
        for (rgb_shapes, rgb_seeds) |partition, *shared| {
            if (self.considerPartition(
                3,
                .{ .partition = partition },
                shared,
                bounds,
                &visited,
                null,
                self.best.error_sum,
            )) return;
        }
    }

    fn fitThreeSubsetMode(
        self: *Search,
        comptime mode: u3,
        shapes: []const u6,
        bounds: *PartitionLineBounds,
        shared_seeds: ?*SharedSubsetSeeds,
    ) bool {
        var cached_subsets: SubsetFits = undefined;
        cached_subsets.used = 0;
        cached_subsets.shared_seeds = shared_seeds;
        var visited: VisiblePartitions = .{};
        // Mode 0 starts in wire order. On a high-error tile, try the shape with the lowest line
        // floor first so it can lower the cutoff for the remaining shapes.
        const promote = mode == 0 and self.valid == 0xffff and self.best.error_sum >= 4 * bounds
            .minimum_error;
        const first = if (promote) bounds.lowestFloorIndex(
            mode,
            shapes,
            self.best.error_sum,
        ) else 0;
        const preferred = shapes[first];
        if (first != 0) {
            _ = self.considerPartition(
                mode,
                .{ .partition = preferred },
                null,
                bounds,
                &visited,
                &cached_subsets,
                self.best.error_sum,
            );
        }
        for (shapes, 0..) |shape, rank| {
            if (first != 0 and rank == first) continue;
            // An earlier ranked shape still has precedence when it ties the preferred fit.
            const winner = self.best.encoding;
            const wins_tie = rank < first and winner.mode == mode and winner.partition == preferred;
            const limit = self.best.error_sum + @intFromBool(wins_tie);
            if (limit == 0 or self.considerPartition(
                mode,
                .{ .partition = shape },
                null,
                bounds,
                &visited,
                &cached_subsets,
                limit,
            )) return true;
        }
        return false;
    }

    fn considerPartition(
        self: *Search,
        comptime mode: u3,
        options: ModeOptions,
        shared_seeds: ?*PartitionSeeds,
        bounds: *PartitionLineBounds,
        visited: *VisiblePartitions,
        cached_subsets: ?*SubsetFits,
        error_limit: u32,
    ) bool {
        const partition = options.partition;
        const mode_info = bc7.modes[mode];
        if (self.valid != 0xffff and !visited.add(mode_info.subsets, partition, self.valid)) {
            return false;
        }
        const floors = bounds.floorsBelowLimit(mode_info, options, error_limit) orelse return false;
        return self.consider(
            bounds.source,
            mode,
            options,
            shared_seeds,
            floors,
            cached_subsets,
            error_limit,
        );
    }
};

// A clipped tile can give different shapes the same visible members. Preserve their ranked order
// and fit the first shape. Anchors only orient the already fitted palettes.
const VisiblePartitions = struct {
    keys: [16]u32 = undefined,
    count: usize = 0,

    fn add(self: *VisiblePartitions, comptime subsets: u2, shape: u6, valid: u16) bool {
        const masks = (comptime partitionMasks(subsets))[shape];
        const first = @as(u32, valid & masks[0]);
        const key = if (subsets == 2) first else first | (@as(u32, valid & masks[1]) << 16);
        for (self.keys[0..self.count]) |prior| {
            if (prior == key) return false;
        }
        self.keys[self.count] = key;
        self.count += 1;
        return true;
    }
};

const Pair = struct { endpoints: [2][4]u8, indices: [2][16]u8, error_sum: u32 };

const SourceTile = struct {
    // The texels stay in RGBA order. The component vectors follow the active rotation.
    texels: *const [16][4]u8,
    components: [4]ComponentVector,
    palette_scores: ?*PaletteScores = null,
    tile_estimates: ?*TileEstimates = null,
    rotation: u2 = 0,

    fn init(texels: *const [16][4]u8) SourceTile {
        var components: [4][16]i16 = undefined;
        for (texels, 0..) |pixel, index| {
            for (0..4) |channel| components[channel][index] = pixel[channel];
        }
        return .{
            .texels = texels,
            .components = .{ components[0], components[1], components[2], components[3] },
        };
    }

    fn bounds(self: *const SourceTile, valid: u16) [2][4]u8 {
        if (valid == 0) return @splat(@splat(0));

        const values = self.rgbaBounds(valid);
        return .{ self.inChannelOrder(values[0]), self.inChannelOrder(values[1]) };
    }

    inline fn rgbaBounds(self: *const SourceTile, valid: u16) [2][4]u8 {
        std.debug.assert(valid != 0);
        // Mask whole texels, then compare the four channels in parallel. Reduce the rows to one row
        // of column extremes, then the columns to one RGBA color.
        const Pixels = @Vector(16, u32);
        const pixels: Pixels = @bitCast(self.texels.*);
        const included = texelLanes(valid);
        const Rows = [4]@Vector(16, u8);
        const white: Pixels = @splat(0xffffffff);
        const black: Pixels = @splat(0);
        const lower: Rows = @bitCast(@select(u32, included, pixels, white));
        const upper: Rows = @bitCast(@select(u32, included, pixels, black));
        const Columns = [4]@Vector(4, u8);
        const low: Columns = @bitCast(@min(lower[0], lower[1], lower[2], lower[3]));
        const high: Columns = @bitCast(@max(upper[0], upper[1], upper[2], upper[3]));
        return .{ @min(low[0], low[1], low[2], low[3]), @max(high[0], high[1], high[2], high[3]) };
    }

    // Swap one color channel with alpha on the caller's copy. Keep the texels in RGBA order so
    // every rotation can share the same covariance matrix.
    fn rotate(self: *SourceTile, rotation: u2) void {
        std.debug.assert(self.rotation == 0);
        if (rotation == 0) return;
        std.mem.swap(ComponentVector, &self.components[rotation - 1], &self.components[3]);
        self.rotation = rotation;
    }

    fn inChannelOrder(self: *const SourceTile, rgba: [4]u8) [4]u8 {
        var pixel = rgba;
        if (self.rotation != 0) std.mem.swap(u8, &pixel[self.rotation - 1], &pixel[3]);
        return pixel;
    }
};

// Modes 4 and 5 give one channel its own selectors. Only balanced effort on a full opaque tile
// trades small potential improvements for fewer fits. The other searches use the actual cutoff.
const RotationPolicy = struct {
    balanced_opaque: bool,
    skip_unrotated: bool,
    favor_precision: bool,
    minimum_gain: u32,
    squared_range: f32,

    inline fn init(
        balanced_opaque: bool,
        bounds: [2][4]f32,
        variable: u4,
        rgb_line_floor: u32,
        squared_range: f32,
    ) RotationPolicy {
        // With constant alpha the unrotated layout spends its second stream on one value. Shorter
        // RGB palettes can still align better with a nearly linear gradient.
        const line_floor: f32 = @floatFromInt(rgb_line_floor);
        const skip_unrotated = balanced_opaque and line_floor > squared_range / 128;
        // On a narrow gradient mode 5's seven-bit endpoints can matter more than mode 4's extra
        // levels. Both represent 0 and 255 exactly, so keep both near saturation.
        const narrow = balanced_opaque and squared_range <= 64 * 64;
        const favor_precision = narrow and !hasSaturatedEndpoints(bounds);
        // When all three RGB channels vary off a line, require a larger gain unless the tile is
        // nearly flat and a few squared units account for most of the error.
        const off_line = variable == 0b0111 and line_floor > 0;
        const minimum_gain: u32 = if (favor_precision and off_line and squared_range >= 4 * 4)
            14
        else
            0;
        return .{
            .balanced_opaque = balanced_opaque,
            .skip_unrotated = skip_unrotated,
            .favor_precision = favor_precision,
            .minimum_gain = minimum_gain,
            .squared_range = squared_range,
        };
    }

    inline fn trialLimit(self: RotationPolicy, step: usize, entry_limit: u32, best_mode: u3) u32 {
        // When a single RGB line fits poorly but the current palette already fits well relative to
        // the color range, require more improvement from later rotations.
        const error_at_entry: f32 = @floatFromInt(entry_limit);
        const low_error = error_at_entry <= self.squared_range / 8;
        const good_fit = self.skip_unrotated and step != 0 and low_error;
        // If separating one channel already helped, an outlier can change which channel wins.
        const cap: u32 = if (best_mode == 6) 16 * 24 else 16 * 8;
        const usual_margin = if (self.balanced_opaque) @min(entry_limit / 4, 64) else 0;
        const margin = if (good_fit) @min(3 * entry_limit / 4, cap) else usual_margin;
        // Keep a positive limit so an exact fit always gets a trial.
        return @max(1, entry_limit -| @max(margin, self.minimum_gain));
    }

    inline fn mode4Limit(self: RotationPolicy, entry_limit: u32, trial_limit: u32) u32 {
        // At eight squared units per texel or less, try mode 4 only if an exact fit is possible.
        return if (self.favor_precision and entry_limit <= 16 * 8) 1 else trial_limit;
    }

    fn hasSaturatedEndpoints(bounds: [2][4]f32) bool {
        const Channels = @Vector(8, f32);
        const endpoints: Channels = @bitCast(bounds);
        const zero: u8 = @bitCast(endpoints == @as(Channels, @splat(0)));
        const full: u8 = @bitCast(endpoints == @as(Channels, @splat(255)));
        // Ignore alpha in both RGBA endpoints. A channel fixed at 0 or 255 counts twice.
        return @popCount((zero | full) & 0x77) >= 2;
    }
};

const SeparatePaletteFloors = struct {
    color: u32,
    // A tighter color bound for rejecting impossible fits. The scalar refit margin uses the spacing
    // bound alone so promising refits can still recover.
    groups: u32,
    scalar: u32,
};

// Measure each RGB channel once. Subtract the separately indexed channel from the total to bound
// the other three channels for each rotation.
const FourLevelBounds = struct {
    channels: [4]FourLevelFloors = @splat(.{}),
    total: FourLevelFloors = .{},

    inline fn init(
        source: *const SourceTile,
        bounds: [2][4]f32,
        full_opaque: bool,
        best_error: u32,
    ) FourLevelBounds {
        var result: FourLevelBounds = .{};
        // Sorting pays off on opaque blocks with a tight incumbent.
        if (full_opaque and best_error <= 16 * 256) {
            var channels: ChannelSamples = undefined;
            inline for (0..3) |i| channels[i] = @intCast(source.components[i]);
            channels[3] = @splat(0);
            const ordered = sortChannels(channels);
            inline for (0..3) |channel| {
                const span = bounds[1][channel] - bounds[0][channel];
                if (span != 0) {
                    result.channels[channel] = sortedChannelFloors(ordered[channel], span);
                }
                result.total = result.total.add(result.channels[channel]);
            }
        }
        return result;
    }
};

const FourLevelFloors = struct {
    general: u32 = 0,
    mode4_color: u32 = 0,
    with_spacing: u32 = 0,
    groups: u32 = 0,

    inline fn add(a: FourLevelFloors, b: FourLevelFloors) FourLevelFloors {
        return .{
            .general = a.general + b.general,
            .mode4_color = a.mode4_color + b.mode4_color,
            .with_spacing = a.with_spacing + b.with_spacing,
            .groups = a.groups + b.groups,
        };
    }

    inline fn subtract(a: FourLevelFloors, b: FourLevelFloors) FourLevelFloors {
        return .{
            .general = a.general - b.general,
            .mode4_color = a.mode4_color - b.mode4_color,
            .with_spacing = a.with_spacing - b.with_spacing,
            .groups = a.groups - b.groups,
        };
    }
};

// Pack the channels into a single register when it holds all 64 bytes. Otherwise keep the component
// width used by the error calculations to avoid narrowing and widening.
const SortSample = if ((std.simd.suggestVectorLength(u8) orelse 1) >= 64) u8 else i16;
const ChannelSamples = [4]@Vector(16, SortSample);

fn sortChannels(channels: ChannelSamples) ChannelSamples {
    // Merge sorted runs in all channels at once. Comparing the first run with the reverse of the
    // second gives a bitonic merge. Later steps halve the comparison distance. Every partner stays
    // within the same sixteen-sample channel.
    var values: @Vector(64, SortSample) = @bitCast(channels);
    inline for (1..5) |level| {
        const group = 1 << level;
        inline for (0..level) |step| {
            const gap = 1 << (level - step - 1);
            const pairs, const ascending = comptime pattern: {
                var partners: [64]i32 = undefined;
                var keep_min: [64]bool = undefined;
                for (0..64) |i| {
                    partners[i] = @intCast(i ^ (if (step == 0) group - 1 else gap));
                    keep_min[i] = i & gap == 0;
                }
                break :pattern .{ partners, keep_min };
            };
            const other = @shuffle(SortSample, values, undefined, pairs);
            values = @select(SortSample, ascending, @min(values, other), @max(values, other));
        }
    }
    return @bitCast(values);
}

noinline fn sortedChannelFloors(sorted: ComponentVector, span: f32) FourLevelFloors {
    // Check adjacent samples and also split the sorted list into even and odd positions. The longer
    // gaps in the second check expose error on gradual ramps. Both checks use the same samples, so
    // only the larger bound counts.
    const threshold: u16 = @max(1, @as(u16, @intFromFloat(span)) >> 3);
    const gap_floor = @max(
        gapErrorFloor(sorted, threshold, 1),
        gapErrorFloor(sorted, threshold, 2),
    );
    const general = @max(gap_floor, FourLevelCosts.minimum(sorted, false));
    const spacing = @max(general, spacingErrorFloor(sorted));
    return .{
        .general = general,
        .with_spacing = spacing,
        // Wide ramps can have many small gaps. Check complete groups on these channels.
        .groups = if (span >= 64) @max(spacing, fourGroupErrorFloor(sorted)) else spacing,
        .mode4_color = @max(general, FourLevelCosts.minimum(sorted, true)),
    };
}

// Nearest palette entries divide each sorted sequence into at most four contiguous groups. For two
// samples a distance d apart, the best shared integer value costs ceil(d² / 2). The two extremes of
// a group alone cover the sum of these bounds on its consecutive gaps. Combining positive gaps a
// and b adds a*b to the unrounded cost, enough to cover both rounding steps.
inline fn gapErrorFloor(sorted: ComponentVector, threshold: u16, comptime stride: u16) u16 {
    const next = @shuffle(i16, sorted, undefined, mask: {
        var indices: [16]i32 = undefined;
        for (0..16) |i| indices[i] = @intCast(if (i + stride < 16) i + stride else i);
        break :mask indices;
    });
    const Gaps = @Vector(16, u16);
    const gaps: Gaps = @intCast(next - sorted);
    // Cap each gap so removing three capped costs per sequence covers every possible boundary. The
    // cap is at most 31, so even the sum of all sixteen lanes fits in u16.
    const capped = @min(gaps, @as(Gaps, @splat(threshold)));
    const errors = (capped * capped + @as(Gaps, @splat(1))) >> @splat(1);
    const limit = (threshold * threshold + 1) / 2;
    return @reduce(.Add, errors) -| 3 * stride * limit;
}

// Take one sample from each quarter of the sorted channel, just as the lookup tables do below. Wide
// gaps can fall outside the tables. Even when four distinct values fit in four slots, the palette
// may be unable to reproduce their spacing.
inline fn spacingErrorFloor(sorted: ComponentVector) u32 {
    const Samples = @Vector(8, i16);
    const Distances = @Vector(8, u16);
    const low = @shuffle(i16, sorted, undefined, @Vector(8, i32){ 0, 1, 2, 3, 0, 1, 2, 3 });
    const high = @shuffle(
        i16,
        sorted,
        undefined,
        @Vector(8, i32){ 12, 13, 14, 15, 12, 13, 14, 15 },
    );
    const inner = @shuffle(i16, sorted, undefined, @Vector(8, i32){ 4, 5, 6, 7, 8, 9, 10, 11 });
    const span = high - low;
    const edge = @min(inner - low, high - inner);

    // Nearest entries stay in sorted order. With both palette endpoints present, an interior entry
    // lies within one of the rounded 21/64 step. Three consecutive entries can instead put it
    // within two of the midpoint. With fewer entries every sample is an extreme.
    const weight: Samples = @splat(@intCast(bptc.weight(2, 1)));
    const step = (span * weight + @as(Samples, @splat(32))) >> @splat(6);
    const distance: Distances = @min(
        @as(Distances, @intCast(edge)),
        @abs(edge - step) -| @as(Distances, @splat(1)),
        @abs(edge - (span >> @splat(1))) -| @as(Distances, @splat(2)),
    );

    // Moving either extreme by at most e moves each predicted entry by at most e. The two residuals
    // therefore cost at most (a + e)² + (b + e)² <= 3(a² + b² + e²), where a and b are the inner
    // samples' absolute errors and e is the larger error at the extremes. Either residual alone
    // also gives (a + e)² <= 2(a² + e²). Take the tighter bound for each group and round up to
    // whole units of squared error. The largest gap between predicted entries is 84, so even eight
    // squared distances of 42 fit in u16.
    const Groups = @Vector(4, u16);
    const squares: [2]Groups = @bitCast(distance * distance);
    const first, const second = squares;
    const both = (first + second + @as(Groups, @splat(2))) / @as(Groups, @splat(3));
    const either = (@max(first, second) + @as(Groups, @splat(1))) >> @splat(1);
    return @reduce(.Add, @max(both, either));
}

// Four palette entries divide a sorted sequence into at most four contiguous groups. Allow the even
// and odd ranks to use independent groups. A shared palette cannot cost less than their sum.
inline fn fourGroupErrorFloor(sorted: ComponentVector) u32 {
    // Read both sequences from both ends. Each vector holds the even and odd ranks in forward order
    // followed by the same two ranks in reverse. Two groups at one end can use at most six samples,
    // since the other two groups need at least one each. Allowing more groups cannot increase the
    // minimum error.
    const Ranks = @Vector(4, i16);
    const Costs = @Vector(4, u16);
    var ranks: [6]Ranks = undefined;
    inline for (&ranks, 0..) |*values, i| {
        const j = 2 * i;
        values.* = @shuffle(i16, sorted, undefined, [4]i32{ j, j + 1, 14 - j, 15 - j });
    }

    // For each prefix length, try every cut between two groups. The two extremes of each group
    // alone cost at least ceil(gap² / 2) when reconstructed by one integer value.
    var best: [7]Costs = undefined;
    inline for (3..7) |length| {
        var least: Costs = @splat(std.math.maxInt(u16));
        inline for (1..length) |cut| {
            const left = groupErrorFloor(ranks[0], ranks[cut - 1]);
            const right = groupErrorFloor(ranks[cut], ranks[length - 1]);
            least = @min(least, left +| right);
        }
        best[length] = least;
    }
    // Combine complementary prefixes. A two-sample prefix costs zero. Reading from both directions
    // covers 2+6, 3+5, 4+4, 5+3 and 6+2. Saturation only weakens the bound.
    const reverse = [4]i32{ 2, 3, 0, 1 };
    const costs = @min(
        best[6],
        best[3] +| @shuffle(u16, best[5], undefined, reverse),
        best[4] +| @shuffle(u16, best[4], undefined, reverse),
    );
    const either = @min(costs, @shuffle(u16, costs, undefined, reverse));
    return @as(u32, either[0]) + either[1];
}

inline fn groupErrorFloor(first: @Vector(4, i16), last: @Vector(4, i16)) @Vector(4, u16) {
    const gap = @abs(last - first);
    return (gap * gap + @as(@Vector(4, u16), @splat(1))) >> @splat(1);
}

// Give each group of four samples its own palette. This can only reduce the error. The general
// table permits any byte endpoints. Mode 4's four-color palette can use only five-bit codes.
const FourLevelCosts = struct {
    const general = build(8, 1);
    const mode4_color = build(5, 33);

    inline fn minimum(sorted: ComponentVector, comptime mode4: bool) u32 {
        // Take one sample from each quarter of the sorted channel. Each lane now holds a different
        // group whose first value and three successive gaps identify its table entry.
        const Lanes = @Vector(4, u16);
        const quarters: [4]Lanes = @bitCast(sorted);
        const a = quarters[1] - quarters[0];
        const b = quarters[2] - quarters[1];
        const c = quarters[3] - quarters[2];
        const row = if (mode4) quarters[0] % @as(Lanes, @splat(33)) else @as(Lanes, @splat(0));
        const indices = (row << @splat(9)) | (a << @splat(6)) | (b << @splat(3)) | c;
        // Each gap has three bits. Wider groups fall back to entry zero, an exact constant.
        const keys = @select(
            u16,
            (a | b | c) < @as(Lanes, @splat(8)),
            indices,
            @as(Lanes, @splat(0)),
        );
        const costs = if (mode4) &mode4_color else &general;
        var sum: u32 = 0;
        inline for (0..4) |i| sum += costs[keys[i]];
        return sum;
    }

    fn build(comptime bits: u4, comptime period: usize) [period * 512]u8 {
        @setEvalBranchQuota(2_000_000);
        var costs: [period * 512]u8 = @splat(4);
        // Allow every constant reconstruction. Beyond a span of 36, adjacent levels differ by at
        // least 12. To cover a sample gap of at most seven, at least one sample would have to miss
        // by two or more, which already costs four squared units.
        for (0..period) |value|
            record(&costs, &.{@intCast(value)}, .{});
        // Shifting both five-bit codes by four shifts every level by 33. Byte endpoints can shift
        // by one. Only the first period of starting codes is needed.
        const starts = if (bits == 5) 4 else 1;
        for (0..starts) |i| {
            const first = bc7.expand(@intCast(i), bits);
            for (i + 1..1 << bits) |j| {
                const last = bc7.expand(@intCast(j), bits);
                if (last - first > 36) break;
                var palette: [4]i16 = undefined;
                for (&palette, bptc.interpolationWeights(2)) |*level, weight| {
                    level.* = bc7.interpolateComponent(first, last, weight);
                }
                record(&costs, &palette, .{});
            }
        }
        return costs;
    }

    const Prefix = struct {
        count: usize = 0,
        level: usize = 0,
        sample: i16 = 0,
        key: usize = 0,
        error_sum: u8 = 0,
    };

    // Extend a sorted group one sample at a time. Its nearest palette levels cannot decrease. Only
    // samples within one of a level can improve the initial cost of four.
    fn record(costs: []u8, palette: []const i16, prefix: Prefix) void {
        const period: i16 = @intCast(costs.len / 512);
        for (prefix.level..palette.len) |level| {
            for ([_]i16{ -1, 0, 1 }) |delta| {
                const cost = prefix.error_sum + @as(u8, @intCast(delta * delta));
                if (cost >= 4) continue;
                const sample = palette[level] + delta;
                var key: usize = @intCast(@mod(sample, period));
                if (prefix.count != 0) {
                    const gap = sample - prefix.sample;
                    if (gap < 0) continue;
                    if (gap >= 8) break;
                    key = prefix.key * 8 + @as(usize, @intCast(gap));
                }
                if (prefix.count == 3) {
                    costs[key] = @min(costs[key], cost);
                } else {
                    record(
                        costs,
                        palette,
                        .{
                            .count = prefix.count + 1,
                            .level = level,
                            .sample = sample,
                            .key = key,
                            .error_sum = cost,
                        },
                    );
                }
            }
        }
    }
};

const separate_channels = [4]usize{ 3, 0, 1, 2 };

// The rounded colors of a palette lie near a line. Allow a small change in slope and offset for
// each component. The exhaustive check below verifies these distances for every possible rounding
// pattern at each selector width.
const four_color_rounding = 31.0 / 86.0;
const eight_color_rounding = 0.45;
const sixteen_color_rounding = 0.475;

// For a distance r and rounding allowance d, (r + d)² ≤ (33/32)r² + 33d². Here 33d² is at most 33 ×
// 48 × 0.025² = 0.99. Round the result up to a whole squared error unit. The caller only needs to
// preserve improvements, so r² < limit.
fn mode6LineLimit(limit: u32) u32 {
    const extra = sixteen_color_rounding - eight_color_rounding;
    comptime std.debug.assert(33 * 48 * extra * extra < 1);
    return limit + limit / 32 + 1;
}

test "BC7 projected line cutoff covers the extra rounding error of sixteen colors" {
    // The gap between the linear allowance and the squared distance is smallest near r = 32d.
    // Include the small budgets around that point and the maximum RGB error.
    const extra = (sixteen_color_rounding - eight_color_rounding) * @sqrt(48.0);
    for (1..129) |limit| {
        const distance = @sqrt(@as(f64, @floatFromInt(limit - 1))) + extra;
        const floor: u32 = @intFromFloat(@ceil(distance * distance));
        try std.testing.expect(floor <= mode6LineLimit(@intCast(limit)));
    }
    try std.testing.expect(mode6LineLimit(48 * 255 * 255) > 48 * 255 * 255);
}

const SingleSubsetErrorFloors = struct { color: [4]u32, four_colors: [4]u32, joint: u32 = 0 };

// Bound the error of palettes that share selectors across three or four channels.
fn singleSubsetErrorFloors(
    source: *const SourceTile,
    valid: u16,
    check_joint: bool,
) SingleSubsetErrorFloors {
    const count: i32 = @popCount(valid);
    const included = texelLanes(valid);
    const zero: DistanceVector = @splat(0);
    var lanes: [4]DistanceVector = undefined;
    var totals: [4]i32 = undefined;
    var spread: [4]i32 = undefined;
    inline for (0..4) |channel| {
        lanes[channel] = @select(
            i32,
            included,
            @as(DistanceVector, source.components[channel]),
            zero,
        );
        totals[channel] = @reduce(.Add, lanes[channel]);
        spread[channel] = count * @reduce(
            .Add,
            lanes[channel] * lanes[channel],
        ) - totals[channel] * totals[channel];
    }
    const variances: @Vector(4, f64) = @floatFromInt(@as(@Vector(4, i32), spread));
    const variance_sum = @reduce(.Add, variances);
    // Each rotation omits one channel. The same covariance terms contribute to the bounds for every
    // rotation that keeps their channels in the color stream.
    var cross_terms: [4][4]f64 = undefined;
    const samples: f64 = @floatFromInt(count);
    inline for (0..4) |first| {
        inline for (first + 1..4) |second| {
            const cross = count * @reduce(
                .Add,
                lanes[first] * lanes[second],
            ) - totals[first] * totals[second];
            cross_terms[first][second] = @floatFromInt(cross);
        }
    }

    // For a full tile, the centered samples are multiples of 1/16. Each product is a multiple of
    // 1/256, so sums through 2^16 are exact in f32. The largest diagonal also bounds the sum of
    // absolute cross products by Cauchy-Schwarz. These terms include a factor of 16. Keep the
    // original accumulation order for larger spreads and clipped tiles.
    if (valid == 0xffff and @reduce(.And, variances <= @as(@Vector(4, f64), @splat(0x1p20)))) {
        if (source.tile_estimates) |cache| {
            const Channels = @Vector(4, f32);
            const scale: Channels = @splat(1.0 / 16.0);
            var matrix: [4]Channels = undefined;
            inline for (0..4) |i| {
                var row: @Vector(4, f64) = undefined;
                inline for (0..4) |j| {
                    row[j] = if (i == j) variances[i] else cross_terms[@min(i, j)][@max(i, j)];
                }
                matrix[i] = @as(Channels, @floatCast(row)) * scale;
            }
            cache.rgba = .{
                .mean = @as(Channels, @floatFromInt(@as(@Vector(4, i32), totals))) * scale,
                .matrix = matrix,
            };
        }
    }

    // Each lane omits a different channel. Keep the other three in source order so every covariance
    // below comes from the upper triangle.
    const Reals = @Vector(4, f64);
    var first: Reals = undefined;
    var second: Reals = undefined;
    var third: Reals = undefined;
    var xy: Reals = undefined;
    var xz: Reals = undefined;
    var yz: Reals = undefined;
    inline for (separate_channels, 0..) |omitted, rotation| {
        const i = if (omitted == 0) 1 else 0;
        const j = if (omitted <= 1) 2 else 1;
        const k = if (omitted <= 2) 3 else 2;
        first[rotation] = variances[i];
        second[rotation] = variances[j];
        third[rotation] = variances[k];
        xy[rotation] = cross_terms[i][j];
        xz[rotation] = cross_terms[i][k];
        yz[rotation] = cross_terms[j][k];
    }
    const two: Reals = @splat(2);
    const three: Reals = @splat(3);
    const zeros: Reals = @splat(0);
    const ones: Reals = @splat(1);
    const trace = first + second + third;
    const cross_squares = xy * xy + xz * xz + yz * yz;
    const norm_squared = first * first + second * second + third * third + two * cross_squares;
    // The best line explains the largest eigenvalue of the covariance matrix C. The trace and
    // squared norm give an upper bound on that eigenvalue.
    const spread_squared = @max(zeros, two * (three * norm_squared - trace * trace));
    const upper = (trace + @sqrt(spread_squared)) / three;

    // Above the largest eigenvalue, p(t) = det(tI - C) is increasing and convex. One Newton step
    // therefore tightens the upper bound without crossing the root. At this starting point
    // p'(upper) is spread_squared / 4. Clamping the divisor also covers a constant spectrum, where
    // the initial bound is exact.
    const x = upper - first;
    const y = upper - second;
    const z = upper - third;
    const determinant = x * y * z - x * yz * yz - y * xz * xz - z * xy * xy - two * xy * xz * yz;
    const derivative = @as(Reals, @splat(0.25)) * spread_squared;
    const explained = upper - @max(zeros, determinant) / @max(ones, derivative);
    // Leave one covariance unit for floating-point roundoff.
    const inverse_count: Reals = @splat(1.0 / samples);
    const scatter = @max(zeros, (trace - explained - ones) * inverse_count);
    const pair_error = @max(
        pairResidual(first, second, xy),
        pairResidual(first, third, xz),
        pairResidual(second, third, yz),
    );
    const pair_distance = @sqrt(@max(zeros, (pair_error - ones) * inverse_count));
    const color_distance = @sqrt(scatter);
    const four_colors = rotationFloors(pair_distance, color_distance, samples, four_color_rounding);
    const floors = rotationFloors(pair_distance, color_distance, samples, eight_color_rounding);
    if (!check_joint) return .{ .four_colors = four_colors, .color = floors };

    // Each cross term is present in two rotations, already giving its full contribution.
    const joint_norm_squared = @reduce(.Add, variances * variances) + @reduce(.Add, cross_squares);
    const joint_spread = @max(0, 3 * (4 * joint_norm_squared - variance_sum * variance_sum));
    const residual = variance_sum - (variance_sum + @sqrt(joint_spread)) * 0.25;
    // Broadly distributed colors tend to benefit from an early separate-channel fit. The threshold
    // only controls order. The rounded error floor decides if mode 6 can be skipped.
    if (residual < variance_sum * (1.0 / 16.0)) return .{
        .four_colors = four_colors,
        .color = floors,
    };
    const joint_scatter = @max(0, (residual - 1) / samples);
    const joint = roundedLineErrorFloor(joint_scatter, sixteen_color_rounding * @sqrt(4 * samples));
    // Keep the joint bound's decision about which mode to fit first. Once mode 6 is deferred, every
    // projection can rule it out. Dropping a channel can only reduce the error, and a projection
    // with fewer channels needs less allowance for interpolation rounding.
    const projections = rotationFloors(
        pair_distance,
        color_distance,
        samples,
        sixteen_color_rounding,
    );
    const strongest = @reduce(.Max, @as(@Vector(4, u32), projections));
    return .{
        .four_colors = four_colors,
        .color = floors,
        .joint = if (joint == 0) 0 else @max(joint, strongest),
    };
}

// The smaller eigenvalue bounds the residual of a line in each two-channel projection.
fn pairResidual(a: @Vector(4, f64), b: @Vector(4, f64), cross: @Vector(4, f64)) @Vector(4, f64) {
    const difference = a - b;
    const twice = cross + cross;
    const gap = @sqrt(difference * difference + twice * twice);
    return (a + b - gap) * @as(@Vector(4, f64), @splat(0.5));
}

// A palette must satisfy both the full color bound and every two-channel projection. A projection
// has a smaller rounding allowance and can give the stronger bound.
fn rotationFloors(
    pair_distance: @Vector(4, f64),
    color_distance: @Vector(4, f64),
    samples: f64,
    rounding: f64,
) [4]u32 {
    const Reals = @Vector(4, f64);
    const pair = pair_distance - @as(Reals, @splat(rounding * @sqrt(2 * samples)));
    const color = color_distance - @as(Reals, @splat(rounding * @sqrt(3 * samples)));
    const distance = @max(@as(Reals, @splat(0)), @max(pair, color));
    const biased = distance * distance + @as(Reals, @splat(1.0 - 0x1p-20));
    return @as(@Vector(4, u32), @intFromFloat(biased));
}

// Estimate palette spacing in addition to the color line error. Mode 4 can improve either stream's
// spacing from three to seven intervals, at the cost of coarser endpoints.
fn preferredRotation(floors: [4]u32, spans: @Vector(4, f32), valid: u16) usize {
    const squared_spans = spans * spans;
    const total = @reduce(.Add, squared_spans);
    const samples: f32 = @floatFromInt(@popCount(valid));
    const spacing_gain = 1.0 / (12.0 * 3 * 3) - 1.0 / (12.0 * 7 * 7);
    // Charge the coarser endpoints five squared-error units per texel when comparing layouts.
    const extra_endpoint_error = 5.0;
    var preferred: usize = 0;
    var lowest = std.math.inf(f32);
    inline for (floors, separate_channels, 0..) |floor, channel, rotation| {
        const scalar = squared_spans[channel];
        const largest_stream_range = @max(scalar, total - scalar);
        const spacing = @min(0, extra_endpoint_error - largest_stream_range * spacing_gain);
        const estimate = @as(f32, @floatFromInt(floor)) + samples * spacing;
        if (estimate < lowest) {
            lowest = estimate;
            preferred = rotation;
        }
    }
    return preferred;
}

// By the triangle inequality, byte rounding can reduce the distance to the line by at most the
// length of the rounding error vector. Squared byte errors are integral, so round up after allowing
// for floating-point error.
fn roundedLineErrorFloor(line_error: f64, rounding_distance: f64) u32 {
    const distance = @max(0, @sqrt(line_error) - rounding_distance);
    // Bias before truncation so targets without a rounding instruction need no ceiling call.
    return @intFromFloat(distance * distance + (1.0 - 0x1p-20));
}

// A texel with both 0 and 255 in RGB costs at least four squared units in modes 1 and 7. Mode 1
// shares a precision bit across each region. Even codes reach at most 253 and odd codes start at 2.
// Mode 7 can mix precision bits, but each endpoint spans at most 251 across its channels.
// Interpolating and rounding with one selector preserves that limit.
fn fullContrastErrorFloor(source: *const SourceTile) u32 {
    const red = source.components[0];
    const green = source.components[1];
    const blue = source.components[2];
    const has_zero: u16 = @bitCast(@min(red, green, blue) == @as(ComponentVector, @splat(0)));
    const has_full: u16 = @bitCast(@max(red, green, blue) == @as(ComponentVector, @splat(255)));
    return 4 * @as(u32, @popCount(has_zero & has_full));
}

// A constant channel stays constant in each region. Both starting estimates and the least-squares
// refit target that value at both endpoints. Mode 1 shares a precision bit across the endpoints, so
// interpolation cannot recover a missing level in these fits.
fn mode1ConstantError(bounds: [2][4]f32) u32 {
    var per_texel: u32 = 0;
    inline for (0..3) |channel| {
        const low: u8 = @intFromFloat(bounds[0][channel]);
        const high: u8 = @intFromFloat(bounds[1][channel]);
        // Expanding a seven-bit code copies its top bit into the low bit.
        per_texel += @intFromBool(low == high and (low >> 7) != (low & 1));
    }
    return 16 * per_texel;
}

// Balanced search on full opaque tiles can skip low-ranked splits with conflicting channel orders.
// A conflict rules out an exact fit, but skipping a possible improvement is a heuristic.
const Mode1Screen = struct {
    conflicts: [4]bool,
    runner_up_limit: u32,

    fn init(
        source: *const SourceTile,
        shapes: *const [4]u6,
        error_sum: u32,
        squared_range: u32,
    ) ?Mode1Screen {
        // Start screening at one squared unit per RGB component. Allow more error when the fit
        // captures most of a wide color range. The same error on a low-contrast tile can hide an
        // edge worth fitting.
        const low_error = 16 * 3;
        const strong_fit = error_sum <= 16 * 10 and squared_range >= 6 * error_sum;
        if (!strong_fit and error_sum > low_error) return null;
        return .{
            .conflicts = mode1OrderConflicts(source, shapes),
            .runner_up_limit = if (strong_fit) low_error else low_error / 2,
        };
    }

    fn skip(self: Mode1Screen, rank: usize, current_error: u32) bool {
        // Always try the leader. Its improvement can make the runner-up expendable.
        if (rank == 0 or !self.conflicts[rank]) return false;
        return rank >= 2 or current_error <= self.runner_up_limit;
    }
};

// A mode 1 region uses one selector for all three channels. As the selector increases, each channel
// can only rise, fall or stay flat. If two channels move together for one pair of texels and in
// opposite directions for another, no palette can reproduce the region exactly.
noinline fn mode1OrderConflicts(source: *const SourceTile, shapes: *const [4]u6) [4]bool {
    // Compare each texel with the ones one and four positions ahead, wrapping around the tile. Each
    // step gets 16 bits. Only pairs entirely within one region constrain its palette.
    const steps = [_]u4{ 1, 4 };
    const region_pairs = comptime table: {
        @setEvalBranchQuota(5000);
        var pairs: [64][2]u32 = @splat(@splat(0));
        for (&pairs, partitionMasks(2)) |*regions, masks| {
            for (regions, [2]u16{ masks[0], ~masks[0] }) |*bits, members| {
                for (steps, 0..) |step, i| {
                    const both = members & std.math.rotr(u16, members, step);
                    bits.* |= @as(u32, both) << (16 * i);
                }
            }
        }
        break :table pairs;
    };
    var rises: [3]u32 = @splat(0);
    var falls: [3]u32 = @splat(0);
    inline for (source.components[0..3], 0..) |values, channel| {
        inline for (steps, 0..) |step, i| {
            const other = std.simd.rotateElementsLeft(values, step);
            const up: u16 = @bitCast(other > values);
            const down: u16 = @bitCast(other < values);
            rises[channel] |= @as(u32, up) << (16 * i);
            falls[channel] |= @as(u32, down) << (16 * i);
        }
    }

    // Two lanes per split keep the regions independent. A tie gives no ordering information.
    const Regions = @Vector(8, u32);
    var pairs: [4][2]u32 = undefined;
    inline for (shapes, 0..) |shape, i| pairs[i] = region_pairs[shape];
    const within: Regions = @bitCast(pairs);
    const zero: Regions = @splat(0);
    var conflicts: u8 = 0;
    inline for (0..3) |a| {
        const b = (a + 1) % 3;
        const same: Regions = @splat((rises[a] & rises[b]) | (falls[a] & falls[b]));
        const opposite: Regions = @splat((rises[a] & falls[b]) | (falls[a] & rises[b]));
        const together: u8 = @bitCast((within & same) != zero);
        const apart: u8 = @bitCast((within & opposite) != zero);
        conflicts |= together & apart;
    }
    var result: [4]bool = undefined;
    inline for (&result, 0..) |*conflict, i| conflict.* = conflicts & (3 << (2 * i)) != 0;
    return result;
}

const Mode7Shapes = enum { none, leading_and_rgb, all };

// Mode 1 tries the same splits with twice as many colors per region. When an opaque tile appears to
// need more colors than mode 7 can supply, keep the split with the strongest separation of region
// means and the split that actually fit best in mode 1.
fn opaqueMode7Shapes(
    source: *const SourceTile,
    sums: *const SubsetSums,
    split: u6,
    floor: u32,
    current: u32,
) Mode7Shapes {
    if (current <= floor) return .none;
    // Above 16 squared units per texel, allow for noise around each palette color. Above 16 per RGB
    // component, even a poor palette can be competitive.
    if (current > 16 * 3 * 16) return .all;
    if (current > 16 * 4 * 4) {
        return if (exceedsMode7Palette(source, .nearby)) .leading_and_rgb else .all;
    }
    if (floor == 0) {
        // The per-texel bound lets every pixel use a different palette. An actual mode 7 block has
        // just two four-color palettes. Keep both preferred splits even for a weak separation.
        return if (exceedsMode7Palette(source, .six_bit_bins)) .leading_and_rgb else .all;
    }
    // With a weak split, skip even those trials if the gain cannot exceed one unit per component.
    if (current <= floor + 64 and !TwoSubsetRank.explainsAtLeast(sums, split, 4 * current)) {
        return .none;
    }
    return .leading_and_rgb;
}

// Mode 7 has two four-color palettes. Greedily group texels around the first remaining color. More
// than eight groups rule out an exact match, but can still yield a useful fit.
fn exceedsMode7Palette(
    source: *const SourceTile,
    comptime grouping: enum { six_bit_bins, nearby },
) bool {
    const Pixels = @Vector(16, u32);
    const pixels: Pixels = @bitCast(source.texels.*);
    const colors = switch (grouping) {
        .six_bit_bins => pixels & @as(Pixels, @splat(0xfcfcfcfc)),
        .nearby => pixels,
    };
    var remaining: u16 = 0xffff;
    for (0..8) |_| {
        if (remaining == 0) return false;
        const color = @as([16]u32, colors)[@ctz(remaining)];
        const centers: Pixels = @splat(color);
        switch (grouping) {
            .six_bit_bins => remaining &= @bitCast(colors != centers),
            .nearby => {
                // Two samples within three of a palette entry can differ by six, including across a
                // bin boundary. A pixel stays if any channel exceeds that distance.
                const Bytes = @Vector(64, u8);
                const samples: Bytes = @bitCast(colors);
                const reference: Bytes = @bitCast(centers);
                const distance = @max(samples -| reference, reference -| samples);
                const excess: Pixels = @bitCast(distance -| @as(Bytes, @splat(6)));
                remaining &= @bitCast(excess != @as(Pixels, @splat(0)));
            },
        }
    }
    return remaining != 0;
}

const Mode7Spacing = enum { skip, independent, shared };

// Line error misses the gaps between the four colors in a mode 7 palette. Use the observed extremes
// to estimate those gaps. The fitted endpoints can extend beyond the observed range, so this
// estimate only guides the balanced search.
inline fn mode7SpacingError(
    source: *const SourceTile,
    second_members: u16,
    first: *const Seeds,
    second: *const Seeds,
    spacing: Mode7Spacing,
    line_error: u32,
) u32 {
    std.debug.assert(spacing != .skip);
    const in_second = texelLanes(second_members);
    var squared: NarrowErrors = @splat(0);
    var at_edge: NarrowErrors = @splat(0);
    var at_step: NarrowErrors = @splat(0);
    var at_middle: NarrowErrors = @splat(0);
    inline for (0..3) |channel| {
        var extremes: [2]ComponentVector = undefined;
        inline for (&extremes, 0..) |*values, end| {
            const a: ComponentVector = @splat(@intFromFloat(first.bounds[end][channel]));
            const b: ComponentVector = @splat(@intFromFloat(second.bounds[end][channel]));
            values.* = @select(i16, in_second, b, a);
        }
        const low, const high = extremes;
        const samples = source.components[channel];
        const span = high - low;
        const edge = @min(samples - low, high - samples);
        // Fold the range at its midpoint. If both endpoints occur, the two interior colors are
        // 21/64 of the span from the nearer edge, within one byte after rounding.
        const weight: ComponentVector = @splat(@intCast(bptc.weight(2, 1)));
        const step = (span * weight + @as(ComponentVector, @splat(32))) >> @splat(6);
        // Three consecutive entries have gaps of 21 and 22 weight units. Their rounded byte gaps
        // differ by at most five, so the middle entry is within two of half the span. With only one
        // or two entries every sample already lies at an edge.
        const middle = span >> @splat(1);
        const to_edge: NarrowErrors = @intCast(edge);
        const to_step = @abs(edge - step);
        const to_middle = @abs(edge - middle);
        const distance = @min(to_edge, to_step, to_middle);
        squared += distance * distance;
        if (spacing == .shared) {
            at_edge += to_edge * to_edge;
            at_step += to_step * to_step;
            at_middle += to_middle * to_middle;
        }
    }
    const independent = sumDistances(squared);
    if (spacing == .independent) return independent;

    // One selector controls all three channels. After folding, a texel is either at an extreme or
    // at an interior level. Each region can use four levels or three consecutive levels, but cannot
    // switch between these two spacings from texel to texel.
    const four = @min(at_edge, at_step);
    const three = @min(at_edge, at_middle);
    const zero: NarrowErrors = @splat(0);
    const first_four = sumDistances(@select(u16, in_second, zero, four));
    const first_three = sumDistances(@select(u16, in_second, zero, three));
    const second_four = sumDistances(four) - first_four;
    const second_three = sumDistances(three) - first_three;
    const first_error = @min(first_four, first_three);
    const second_error = @min(second_four, second_three);

    // A single outlier can shift an entire region's palette. Let the shared estimate reject the
    // split only when each region accounts for at least a quarter of the rejection threshold.
    const region_limit = 4 * @min(first_error, second_error);
    // Discount the part already explained by deviations from the two RGB lines.
    const spacing_error = (first_error + second_error) -| line_error;
    return @max(independent, @min(spacing_error, region_limit));
}

// A mode 7 selector and its endpoint precision bits constrain the reconstructed bytes. Allow
// separate endpoints for every texel and component to bound the error of any opaque partition.
const OpaqueMode7Floor = struct {
    // Odd endpoint codes reproduce alpha exactly. The RGB distance to such a code is at most four
    // in each component, so the floor cannot exceed this error per texel.
    const maximum_texel_error = 3 * 4 * 4;
    const precision = bc7.modes[7].precision(0);
    const weights = bptc.interpolationWeights(bc7.modes[7].index_bits);

    const PaletteLevel = struct { endpoint_bits: [2]u1, weight: u7 };

    // Reversing the endpoints also reverses the selectors. Equal endpoint bits need only the first
    // two weights and unequal bits need all four weights in one endpoint order.
    const levels: [8]PaletteLevel = .{
        .{ .endpoint_bits = .{ 0, 0 }, .weight = weights[0] },
        .{ .endpoint_bits = .{ 0, 0 }, .weight = weights[1] },
        .{ .endpoint_bits = .{ 0, 1 }, .weight = weights[0] },
        .{ .endpoint_bits = .{ 0, 1 }, .weight = weights[1] },
        .{ .endpoint_bits = .{ 0, 1 }, .weight = weights[2] },
        .{ .endpoint_bits = .{ 0, 1 }, .weight = weights[3] },
        .{ .endpoint_bits = .{ 1, 1 }, .weight = weights[0] },
        .{ .endpoint_bits = .{ 1, 1 }, .weight = weights[1] },
    };

    const Penalties = struct { color: [256]u64, alpha: u64 };
    const penalties = buildPenalties();

    noinline fn blockError(source: *const SourceTile, valid: u16) u32 {
        var sum: u32 = 0;
        var remaining = valid;
        while (remaining != 0) : (remaining &= remaining - 1) {
            const texel = source.texels[@ctz(remaining)];
            // Each byte lane holds one level's squared error. Its total is at most 64.
            const rgb = penalties.color[texel[0]] + penalties.color[texel[1]] + penalties
                .color[texel[2]];
            const errors = rgb + penalties.alpha;
            sum += @reduce(.Min, @as(@Vector(8, u8), @bitCast(errors)));
        }
        return sum;
    }

    const PartitionErrors = @Vector(4, u16);
    const corners = [4]u4{ 0, 2, 8, 10 };
    // Offsets in a 2×2 square with a row stride of four. The two rows precede the two columns.
    const pairs = [4][2]u4{ .{ 0, 1 }, .{ 4, 5 }, .{ 0, 4 }, .{ 1, 5 } };

    // Each pair in the same region must share a palette. Let different pairs choose their own
    // endpoints. Within each square the rows are disjoint, as are the columns. Keep the stronger of
    // the two bounds so each texel contributes at most once.
    noinline fn partitionErrors(source: *const SourceTile, shapes: *const [4]u6) [4]u16 {
        const masks = comptime partitionMasks(2);
        var membership: PartitionErrors = undefined;
        inline for (0..4) |i| membership[i] = masks[shapes[i]][0];

        // A lane in the key vectors identifies one pair. Its costs serve all four partitions.
        const red = pairKeys(source.components[0]);
        const green = pairKeys(source.components[1]);
        const blue = pairKeys(source.components[2]);
        var sums: PartitionErrors = @splat(0);
        for (corners, 0..) |corner, i| {
            const region = membership >> @splat(corner);
            var costs: [4]PartitionErrors = undefined;
            inline for (pairs, 0..) |pair, j| {
                const k = i * pairs.len + j;
                const r: PairCosts = pair_table[red[k]];
                const g: PairCosts = pair_table[green[k]];
                const b: PairCosts = pair_table[blue[k]];
                // Each component costs at most 16, so the byte sums cannot overflow.
                const errors = r +% g +% b +% pair_alpha;
                const cost: PartitionErrors = @splat(@min(pair_cap, @reduce(.Min, errors)));
                // A pair split between regions contributes zero to that partition.
                const split = (region >> @splat(pair[0])) ^ (region >> @splat(pair[1]));
                costs[j] = (~split & @as(PartitionErrors, @splat(1))) * cost;
            }
            sums += @max(costs[0] + costs[1], costs[2] + costs[3]);
        }
        return sums;
    }

    fn pairIndices(comptime side: u1) [16]i32 {
        var indices: [16]i32 = undefined;
        for (corners, 0..) |corner, i| {
            for (pairs, 0..) |pair, j| indices[i * pairs.len + j] = corner + pair[side];
        }
        return indices;
    }

    // Adding 16 to both six-bit endpoint codes shifts every palette level by 65. The first sample
    // modulo 65 and the signed difference therefore identify the table entry. Reserve column zero
    // for differences outside the window, where the bound is zero.
    const period = 65;
    const window = 16;
    const columns = 2 * window;

    fn pairKeys(samples: ComponentVector) [16]u16 {
        const first = @shuffle(i16, samples, undefined, pairIndices(0));
        const second = @shuffle(i16, samples, undefined, pairIndices(1));
        const Keys = @Vector(16, u16);
        const row = @as(Keys, @intCast(first)) % @as(Keys, @splat(period));
        // Negative columns become large unsigned values and fail the same upper bound check.
        const column: Keys = @bitCast(second - first + @as(ComponentVector, @splat(window)));
        const stride: Keys = @splat(columns);
        return row * stride + @select(u16, column < stride, column, @as(Keys, @splat(0)));
    }

    // Each of the eight first-sample choices leaves four selectors for the second. Half of those
    // combinations already cost at least 16 in alpha alone. Cap the bound at 16 so we only need to
    // store the other half.
    const pair_cap = 16;
    const PairChoice = struct { first: PaletteLevel, second_weight: u7, alpha_error: u8 };
    const pair_choices = pairChoices();
    const PairCosts = @Vector(pair_choices.len, u8);
    const pair_alpha: PairCosts = blk: {
        var costs: [pair_choices.len]u8 = undefined;
        for (pair_choices, &costs) |choice, *cost| cost.* = choice.alpha_error;
        break :blk costs;
    };
    const PairTable = [period * columns][pair_choices.len]u8;
    const pair_table = buildPairTable();

    fn pairChoices() [16]PairChoice {
        var choices: [16]PairChoice = undefined;
        var count: usize = 0;
        for (levels) |level| {
            const first = bc7.expand(62 | @as(u8, level.endpoint_bits[0]), precision);
            const second = bc7.expand(62 | @as(u8, level.endpoint_bits[1]), precision);
            const x = 255 - bc7.interpolateComponent(first, second, level.weight);
            for (weights) |weight| {
                const y = 255 - bc7.interpolateComponent(first, second, weight);
                const error_sum = x * x + y * y;
                if (error_sum >= pair_cap) continue;
                choices[count] = .{
                    .first = level,
                    .second_weight = weight,
                    .alpha_error = error_sum,
                };
                count += 1;
            }
        }
        std.debug.assert(count == choices.len);
        return choices;
    }

    fn buildPairTable() PairTable {
        @setEvalBranchQuota(2_000_000);
        var result: PairTable = @splat(@splat(pair_cap));
        for (0..period) |row| result[row * columns] = @splat(0);
        for (pair_choices, 0..) |choice, lane| {
            const first_bit, const second_bit = choice.first.endpoint_bits;
            for (0..32) |a| {
                const first = bc7.expand(@as(u8, @intCast(2 * a)) | first_bit, precision);
                // Shift both endpoint codes down by 16 until one is below 16.
                const count: usize = if (a < 8) 32 else 8;
                for (0..count) |b| {
                    const second = bc7.expand(@as(u8, @intCast(2 * b)) | second_bit, precision);
                    const x = bc7.interpolateComponent(first, second, choice.first.weight);
                    const y = bc7.interpolateComponent(first, second, choice.second_weight);
                    recordPair(&result, lane, x, y);
                }
            }
        }
        return result;
    }

    // An absolute error of four already costs 16. With penalties capped there, a reachable pair
    // only affects inputs within three of each byte. Include offsets across period boundaries.
    fn recordPair(table: *PairTable, lane: usize, x: i16, y: i16) void {
        if (@abs(x - y) >= window + 6) return;
        // Many endpoint pairs produce the same value twice. A zero at the center means we already
        // recorded this pair and all its neighbors for this selector choice.
        if (x == y) {
            const row: usize = @intCast(@mod(x, period));
            if (table[row * columns + window][lane] == 0) return;
        }

        for (0..7) |i| {
            const dx = @as(i16, @intCast(i)) - 3;
            const row: usize = @intCast(@mod(x + dx, period));
            for (0..7) |j| {
                const dy = @as(i16, @intCast(j)) - 3;
                const column = (y + dy) - (x + dx) + window;
                if (column <= 0 or column >= columns) continue;
                const key = row * columns + @as(usize, @intCast(column));
                const cost = &table[key][lane];
                cost.* = @min(cost.*, @as(u8, @intCast(dx * dx + dy * dy)));
            }
        }
    }

    fn buildPenalties() Penalties {
        @setEvalBranchQuota(500_000);
        var result: Penalties = .{ .color = @splat(0), .alpha = 0 };
        for (levels, 0..) |level, index| {
            const first_bit, const second_bit = level.endpoint_bits;
            const shift: u6 = @intCast(index * 8);
            const max_first = bc7.expand(62 | @as(u8, first_bit), precision);
            const max_second = bc7.expand(62 | @as(u8, second_bit), precision);
            const alpha_error = 255 - bc7.interpolateComponent(max_first, max_second, level.weight);
            result.alpha |= @as(u64, alpha_error * alpha_error) << shift;

            var reachable: [256]bool = @splat(false);
            for (0..32) |first| {
                const a = bc7.expand(@as(u8, @intCast(first * 2)) | first_bit, precision);
                for (0..32) |second| {
                    const b = bc7.expand(@as(u8, @intCast(second * 2)) | second_bit, precision);
                    reachable[bc7.interpolateComponent(a, b, level.weight)] = true;
                }
            }

            // Two sweeps find the closest reachable value below and above each byte.
            var closest_below: [256]i16 = undefined;
            var lower: i16 = -256;
            for (reachable, &closest_below, 0..) |seen, *distance, value| {
                const byte: i16 = @intCast(value);
                if (seen) lower = byte;
                distance.* = byte - lower;
            }
            var upper: i16 = 512;
            var value: usize = reachable.len;
            while (value != 0) {
                value -= 1;
                const byte: i16 = @intCast(value);
                if (reachable[value]) upper = byte;
                const distance: u8 = @intCast(@min(closest_below[value], upper - byte));
                std.debug.assert(distance <= 4);
                result.color[value] |= @as(u64, distance * distance) << shift;
            }
        }
        return result;
    }
};

fn opaqueAlphaError(source: *const SourceTile, valid: u16) u32 {
    const difference: DistanceVector = source.components[3] - @as(ComponentVector, @splat(255));
    return @intCast(@reduce(
        .Add,
        @select(i32, texelLanes(valid), difference * difference, @as(DistanceVector, @splat(0))),
    ));
}

fn fit(
    source: *const SourceTile,
    valid: u16,
    comptime mode: u3,
    options: ModeOptions,
    iterations: u8,
    shared_seeds: ?*PartitionSeeds,
    floors: SubsetFloors,
    error_limit: u32,
    cached_subsets: ?*SubsetFits,
) ?Bc7Fit {
    const mode_info = bc7.modes[mode];
    var result: Bc7Fit = .{
        .encoding = .{
            .mode = mode,
            .partition = options.partition,
            .rotation = options.rotation,
            .selection = options.selection,
        },
        .error_sum = 0,
    };
    if (mode_info.alpha_bits == 0) result.error_sum = opaqueAlphaError(source, valid);
    if (result.error_sum >= error_limit) return null;
    const members = subsetMasks(mode_info.subsets, options.partition);
    const second_members = if (mode_info.subsets == 2) members[1] else 0;
    const second_count: u32 = @popCount(valid & second_members);
    const first_count: u32 = @as(u32, @popCount(valid)) - second_count;
    var second_first = second_count > first_count;
    var prepared = shared_seeds;
    var local_seeds: PartitionSeeds = .{};
    // Fit the region more likely to exhaust the error budget first. Keep the original subset
    // numbers for endpoints and selectors. Mode 7 shares seeds only on opaque tiles.
    if (mode_info.subsets == 2 and first_count != 0 and second_count != 0 and (mode_info
        .alpha_bits == 0 or shared_seeds != null))
    {
        const cache = shared_seeds orelse &local_seeds;
        // Mode 1 visits both regions first. Later modes reuse their bounds and projected endpoints.
        // Keep the separate reductions on big-endian targets. Combining the masks on AArch64 BE can
        // select the wrong texels, even with wide vectors.
        const lanes = std.simd.suggestVectorLength(u32) orelse 1;
        const pair_ranges = lanes >= 8 and builtin.cpu.arch.endian() == .little;
        const first, const second = if (mode == 1 and pair_ranges) initial: {
            cache.prepareSplit(source, valid, second_members);
            break :initial .{ &cache.subsets[0].?, &cache.subsets[1].? };
        } else .{
            cache.get(0, source, valid & ~second_members),
            cache.get(1, source, valid & second_members),
        };
        if (mode == 7 and options.mode7_spacing != .skip and error_limit > 16 * 4) {
            // Allow the fit to move the endpoints. Skip it only when the spacing estimate exceeds
            // three times the current error. An exact palette scores at most 16 texels × 3 channels
            // × 2² here, so this cannot exclude an exact match.
            const estimate = mode7SpacingError(
                source,
                second_members,
                first,
                second,
                options.mode7_spacing,
                floors.sum(),
            );
            if (estimate > 3 * error_limit) return null;
        }
        const first_priority = first.fitPriority(mode_info, first_count);
        const second_priority = second.fitPriority(mode_info, second_count);
        if (first_priority != second_priority) second_first = second_priority > first_priority;
        prepared = cache;
    }
    var remaining_error = floors.sum();
    for (0..mode_info.subsets) |step| {
        const subset = if (second_first) step ^ 1 else step;
        remaining_error -= floors.errors[subset];
        const membership = members[subset];
        const active = valid & membership;
        const pair: Pair = fitted: {
            if (mode_info.subsets == 3) {
                if (cached_subsets) |cache| {
                    const seed_slot = if (cache.shared_seeds != null) SharedSubsetSeeds
                        .slots[options.partition][subset] else SharedSubsetSeeds.missing;
                    break :fitted cache.get(source, active, mode, iterations, seed_slot);
                }
            }
            var local: Seeds = undefined;
            const seeds = if (prepared) |shared| shared.get(subset, source, active) else seeds: {
                local = Seeds.init(source, active);
                break :seeds &local;
            };
            break :fitted fitPair(
                source,
                active,
                mode,
                options,
                iterations,
                seeds,
                error_limit -| (result.error_sum + remaining_error + floors.errors[subset]),
            ) orelse return null;
        };
        result.error_sum += pair.error_sum;
        // Remaining subsets contribute at least their line residuals.
        const minimum_error = result.error_sum + remaining_error;
        if (minimum_error >= error_limit) return null;
        if (mode == 1 and step == 0 and options.screen_second_region) {
            const remaining_texels = if (second_first) first_count else second_count;
            if (minimum_error + mode1Margin(
                error_limit,
                remaining_texels,
            ) >= error_limit) return null;
        }
        result.encoding.endpoints[subset * 2] = pair.endpoints[0];
        result.encoding.endpoints[subset * 2 + 1] = pair.endpoints[1];
        if (mode_info.subsets == 1) {
            result.encoding.indices = pair.indices;
        } else {
            result.encoding.indices[0] = @select(
                u8,
                texelLanes(membership),
                @as(IndexVector, pair.indices[0]),
                @as(IndexVector, result.encoding.indices[0]),
            );
        }
    }
    return result;
}

// Reuse a completed fit when another partition assigns the same visible texels to a subset. Each
// cache belongs to one tile and mode.
const SubsetFits = struct {
    const Slot = u5;
    const Entry = struct { mask: u16, pair: Pair };

    used: u32 = 0,
    entries: [1 << @bitSizeOf(Slot)]Entry = undefined,

    shared_seeds: ?*SharedSubsetSeeds = null,

    noinline fn get(
        self: *SubsetFits,
        source: *const SourceTile,
        active: u16,
        comptime mode: u3,
        iterations: u8,
        seed_slot: SharedSubsetSeeds.Slot,
    ) Pair {
        const slot: Slot = @truncate((active *% 0x9e37) >> (16 - @bitSizeOf(Slot)));
        const bit = @as(u32, 1) << slot;
        const entry = &self.entries[slot];
        if (self.used & bit != 0 and entry.mask == active) return entry.pair;
        var local: Seeds = undefined;
        const seeds = if (seed_slot != SharedSubsetSeeds.missing) self.shared_seeds.?.get(
            source,
            active,
            seed_slot,
        ) else fallback: {
            local = Seeds.init(source, active);
            break :fallback &local;
        };
        const pair = fitPair(source, active, mode, .{}, iterations, seeds, no_error_limit).?;
        entry.* = .{ .mask = active, .pair = pair };
        self.used |= bit;
        return pair;
    }
};

// On a full tile, modes 0 and 2 can share endpoint estimates wherever their partitions use the same
// texels. Their precision and selectors differ, so each mode still fits its own palette.
const SharedSubsetSeeds = struct {
    const Slot = u6;
    const missing = std.math.maxInt(Slot);
    const assignments = collect();
    const slots = assignments.slots;

    used: u64 = 0,
    values: [assignments.count]Seeds = undefined,

    inline fn get(
        self: *SharedSubsetSeeds,
        source: *const SourceTile,
        active: u16,
        slot: Slot,
    ) *Seeds {
        const bit = @as(u64, 1) << slot;
        const entry = &self.values[slot];
        if (self.used & bit == 0) {
            entry.* = Seeds.init(source, active);
            self.used |= bit;
        }
        return entry;
    }

    fn collect() struct { slots: [64][3]Slot, count: usize } {
        @setEvalBranchQuota(150_000);
        const mode0_shapes = 1 << bc7.modes[0].partition_bits;
        var stored: [mode0_shapes * 3]u16 = undefined;
        var count: usize = 0;
        var indices: [64][3]Slot = @splat(@splat(missing));
        for (&indices, 0..) |*slots_for_shape, i| {
            const shape: u6 = @intCast(i);
            const masks = subsetMasks(3, shape);
            for (masks, slots_for_shape) |mask, *slot| {
                if (std.mem.indexOfScalar(u16, stored[0..count], mask)) |prior| {
                    slot.* = @intCast(prior);
                } else if (i < mode0_shapes) {
                    slot.* = @intCast(count);
                    stored[count] = mask;
                    count += 1;
                }
            }
        }
        return .{ .slots = indices, .count = count };
    }
};

// Endpoint estimates describe the samples in a subset. Modes that share those samples and the same
// channel grouping can quantize and score the estimates independently.
const PartitionSeeds = struct {
    subsets: [3]?Seeds = @splat(null),

    // Both regions are nonempty and use RGBA order. Reduce their ranges together so they share the
    // load of the sixteen texels.
    noinline fn prepareSplit(
        self: *PartitionSeeds,
        source: *const SourceTile,
        valid: u16,
        second_members: u16,
    ) void {
        std.debug.assert(source.rotation == 0);
        const first = source.rgbaBounds(valid & ~second_members);
        const second = source.rgbaBounds(valid & second_members);
        self.subsets[0] = Seeds.fromBounds(first);
        self.subsets[1] = Seeds.fromBounds(second);
    }

    fn get(self: *PartitionSeeds, subset: usize, source: *const SourceTile, valid: u16) *Seeds {
        const cached = &self.subsets[subset];
        if (cached.* == null) cached.* = Seeds.init(source, valid);
        return &cached.*.?;
    }
};

const Seeds = struct {
    bounds: [2][4]f32,
    principal: ?[2][4]f32 = null,

    fn init(source: *const SourceTile, valid: u16) Seeds {
        return fromBounds(source.bounds(valid));
    }

    fn fromBounds(bytes: [2][4]u8) Seeds {
        return .{ .bounds = .{ rgbaValues(bytes[0]), rgbaValues(bytes[1]) } };
    }

    fn fitPriority(self: *const Seeds, comptime mode: Mode, count: u32) f32 {
        const Lanes = @Vector(4, f32);
        const span = @as(Lanes, self.bounds[1]) - @as(Lanes, self.bounds[0]);
        const channels: @Vector(4, bool) = .{ true, true, true, mode.hasJointAlpha() };
        // Summing the ranges gives a region with variation across several channels more weight than
        // squaring each range would. This estimate only decides the visit order.
        const ranges = @select(f32, channels, span, @as(Lanes, @splat(0)));
        return @reduce(.Add, ranges) * @as(f32, @floatFromInt(count));
    }

    fn principalAxis(
        self: *Seeds,
        source: *const SourceTile,
        valid: u16,
        comptime mode: Mode,
    ) [2][4]f32 {
        if (self.principal) |endpoints| return endpoints;
        if (mode.subsets == 1) {
            const Channels = @Vector(4, f32);
            const indexed: @Vector(4, bool) = .{ true, true, true, mode.hasJointAlpha() };
            const varying = @select(
                bool,
                indexed,
                @as(Channels, self.bounds[0]) != @as(Channels, self.bounds[1]),
                @as(@Vector(4, bool), @splat(false)),
            );
            // On a single axis, the range already gives the projected extremes. A separate channel
            // keeps its own range in both seeds.
            if (@popCount(@as(u4, @bitCast(varying))) <= 1) return self.bounds;
        }
        const endpoints = principalEndpoints(source, valid, mode, self.bounds);
        self.principal = endpoints;
        return endpoints;
    }
};

fn fitPair(
    source: *const SourceTile,
    valid: u16,
    comptime mode: u3,
    options: ModeOptions,
    iterations: u8,
    seeds: *Seeds,
    scalar_error_limit: u32,
) ?Pair {
    const selection = options.selection;
    const mode_info = bc7.modes[mode];
    const separate = mode_info.secondary_index_bits != 0;
    const included = texelLanes(valid);
    const count: u5 = @popCount(valid);

    var scalar: ScalarPalette = .{};
    var scalar_settled = false;
    var first_refit: ?ScalarPalette = null;
    if (separate) {
        if (scalar_error_limit == 0) return null;
        // A channel fixed at 255 uses the largest code at both ends. Every selector is zero.
        if (seeds.bounds[0][3] == 255) {
            const last: u8 = (1 << mode_info.alpha_bits) - 1;
            scalar.codes = @splat(last);
        } else {
            scalar = ScalarPalette.quantize(
                source,
                included,
                mode_info,
                selection,
                seeds.bounds,
                null,
            );
        }
        // When the extremes map to one code, every sample selects the same entry. Refitting gives
        // their mean, which must map to the same code.
        scalar_settled = scalar.codes[0] == scalar.codes[1];

        // Color can only add error. The range and principal seeds share this scalar palette, and
        // every subsequent scalar update depends only on its own selectors.
        if (scalar.error_sum >= scalar_error_limit) {
            if (scalar_settled) return null;
            if (scalar.error_sum >= options.scalar_refit_limit) return null;
            var probe = scalar;
            for (0..iterations) |step| {
                const next = probe.refit(source, included, count, mode_info, selection);
                if (step == 0) first_refit = next;
                if (next.error_sum < scalar_error_limit) break;
                if (!selectorsChanged(probe.indices, next.indices, valid)) return null;
                probe = next;
            } else return null;
        }
    }

    // A refit can change the endpoint estimates without changing any of the available palettes.
    // Remember the previous trial so we can skip scoring those palettes again.
    var last_codes: u128 = undefined;
    const trial = if (mode_info.pbits == .none) null else &last_codes;
    // Use byte quantization for both initial estimates in modes 1 and 6. For modes 4 and 5,
    // specialize only the range. Sharing the projected trial with the refit quantizer keeps the
    // search loop smaller.
    const projected_kind: EndpointEstimate = if (mode == 1 or mode == 6) .byte_seed else .general;
    var best = quantizePair(
        source,
        included,
        mode_info,
        selection,
        seeds.bounds,
        null,
        trial,
        if (separate) .byte_seed else projected_kind,
    );
    if (iterations == 0 or valid == 0 or best.error_sum + scalar.error_sum == 0)
        return if (separate) scalar.join(
            best,
        ) else best;
    // A constant subset's visible samples choose the same selector. Refitting returns their common
    // color, so another trial would reproduce these palettes.
    if (std.meta.eql(
        seeds.bounds[0],
        seeds.bounds[1],
    )) return if (separate) scalar.join(best) else best;

    // Modes 4 and 5 have one color palette per estimate. Keep updates in the loop. Mode 1 tries
    // both values of a shared precision bit. Inlining those trials saves a pair copy on wide
    // targets but costs more than the copy on narrower ones.
    const lanes = std.simd.suggestVectorLength(u16) orelse 1;
    const quantizeUpdate = if (separate or (mode == 1 and lanes >= 16))
        inlineQuantizePair
    else
        quantizePair;
    const seed = seeds.principalAxis(source, valid, mode_info);
    if (!std.meta.eql(seed, seeds.bounds)) {
        const principal = quantizeUpdate(
            source,
            included,
            mode_info,
            selection,
            seed,
            &best,
            trial,
            projected_kind,
        );
        if (principal.error_sum < best.error_sum) best = principal;
        if (best.error_sum + scalar.error_sum == 0) return if (separate) scalar.join(
            best,
        ) else best;
    }
    for (0..iterations) |step| {
        const best_error = best.error_sum + scalar.error_sum;
        const fitted = fitStream(
            &source.components,
            included,
            count,
            mode_info.colorIndexBits(selection),
            best.indices[0],
            0,
            if (mode_info.hasJointAlpha()) 4 else 3,
        );
        const next = quantizeUpdate(
            source,
            included,
            mode_info,
            selection,
            fitted,
            &best,
            trial,
            .general,
        );
        const color_changed = selectorsChanged(best.indices[0], next.indices[0], valid);
        // With unchanged visible selectors, the next color solve would repeat this one. If even the
        // minimum scalar error would put the palette over budget, a final color fit needs no scalar
        // update.
        if (separate and next.error_sum >= options.color_error_limit) {
            if (!color_changed or step + 1 == iterations) break;
        }

        const updated_scalar = if (separate and !scalar_settled) updated: {
            if (step == 0) if (first_refit) |refit| break :updated refit;
            break :updated scalar.refit(source, included, count, mode_info, selection);
        } else scalar;
        if (next.error_sum + updated_scalar.error_sum >= best_error) break;
        if (separate) {
            scalar_settled = !selectorsChanged(scalar.indices, updated_scalar.indices, valid);
            scalar = updated_scalar;
        }
        best = next;
        // A refit repeats once both streams keep their visible selectors.
        if (best.error_sum + scalar.error_sum == 0 or (!color_changed and (!separate or
            scalar_settled))) break;
    }
    return if (separate) scalar.join(best) else best;
}

fn selectorsChanged(previous: IndexVector, next: IndexVector, valid: u16) bool {
    const differs: u16 = @bitCast(previous != next);
    return differs & valid != 0;
}

const ScalarPalette = struct {
    codes: [2]u8 = @splat(0),
    indices: IndexVector = @splat(0),
    error_sum: u32 = 0,

    fn quantize(
        source: *const SourceTile,
        included: @Vector(16, bool),
        comptime mode: Mode,
        selection: u1,
        bounds: [2][4]f32,
        previous: ?*const ScalarPalette,
    ) ScalarPalette {
        const precision = comptime mode.precision(3);
        const values: Endpoint.Channels = .{ bounds[0][3], bounds[1][3], 0, 0 };
        // Only the initial range comes directly from the source. Refits can be fractional.
        const nearest = if (previous == null) Endpoint.seedChoice(
            precision,
            values,
        ) else Endpoint.quantize(precision, Endpoint.midpointBins(values));
        const first = nearest.codes[0];
        const second = nearest.codes[1];
        if (previous) |palette| {
            if (first == palette.codes[0] and second == palette.codes[1]) return palette.*;
        }
        const a = nearest.colors[0];
        const b = nearest.colors[1];
        const samples = source.components[3];
        // Equal endpoints give every entry the same value. The usual tie rule selects index zero.
        const scalar = switch (mode.alphaIndexBits(selection)) {
            inline 2...3 => |width| scoreScalar(width, samples, a, b),
            else => unreachable,
        };
        const visible = @select(u16, included, scalar.errors, @as(NarrowErrors, @splat(0)));
        return .{
            .codes = .{ first, second },
            .indices = scalar.indices,
            .error_sum = sumDistances(visible),
        };
    }

    fn refit(
        self: *const ScalarPalette,
        source: *const SourceTile,
        included: @Vector(16, bool),
        count: u5,
        comptime mode: Mode,
        selection: u1,
    ) ScalarPalette {
        const fitted = fitStream(
            &source.components,
            included,
            count,
            mode.alphaIndexBits(selection),
            self.indices,
            3,
            4,
        );
        return quantize(source, included, mode, selection, fitted, self);
    }

    fn join(self: *const ScalarPalette, color: Pair) Pair {
        var pair = color;
        pair.endpoints[0][3] = self.codes[0];
        pair.endpoints[1][3] = self.codes[1];
        pair.indices[1] = self.indices;
        pair.error_sum += self.error_sum;
        return pair;
    }
};

fn rgbaValues(pixel: [4]u8) @Vector(4, f32) {
    return @floatFromInt(@as(@Vector(4, u8), pixel));
}

// All one-subset modes use the same visible texels. Modes 4 and 5 take the covariance of their
// three jointly indexed channels from the full RGBA covariance.
const TileEstimates = struct {
    texels: *const [16][4]u8,
    valid: u16,
    rgba: ?SampleCovariance = null,
    opaque_line: ?[2][4]u8 = null,

    fn covariance(self: *TileEstimates) *const SampleCovariance {
        if (self.rgba == null) self.rgba = SampleCovariance.init(self.texels, self.valid, 4);
        return &self.rgba.?;
    }
};

const SampleCovariance = struct {
    const Rgba = @Vector(4, f32);

    mean: Rgba,
    matrix: [4]Rgba,

    // Squared distance to the infinite line is a lower bound for any unrounded palette on it. For
    // 16 samples, total squared distance to the first endpoint is the covariance trace plus 16
    // times the squared mean offset. Subtract the part along the line, multiplying through by the
    // squared length to avoid division. Coincident endpoints pass the test automatically.
    inline fn rgbLineWithin(self: *const SampleCovariance, ends: [2][4]u8, cutoff: f32) bool {
        const start = rgbaValues(ends[0]);
        var direction = rgbaValues(ends[1]) - start;
        var offset = self.mean - start;
        direction[3] = 0;
        offset[3] = 0;
        const length_squared = @reduce(.Add, direction * direction);
        const trace = self.matrix[0][0] + self.matrix[1][1] + self.matrix[2][2];
        const total = trace + 16 * @reduce(.Add, offset * offset);
        const projected = multiply(self.matrix, direction, 3);
        const center = @reduce(.Add, direction * offset);
        const along = @reduce(.Add, direction * projected) + 16 * center * center;
        return (total - cutoff) * length_squared <= along;
    }

    // Eight power iterations starting on the most variable channel give an approximate principal
    // axis. Callers use the direction at its original scale. Square the matrix twice and compute
    // just the needed column of the eighth power.
    fn principalDirection(self: *const SampleCovariance, comptime components: usize) Rgba {
        // Sixteen samples of four bytes give a trace below 2^20. Scaling by 2^-10 bounds the eighth
        // power by 2^80. Even two samples one byte apart retain a component of 2^-88.
        var power = self.matrix;
        for (&power) |*row| row.* *= @as(Rgba, @splat(0x1p-10));
        inline for (0..2) |_| {
            var square: [4]Rgba = @splat(@splat(0));
            inline for (0..components) |i| square[i] = multiply(power, power[i], components);
            power = square;
        }

        // The original variances choose the starting channel. Keep the first on ties. On narrower
        // targets, indexing once costs less than selecting whole columns.
        if ((std.simd.suggestVectorLength(f32) orelse 1) < 8) {
            var largest: usize = 0;
            var maximum = self.matrix[0][0];
            inline for (1..components) |i| {
                if (self.matrix[i][i] > maximum) {
                    maximum = self.matrix[i][i];
                    largest = i;
                }
            }
            return multiply(power, power[largest], components);
        }

        // Select directly to keep the squared matrix in registers.
        var column = power[0];
        var largest_variance: Rgba = @splat(self.matrix[0][0]);
        inline for (1..components) |i| {
            const variance: Rgba = @splat(self.matrix[i][i]);
            column = @select(f32, variance > largest_variance, power[i], column);
            largest_variance = @max(largest_variance, variance);
        }
        return multiply(power, column, components);
    }

    inline fn multiply(matrix: [4]Rgba, vector: Rgba, comptime components: usize) Rgba {
        var result = matrix[0] * @as(Rgba, @splat(vector[0]));
        inline for (1..components) |i| result += matrix[i] * @as(Rgba, @splat(vector[i]));
        return result;
    }

    // In a rotated opaque block, constant alpha replaces one of the three color channels. Its row
    // and column are zero. Square the remaining symmetric 2×2 matrix three times to get the same
    // eighth power and choose the same column as principalDirection.
    inline fn twoChannelDirection(self: *const SampleCovariance, comptime fixed: usize) Rgba {
        const x = if (fixed == 0) 1 else 0;
        const y = if (fixed == 2) 1 else 2;
        var xx = self.matrix[x][x] * 0x1p-10;
        var xy = self.matrix[x][y] * 0x1p-10;
        var yy = self.matrix[y][y] * 0x1p-10;
        const start_x = xx >= yy;
        inline for (0..3) |_| {
            const square = xy * xy;
            xy = xx * xy + xy * yy;
            xx = xx * xx + square;
            yy = yy * yy + square;
        }
        var direction: Rgba = @splat(0);
        direction[x] = if (start_x) xx else xy;
        direction[y] = if (start_x) xy else yy;
        return direction;
    }

    fn colorChannels(self: *const SampleCovariance, rotation: u2) SampleCovariance {
        return switch (rotation) {
            inline 0...3 => |selected| selected_channels: {
                const order = comptime order: {
                    var channels: [4]i32 = .{ 0, 1, 2, 3 };
                    if (selected != 0) std.mem.swap(i32, &channels[selected - 1], &channels[3]);
                    channels[3] = -1;
                    break :order channels;
                };
                const zero: Rgba = @splat(0);
                var result: SampleCovariance = .{
                    .mean = @shuffle(f32, self.mean, zero, order),
                    .matrix = @splat(zero),
                };
                inline for (0..3) |row| {
                    result.matrix[row] = @shuffle(f32, self.matrix[order[row]], zero, order);
                }
                break :selected_channels result;
            },
        };
    }

    inline fn init(
        texels: *const [16][4]u8,
        valid: u16,
        comptime components: usize,
    ) SampleCovariance {
        // Mask whole texels, then add rows and columns without mixing channels. Each channel totals
        // at most 16 × 255, so the sums fit in u16 and convert exactly to f32.
        const pixels: @Vector(16, u32) = @bitCast(texels.*);
        const visible = @select(u32, texelLanes(valid), pixels, @as(@Vector(16, u32), @splat(0)));
        const rows: [4]@Vector(16, u8) = @bitCast(visible);
        const sums = @as(@Vector(16, u16), rows[0]) + rows[1] + rows[2] + rows[3];
        const columns: [4]@Vector(4, u16) = @bitCast(sums);
        const totals = columns[0] + columns[1] + columns[2] + columns[3];
        const count: f32 = @floatFromInt(@popCount(valid));
        const mean = @as(Rgba, @floatFromInt(totals)) / @as(Rgba, @splat(count));
        // The covariance is symmetric, so accumulate each off-diagonal product once.
        const adjacent_order: [4]i32 = if (components == 3) .{ 1, 2, 0, 3 } else .{ 1, 2, 3, 0 };
        var variance: Rgba = @splat(0);
        var adjacent: Rgba = @splat(0);
        var opposite: Rgba = @splat(0);
        var remaining = valid;
        while (remaining != 0) : (remaining &= remaining - 1) {
            const centered = rgbaValues(texels[@ctz(remaining)]) - mean;
            variance += centered * centered;
            adjacent += centered * @shuffle(f32, centered, undefined, adjacent_order);
            if (components == 4) opposite += centered * @shuffle(
                f32,
                centered,
                undefined,
                [4]i32{ 2, 3, 0, 1 },
            );
        }
        const covariance: [4]Rgba = if (components == 3) .{
            .{ variance[0], adjacent[0], adjacent[2], 0 },
            .{ adjacent[0], variance[1], adjacent[1], 0 },
            .{ adjacent[2], adjacent[1], variance[2], 0 },
            @splat(0),
        } else .{
            .{ variance[0], adjacent[0], opposite[0], adjacent[3] },
            .{ adjacent[0], variance[1], adjacent[1], opposite[1] },
            .{ opposite[0], adjacent[1], variance[2], adjacent[2] },
            .{ adjacent[3], opposite[1], adjacent[2], variance[3] },
        };
        return .{ .mean = mean, .matrix = covariance };
    }
};

// For a partition with constant alpha, the RGB range can give both projected endpoints. First
// require both corners to occur. A texel can match the sum of the channel minima only by matching
// every minimum, and likewise for the maxima.
fn hasAlignedRgbExtremes(source: *const SourceTile, valid: u16, bounds: [2][4]f32) bool {
    if (bounds[0][3] != bounds[1][3]) return false;
    const sums = source.components[0] + source.components[1] + source.components[2];
    inline for (bounds) |corner| {
        const target: ComponentVector = @splat(@intFromFloat(corner[0] + corner[1] + corner[2]));
        const matches: u16 = @bitCast(sums == target);
        if (matches & valid == 0) return false;
    }

    const span = @as(@Vector(4, f32), bounds[1]) - @as(@Vector(4, f32), bounds[0]);
    const varying: u4 = @bitCast(span != @as(@Vector(4, f32), @splat(0)));
    if (varying != 0b0111) {
        // With just one varying channel, its extrema are already the ends of the principal axis.
        return @popCount(varying) <= 1;
    }

    // The corners alone need not determine the principal axis. For any two channels X and Y,
    // positive covariance means X + Y has more variance than X - Y. If their spans sum to S, the
    // two corners alone give X + Y a sum of squared deviations of at least S²/2. Bound the
    // variation of X - Y across all visible texels together so an outlier can be offset by the
    // others. With positive covariance for every pair, power iteration gives a positive direction
    // and the corners are the projected extrema. Double the offsets from each channel midpoint to
    // work in whole bytes.
    var doubled: [3]ComponentVector = undefined;
    inline for (0..3) |channel| {
        const sum = bounds[0][channel] + bounds[1][channel];
        const center: ComponentVector = @splat(@intFromFloat(sum));
        const values = source.components[channel];
        doubled[channel] = values + values - center;
    }
    const largest = @max(doubled[0], doubled[1], doubled[2]);
    const smallest = @min(doubled[0], doubled[1], doubled[2]);
    // Each spread bounds twice the deviation of X - Y from the difference of the midpoints.
    // Centering at the mean can only reduce the sum of squares. Stay below 2S² with a margin for
    // floating-point rounding, using the smallest S to cover all three pairs.
    const spread: DistanceVector = @select(
        i16,
        texelLanes(valid),
        largest - smallest,
        @as(ComponentVector, @splat(0)),
    );
    const sum_squares = @reduce(.Add, spread * spread);
    const largest_span = @max(span[0], span[1], span[2]);
    const min_combined_span = span[0] + span[1] + span[2] - largest_span;
    return sum_squares <= @as(i32, @intFromFloat(1.75 * min_combined_span * min_combined_span));
}

fn principalEndpoints(
    source: *const SourceTile,
    valid: u16,
    comptime mode_info: Mode,
    bounds: [2][4]f32,
) [2][4]f32 {
    const texels = source.texels;
    const components: usize = if (comptime mode_info.hasJointAlpha()) 4 else 3;
    if (mode_info.subsets > 1 and hasAlignedRgbExtremes(source, valid, bounds)) return bounds;
    const geometry = covariance: {
        if (mode_info.subsets == 1) {
            if (source.tile_estimates) |cached| {
                const rgba = cached.covariance();
                break :covariance if (components == 3) rgba.colorChannels(
                    source.rotation,
                ) else rgba.*;
            }
        }
        std.debug.assert(source.rotation == 0);
        break :covariance SampleCovariance.init(texels, valid, components);
    };
    const projection = projectSamples(source, valid, components, geometry);
    // Save the extra fast candidate while the projection is available. When only one channel varies
    // its projected endpoints already coincide with the range.
    if (comptime std.meta.eql(mode_info, bc7.modes[6])) {
        if (source.tile_estimates) |cache| {
            const spans = @as(@Vector(4, f32), bounds[1]) - @as(@Vector(4, f32), bounds[0]);
            if (bounds[0][3] == 255 and @reduce(.Or, spans >= @as(@Vector(4, f32), @splat(25)))) {
                cache.opaque_line = projection.lineEndpoints(geometry.mean);
            }
        }
    }
    if (mode_info.secondary_index_bits == 0) {
        const extremes = projection.extremes(source);
        return .{ rgbaValues(extremes[0]), rgbaValues(extremes[1]) };
    }

    // Modes 4 and 5 fit the separate channel to its full range. Copy alpha into the color lane
    // selected by the rotation. The fourth lane always comes from the range, so there is no need to
    // move the displaced color there.
    const rotations: @Vector(4, u8) = .{ 1, 2, 3, 0 };
    const use_alpha = rotations == @as(@Vector(4, u8), @splat(source.rotation));
    var endpoints: [2][4]f32 = undefined;
    inline for (.{ projection.first_index, projection.second_index }, 0..) |index, i| {
        const pixel: @Vector(4, u8) = source.texels[index];
        const alpha: @Vector(4, u8) = @splat(pixel[3]);
        endpoints[i] = rgbaValues(@select(u8, use_alpha, alpha, pixel));
        endpoints[i][3] = bounds[i][3];
    }
    return endpoints;
}

const AxisProjection = struct {
    direction: @Vector(4, f32),
    low: f32,
    high: f32,
    first_index: u5,
    second_index: u5,

    fn extremes(self: AxisProjection, source: *const SourceTile) [2][4]u8 {
        return .{
            source.inChannelOrder(source.texels[self.first_index]),
            source.inChannelOrder(source.texels[self.second_index]),
        };
    }

    // The extreme texels can lie far to either side of the line through the mean. Project them back
    // onto that line so their off-axis colors do not tilt the whole palette.
    fn lineEndpoints(self: AxisProjection, mean: @Vector(4, f32)) [2][4]u8 {
        const Rgba = @Vector(4, f32);
        // Divide by the squared length to undo the projection scale. Rescale one factor in both
        // numerator and denominator so the dot product cannot overflow.
        const scaled = self.direction / @as(Rgba, @splat(@reduce(.Max, @abs(self.direction))));
        const step = scaled / @as(Rgba, @splat(@reduce(.Add, scaled * self.direction)));
        var ends: [2][4]u8 = undefined;
        inline for (&ends, [2]f32{ self.low, self.high }) |*color, coordinate| {
            const point = mean + step * @as(Rgba, @splat(coordinate));
            const rounded = point + @as(Rgba, @splat(0.5));
            const clamped = @min(@as(Rgba, @splat(255)), @max(@as(Rgba, @splat(0)), rounded));
            const bytes: @Vector(4, u8) = @intFromFloat(clamped);
            color.* = bytes;
        }
        return ends;
    }
};

inline fn projectSamples(
    source: *const SourceTile,
    valid: u16,
    comptime components: usize,
    geometry: SampleCovariance,
) AxisProjection {
    const mean = geometry.mean;
    const direction = projected_axis: {
        // Modes 4 and 5 can put a color channel on its own palette. Alpha takes its place.
        if (components == 3) switch (source.rotation) {
            0 => {},
            inline 1...3 => |rotation| {
                const alpha = rotation - 1;
                if (geometry.matrix[alpha][alpha] == 0) {
                    break :projected_axis geometry.twoChannelDirection(alpha);
                }
            },
        };
        break :projected_axis geometry.principalDirection(components);
    };
    // Project samples in parallel and keep the first visible texel at each extreme.
    const FloatLanes = @Vector(16, f32);
    var projected: [components]FloatLanes = undefined;
    inline for (0..components) |channel| {
        const values: FloatLanes = @floatFromInt(source.components[channel]);
        const center: FloatLanes = @splat(mean[channel]);
        const axis: FloatLanes = @splat(direction[channel]);
        projected[channel] = (values - center) * axis;
    }
    var projections = (projected[0] + projected[1]) + projected[2];
    if (components == 4) projections += projected[3];
    const included = texelLanes(valid);

    // The scaled covariance keeps every projection finite. Find both extremes without checking each
    // pair for NaNs. Keep the projection arithmetic above strict so close values retain their
    // order.
    const low, const high = extremes: {
        @setFloatMode(.optimized);
        const limit: FloatLanes = @splat(std.math.floatMax(f32));
        const min = @reduce(.Min, @select(f32, included, projections, limit));
        const max = @reduce(.Max, @select(f32, included, projections, -limit));
        break :extremes .{ min, max };
    };
    return .{
        .direction = direction,
        .low = low,
        .high = high,
        .first_index = @ctz(
            @as(u16, @bitCast(projections == @as(FloatLanes, @splat(low)))) & valid,
        ),
        .second_index = @ctz(
            @as(u16, @bitCast(projections == @as(FloatLanes, @splat(high)))) & valid,
        ),
    };
}

// Expand the BC7 table in parallel. For two and three bits the weights gain one extra unit at the
// halfway point. Four-bit weights add one unit at selectors 2, 6, 10 and 14 to a step of four.
fn selectorWeights(comptime bits: u3, indices: IndexVector) ComponentVector {
    const i: ComponentVector = indices;
    return switch (bits) {
        2 => i * @as(ComponentVector, @splat(21)) + (i >> @splat(1)),
        3 => i * @as(ComponentVector, @splat(9)) + (i >> @splat(2)),
        4 => (i << @splat(2)) + ((i + @as(ComponentVector, @splat(2))) >> @splat(2)),
        else => unreachable,
    };
}

test "BC7 least-squares weights match every stored selector" {
    inline for (2..5) |bits| {
        const weights = comptime bptc.interpolationWeights(bits);
        for (weights, 0..) |weight, index| {
            const actual = selectorWeights(bits, @splat(@intCast(index)));
            try std.testing.expectEqual(@as(ComponentVector, @splat(weight)), actual);
        }
    }
}

const ProductPairs = @Vector(8, i32);

// Sum adjacent products so a packed multiply-add can handle two texels at once. Each input is a
// byte component or a BC7 weight. The full sum is at most 16 × 255².
fn pairProducts(left: ComponentVector, right: ComponentVector) ProductPairs {
    const even = [8]i32{ 0, 2, 4, 6, 8, 10, 12, 14 };
    const odd = [8]i32{ 1, 3, 5, 7, 9, 11, 13, 15 };
    const even_right: ProductPairs = @shuffle(i16, right, undefined, even);
    const odd_right: ProductPairs = @shuffle(i16, right, undefined, odd);
    const even_left: ProductPairs = @shuffle(i16, left, undefined, even);
    const odd_left: ProductPairs = @shuffle(i16, left, undefined, odd);
    return even_right * even_left + odd_right * odd_left;
}

fn dotProduct(left: ComponentVector, right: ComponentVector) i32 {
    return @reduce(.Add, pairProducts(left, right));
}

// Reduce four dot products together. In each half, the first pass leaves two sums per input. The
// second leaves one per input, in the order supplied. Only the last addition crosses halves.
inline fn sumProducts(products: [4]ProductPairs) @Vector(4, i32) {
    const xy = addAdjacent(products[0], products[1]);
    const zw = addAdjacent(products[2], products[3]);
    const halves: [2]@Vector(4, i32) = @bitCast(addAdjacent(xy, zw));
    return halves[0] + halves[1];
}

inline fn addAdjacent(x: ProductPairs, y: ProductPairs) ProductPairs {
    // Negative indices select from y. Keep each group of four lanes in its original half.
    const even = [8]i32{ 0, 2, -1, -3, 4, 6, -5, -7 };
    const odd = [8]i32{ 1, 3, -2, -4, 5, 7, -6, -8 };
    return @shuffle(i32, x, y, even) + @shuffle(i32, x, y, odd);
}

test "BC7 grouped dot products keep channel order and include both halves" {
    const weights: ComponentVector = .{ 1, 4, 3, 9, 0, 5, 64, 2, 12, 7, 0, 9, 19, 21, 8, 17 };
    var products: [4]ProductPairs = undefined;
    var expected: @Vector(4, i32) = @splat(0);
    inline for (0..4) |channel| {
        var samples: ComponentVector = @splat(0);
        inline for (0..16) |i| {
            samples[i] = @intCast(i * (channel + 1) + channel);
            expected[channel] += @as(i32, samples[i]) * weights[i];
        }
        products[channel] = pairProducts(weights, samples);
    }
    try std.testing.expectEqual(expected, sumProducts(products));
}

inline fn weightedSums(
    components: *const [4]ComponentVector,
    weights: ComponentVector,
    comptime first: usize,
    comptime end: usize,
) @Vector(4, i32) {
    const lanes = std.simd.suggestVectorLength(u16) orelse 1;
    if (lanes >= 16 and end - first > 1) {
        var products: [4]ProductPairs = @splat(@splat(0));
        inline for (first..end) |channel| {
            products[channel] = pairProducts(weights, components[channel]);
        }
        return sumProducts(products);
    }

    var sums: @Vector(4, i32) = @splat(0);
    inline for (first..end) |channel| sums[channel] = dotProduct(weights, components[channel]);
    return sums;
}

// Refit both endpoints to the current selectors. BC7 assigns each texel two integer weights that
// sum to 64. Keep that scale through the dot products so every sum converts exactly to f32.
inline fn fitStream(
    components: *const [4]ComponentVector,
    included: @Vector(16, bool),
    count: u5,
    bits: u3,
    indices: IndexVector,
    comptime first: usize,
    comptime end: usize,
) [2][4]f32 {
    // Return both endpoints from the solver in one vector so wide targets can pass them in a
    // register. The quantizer addresses each endpoint by channel.
    return @bitCast(solveEndpoints(components, included, count, bits, indices, first, end));
}

noinline fn solveEndpoints(
    components: *const [4]ComponentVector,
    included: @Vector(16, bool),
    count: u5,
    bits: u3,
    indices: IndexVector,
    comptime first: usize,
    comptime end: usize,
) @Vector(8, f32) {
    const weights = switch (bits) {
        inline 2...4 => |width| selectorWeights(width, indices),
        else => unreachable,
    };
    const span: ComponentVector = @splat(64);
    const zero: ComponentVector = @splat(0);
    const a = @select(i16, included, span - weights, zero);
    const b = @select(i16, included, weights, zero);

    // With all sixteen weights in one vector, reduce the three dot products together. On narrower
    // targets use a + b = 64 to recover both diagonals from two shorter sums.
    const lanes = std.simd.suggestVectorLength(u16) orelse 1;
    const sum_aa, const sum_bb, const sum_ab = if (lanes >= 16) sums: {
        const terms = sumProducts(.{
            pairProducts(a, a),
            pairProducts(b, b),
            pairProducts(a, b),
            @splat(0),
        });
        break :sums .{ terms[0], terms[1], terms[2] };
    } else sums: {
        // The largest mixed product is 32², so sixteen fit in a signed 16-bit lane.
        const mixed: i32 = @reduce(.Add, a * b);
        const total_b = @as(i32, @reduce(.Add, b)) * 64;
        const total = @as(i32, count) * 64 * 64;
        break :sums .{ total - total_b - mixed, total_b - mixed, mixed };
    };
    const aa: f32 = @floatFromInt(sum_aa);
    const bb: f32 = @floatFromInt(sum_bb);
    const ab: f32 = @floatFromInt(sum_ab);
    const determinant = aa * bb - ab * ab;

    // Every channel uses the same selectors. Solve the two endpoint equations across channels,
    // leaving the lanes outside this stream at zero.
    const sums_a = weightedSums(components, a, first, end);
    const sums_b = weightedSums(components, b, first, end);
    const Channels = @Vector(4, f32);
    const av: Channels = @floatFromInt(sums_a);
    const bv: Channels = @floatFromInt(sums_b);
    // The determinant is 64² times the sum of squared weight differences over visible texel pairs.
    // Any unequal pair contributes at least 64² × 4², well above f32 rounding.
    if (determinant <= 0) {
        // All visible selectors agree. The two sums together give 64 times the sample total.
        const weight: f32 = @floatFromInt(@as(u16, count) * 64);
        const mean = (av + bv) / @as(Channels, @splat(weight));
        return std.simd.join(mean, mean);
    }
    const cross: Channels = @splat(ab);
    // The determinant contains four weight factors and the numerators contain three. Remove the
    // extra factor of 64 once for all channels and both endpoints.
    const divisor: Channels = @splat(determinant * (1.0 / 64.0));
    return std.simd.join(
        (av * @as(Channels, @splat(bb)) - bv * cross) / divisor,
        (bv * @as(Channels, @splat(aa)) - av * cross) / divisor,
    );
}

test "BC7 refits preserve full-scale samples and ignore masked selectors" {
    const white: ComponentVector = @splat(255);
    try std.testing.expectEqual(16 * 64 * 255, dotProduct(@splat(64), white));
    try std.testing.expectEqual(16 * 255 * 255, dotProduct(white, white));

    // With one interior selector and the two endpoints, the fitted line must pass through all three
    // samples. A masked white texel would move that line.
    inline for (2..5) |bits| {
        const last = (1 << bits) - 1;
        var selectors: IndexVector = @splat(0);
        selectors[5] = 1;
        selectors[15] = last;
        var channel = white;
        channel[0] = 0;
        channel[5] = @intCast(bptc.weight(bits, 1));
        channel[15] = 64;
        const samples: [4]ComponentVector = @splat(channel);
        const result = fitStream(&samples, texelLanes(0x8021), 3, bits, selectors, 0, 3);
        try std.testing.expectEqual(@as(f32, 0), result[0][0]);
        try std.testing.expectEqual(@as(f32, 64), result[1][0]);
    }
}

test "BC7 refits distinguish adjacent four-bit selectors" {
    // Only two texels are visible. Their weights differ by four, the smallest nonzero gap.
    var selectors: IndexVector = @splat(0);
    selectors[15] = 1;
    var samples: [4]ComponentVector = @splat(@splat(0));
    samples[0][15] = 15;
    const rgba = fitStream(&samples, texelLanes(0x8001), 2, 4, selectors, 0, 4);
    try std.testing.expectEqual(@as(f32, 0), rgba[0][0]);
    try std.testing.expectEqual(@as(f32, 240), rgba[1][0]);
}

test "BC7 refits a single visible selector to the mean of each active channel" {
    // Only texels 0, 5 and 15 use this stream. An interior selector gives both endpoints a nonzero
    // share of the sum.
    var samples: [4]ComponentVector = @splat(@splat(255));
    samples[0][0] = 0;
    samples[0][5] = 30;
    samples[0][15] = 60;
    samples[3][0] = 3;
    samples[3][5] = 12;
    samples[3][15] = 24;
    const visible = texelLanes(0x8021);
    const rgb = fitStream(&samples, visible, 3, 2, @splat(1), 0, 3);
    const scalar = fitStream(&samples, visible, 3, 3, @splat(5), 3, 4);
    try std.testing.expectEqual(@as([2][4]f32, @splat(.{ 30, 255, 255, 0 })), rgb);
    try std.testing.expectEqual(@as([2][4]f32, @splat(.{ 0, 0, 0, 13 })), scalar);
}

const EndpointEstimate = enum { byte_seed, general };

inline fn inlineQuantizePair(
    source: *const SourceTile,
    included: @Vector(16, bool),
    comptime mode_info: Mode,
    selection: u1,
    fitted: [2][4]f32,
    previous: ?*const Pair,
    last_codes: ?*u128,
    comptime estimate: EndpointEstimate,
) Pair {
    return @call(
        .always_inline,
        quantizePair,
        .{ source, included, mode_info, selection, fitted, previous, last_codes, estimate },
    );
}

fn quantizePair(
    source: *const SourceTile,
    included: @Vector(16, bool),
    comptime mode_info: Mode,
    selection: u1,
    fitted: [2][4]f32,
    previous: ?*const Pair,
    last_codes: ?*u128,
    comptime estimate: EndpointEstimate,
) Pair {
    const choices: usize = if (mode_info.pbits == .none) 1 else 2;
    const precision = comptime mode_info.precision(0);
    const alpha = comptime mode_info.hasJointAlpha();
    comptime {
        if (alpha) std.debug.assert(mode_info.precision(3) == precision);
    }
    const used: @Vector(4, bool) = .{ true, true, true, alpha };
    const implicit: Endpoint.Bytes = @splat(255);

    // The closest even and odd codes are adjacent. The lower code identifies both choices. Ignore
    // alpha when the color palette does not encode it.
    const Lanes = Endpoint.CodeLanes;
    const targets = [2]Lanes{ Endpoint.midpointBins(fitted[0]), Endpoint.midpointBins(fitted[1]) };
    var lower: [2]Lanes = undefined;
    if (choices == 2) {
        for (targets, &lower, fitted) |target, *base, value| {
            const code = switch (estimate) {
                .byte_seed => Endpoint.lowerSeedCode(precision, value),
                .general => Endpoint.lowerParityCode(precision, target),
            };
            base.* = @select(i16, used, code, @as(Lanes, @splat(0)));
        }
        if (last_codes) |last| {
            const key: u128 = @bitCast(lower);
            // The current pair beat or tied every palette in the last trial, even when a
            // principal-axis estimate lost to the initial range.
            if (previous) |pair| {
                if (last.* == key) return pair.*;
            }
            last.* = key;
        }
    }

    // Index both arrays by endpoint, precision bit and channel.
    var codes: [2][2][4]u8 = @splat(@splat(@splat(255)));
    var colors: [2][2][4]u8 = @splat(@splat(@splat(255)));
    for (&codes, &colors, targets, 0..) |*endpoint, *expanded, target, i| {
        const nearest: [choices]Endpoint = if (choices == 1) .{switch (estimate) {
            .byte_seed => Endpoint.seedChoice(precision, fitted[i]),
            .general => Endpoint.quantize(precision, target),
        }} else Endpoint.parityChoices(precision, lower[i]);
        inline for (nearest, 0..) |option, parity| {
            endpoint[parity] = @select(u8, used, option.codes, implicit);
            expanded[parity] = @select(u8, used, option.colors, implicit);
        }
    }
    // Refined opaque tiles can reuse entire palettes across shapes through the block cache.
    const mode7 = comptime std.meta.eql(mode_info, bc7.modes[7]);
    if (mode7 and source.palette_scores == null) {
        if (scoreMode7Palettes(source, included, codes, colors)) |best| return best;
    }
    const trial: EndpointTrial = .{
        .source = source,
        .included = included,
        .selection = selection,
        .codes = codes,
        .colors = colors,
        .previous = previous,
    };
    // Score independent precision choices before comparing their errors. This lets the next palette
    // start while the previous error sum is still being reduced. Keep the earlier choice on ties,
    // including the case where several palettes are exact.
    if (mode_info.pbits == .subset and source.palette_scores == null) {
        return trial.betterOf(mode_info, 0, 1);
    }
    if (comptime std.meta.eql(mode_info, bc7.modes[6])) {
        // A translucent block can match the first range palette exactly. On an opaque block both
        // even endpoints encode alpha 254, so that palette always misses.
        if (previous == null and (fitted[0][3] != 255 or fitted[1][3] != 255)) {
            return trial.stopAtExactFit(mode_info);
        }
        // With nearly opaque endpoints the four palettes follow the same RGB line to within a byte.
        // Short spans leave too little separation to rule out other colors.
        const lanes = std.simd.suggestVectorLength(f32) orelse 1;
        if (lanes >= 8 and lower[0][3] == 254 and lower[1][3] == 254) {
            const span: @Vector(4, i32) = lower[1] - lower[0];
            const length_squared = @reduce(.Add, span * span);
            if (length_squared >= 64 * 64) {
                if (scoreMode6Window(source, included, colors, lower, length_squared)) |best| {
                    return best;
                }
            }
        }
        // The low bit chooses the first endpoint. Group the trials by the second endpoint.
        const last_even = trial.betterOf(mode_info, 0, 1);
        const last_odd = trial.betterOf(mode_info, 2, 3);
        return if (last_even.error_sum <= last_odd.error_sum) last_even else last_odd;
    }
    return trial.stopAtExactFit(mode_info);
}

const EndpointTrial = struct {
    source: *const SourceTile,
    included: @Vector(16, bool),
    selection: u1,
    codes: [2][2][4]u8,
    colors: [2][2][4]u8,
    previous: ?*const Pair,

    // The fast encoder and the remaining modes can stop at the first exact match.
    inline fn stopAtExactFit(self: *const EndpointTrial, comptime mode: Mode) Pair {
        const parity_count: usize = switch (mode.pbits) {
            .none => 1,
            .subset => 2,
            .endpoint => 4,
        };
        var best: Pair = undefined;
        for (0..parity_count) |parity| {
            const candidate = self.evaluate(mode, parity);
            if (parity == 0 or candidate.error_sum < best.error_sum) best = candidate;
            if (best.error_sum == 0) break;
        }
        return best;
    }

    inline fn betterOf(
        self: *const EndpointTrial,
        comptime mode: Mode,
        first: usize,
        second: usize,
    ) Pair {
        const a = self.evaluate(mode, first);
        const b = self.evaluate(mode, second);
        return if (a.error_sum <= b.error_sum) a else b;
    }

    inline fn evaluate(self: *const EndpointTrial, comptime mode: Mode, parity: usize) Pair {
        const first = parity & 1;
        const second = if (mode.pbits == .endpoint) parity >> 1 else first;
        const raw = [2][4]u8{ self.codes[0][first], self.codes[1][second] };
        if (self.previous) |pair| {
            if (std.meta.eql(raw, pair.endpoints)) return pair.*;
        }
        const expanded = [2][4]u8{ self.colors[0][first], self.colors[1][second] };
        if (mode.pbits == .subset and self.source.palette_scores == null) return scoreMode1(
            self.source,
            self.included,
            raw,
            expanded,
        );
        return score(self.source, self.included, mode, self.selection, raw, expanded);
    }
};

// Without a cache, only this subset needs the score. Reduce its errors here so neither mode 1
// palette has to return sixteen distances to the caller.
noinline fn scoreMode1(
    source: *const SourceTile,
    included: @Vector(16, bool),
    codes: [2][4]u8,
    colors: [2][4]u8,
) Pair {
    const samples = source.components[0..3];
    const scores = nearestSelectors(u16, 3, 3, samples, colors, .per_color);
    // A saturated distance can hide a closer color. Keep selectors exact even for texels outside
    // the subset, but count only the visible errors in the score.
    const saturated: NarrowErrors = @splat(std.math.maxInt(u16));
    if (@reduce(.Or, scores.errors == saturated)) {
        return scoreMode1Wide(source, included, codes, colors);
    }
    const visible = @select(u16, included, scores.errors, @as(NarrowErrors, @splat(0)));
    return .{
        .endpoints = codes,
        .indices = .{ scores.indices, @splat(0) },
        .error_sum = sumDistances(visible),
    };
}

// Keep the storage for sixteen 32-bit distances off the common path.
noinline fn scoreMode1Wide(
    source: *const SourceTile,
    included: @Vector(16, bool),
    codes: [2][4]u8,
    colors: [2][4]u8,
) Pair {
    const scores = nearestSelectors(i32, 3, 3, source.components[0..3], colors, .per_color);
    const visible = @select(i32, included, scores.errors, @as(DistanceVector, @splat(0)));
    return .{
        .endpoints = codes,
        .indices = .{ scores.indices, @splat(0) },
        .error_sum = @intCast(@reduce(.Add, visible)),
    };
}

const Color = @Vector(4, i16);
const NarrowErrors = @Vector(16, u16);

inline fn sumDistances(errors: NarrowErrors) u32 {
    // Sum adjacent distances in 32-bit lanes. Their order within a word does not matter.
    const Words = @Vector(8, u32);
    const words: Words = @bitCast(errors);
    const pairs = (words & @as(Words, @splat(0xffff))) + (words >> @splat(16));
    return @reduce(.Add, pairs);
}

// Use one projection per texel to locate three likely selectors for all four precision choices. The
// projection only guides the search. Return null for a full search unless the exact distances below
// prove that no omitted selector could win.
noinline fn scoreMode6Window(
    source: *const SourceTile,
    included: @Vector(16, bool),
    colors: [2][2][4]u8,
    lower: [2]Endpoint.CodeLanes,
    length_squared: i32,
) ?Pair {
    // Center the line halfway between the adjacent codes at each endpoint. Doubling the
    // displacement keeps that offset of half a unit exact until the projection.
    const Floats = @Vector(16, f32);
    const span = lower[1] - lower[0];
    const one: ComponentVector = @splat(1);
    var dot: Floats = @splat(0);
    inline for (0..3) |channel| {
        const offset = source.components[channel] - @as(ComponentVector, @splat(lower[0][channel]));
        const centered: Floats = @floatFromInt(offset + offset - one);
        dot += centered * @as(Floats, @splat(@floatFromInt(span[channel])));
    }
    const scale: Floats = @splat((15.0 / 2.0) / @as(f32, @floatFromInt(length_squared)));
    const projected = @min(@as(Floats, @splat(15)), @max(@as(Floats, @splat(0)), dot * scale));
    const center: ComponentVector = @intFromFloat(projected + @as(Floats, @splat(0.5)));
    const last: ComponentVector = @splat(15);
    const zero: ComponentVector = @splat(0);
    const left = @max(center - one, zero);
    const right = @min(center + one, last);
    const scores = .{
        mode6SelectorErrors(source, colors, left),
        mode6SelectorErrors(source, colors, center),
        mode6SelectorErrors(source, colors, right),
    };
    var worst: NarrowErrors = @splat(0);
    // All three selector scores are available for every precision choice. Select the indices
    // alongside the endpoints to avoid a hard-to-predict branch on every improvement. Visiting the
    // choices in order and keeping the first minimum preserves ties.
    var best: Pair = undefined;
    inline for (0..4) |parity| {
        const nearest = @min(scores[0][parity], scores[1][parity], scores[2][parity]);
        worst = @max(worst, nearest);
        const total = sumDistances(@select(u16, included, nearest, @as(NarrowErrors, @splat(0))));
        const indices = @select(
            i16,
            nearest == scores[0][parity],
            left,
            @select(i16, nearest == scores[1][parity], center, right),
        );
        const candidate: Pair = .{
            .endpoints = .{ colors[0][parity & 1], colors[1][parity >> 1] },
            .indices = .{ @as(IndexVector, @intCast(indices)), @splat(0) },
            .error_sum = total,
        };
        best = if (parity == 0) candidate else betterMode6Pair(best, candidate);
    }

    // Each component changes monotonically from the first omitted selector to its endpoint.
    // Interpolating the lower codes bounds all four palettes from below. Adding one bounds them
    // from above. Distance to this RGB box also bounds the full RGBA error from below.
    const two: ComponentVector = @splat(2);
    const rounding: ComponentVector = @splat(32);
    var outside: [2]NarrowErrors = @splat(@splat(0));
    inline for (0..2) |side| {
        const first = if (side == 0) @max(center - two, zero) else @min(center + two, last);
        const weight = selectorWeights(4, @intCast(first));
        inline for (0..3) |channel| {
            const endpoint: ComponentVector = @splat(lower[side][channel]);
            const start: ComponentVector = @splat(lower[0][channel]);
            const delta: ComponentVector = @splat(span[channel]);
            const boundary = start + ((delta * weight + rounding) >> @splat(6));
            const low = @min(boundary, endpoint);
            const high = @max(boundary, endpoint) + one;
            const x = source.components[channel];
            const distance: NarrowErrors = @bitCast(x - @min(high, @max(x, low)));
            outside[side] +|= distance *% distance;
        }
    }
    // Earlier selectors win ties. The strict left comparison also rejects saturated minima, even
    // for hidden texels whose selectors still appear in the block.
    const unbounded: NarrowErrors = @splat(0xffff);
    const before = @select(u16, center < two, unbounded, outside[0]);
    const after = @select(u16, center > last - two, unbounded, outside[1]);
    if (@reduce(.Or, worst >= before) or @reduce(.Or, worst > after)) return null;
    return best;
}

inline fn betterMode6Pair(first: Pair, second: Pair) Pair {
    const keep = first.error_sum <= second.error_sum;
    const Endpoints = @Vector(8, u8);
    const endpoints = @select(
        u8,
        @as(@Vector(8, bool), @splat(keep)),
        @as(Endpoints, @bitCast(first.endpoints)),
        @as(Endpoints, @bitCast(second.endpoints)),
    );
    const indices = @select(
        u8,
        @as(@Vector(16, bool), @splat(keep)),
        first.indices[0],
        second.indices[0],
    );
    return .{
        .endpoints = @bitCast(endpoints),
        .indices = .{ indices, @splat(0) },
        .error_sum = @min(first.error_sum, second.error_sum),
    };
}

inline fn mode6SelectorErrors(
    source: *const SourceTile,
    colors: [2][2][4]u8,
    indices: ComponentVector,
) [4]NarrowErrors {
    const weight = selectorWeights(4, @intCast(indices));
    const rounding: ComponentVector = @splat(32);
    var errors: [4]NarrowErrors = @splat(@splat(0));
    inline for (0..3) |channel| {
        inline for (0..4) |parity| {
            const a: ComponentVector = @splat(colors[0][parity & 1][channel]);
            const b: ComponentVector = @splat(colors[1][parity >> 1][channel]);
            const value = a + (((b - a) * weight + rounding) >> @splat(6));
            const distance: NarrowErrors = @bitCast(source.components[channel] - value);
            errors[parity] +|= distance *% distance;
        }
    }

    // Alpha is 254 or 255. No mode 6 weight is exactly halfway, so the nearer endpoint determines
    // the rounded alpha.
    const first_half = indices < @as(ComponentVector, @splat(8));
    const even = squaredDifference(source.components[3], 254);
    const odd = squaredDifference(source.components[3], 255);
    errors[0] +|= even;
    errors[1] +|= @select(u16, first_half, odd, even);
    errors[2] +|= @select(u16, first_half, even, odd);
    errors[3] +|= odd;
    return errors;
}

test "BC7 mode 6 projected selectors match exhaustive scoring or request a full search" {
    var prng = std.Random.DefaultPrng.init(0xb7c6);
    const random = prng.random();
    var accepted: usize = 0;
    for (0..256) |trial| {
        var lower: [2]Endpoint.CodeLanes = undefined;
        var colors: [2][2][4]u8 = undefined;
        for (&lower, &colors) |*base, *choices| {
            base.* = @splat(254);
            inline for (0..3) |c| base.*[c] = random.uintLessThan(u8, 255);
            const pair = Endpoint.parityChoices(8, base.*);
            choices.* = .{ pair[0].colors, pair[1].colors };
        }
        const span: @Vector(4, i32) = lower[1] - lower[0];
        const length_squared = @reduce(.Add, span * span);
        if (length_squared < 64 * 64) continue;

        var texels: [16][4]u8 = undefined;
        for (&texels, bptc.interpolationWeights(4)) |*texel, weight| {
            for (0..4) |c| {
                const a = colors[0][trial & 1][c];
                const b = colors[1][(trial >> 1) & 1][c];
                const value = bc7.interpolateComponent(a, b, weight);
                texel[c] = value +| random.uintLessThan(u8, 4) -| random.uintLessThan(u8, 4);
            }
        }
        const included = texelLanes(0xb47f);
        const source = SourceTile.init(&texels);
        const actual = scoreMode6Window(
            &source,
            included,
            colors,
            lower,
            length_squared,
        ) orelse continue;
        accepted += 1;
        var expected: Pair = undefined;
        for (0..4) |parity| {
            const ends = [2][4]u8{ colors[0][parity & 1], colors[1][parity >> 1] };
            const candidate = score(&source, included, bc7.modes[6], 0, ends, ends);
            if (parity == 0 or candidate.error_sum < expected.error_sum) expected = candidate;
        }
        try std.testing.expectEqual(expected, actual);
    }
    try std.testing.expect(accepted >= 128);
}

test "BC7 mode 6 checks the projected distances of hidden texels" {
    const lower = [2]Endpoint.CodeLanes{ .{ 0, 0, 0, 254 }, .{ 254, 0, 0, 254 } };
    const colors = [2][2][4]u8{
        .{ .{ 0, 0, 0, 254 }, .{ 1, 1, 1, 255 } },
        .{ .{ 254, 0, 0, 254 }, .{ 255, 1, 1, 255 } },
    };
    var texels: [16][4]u8 = @splat(.{ 0, 0, 0, 255 });
    const included = texelLanes(0x7fff);
    const length_squared = 254 * 254;
    for ([_][4]u8{
        .{ 0, 0, 0, 255 }, // All selectors are provable.
        .{ 0, 0, 0, 210 }, // Alpha error exceeds the RGB bound for omitted selectors.
        @splat(255), // The squared distance saturates.
    }, 0..) |hidden, i| {
        texels[15] = hidden;
        const source = SourceTile.init(&texels);
        const best = scoreMode6Window(&source, included, colors, lower, length_squared);
        try std.testing.expectEqual(i == 0, best != null);
    }
}

const Mode7Score = struct {
    parity: usize,
    indices: IndexVector,
    errors: NarrowErrors,
    sum: u32,

    inline fn better(a: Mode7Score, b: Mode7Score) Mode7Score {
        // The winning precision bits vary from block to block. Select both vectors with the same
        // mask so the saturation check sees the errors for the chosen selectors.
        const keep_first = a.sum <= b.sum;
        const mask: @Vector(16, bool) = @splat(keep_first);
        return .{
            .parity = if (keep_first) a.parity else b.parity,
            .indices = @select(u8, mask, a.indices, b.indices),
            .errors = @select(u16, mask, a.errors, b.errors),
            .sum = @min(a.sum, b.sum),
        };
    }
};

// Mode 7 gives each endpoint its own precision bit. Each of the four endpoint colors occurs in two
// palettes. Score it once and evaluate just the two interior colors for each pairing.
inline fn scoreMode7Palettes(
    source: *const SourceTile,
    included: @Vector(16, bool),
    codes: [2][2][4]u8,
    colors: [2][2][4]u8,
) ?Pair {
    var endpoint_errors: [2][2]NarrowErrors = undefined;
    inline for (0..2) |endpoint| {
        inline for (0..2) |bit| {
            const color: Color = @as(@Vector(4, u8), colors[endpoint][bit]);
            endpoint_errors[endpoint][bit] = colorDistance(u16, 4, &source.components, color);
        }
    }

    var scores: [4]Mode7Score = undefined;
    inline for (0..4) |parity| {
        const first_bit = parity & 1;
        const last_bit = parity >> 1;
        const first: Color = @as(@Vector(4, u8), colors[0][first_bit]);
        const last: Color = @as(@Vector(4, u8), colors[1][last_bit]);
        const offset = (last - first) * @as(Color, @splat(@intCast(bptc.weight(2, 1))));
        const shift: @Vector(4, u4) = @splat(6);
        const rounding: Color = @splat(32);
        const left = first + ((rounding + offset) >> shift);
        const right = last + ((rounding - offset) >> shift);
        const d0 = endpoint_errors[0][first_bit];
        const d1 = colorDistance(u16, 4, &source.components, left);
        const d2 = colorDistance(u16, 4, &source.components, right);
        const d3 = endpoint_errors[1][last_bit];
        const nearest = @min(d0, d1, d2, d3);
        const visible = @select(u16, included, nearest, @as(NarrowErrors, @splat(0)));

        // Replace on ties from the highest selector down so the lowest wins.
        var selectors = @select(
            u8,
            d2 == nearest,
            @as(IndexVector, @splat(2)),
            @as(IndexVector, @splat(3)),
        );
        selectors = @select(u8, d1 == nearest, @as(IndexVector, @splat(1)), selectors);
        selectors = @select(u8, d0 == nearest, @as(IndexVector, @splat(0)), selectors);
        scores[parity] = .{
            .parity = parity,
            .indices = selectors,
            .errors = nearest,
            .sum = sumDistances(visible),
        };
    }

    // Compare the two pairs independently. The earlier palette wins each tie, just as it would in a
    // scan through all four precision choices.
    const last_even = scores[0].better(scores[1]);
    const last_odd = scores[2].better(scores[3]);
    const best = last_even.better(last_odd);
    // Saturation can only lower a score. An exact winner beats every underestimated rival. If the
    // winner itself saturated, retry through the ordinary palette search.
    const limit: NarrowErrors = @splat(std.math.maxInt(u16));
    if (@reduce(.Or, best.errors == limit)) return null;
    const winner = best.parity;
    return .{
        .endpoints = .{ codes[0][winner & 1], codes[1][winner >> 1] },
        .indices = .{ best.indices, @splat(0) },
        .error_sum = best.sum,
    };
}

test "BC7 fitting matches a direct scan of legal precision bits and selectors" {
    var prng = std.Random.DefaultPrng.init(0xbc7e);
    const random = prng.random();
    inline for (bc7.modes) |mode| {
        const channels = comptime if (mode.hasJointAlpha()) 4 else 3;
        const precision = comptime mode.precision(0);
        const pair_count: usize = switch (mode.pbits) {
            .none => 1,
            .subset => 2,
            .endpoint => 4,
        };
        for (0..16) |trial| {
            var texels: [16][4]u8 = undefined;
            random.bytes(std.mem.asBytes(&texels));
            const source = SourceTile.init(&texels);
            const valid: u16 = if (trial % 2 == 0) 0xffff else 0x0753;
            const selection: u1 = @intFromBool(mode.has_index_selection and trial % 4 >= 2);
            var targets: [2][4]f32 = undefined;
            for (&targets) |*endpoint| {
                for (endpoint) |*value| {
                    const byte: f32 = @floatFromInt(random.int(u8));
                    value.* = byte + 0.5;
                }
            }
            const actual = quantizePair(
                &source,
                texelLanes(valid),
                mode,
                selection,
                targets,
                null,
                null,
                .general,
            );
            var best: Pair = undefined;
            for (0..pair_count) |bits| {
                var candidate: Pair = .{
                    .endpoints = @splat(@splat(255)),
                    .indices = @splat(@splat(0)),
                    .error_sum = 0,
                };
                var colors: [2][4]u8 = undefined;
                for (0..2) |endpoint| {
                    const bit = if (mode.pbits == .subset) bits else bits >> @intCast(endpoint);
                    for (0..channels) |channel| {
                        var closest = std.math.inf(f32);
                        for (0..@as(usize, 1) << precision) |code| {
                            if (mode.pbits != .none and code & 1 != bit & 1) continue;
                            const expanded = bc7.expand(@intCast(code), precision);
                            const value: f32 = @floatFromInt(expanded);
                            const distance = @abs(targets[endpoint][channel] - value);
                            if (distance >= closest) continue;
                            closest = distance;
                            candidate.endpoints[endpoint][channel] = @intCast(code);
                            colors[endpoint][channel] = expanded;
                        }
                    }
                }
                const weights: []const u8 = switch (mode.colorIndexBits(selection)) {
                    inline 2...4 => |width| &bptc.interpolationWeights(width),
                    else => unreachable,
                };
                for (texels, 0..) |texel, lane| {
                    if (valid & (@as(u16, 1) << @intCast(lane)) == 0) continue;
                    var minimum: u32 = std.math.maxInt(u32);
                    for (weights, 0..) |weight, index| {
                        var distance: u32 = 0;
                        for (0..channels) |channel| {
                            const sample = bc7.interpolateComponent(
                                colors[0][channel],
                                colors[1][channel],
                                weight,
                            );
                            const delta = @as(i32, texel[channel]) - sample;
                            distance += @intCast(delta * delta);
                        }
                        if (distance >= minimum) continue;
                        minimum = distance;
                        candidate.indices[0][lane] = @intCast(index);
                    }
                    candidate.error_sum += minimum;
                }
                if (bits == 0 or candidate.error_sum < best.error_sum) best = candidate;
            }
            try std.testing.expectEqual(best.error_sum, actual.error_sum);
            try std.testing.expectEqual(best.endpoints, actual.endpoints);
            for (0..16) |lane| {
                if (valid & (@as(u16, 1) << @intCast(lane)) == 0) continue;
                try std.testing.expectEqual(best.indices[0][lane], actual.indices[0][lane]);
            }
        }
    }
}

test "BC7 mode 6 keeps the earlier endpoint pair when two palettes are exact" {
    const texels: [16][4]u8 = @splat(@splat(255));
    const source = SourceTile.init(&texels);
    const estimate: [2][4]f32 = .{ @splat(255), .{ 0, 0, 0, 255 } };
    // White requires an odd first endpoint. Both choices for the second are exact.
    const best = quantizePair(
        &source,
        texelLanes(0xffff),
        bc7.modes[6],
        0,
        estimate,
        null,
        null,
        .byte_seed,
    );
    try std.testing.expectEqual(0, best.error_sum);
    try std.testing.expectEqual([2][4]u8{ @splat(255), .{ 0, 0, 0, 254 } }, best.endpoints);
}

test "BC7 mode 1 keeps the even precision bit on equal errors" {
    // The two constant palettes reconstruct RGB as either zero or two.
    const texels: [16][4]u8 = @splat(.{ 1, 1, 1, 255 });
    const source = SourceTile.init(&texels);
    const estimate: [2][4]f32 = @splat(.{ 1, 1, 1, 255 });
    const best = quantizePair(
        &source,
        texelLanes(0xffff),
        bc7.modes[1],
        0,
        estimate,
        null,
        null,
        .byte_seed,
    );
    try std.testing.expectEqual(16 * 3, best.error_sum);
    try std.testing.expectEqual([2][4]u8{ .{ 0, 0, 0, 255 }, .{ 0, 0, 0, 255 } }, best.endpoints);
}

test "BC7 mode 1 accumulates narrow distances without wrapping their sum" {
    const texels: [16][4]u8 = @splat(.{ 136, 136, 136, 255 });
    const source = SourceTile.init(&texels);
    const codes = [2][4]u8{ .{ 0, 0, 0, 255 }, .{ 2, 2, 2, 255 } };
    const colors = [2][4]u8{ .{ 0, 0, 0, 255 }, .{ 4, 4, 4, 255 } };
    const best = scoreMode1(&source, texelLanes(0xff0f), codes, colors);
    try std.testing.expectEqual(12 * 3 * 132 * 132, best.error_sum);
}

test "BC7 mode 1 subset scores preserve selectors when a hidden texel saturates" {
    var texels: [16][4]u8 = @splat(@splat(0));
    texels[0] = @splat(255);
    texels[1] = @splat(3);
    const source = SourceTile.init(&texels);
    const codes = [2][4]u8{ .{ 0, 0, 0, 255 }, .{ 2, 2, 2, 255 } };
    const colors = [2][4]u8{ .{ 0, 0, 0, 255 }, .{ 4, 4, 4, 255 } };
    for ([_]u16{ 0xffff, 0xfffe }) |valid| {
        const included = texelLanes(valid);
        const expected = score(&source, included, bc7.modes[1], 0, codes, colors);
        const actual = scoreMode1(&source, included, codes, colors);
        try std.testing.expectEqual(expected.error_sum, actual.error_sum);
        try std.testing.expectEqual(expected.indices, actual.indices);
    }
}

test "BC7 checks both precision bits before treating a palette as repeated" {
    const texels: [16][4]u8 = @splat(.{ 4, 4, 4, 255 });
    const source = SourceTile.init(&texels);
    const included = texelLanes(0xffff);
    const mode = bc7.modes[1];
    var last_codes: u128 = undefined;

    // At 2 the odd code wins. Moving to 3 leaves that code unchanged, but now the even code
    // reconstructs 4 exactly.
    const first: [2][4]f32 = @splat(.{ 2, 2, 2, 255 });
    const second: [2][4]f32 = @splat(.{ 3, 3, 3, 255 });
    const initial = quantizePair(&source, included, mode, 0, first, null, &last_codes, .byte_seed);
    try std.testing.expectEqual(16 * 3 * 4, initial.error_sum);
    const improved = quantizePair(
        &source,
        included,
        mode,
        0,
        second,
        &initial,
        &last_codes,
        .byte_seed,
    );
    try std.testing.expectEqual(0, improved.error_sum);
}

test "BC7 repeat checks ignore unused alpha but distinguish joint alpha" {
    const texels: [16][4]u8 = @splat(.{ 90, 70, 55, 255 });
    const source = SourceTile.init(&texels);
    const included = texelLanes(0xffff);
    const low: [2][4]f32 = @splat(.{ 90, 70, 55, 0 });
    const high: [2][4]f32 = @splat(.{ 90, 70, 55, 255 });
    inline for (.{ 1, 6 }) |number| {
        const mode = bc7.modes[number];
        var key: u128 = undefined;
        const first = quantizePair(&source, included, mode, 0, low, null, &key, .byte_seed);
        const first_key = key;
        const next = quantizePair(&source, included, mode, 0, high, &first, &key, .byte_seed);
        if (number == 1) {
            try std.testing.expectEqual(first_key, key);
            try std.testing.expectEqual(first, next);
        } else {
            try std.testing.expect(key != first_key);
            try std.testing.expect(next.error_sum < first.error_sum);
        }
    }
}

test "BC7 mode 7 compares both precision pairs with full subset sums" {
    // The two mixed palettes tie. The first has the odd endpoint first. Summing only in 16 bits
    // would let the worse all-even palette win after wraparound.
    const texels: [16][4]u8 = @splat(@splat(33));
    const source = SourceTile.init(&texels);
    const codes = [2][2][4]u8{ .{ @splat(0), @splat(17) }, .{ @splat(0), @splat(17) } };
    const colors = [2][2][4]u8{ .{ @splat(0), @splat(69) }, .{ @splat(0), @splat(69) } };
    const best = scoreMode7Palettes(&source, texelLanes(0xffff), codes, colors).?;
    try std.testing.expectEqual([2][4]u8{ @splat(17), @splat(0) }, best.endpoints);
    try std.testing.expectEqual(16 * 4 * 10 * 10, best.error_sum);
    try std.testing.expectEqual(2, best.indices[0][0]);
}

test "BC7 shared mode 7 scores preserve ties and retry saturated winners" {
    var texels: [16][4]u8 = @splat(@splat(0));
    var source = SourceTile.init(&texels);
    const codes = [2][2][4]u8{ .{ @splat(0), @splat(1) }, .{ @splat(2), @splat(3) } };
    const colors = [2][2][4]u8{ .{ @splat(0), @splat(4) }, .{ @splat(8), @splat(12) } };
    // Both palettes starting at black are exact. The first precision-bit pairing wins.
    const visible = scoreMode7Palettes(&source, texelLanes(1), codes, colors).?;
    try std.testing.expectEqual(0, visible.error_sum);
    try std.testing.expectEqual(codes[0][0], visible.endpoints[0]);
    try std.testing.expectEqual(codes[1][0], visible.endpoints[1]);
    // Clipped texels still have stored selectors. Keep them exact on a wide retry.
    texels[1] = @splat(255);
    source = SourceTile.init(&texels);
    try std.testing.expectEqual(null, scoreMode7Palettes(&source, texelLanes(1), codes, colors));
    try std.testing.expectEqual(null, scoreMode7Palettes(&source, texelLanes(3), codes, colors));
}

const DistanceVector = @Vector(16, i32);
const ComponentVector = @Vector(16, i16);
const IndexVector = @Vector(16, u8);

fn score(
    source: *const SourceTile,
    included: @Vector(16, bool),
    comptime mode_info: Mode,
    selection: u1,
    raw: [2][4]u8,
    endpoints: [2][4]u8,
) Pair {
    const channels = comptime if (mode_info.hasJointAlpha()) 4 else 3;
    const primary = switch (mode_info.colorIndexBits(selection)) {
        inline 2...4 => |width| scorePrimaryStream(
            width,
            channels,
            mode_info.subsets > 1,
            source,
            endpoints,
        ),
        else => unreachable,
    };
    return .{
        .endpoints = raw,
        .indices = .{ primary.indices, @splat(0) },
        .error_sum = @intCast(@reduce(
            .Add,
            @select(i32, included, primary.errors, @as(DistanceVector, @splat(0))),
        )),
    };
}

const StreamScore = SelectorScores(i32);

fn SelectorScores(comptime Distance: type) type {
    return struct { errors: @Vector(16, Distance), indices: IndexVector };
}

inline fn scoreScalar(
    comptime width: u3,
    samples: ComponentVector,
    first: u8,
    last: u8,
) SelectorScores(u16) {
    // One squared byte difference fits in u16, so the nearest selector is always exact.
    return nearestSelectors(
        u16,
        width,
        1,
        &.{samples},
        .{ @splat(first), @splat(last) },
        .per_color,
    );
}

// The score and nearest selector of every texel depend on the palette, regardless of which texels a
// partition ends up using.
const PaletteScores = struct {
    const Slot = u5;
    const Entry = struct { endpoints: u64, layout: u4, score: StreamScore };
    const rgb_mask: u64 = @bitCast([2][4]u8{ .{ 255, 255, 255, 0 }, .{ 255, 255, 255, 0 } });

    used: u32 = 0,
    entries: [1 << @bitSizeOf(Slot)]Entry = undefined,

    fn get(
        self: *PaletteScores,
        comptime width: u3,
        comptime end: usize,
        source: *const SourceTile,
        endpoints: [2][4]u8,
    ) StreamScore {
        const mask = if (end == 3) rgb_mask else std.math.maxInt(u64);
        const colors = @as(u64, @bitCast(endpoints)) & mask;
        const layout = @as(u4, width) | (@as(u4, @intFromBool(end == 4)) << 3);
        const hash = (colors ^ @as(u64, layout)) *% 0x9e37_79b9_7f4a_7c15;
        const index: Slot = @truncate(hash >> (64 - @bitSizeOf(Slot)));
        const bit = @as(u32, 1) << index;
        const entry = &self.entries[index];
        if (self.used & bit != 0 and entry.endpoints == colors and entry.layout == layout) {
            return entry.score;
        }
        const scores = scoreStream(width, end, source, endpoints);
        entry.* = .{ .endpoints = colors, .layout = layout, .score = scores };
        self.used |= bit;
        return scores;
    }
};

fn scorePrimaryStream(
    comptime width: u3,
    comptime channels: usize,
    comptime partitioned: bool,
    source: *const SourceTile,
    endpoints: [2][4]u8,
) StreamScore {
    if (partitioned) {
        if (source.palette_scores) |cache| return cache.get(width, channels, source, endpoints);
    }
    return scoreStream(width, channels, source, endpoints);
}

fn scoreStream(
    comptime width: u3,
    comptime channels: usize,
    source: *const SourceTile,
    endpoints: [2][4]u8,
) StreamScore {
    // Mode 7 scores four precision-bit combinations per endpoint estimate. Keep its four-color RGBA
    // sweep in the caller to avoid returning an intermediate score each time.
    const modifier = if (width == 2 and channels == 4) .always_inline else .never_inline;

    // Mode 6 has no midpoint selector. Equal or adjacent alpha endpoints give one value per half.
    const alpha_span = @abs(@as(i16, endpoints[0][3]) - endpoints[1][3]);
    if (width == 4 and channels == 4 and alpha_span <= 1) {
        return @call(modifier, scorePalette, .{ width, channels, source, endpoints, .per_half });
    }
    return @call(modifier, scorePalette, .{ width, channels, source, endpoints, .per_color });
}

const AlphaScoring = enum { per_color, per_half };

fn scorePalette(
    comptime width: u3,
    comptime channels: usize,
    source: *const SourceTile,
    endpoints: [2][4]u8,
    comptime alpha: AlphaScoring,
) StreamScore {
    const components = source.components[0..channels];
    const scores = nearestSelectors(u16, width, channels, components, endpoints, alpha);
    const saturated = @as(@Vector(16, u16), @splat(std.math.maxInt(u16)));
    // An unsaturated winner is exact because saturation can only affect larger distances.
    if (!@reduce(.Or, scores.errors == saturated)) {
        return .{ .errors = @intCast(scores.errors), .indices = scores.indices };
    }
    return nearestSelectors(i32, width, channels, components, endpoints, .per_color);
}

// Each half of the palette starts at an endpoint and steps toward the other. Measure the samples
// from that endpoint so palettes with the same signed span can share the rounded steps.
fn PaletteHalf(comptime width: u3, comptime channels: usize) type {
    return struct {
        const Self = @This();
        const half_size: usize = 1 << (width - 1);
        const Steps = [half_size]i16;
        const offsets = blk: {
            @setEvalBranchQuota(10_000);
            const weights = bptc.interpolationWeights(width);
            var table: [511]Steps = undefined;
            for (&table, 0..) |*row, index| {
                const span = @as(i16, @intCast(index)) - 255;
                for (row, weights[0..half_size]) |*step, weight| {
                    step.* = (span * weight + 32) >> 6;
                }
            }
            break :blk table;
        };

        samples: [channels]ComponentVector,
        steps: [channels]*const Steps,

        inline fn init(
            components: *const [channels]ComponentVector,
            start: Color,
            end: Color,
        ) Self {
            var half: Self = undefined;
            inline for (0..channels) |channel| {
                const span = end[channel] - start[channel];
                half.steps[channel] = &offsets[@intCast(span + 255)];
                const origin: ComponentVector = @splat(start[channel]);
                half.samples[channel] = components[channel] - origin;
            }
            return half;
        }

        inline fn distances(self: *const Self, comptime index: usize) NarrowErrors {
            var errors: NarrowErrors = @splat(0);
            inline for (self.samples, self.steps) |samples, steps| {
                errors +|= squaredDifference(samples, if (index == 0) 0 else steps[index]);
            }
            return errors;
        }
    };
}

fn nearestSelectors(
    comptime Distance: type,
    comptime width: u3,
    comptime channels: usize,
    components: *const [channels]ComponentVector,
    endpoints: [2][4]u8,
    comptime alpha: AlphaScoring,
) SelectorScores(Distance) {
    const color_channels = if (alpha == .per_half) 3 else channels;
    const samples = components[0..color_channels];
    const weights = comptime bptc.interpolationWeights(width);
    const Scores = @Vector(16, Distance);
    const first: Color = @as(@Vector(4, u8), endpoints[0]);
    const second: Color = @as(@Vector(4, u8), endpoints[1]);
    const use_steps = channels == 1 or alpha == .per_half or width == 3 and channels == 3 and
        Distance == u16;
    const Half = PaletteHalf(width, color_channels);
    const from_first = if (use_steps) Half.init(samples, first, second);
    const from_second = if (use_steps) Half.init(samples, second, first);
    var low: Scores = @splat(std.math.maxInt(Distance));
    var high: Scores = @splat(std.math.maxInt(Distance));
    var forward: IndexVector = @splat(0);
    var reverse: IndexVector = @splat(0);
    inline for (weights[0 .. weights.len / 2], 0..) |weight, index| {
        const left_error, const right_error = if (use_steps) .{
            from_first.distances(index),
            from_second.distances(index),
        } else errors: {
            // Opposite entries have complementary weights. Use one product for both colors.
            const rounding: Color = @splat(32);
            const shift: @Vector(4, u4) = @splat(6);
            const offset = (second - first) * @as(Color, @splat(weight));
            const left = first + ((rounding + offset) >> shift);
            const right = second + ((rounding - offset) >> shift);
            break :errors .{
                colorDistance(Distance, color_channels, samples, left),
                colorDistance(Distance, color_channels, samples, right),
            };
        };
        // The reverse sweep visits smaller indices last, so replace on ties there.
        forward = @select(u8, left_error < low, @as(IndexVector, @splat(@intCast(index))), forward);
        reverse = @select(
            u8,
            right_error <= high,
            @as(IndexVector, @splat(@intCast(weights.len - 1 - index))),
            reverse,
        );
        low = @min(low, left_error);
        high = @min(high, right_error);
    }
    if (alpha == .per_half) {
        // Each half has a common alpha penalty, so its best RGB selector also minimizes RGBA error.
        low +|= squaredDifference(components[3], first[3]);
        high +|= squaredDifference(components[3], second[3]);
    }
    return .{ .errors = @min(low, high), .indices = @select(u8, low <= high, forward, reverse) };
}

// One squared byte difference fits in a sixteen-bit lane.
inline fn squaredDifference(samples: ComponentVector, value: i16) @Vector(16, u16) {
    const delta: @Vector(16, u16) = @bitCast(samples - @as(ComponentVector, @splat(value)));
    return delta *% delta;
}

inline fn colorDistance(
    comptime Distance: type,
    comptime channels: usize,
    components: *const [channels]ComponentVector,
    color: Color,
) @Vector(16, Distance) {
    var distance: @Vector(16, Distance) = @splat(0);
    inline for (0..channels) |component| {
        const square: @Vector(
            16,
            Distance,
        ) = @intCast(squaredDifference(components[component], color[component]));
        if (Distance == u16) distance +|= square else distance += square;
    }
    return distance;
}

test "BC7 offsets match decoded colors in both directions for every span" {
    inline for (.{ 2, 3, 4 }) |width| {
        const weights = bptc.interpolationWeights(width);
        const half = weights.len / 2;
        for (0..256) |span| {
            const first: u8 = @intCast((255 - span) / 2);
            const last: u8 = @intCast(first + span);
            const forward = PaletteHalf(width, 3).offsets[255 + span];
            const reverse = PaletteHalf(width, 3).offsets[255 - span];
            for (0..half) |i| {
                try std.testing.expectEqual(
                    @as(i16, bc7.interpolateComponent(first, last, weights[i])),
                    first + forward[i],
                );
                try std.testing.expectEqual(
                    @as(i16, bc7.interpolateComponent(first, last, weights[weights.len - 1 - i])),
                    last + reverse[i],
                );
            }
        }
    }
}

test "BC7 color scoring matches a forward scan at every selector width" {
    var prng = std.Random.DefaultPrng.init(0xBC7);
    const random = prng.random();
    var texels: [16][4]u8 = undefined;
    for (0..64) |trial| {
        var endpoints: [2][4]u8 = undefined;
        random.bytes(std.mem.asBytes(&endpoints));
        random.bytes(std.mem.asBytes(&texels));
        if (trial == 0) {
            // Close endpoints leave identical colors at several indices in the reverse sweep.
            endpoints = .{ .{ 12, 30, 10, 20 }, .{ 11, 31, 9, 20 } };
            @memset(&texels, endpoints[1]);
        } else if (trial <= 16) {
            // Exercise both directions of the one-step alpha transition in mode 6.
            endpoints[0][3] = if (trial % 2 == 0) 128 else 127;
            endpoints[1][3] = if (trial % 2 == 0) 127 else 128;
        }
        const source = SourceTile.init(&texels);
        inline for (2..5) |width| {
            const weights = comptime bptc.interpolationWeights(width);
            inline for (3..5) |channels| {
                const scored = scoreStream(width, channels, &source, endpoints);
                const errors: [16]i32 = scored.errors;
                const indices: [16]u8 = scored.indices;
                for (texels, 0..) |pixel, lane| {
                    var best: i32 = std.math.maxInt(i32);
                    var index: u8 = 0;
                    for (weights, 0..) |weight, selector| {
                        var distance: i32 = 0;
                        for (0..channels) |channel| {
                            const color = bc7.interpolateComponent(
                                endpoints[0][channel],
                                endpoints[1][channel],
                                weight,
                            );
                            const difference = @as(i32, pixel[channel]) - color;
                            distance += difference * difference;
                        }
                        if (distance < best) {
                            best = distance;
                            index = @intCast(selector);
                        }
                    }
                    try std.testing.expectEqual(best, errors[lane]);
                    try std.testing.expectEqual(index, indices[lane]);
                }
            }
        }
    }
}

test "BC7 selector scoring keeps exact ties at the narrow-score limit" {
    var texels: [16][4]u8 = @splat(.{ 255, 0, 0, 1 });
    texels[0] = .{ 0, 22, 5, 0 };
    texels[1] = .{ 0, 255, 255, 255 };
    const endpoints = [2][4]u8{ .{ 255, 0, 0, 2 }, .{ 255, 0, 0, 1 } };
    inline for (.{ 2, 4 }) |width| {
        const scored = scoreStream(width, 4, &SourceTile.init(&texels), endpoints);
        const first_in_second_half = 1 << (width - 1);
        try std.testing.expectEqual(65_535, scored.errors[0]);
        try std.testing.expectEqual(first_in_second_half, scored.indices[0]);
        try std.testing.expectEqual(259_084, scored.errors[1]);
        try std.testing.expectEqual(0, scored.indices[1]);
        try std.testing.expectEqual(0, scored.errors[2]);
        try std.testing.expectEqual(first_in_second_half, scored.indices[2]);
    }
}

const RankedPartitions = struct { rgb: [16]u6, rgba: [16]u6 };

const PartitionOrder = struct {
    shapes: [16]u6 = @splat(0),
    totals: [16]u32 = @splat(0),

    fn consider(self: *PartitionOrder, shape: u6, total: u32, limit: usize) void {
        // Zero marks an empty slot even if every sample has the same color.
        const rank = total + 1;
        var slot = limit - 1;
        if (rank <= self.totals[slot]) return;
        while (slot != 0 and rank > self.totals[slot - 1]) : (slot -= 1) {
            self.totals[slot] = self.totals[slot - 1];
            self.shapes[slot] = self.shapes[slot - 1];
        }
        self.totals[slot] = rank;
        self.shapes[slot] = shape;
    }
};

const SubsetSums = struct {
    // Each row has one RGBA sum for every four-bit membership mask. A channel sums to at most 4080
    // across the tile, so adding packed 16-bit channels cannot carry into a neighbor.
    rows: [4][16]u64,

    fn init(source: *const SourceTile) SubsetSums {
        var sums: SubsetSums = undefined;
        for (&sums.rows, 0..) |*row, y| {
            const bytes: @Vector(16, u8) = std.mem.asBytes(source.texels[y * 4 ..][0..4]).*;
            const channels: @Vector(16, u16) = bytes;
            const colors: [4]u64 = @bitCast(channels);
            // Adding the next texel doubles the table. The lower half excludes it and the upper
            // half adds it to every combination built so far.
            row[0] = 0;
            inline for (0..4) |bit| {
                const count = 1 << bit;
                const Sums = @Vector(count, u64);
                const prior: Sums = row[0..count].*;
                row[count..][0..count].* = prior + @as(Sums, @splat(colors[bit]));
            }
        }
        return sums;
    }

    // The vector bitcast puts the first lane in the low bits on both byte orders.
    fn channelShift(comptime channel: usize) u6 {
        return @intCast(16 * channel);
    }

    fn channelSum(total: u64, comptime channel: usize) u12 {
        return @truncate(total >> channelShift(channel));
    }

    fn subset(self: *const SubsetSums, mask: u16) u64 {
        return self.rows[0][mask & 15] + self.rows[1][(mask >> 4) & 15] + self.rows[2][
            (mask >> 8) &
                15
        ] + self.rows[3][mask >> 12];
    }
};

test "BC7 partition sums preserve RGBA order and row membership" {
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, i| {
        const index: u8 = @intCast(i);
        pixel.* = .{ 255, index, 16 - index, 3 * index };
    }
    const source = SourceTile.init(&texels);
    const sums = SubsetSums.init(&source);
    for (0..65536) |mask| {
        const members: u16 = @intCast(mask);
        var expected: [4]u12 = @splat(0);
        for (texels, 0..) |pixel, index| {
            if (members & (@as(u16, 1) << @intCast(index)) == 0) continue;
            for (&expected, pixel) |*sum, value| sum.* += value;
        }
        const total = sums.subset(members);
        inline for (0..4) |channel| {
            try std.testing.expectEqual(expected[channel], SubsetSums.channelSum(total, channel));
        }
    }
}

const SubsetFloors = struct {
    errors: [3]u32 = @splat(0),

    fn sum(self: SubsetFloors) u32 {
        return self.errors[0] + self.errors[1] + self.errors[2];
    }
};

// Each jointly indexed subset reconstructs along a line, then rounds to byte colors.
const PartitionLineBounds = struct {
    const minimum_error_per_texel = 16;

    const FloorCache = struct { present: u64, errors: [64]SubsetFloors };

    source: *const SourceTile,
    sums: *const SubsetSums,
    valid: u16,
    opaque_alpha_error: u32,
    minimum_error: u32,
    // Reuse the tile totals across all splits and both opaque partition modes.
    product_totals: [4][4]i32 = undefined,
    channel_totals: u64 = undefined,
    prepared: bool = false,
    rgb_two_subsets: FloorCache = undefined,
    rgb_three_subsets: FloorCache = undefined,
    rgba_two_subsets: FloorCache = undefined,

    fn canFitMode7(self: *PartitionLineBounds, shapes: []const u6, limit: u32) bool {
        for (shapes) |shape| {
            if (self.floorsBelowLimit(
                bc7.modes[7],
                .{ .partition = shape },
                limit,
            ) != null) return true;
        }
        return false;
    }

    fn lowestFloorIndex(
        self: *PartitionLineBounds,
        comptime mode: u3,
        shapes: []const u6,
        limit: u32,
    ) usize {
        var first: usize = 0;
        var lowest = limit;
        for (shapes, 0..) |shape, index| {
            const floors = self.floorsBelowLimit(
                bc7.modes[mode],
                .{ .partition = shape },
                limit,
            ) orelse continue;
            const error_floor = floors.sum();
            if (error_floor >= lowest) continue;
            first = index;
            lowest = error_floor;
        }
        return first;
    }

    fn floorsBelowLimit(
        self: *PartitionLineBounds,
        comptime mode: Mode,
        options: ModeOptions,
        limit: u32,
    ) ?SubsetFloors {
        const shape = options.partition;
        const cutoff = if (mode.alpha_bits == 0) limit -| self.opaque_alpha_error else limit;
        if (cutoff == 0) return null;
        if (cutoff < self.minimum_error) return .{};
        if (!self.prepared) self.prepare();
        // The same RGB floor applies when the mode omits alpha or all visible samples are opaque.
        const floors = if (mode.alpha_bits == 0 or self.opaque_alpha_error == 0) self.cachedFloors(
            shape,
            mode.subsets,
            3,
        ) else self.cachedFloors(shape, mode.subsets, 4);
        // On full opaque tiles, mode 1 can sometimes reject the split before fitting either region.
        // Each fit costs at least its line floor. Whichever region goes second, its margin will be
        // at least the smaller region's margin.
        const margin = if (mode.pbits == .subset and options.screen_second_region) minimum: {
            std.debug.assert(self.valid == 0xffff and self.opaque_alpha_error == 0);
            const count = TwoSubsetRank.shapes[shape].count;
            break :minimum mode1Margin(limit, @min(count, 16 - count));
        } else 0;
        return if (floors.sum() + margin < cutoff) floors else null;
    }

    fn cachedFloors(
        self: *PartitionLineBounds,
        shape: u6,
        comptime subsets: u2,
        comptime channels: usize,
    ) SubsetFloors {
        const cache = if (channels == 4) &self.rgba_two_subsets else if (subsets == 2) &self
            .rgb_two_subsets else &self.rgb_three_subsets;
        const bit = @as(u64, 1) << shape;
        if (cache.present & bit == 0) {
            cache.errors[shape] = self.partitionFloors(1, .{shape}, subsets, channels)[0];
            cache.present |= bit;
        }
        return cache.errors[shape];
    }

    inline fn maskedProducts(
        self: *const PartitionLineBounds,
        comptime row: usize,
        comptime column: usize,
        mask: @Vector(16, bool),
    ) ProductPairs {
        const zero: ComponentVector = @splat(0);
        const selected = @select(i16, mask, self.source.components[row], zero);
        return pairProducts(selected, self.source.components[column]);
    }

    noinline fn prepare(self: *PartitionLineBounds) void {
        var totals: [4][4]i32 = undefined;
        const included = texelLanes(self.valid);
        inline for (0..4) |row| {
            inline for (row..4) |column| {
                totals[row][column] = @reduce(.Add, self.maskedProducts(row, column, included));
            }
        }
        self.product_totals = totals;
        self.channel_totals = self.sums.subset(self.valid);
        // Each shape writes its error bounds before setting the corresponding bit.
        self.rgb_two_subsets.present = 0;
        self.rgb_three_subsets.present = 0;
        self.rgba_two_subsets.present = 0;
        self.prepared = true;
    }

    noinline fn prepareShortlist(self: *PartitionLineBounds, shapes: *const [4]u6) void {
        self.prepare();
        const floors = self.partitionFloors(4, shapes.*, 2, 3);
        inline for (shapes.*, floors) |shape, value| {
            self.rgb_two_subsets.errors[shape] = value;
            self.rgb_two_subsets.present |= @as(u64, 1) << shape;
        }
    }

    // Each shape occupies consecutive lanes, one per region. Only RGB bounds can be batched. The
    // four-channel test below considers all regions of one shape together.
    noinline fn partitionFloors(
        self: *const PartitionLineBounds,
        comptime batch_size: usize,
        shapes: [batch_size]u6,
        comptime subsets: u2,
        comptime channels: usize,
    ) [batch_size]SubsetFloors {
        comptime std.debug.assert(
            batch_size == 1 or (batch_size == 4 and subsets == 2 and channels == 3),
        );
        const lanes = batch_size * subsets;
        const Integers = @Vector(lanes, i32);
        const Reals = @Vector(lanes, f64);
        const last = subsets - 1;
        var counts: Integers = undefined;
        // The regions of each split cover the tile. Get the final region's moments by subtracting
        // the others from the tile totals.
        var included: [batch_size][last]@Vector(16, bool) = undefined;
        var channel_sums: [lanes]u64 = undefined;
        inline for (shapes, 0..) |shape, i| {
            const offset = i * subsets;
            const members = subsetMasks(subsets, shape);
            inline for (members, 0..) |member, subset| {
                counts[offset + subset] = @popCount(self.valid & member);
            }
            var remaining = self.channel_totals;
            inline for (&included[i], 0..) |*bits, subset| {
                const mask = self.valid & members[subset];
                bits.* = texelLanes(mask);
                channel_sums[offset + subset] = self.sums.subset(mask);
                remaining -= channel_sums[offset + subset];
            }
            channel_sums[offset + last] = remaining;
        }
        var sums: [channels]Integers = undefined;
        inline for (0..channels) |channel| {
            inline for (0..lanes) |subset| {
                sums[channel][subset] = SubsetSums.channelSum(channel_sums[subset], channel);
            }
        }
        var trace: Reals = @splat(0);
        var norm_squared: Reals = @splat(0);
        var matrix: [4][4]Reals = undefined;
        inline for (0..channels) |row| {
            inline for (row..channels) |column| {
                var totals: Integers = undefined;
                if (batch_size == 4) {
                    // Each split has two regions. Accumulate the first regions together, then
                    // interleave each sum with its complement to match the lane order above.
                    var products: [4]ProductPairs = undefined;
                    inline for (included, 0..) |masks, i| {
                        products[i] = self.maskedProducts(row, column, masks[0]);
                    }
                    const first = sumProducts(products);
                    const total: @Vector(4, i32) = @splat(self.product_totals[row][column]);
                    const second = total - first;
                    totals = @shuffle(i32, first, second, [8]i32{ 0, -1, 1, -2, 2, -3, 3, -4 });
                } else inline for (included, 0..) |masks, i| {
                    const offset = i * subsets;
                    var rest = self.product_totals[row][column];
                    inline for (masks, 0..) |mask, subset| {
                        const products = self.maskedProducts(row, column, mask);
                        totals[offset + subset] = @reduce(.Add, products);
                        rest -= totals[offset + subset];
                    }
                    totals[offset + last] = rest;
                }
                const covariance: Reals = @floatFromInt(counts * totals - sums[row] * sums[column]);
                if (channels == 4) {
                    matrix[row][column] = covariance;
                    matrix[column][row] = covariance;
                }
                if (row == column) trace += covariance;
                const symmetry: Reals = @splat(if (row == column) 1 else 2);
                norm_squared += (covariance * covariance) * symmetry;
            }
        }

        // Subtract an upper bound on the largest covariance eigenvalue to bound the residual
        // variance of a line. One covariance unit covers rounding in the square root.
        const zero: Reals = @splat(0);
        const dimensions: Reals = @splat(channels);
        const others: Reals = @splat(channels - 1);
        const spread = @max(zero, others * (dimensions * norm_squared - trace * trace));
        var explained = (trace + @sqrt(spread)) / dimensions;
        // On diffuse RGBA subsets, apply the same bound to the squared covariance. Its eigenvalues
        // are squared too, so the largest stands out more clearly.
        if (channels == 4 and @reduce(
            .Or,
            norm_squared < @as(Reals, @splat(2.0 / 3.0)) * trace * trace,
        )) {
            const fourth_moment = squaredCovarianceNorm(lanes, &matrix);
            const squared_spread = @max(
                zero,
                others * (dimensions * fourth_moment - norm_squared * norm_squared),
            );
            explained = @min(explained, @sqrt((norm_squared + @sqrt(squared_spread)) / dimensions));
        }
        const samples: Reals = @floatFromInt(@max(counts, @as(Integers, @splat(1))));
        const scatter = @max(zero, (trace - explained - @as(Reals, @splat(1))) / samples);

        // Only mode 7 uses the four-channel partition bounds.
        const rounding: Reals = @splat(
            if (channels == 4) four_color_rounding else eight_color_rounding,
        );
        const distance = @max(zero, @sqrt(scatter) - rounding * @sqrt(samples * dimensions));
        // Round up to an integral squared byte error with the same margin as the single palette.
        const biased = distance * distance + @as(Reals, @splat(1.0 - 0x1p-20));
        const errors: @Vector(lanes, u32) = @intFromFloat(biased);
        var floors: [batch_size]SubsetFloors = @splat(.{});
        inline for (&floors, 0..) |*out, i| {
            inline for (0..subsets) |subset| {
                out.errors[subset] = errors[i * subsets + subset];
            }
        }
        return floors;
    }

    // The squared Frobenius norm of the squared covariance sums the fourth powers of its
    // eigenvalues. The covariance is symmetric, so a dot product gives each entry of its square.
    fn squaredCovarianceNorm(
        comptime subsets: u2,
        matrix: *const [4][4]@Vector(subsets, f64),
    ) @Vector(subsets, f64) {
        const Reals = @Vector(subsets, f64);
        var sum: Reals = @splat(0);
        inline for (0..4) |row| {
            inline for (row..4) |column| {
                var product: Reals = @splat(0);
                inline for (0..4) |entry| product += matrix[row][entry] * matrix[column][entry];
                const symmetry: Reals = @splat(if (row == column) 1 else 2);
                sum += (product * product) * symmetry;
            }
        }
        return sum;
    }
};

// Read the stored membership masks and recover the last subset from their complement.
fn subsetMasks(comptime subsets: u2, shape: u6) [subsets]u16 {
    if (subsets == 1) return .{0xffff};
    const masks = (comptime partitionMasks(subsets))[shape];
    if (subsets == 2) return .{ masks[0], ~masks[0] };
    return .{ masks[0], masks[1], ~(masks[0] | masks[1]) };
}

fn partitionMasks(comptime subsets: u2) [64][subsets - 1]u16 {
    var masks: [64][subsets - 1]u16 = undefined;
    for (&masks, 0..) |*entry, shape| {
        const partition = bptc.Partition.select(subsets, @intCast(shape));
        for (entry, 0..) |*mask, subset| mask.* = partition.subsetMask(@intCast(subset));
    }
    return masks;
}

// Scale each squared channel sum by 256 / count. The rounded-up reciprocal adds less than 1/16
// because the squared channel sum is below 2^24. The original quotient's fractional part is a
// multiple of 1 / count, so truncation gives the same integer.
const partition_rank_reciprocals: [16]u64 = scales: {
    var result: [16]u64 = undefined;
    for (&result, 1..) |*scale, count| scale.* = ((@as(u64, 1) << 36) + count - 1) / count;
    break :scales result;
};

inline fn scaledChannelRank(total: u12, reciprocal: u64) u32 {
    const value: u32 = total;
    return scaledRank(value * value, reciprocal);
}

inline fn scaledRank(squares: u32, reciprocal: u64) u32 {
    return @intCast((@as(u64, squares) * reciprocal) >> 28);
}

// Every partition has the same total sum of squared samples. Rank by the portion explained by the
// subset means, keeping the original integer rounding and order on ties.
fn rankPartitions(
    sums: *const SubsetSums,
    valid: u16,
    comptime subsets: u2,
    limit: usize,
    rgb_needed: bool,
    comptime channels: enum { rgb, rgba },
) RankedPartitions {
    if (subsets == 2 and valid != 0) {
        if (channels == .rgb and rgb_needed) {
            const shapes = TwoSubsetRank.order(sums, valid, limit, 3);
            return .{ .rgb = shapes, .rgba = shapes };
        }
        if (channels == .rgba and !rgb_needed) return .{
            .rgb = @splat(0),
            .rgba = TwoSubsetRank.order(sums, valid, limit, 4),
        };
    }

    const rank_rgba = channels == .rgba;
    const full_sum = sums.subset(valid);
    const shapes = comptime partitionMasks(subsets);
    var rgb: PartitionOrder = .{};
    var rgba: PartitionOrder = .{};
    for (shapes, 0..) |shape, index| {
        var unused = valid;
        var remaining_sum = full_sum;
        var rgb_total: u32 = 0;
        var rgba_total: u32 = 0;
        inline for (0..subsets) |subset| {
            const members = if (subset < subsets - 1) valid & shape[subset] else unused;
            const count: u5 = @popCount(members);
            if (count != 0) {
                const scale = partition_rank_reciprocals[count - 1];
                const packed_sum = if (subset < subsets - 1) sums.subset(
                    members,
                ) else remaining_sum;
                if (subset < subsets - 1) {
                    remaining_sum -= packed_sum;
                    unused &= ~members;
                }
                inline for (0..if (rank_rgba) 4 else 3) |channel| {
                    const total = SubsetSums.channelSum(packed_sum, channel);
                    const benefit = scaledChannelRank(total, scale);
                    if (channel < 3) rgb_total += benefit;
                    if (rank_rgba) rgba_total += benefit;
                }
            }
        }
        if (rgb_needed) rgb.consider(@intCast(index), rgb_total, limit);
        if (rank_rgba) rgba.consider(@intCast(index), rgba_total, limit);
    }
    return .{ .rgb = rgb.shapes, .rgba = if (rank_rgba) rgba.shapes else rgb.shapes };
}

// For N visible samples and a subset of size n, let d be N times its channel sums minus n times the
// tile's channel sums. The unrounded rank is the whole-tile rank plus 256 * sum(d²) / (N * n * (N -
// n)). Clear the denominators to screen shapes before rounding the individual channel
// contributions.
const TwoSubsetRank = struct {
    const ChannelSums = @Vector(4, i32);
    const ChannelSquares = @Vector(4, u32);

    const Shape = struct { mask: u16, count: u5, divisor: u32 };
    const shapes: [64]Shape = shapes: {
        var result: [64]Shape = undefined;
        for (&result, partitionMasks(2)) |*shape, masks| {
            const count: u5 = @popCount(masks[0]);
            shape.* = .{
                .mask = masks[0],
                .count = count,
                .divisor = @as(u32, count) * (16 - @as(u32, count)),
            };
        }
        break :shapes result;
    };

    fn order(sums: *const SubsetSums, valid: u16, limit: usize, comptime channels: usize) [16]u6 {
        return if (valid == 0xffff) fullTile(
            sums,
            limit,
            channels,
        ) else clippedTile(sums, valid, limit, channels);
    }

    // The reduction in squared error from using two means instead of one is this numerator divided
    // by 16 * n * (16 - n) for a full tile.
    inline fn splitNumerator(total: ChannelSums, first: ChannelSums, count: u5) u64 {
        const delta = (first << @splat(4)) - total * @as(ChannelSums, @splat(count));
        return @intCast(@reduce(.Add, delta * delta));
    }

    fn explainsAtLeast(sums: *const SubsetSums, partition: u6, minimum: u32) bool {
        const shape = shapes[partition];
        const total = channelSums(sums.subset(0xffff), 3);
        const first = channelSums(sums.subset(shape.mask), 3);
        return splitNumerator(total, first, shape.count) >= @as(u64, minimum) * 16 * shape.divisor;
    }

    const PackedSums = @Vector(8, u64);
    const Ranks = @Vector(8, u32);

    const Batch = struct {
        partitions: [8]u6,
        row_masks: [4][8]i32,
        left_scale: PackedSums,
        right_scale: PackedSums,
    };

    // Rank is symmetric, so gather the smaller side first. Eight shapes have an odd subset size,
    // eight split 6/10, thirteen split 4/12 and thirty-five split 8/8. In six batches all lanes now
    // share the same two divisors. For the four batches of equal splits the compiler can replace
    // both divisions with shifts.
    const batches: [8]Batch = blk: {
        var result: [8]Batch = undefined;
        var next: usize = 0;
        for ([_]u5{ 3, 5, 6, 4, 8 }) |size| {
            for (shapes, 0..) |shape, partition| {
                if (@min(shape.count, 16 - shape.count) != size) continue;
                const mask = if (shape.count == size) shape.mask else ~shape.mask;
                const group = &result[next / 8];
                const lane = next % 8;
                group.partitions[lane] = @intCast(partition);
                for (0..4) |row| group.row_masks[row][lane] = (mask >> (4 * row)) & 15;
                group.left_scale[lane] = partition_rank_reciprocals[size - 1];
                group.right_scale[lane] = partition_rank_reciprocals[15 - size];
                next += 1;
            }
        }
        std.debug.assert(next == shapes.len);
        break :blk result;
    };

    noinline fn fullTile(sums: *const SubsetSums, limit: usize, comptime channels: usize) [16]u6 {
        // Each four-bit mask selects one of the 16 possible sums for a row.
        const total = sums.subset(0xffff);
        var groups: [8]Ranks = undefined;
        inline for (&groups, batches) |*group, batch| {
            var first: PackedSums = @splat(0);
            inline for (batch.row_masks, 0..) |masks, row| {
                const values: @Vector(16, u64) = sums.rows[row];
                first += @shuffle(u64, values, undefined, masks);
            }
            var ranks: Ranks = @splat(0);
            inline for (0..channels) |channel| {
                const shift = SubsetSums.channelShift(channel);
                const left: @Vector(8, u12) = @truncate(first >> @splat(shift));
                const sum: u12 = @truncate(total >> shift);
                const right = @as(Ranks, @splat(sum)) - left;
                ranks += scaledRanks(left, batch.left_scale);
                ranks += scaledRanks(right, batch.right_scale);
            }
            group.* = ranks;
        }

        var shortlist: PartitionOrder = .{};
        if (limit == 4 and (std.simd.suggestVectorLength(u64) orelse 1) >= 4) {
            shortlist.shapes[0..4].* = bestFour(groups);
            return shortlist.shapes;
        }
        // PartitionOrder keeps the first shape on ties. Restore partition number order before
        // inserting candidates.
        var ordered: [8]Ranks = undefined;
        inline for (groups, batches) |ranks, batch| {
            inline for (batch.partitions, 0..) |id, lane| ordered[id / 8][id % 8] = ranks[lane];
        }
        for (ordered, 0..) |ranks, i| {
            // The stored cutoff includes one, so a raw rank meeting it beats the last entry.
            const cutoff: Ranks = @splat(shortlist.totals[limit - 1]);
            var candidates: u8 = @bitCast(ranks >= cutoff);
            const values: [8]u32 = ranks;
            while (candidates != 0) : (candidates &= candidates - 1) {
                const lane = @ctz(candidates);
                shortlist.consider(@intCast(i * 8 + lane), values[lane], limit);
            }
        }
        return shortlist.shapes;
    }

    // Balanced fitting needs just four shapes. A fifth entry in any lane cannot make the final
    // four, so each lane keeps only its four highest ranks.
    fn bestFour(groups: [8]Ranks) [4]u6 {
        const Keys = @Vector(8, u64);
        var best: [4]Keys = @splat(@splat(0));
        inline for (groups, batches) |ranks, batch| {
            // Invert the six shape bits so an earlier shape wins equal ranks.
            const partitions: @Vector(8, u6) = batch.partitions;
            const tie_break = @as(Keys, @splat(63)) - partitions;
            var candidate = (@as(Keys, ranks) << @splat(6)) | tie_break;
            inline for (&best) |*slot| {
                const current = slot.*;
                slot.* = @max(current, candidate);
                candidate = @min(current, candidate);
            }
        }

        // Take the highest remaining key and advance only the lane it came from.
        var shapes_in_order: [4]u6 = undefined;
        inline for (0..4) |i| {
            const key = @reduce(.Max, best[0]);
            shapes_in_order[i] = ~@as(u6, @truncate(key));
            const winner = best[0] == @as(Keys, @splat(key));
            inline for (0..3 - i) |j| best[j] = @select(u64, winner, best[j + 1], best[j]);
        }
        return shapes_in_order;
    }

    inline fn scaledRanks(values: Ranks, reciprocals: PackedSums) Ranks {
        const squares: PackedSums = values * values;
        return @truncate((squares * reciprocals) >> @splat(28));
    }

    fn clippedTile(
        sums: *const SubsetSums,
        valid: u16,
        limit: usize,
        comptime channels: usize,
    ) [16]u6 {
        const count: u5 = @popCount(valid);
        const total = channelSums(sums.subset(valid), channels);
        const whole_squared: u64 = @intCast(@reduce(.Add, total * total));
        const whole_numerator = whole_squared << 8;
        const whole = rankSubset(total, count, channels);
        var shortlist: PartitionOrder = .{};
        for (&shapes, 0..) |*shape, index| {
            const mask = shape.mask & valid;
            const first_count: u5 = @popCount(mask);
            if (first_count == 0 or first_count == count) {
                shortlist.consider(@intCast(index), whole, limit);
                continue;
            }
            const first = channelSums(sums.subset(mask), channels);
            const delta = first * @as(
                ChannelSums,
                @splat(count),
            ) - total * @as(ChannelSums, @splat(first_count));
            const squared: u64 = @intCast(@reduce(.Add, delta * delta));
            const cutoff = (@as(u64, shortlist.totals[limit - 1]) * count) -| whole_numerator;
            const second_count = count - first_count;
            if (squared << 8 < cutoff * first_count * second_count) continue;
            const rank = rankSubset(
                first,
                first_count,
                channels,
            ) + rankSubset(total - first, second_count, channels);
            shortlist.consider(@intCast(index), rank, limit);
        }
        return shortlist.shapes;
    }

    inline fn channelSums(total: u64, comptime channels: usize) ChannelSums {
        return .{
            SubsetSums.channelSum(total, 0),
            SubsetSums.channelSum(total, 1),
            SubsetSums.channelSum(total, 2),
            if (channels == 4) SubsetSums.channelSum(total, 3) else 0,
        };
    }

    inline fn rankSubset(sums: ChannelSums, count: u5, comptime channels: usize) u32 {
        const squared: ChannelSquares = @intCast(sums * sums);
        const reciprocal = partition_rank_reciprocals[count - 1];
        var rank: u32 = 0;
        inline for (0..channels) |i| rank += scaledRank(squared[i], reciprocal);
        return rank;
    }
};

test "BC7 balanced fits a third region when two cannot capture the color changes" {
    // Three horizontal bands, each alternating between two shades of green.
    const rows = [4][2][4]u8{
        .{ .{ 0, 0, 0, 255 }, .{ 0, 32, 0, 255 } },
        .{ .{ 240, 208, 240, 255 }, .{ 240, 255, 240, 255 } },
        .{ .{ 0, 96, 0, 255 }, .{ 0, 160, 0, 255 } },
        .{ .{ 0, 96, 0, 255 }, .{ 0, 160, 0, 255 } },
    };
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, i| pixel.* = rows[i / 4][i % 2];
    const encoding = search(&texels, 0xffff, .balanced);
    try std.testing.expectEqual(0, encoding.mode);
    try std.testing.expectEqual(10, encoding.partition);
}

test "BC7 balanced preserves three bands with moderate color separation" {
    const bands = [3][2][4]u8{
        .{ .{ 88, 56, 0, 255 }, .{ 72, 72, 0, 255 } },
        .{ .{ 48, 40, 88, 255 }, .{ 80, 8, 112, 255 } },
        .{ .{ 40, 8, 80, 255 }, .{ 72, 0, 48, 255 } },
    };
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, i| pixel.* = bands[@min(i / 4, 2)][i % 2];
    // Two regions leave more than 4,000 units of squared error across this block.
    try std.testing.expect(balancedBlockError(&texels) <= 500);
}

test "BC7 screens mode 1 against the smaller region before choosing the fit order" {
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, i| {
        pixel.* = .{ @intCast(i * 15), @intCast((i % 3) * 90), 0, 255 };
    }
    const source = SourceTile.init(&texels);
    const sums = SubsetSums.init(&source);
    var bounds: PartitionLineBounds = .{
        .source = &source,
        .sums = &sums,
        .valid = 0xffff,
        .opaque_alpha_error = 0,
        .minimum_error = 0,
    };
    // Shape 1 splits off one column. Either visit order leaves at least four texels to fit.
    const mode = bc7.modes[1];
    const full: ModeOptions = .{ .partition = 1 };
    const screened: ModeOptions = .{ .partition = 1, .screen_second_region = true };
    const floor = bounds.floorsBelowLimit(mode, full, no_error_limit).?.sum();
    try std.testing.expect(floor > 48);
    try std.testing.expect(bounds.floorsBelowLimit(mode, full, floor + 12) != null);
    try std.testing.expect(bounds.floorsBelowLimit(mode, screened, floor + 12) == null);
    try std.testing.expect(bounds.floorsBelowLimit(mode, screened, floor + 13) != null);
}

test "BC7 refined partition pruning and reuse preserve the winner of independent fits" {
    var prng = std.Random.DefaultPrng.init(0xbc73);
    const random = prng.random();
    for (0..32) |trial| {
        var texels: [16][4]u8 = undefined;
        random.bytes(std.mem.asBytes(&texels));
        for (&texels) |*pixel| {
            switch (trial % 4) {
                0 => pixel[3] = 255,
                1 => pixel[3] = 252 + pixel[3] % 4,
                2 => {
                    for (pixel) |*channel| channel.* = 124 + channel.* % 8;
                    pixel[3] = 255;
                },
                else => {},
            }
        }
        const valid: u16 = if (trial % 8 < 4) 0xffff else 0x0777;
        var estimates: TileEstimates = .{ .texels = &texels, .valid = valid };
        var source = SourceTile.init(&texels);
        source.tile_estimates = &estimates;
        var search_state: Search = .{
            .valid = valid,
            .iterations = 8,
            .best = .{ .encoding = .{ .mode = 6 }, .error_sum = no_error_limit },
        };
        if (search_state.fitSingleSubsetModes(&source, .refined)) continue;
        var best = search_state.best;
        const is_opaque = opaqueAlphaError(&source, valid) == 0;
        var scores: PaletteScores = undefined;
        scores.used = 0;
        if (is_opaque) source.palette_scores = &scores;
        search_state.fitPartitions(&source, .refined);

        // Keep the same shortlists, but fit every shape in tie order without bounds or caches.
        const original = SourceTile.init(&texels);
        const sums = SubsetSums.init(&original);
        const two = rankPartitions(&sums, valid, 2, 16, true, .rgba);
        const three = rankPartitions(&sums, valid, 3, 16, true, .rgb);
        inline for (.{ 1, 7, 0, 2, 3 }) |mode| {
            const shapes = switch (mode) {
                0 => Search.mode0_shapes,
                2 => three.rgb,
                7 => if (is_opaque) two.rgb else two.rgba,
                else => two.rgb,
            };
            for (shapes) |shape| {
                const options: ModeOptions = .{ .partition = shape };
                const candidate = fit(
                    &original,
                    valid,
                    mode,
                    options,
                    8,
                    null,
                    .{},
                    no_error_limit,
                    null,
                ).?;
                if (candidate.error_sum < best.error_sum) best = candidate;
            }
        }
        try std.testing.expectEqual(best.error_sum, search_state.best.error_sum);
        var expected: [16]u8 = undefined;
        var actual: [16]u8 = undefined;
        best.encoding.write(&expected);
        search_state.best.encoding.write(&actual);
        try std.testing.expectEqual(expected, actual);
    }
}

test "BC7 keeps the earlier mode 0 shape when a promoted fit ties" {
    const colors = [4][4]u8{
        .{ 19, 199, 227, 255 },
        .{ 8, 40, 16, 255 },
        .{ 130, 180, 72, 255 },
        .{ 136, 168, 24, 255 },
    };
    const samples: [16]u2 = .{ 0, 1, 0, 0, 0, 0, 2, 3, 2, 0, 0, 0, 3, 3, 2, 0 };
    var texels: [16][4]u8 = undefined;
    for (&texels, samples) |*texel, sample| texel.* = colors[sample];
    const source = SourceTile.init(&texels);
    const sums = SubsetSums.init(&source);
    var bounds: PartitionLineBounds = .{
        .source = &source,
        .sums = &sums,
        .valid = 0xffff,
        .opaque_alpha_error = 0,
        .minimum_error = 16 * PartitionLineBounds.minimum_error_per_texel,
    };
    const shapes: [2]u6 = .{ 7, 14 };
    const cutoff = 14_085;
    try std.testing.expectEqual(1, bounds.lowestFloorIndex(0, &shapes, cutoff));
    var search_state: Search = .{
        .valid = 0xffff,
        .iterations = 8,
        .best = .{ .encoding = .{ .mode = 6 }, .error_sum = cutoff },
    };
    var shared_seeds: SharedSubsetSeeds = .{};
    try std.testing.expect(!search_state.fitThreeSubsetMode(0, &shapes, &bounds, &shared_seeds));
    try std.testing.expectEqual(7, search_state.best.encoding.partition);
    try std.testing.expectEqual(1278, search_state.best.error_sum);
}

test "BC7 subset fit cache verifies the visible mask on a collision" {
    var texels: [16][4]u8 = @splat(.{ 44, 91, 12, 255 });
    texels[0] = .{ 240, 20, 215, 255 };
    texels[1] = .{ 50, 70, 110, 255 };
    const source = SourceTile.init(&texels);
    var cached: SubsetFits = .{};
    const first = cached.get(&source, 0x0001, 0, 8, SharedSubsetSeeds.missing);
    // These masks map to the same slot. Their fitted endpoint pairs differ.
    const colliding = 0x0016;
    var seeds = Seeds.init(&source, colliding);
    const expected = fitPair(&source, colliding, 0, .{}, 8, &seeds, no_error_limit).?;
    try std.testing.expect(!std.meta.eql(first.endpoints, expected.endpoints));
    try std.testing.expectEqualDeep(
        expected,
        cached.get(&source, colliding, 0, 8, SharedSubsetSeeds.missing),
    );
    try std.testing.expectEqualDeep(
        first,
        cached.get(&source, 0x0001, 0, 8, SharedSubsetSeeds.missing),
    );
}

test "BC7 shared RGB estimates follow subset membership across modes" {
    const members: u16 = 0x3300;
    try std.testing.expectEqual(members, subsetMasks(3, 4)[1]);
    try std.testing.expectEqual(members, subsetMasks(3, 23)[2]);
    const mode0_slot = SharedSubsetSeeds.slots[4][1];
    const mode2_slot = SharedSubsetSeeds.slots[23][2];
    try std.testing.expect(mode0_slot != SharedSubsetSeeds.missing);
    try std.testing.expectEqual(mode0_slot, mode2_slot);
    try std.testing.expectEqual(SharedSubsetSeeds.missing, SharedSubsetSeeds.slots[16][0]);

    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, index| {
        const x: u8 = @intCast(index % 4);
        const y: u8 = @intCast(index / 4);
        pixel.* = .{ 18 + 7 * x, 37 + 5 * y + 4 * x, 21 + 3 * x * y, 255 };
    }
    const source = SourceTile.init(&texels);
    var shared: SharedSubsetSeeds = .{};
    const first = shared.get(&source, members, mode0_slot);
    _ = first.principalAxis(&source, members, bc7.modes[0]);
    const reused = shared.get(&source, members, mode2_slot);
    try std.testing.expectEqual(first, reused);
    var fresh = Seeds.init(&source, members);
    try std.testing.expectEqualDeep(
        fitPair(&source, members, 2, .{}, 8, &fresh, no_error_limit).?,
        fitPair(&source, members, 2, .{}, 8, reused, no_error_limit).?,
    );
}

test "BC7 partition rank reciprocals match division for every possible channel sum" {
    for (partition_rank_reciprocals, 1..) |reciprocal, count| {
        for (0..255 * count + 1) |total| {
            const expected: u32 = @intCast(((total * total) << 8) / count);
            try std.testing.expectEqual(expected, scaledChannelRank(@intCast(total), reciprocal));
        }
    }
}

test "BC7 partition ranking can take all four winners from one lane" {
    var groups: [8]TwoSubsetRank.Ranks = @splat(@splat(0));
    try std.testing.expectEqual([4]u6{ 0, 1, 2, 3 }, TwoSubsetRank.bestFour(groups));
    groups[1][7] = 10;
    groups[3][7] = 11;
    groups[4][7] = 10;
    groups[7][7] = 12;
    const batches = TwoSubsetRank.batches;
    const a = batches[1].partitions[7];
    const b = batches[4].partitions[7];
    try std.testing.expectEqual(
        [4]u6{ batches[7].partitions[7], batches[3].partitions[7], @min(a, b), @max(a, b) },
        TwoSubsetRank.bestFour(groups),
    );
}

test "BC7 grouped and clipped partition ranks preserve shortlist order and ties" {
    var prng = std.Random.DefaultPrng.init(0xbcc7);
    const random = prng.random();
    var texels: [16][4]u8 = @splat(.{ 255, 255, 255, 255 });
    const masks = [_]u16{ 0xffff, 0x0001, 0x0777, 0x5d94 };
    for (0..128) |trial| {
        const source = SourceTile.init(&texels);
        const sums = SubsetSums.init(&source);
        for (masks) |valid| {
            for ([_]usize{ 4, 16 }) |limit| {
                const expected = rankPartitions(&sums, valid, 2, limit, true, .rgba);
                const rgb = rankPartitions(&sums, valid, 2, limit, true, .rgb);
                const rgba = rankPartitions(&sums, valid, 2, limit, false, .rgba);
                try std.testing.expectEqual(expected.rgb, rgb.rgb);
                try std.testing.expectEqual(expected.rgba, rgba.rgba);
            }
        }
        for (&texels) |*pixel| {
            random.bytes(pixel);
            // Repeated colors force ties between shapes in different groups.
            if (trial % 2 == 0) pixel.* = @splat(pixel[0] & 1);
        }
    }
}

test "BC7 skips ranked shapes with the same visible partition" {
    const valid: u16 = 0x0007;
    var two: VisiblePartitions = .{};
    try std.testing.expect(two.add(2, 0, valid));
    // Shape 20 uses a visible anchor where shape 0 uses a clipped anchor.
    try std.testing.expect(!two.add(2, 20, valid));
    try std.testing.expect(two.add(2, 1, valid));

    var three: VisiblePartitions = .{};
    try std.testing.expect(three.add(3, 0, valid));
    try std.testing.expect(!three.add(3, 7, valid));
    try std.testing.expect(three.add(3, 6, valid));
}

test "BC7 fast mode 6 follows opposing color channels in full and clipped tiles" {
    const red = [4]u8{ 254, 0, 0, 254 };
    const green = [4]u8{ 0, 254, 0, 254 };
    for ([_]u16{ 0xffff, 0x0777 }) |valid| {
        var texels: [16][4]u8 = @splat(@splat(255));
        var remaining = valid;
        while (remaining != 0) : (remaining &= remaining - 1) {
            const index = @ctz(remaining);
            texels[index] = if (index % 2 == 0) red else green;
        }
        var wire: [16]u8 = undefined;
        encode(&wire, &texels, valid, .fast);
        var decoded: [16][4]u8 = undefined;
        bc7.decode(&wire, &decoded);
        remaining = valid;
        while (remaining != 0) : (remaining &= remaining - 1) {
            const index = @ctz(remaining);
            try std.testing.expectEqual(texels[index], decoded[index]);
        }
    }
}

test "BC7 opaque line pruning preserves range-first choices and selector ties" {
    var prng = std.Random.DefaultPrng.init(0xbcc706);
    const random = prng.random();
    var texels: [16][4]u8 = undefined;
    for (0..512) |trial| {
        random.bytes(std.mem.asBytes(&texels));
        for (&texels) |*texel| {
            // Coarse levels give repeated colors and ties at the projection extremes.
            if (trial % 2 == 0) for (texel[0..3]) |*value| {
                value.* = if (value.* < 128) 0 else 255;
            };
            texel[3] = 255;
        }
        const source = SourceTile.init(&texels);
        const bounds = source.bounds(0xffff);
        const range = scoreMode6Estimate(&source, texelLanes(0xffff), bounds);
        const expected = if (range.error_sum <= 64) range else fitMode6Axis(
            &source,
            0xffff,
            3,
            range,
        );
        try std.testing.expectEqual(expected, fitOpaqueLineFirst(&source, bounds));
    }
}

test "BC7 higher efforts retain the opaque mode 6 line fit" {
    // Clipping the brightest color bends this ramp away from the line through its mean. The
    // projected endpoints give a lower error than using the extreme texels directly.
    const levels = [_]u8{ 206, 255, 180, 71, 224 };
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*texel, i| {
        const level = levels[i % levels.len];
        texel.* = .{ level, level +| 1, level +| 3, 255 };
    }

    var limit: u32 = 147;
    for ([_]bc.Effort{ .fast, .balanced, .refined }) |effort| {
        var wire: [16]u8 = undefined;
        encode(&wire, &texels, 0xffff, effort);
        var decoded: [16][4]u8 = undefined;
        bc7.decode(&wire, &decoded);
        var total: u32 = 0;
        for (texels, decoded) |original, actual| {
            for (original, actual) |a, b| {
                const delta = @as(i32, a) - b;
                total += @intCast(delta * delta);
            }
        }
        try std.testing.expect(total <= limit);
        limit = total;
    }
}

test "BC7 fast mode 6 preserves exact range palettes near a rounding boundary" {
    // Odd endpoints 251 and 255 can represent 252 at an interior selector. Choosing the low
    // endpoint's majority bit would make its alpha 254.
    const low = [4]u8{ 252, 252, 252, 255 };
    const high = [4]u8{ 255, 255, 255, 255 };
    var texels: [16][4]u8 = @splat(low);
    texels[0] = high;
    var wire: [16]u8 = undefined;
    encode(&wire, &texels, 0xffff, .fast);
    var decoded: [16][4]u8 = undefined;
    bc7.decode(&wire, &decoded);
    try std.testing.expectEqual(texels, decoded);
}

test "BC7 fast range fit can reverse zero and one when the other channel rises" {
    var texels: [16][4]u8 = @splat(.{ 1, 1, 1, 1 });
    texels[0] = .{ 254, 0, 0, 0 };
    const pair = fastMode6(&texels, 0xffff);
    try std.testing.expectEqual(0, pair.error_sum);
    try std.testing.expectEqual(texels[1], pair.endpoints[0]);
    try std.testing.expectEqual(texels[0], pair.endpoints[1]);
}

test "BC7 uniform mode represents every byte code exactly" {
    for (0..256) |index| {
        const value: u8 = @intCast(index);
        const color: [4]u8 = .{ value, 255 - value, value ^ 0x80, value ^ 0xc3 };
        var texels: [16][4]u8 = @splat(color);
        // A clipped tile can disregard texels outside its logical area.
        texels[15] = @splat(0);
        var wire: [16]u8 = undefined;
        encode(&wire, &texels, 0x0777, .fast);
        var decoded: [16][4]u8 = undefined;
        bc7.decode(&wire, &decoded);
        try std.testing.expectEqual(@as([16][4]u8, @splat(color)), decoded);
    }
}

test "BC7 subset bounds keep the visible extremes in rotated channel order" {
    var texels: [16][4]u8 = @splat(.{ 0, 255, 0, 255 });
    texels[3] = .{ 30, 60, 10, 80 };
    texels[12] = .{ 40, 50, 20, 70 };
    const tile = SourceTile.init(&texels);
    var rotated = tile;
    rotated.rotate(2);
    try std.testing.expectEqual(
        [2][4]u8{ .{ 30, 70, 10, 50 }, .{ 40, 80, 20, 60 } },
        rotated.bounds(0x1008),
    );
    try std.testing.expectEqual(@as([2][4]u8, @splat(@splat(0))), tile.bounds(0));
}

test "BC7 scalar refit stays in the same quantization interval" {
    var texels: [16][4]u8 = @splat(.{ 0, 0, 0, 255 });
    texels[0][3] = 3;
    texels[9][3] = 5;
    const source = SourceTile.init(&texels);
    const valid = 0x0201;
    const included = texelLanes(valid);
    const mode = bc7.modes[4];
    var seeds = Seeds.init(&source, valid);
    const scalar = ScalarPalette.quantize(&source, included, mode, 0, seeds.bounds, null);
    try std.testing.expectEqual([2]u8{ 1, 1 }, scalar.codes);
    try std.testing.expectEqual(scalar, scalar.refit(&source, included, 2, mode, 0));
    try std.testing.expectEqual(null, fitPair(&source, valid, 4, .{}, 4, &seeds, scalar.error_sum));
}

test "BC7 separate scalar refits can recover a palette over the error limit" {
    const valid: u16 = 0x0777;
    const alpha = [9]u8{ 27, 45, 48, 72, 109, 145, 149, 152, 170 };
    var texels: [16][4]u8 = @splat(.{ 255, 255, 255, 255 });
    var remaining = valid;
    for (alpha) |sample| {
        texels[@ctz(remaining)] = .{ 0, 0, 0, sample };
        remaining &= remaining - 1;
    }
    const source = SourceTile.init(&texels);
    var seeds = Seeds.init(&source, valid);
    // The range error is 2,214 and the first refit reaches 894. The second reaches 692.
    try std.testing.expectEqual(null, fitPair(&source, valid, 5, .{}, 1, &seeds, 700));
    const recovered = fitPair(&source, valid, 5, .{}, 4, &seeds, 700).?;
    try std.testing.expectEqual(692, recovered.error_sum);
    try std.testing.expectEqual(null, fitPair(&source, valid, 5, .{}, 4, &seeds, 692));
}

test "BC7 scalar error sums can exceed a single squared byte difference" {
    // Both scalar endpoints are zero. Every sample selects the first entry, but only five count.
    const texels: [16][4]u8 = @splat(.{ 0, 0, 0, 255 });
    const source = SourceTile.init(&texels);
    const visible = texelLanes(0x8107);
    const zero_endpoints: [2][4]f32 = @splat(@splat(0));
    inline for (.{ bc7.modes[4], bc7.modes[5] }) |mode| {
        const palette = ScalarPalette.quantize(&source, visible, mode, 0, zero_endpoints, null);
        try std.testing.expectEqual(@as(u32, 5 * 255 * 255), palette.error_sum);
        try std.testing.expectEqual(@as(IndexVector, @splat(0)), palette.indices);
    }
}

test "BC7 scalar scoring prefers the first closest value in either endpoint order" {
    const endpoints = [_][2]u8{
        .{ 0, 0 },
        .{ 255, 255 },
        .{ 100, 101 },
        .{ 101, 100 },
        .{ 100, 103 },
        .{ 103, 100 },
        .{ 99, 117 },
        .{ 117, 99 },
        .{ 0, 255 },
        .{ 255, 0 },
    };
    inline for (2..4) |width| {
        const weights = comptime bptc.interpolationWeights(width);
        for (endpoints) |bounds| {
            const first, const last = bounds;
            for (0..16) |group| {
                var samples: [16]i16 = undefined;
                for (0..16) |lane| samples[lane] = @intCast(group * 16 + lane);
                const scores = scoreScalar(width, samples, first, last);
                const errors: [16]u16 = scores.errors;
                const indices: [16]u8 = scores.indices;
                for (samples, 0..) |sample, lane| {
                    var best: i32 = std.math.maxInt(i32);
                    var index: u8 = 0;
                    for (weights, 0..) |weight, selector| {
                        const value = bc7.interpolateComponent(first, last, weight);
                        const difference = @as(i32, sample) - value;
                        const distance = difference * difference;
                        if (distance < best) {
                            best = distance;
                            index = @intCast(selector);
                        }
                    }
                    try std.testing.expectEqual(best, errors[lane]);
                    try std.testing.expectEqual(index, indices[lane]);
                }
            }
        }
    }
}

test "BC7 channel sorting keeps each set of sixteen samples independent" {
    var prng = std.Random.DefaultPrng.init(0xBC74);
    const random = prng.random();
    for (0..128) |_| {
        var samples: [4][16]SortSample = undefined;
        random.bytes(std.mem.asBytes(&samples));
        const sorted = sortChannels(@bitCast(samples));
        for (&samples, sorted) |*channel, result| {
            std.mem.sort(SortSample, channel, {}, std.sort.asc(SortSample));
            try std.testing.expectEqual(channel.*, @as([16]SortSample, result));
        }
    }
}

fn fourLevelErrorFloors(samples: ComponentVector, span: f32) FourLevelFloors {
    const sorted = sortChannels(@splat(@intCast(samples)));
    return sortedChannelFloors(sorted[0], span);
}

test "BC7 four-level error floor allows three gaps between groups" {
    const four_colors: ComponentVector = .{
        253, 0, 64, 130, 64, 253, 130, 0, 253, 0, 64, 130, 64, 253, 130, 0,
    };
    try std.testing.expectEqual(0, fourLevelErrorFloors(four_colors, 253).general);

    // A span of three can use four consecutive byte values. Five-bit endpoints are too far apart to
    // represent that same sequence.
    const narrow: ComponentVector = .{ 0, 1, 2, 3, 0, 1, 2, 3, 0, 1, 2, 3, 0, 1, 2, 3 };
    const floors = fourLevelErrorFloors(narrow, 3);
    try std.testing.expectEqual(0, floors.general);
    try std.testing.expect(floors.mode4_color > 0);

    const ramp: ComponentVector = .{
        124, 64, 120, 68, 116, 72, 112, 76, 108, 80, 104, 84, 100, 88, 96, 92,
    };
    // Each sequence has seven gaps of eight. Four remain after allowing three boundaries. At the
    // capped distance of seven each costs at least 25.
    try std.testing.expectEqual(200, fourLevelErrorFloors(ramp, 60).general);

    // Each sequence sees only four values. Together they have five, so at least one adjacent gap
    // contributes its capped cost.
    const peaks: ComponentVector = .{
        0, 32, 32, 32, 32, 64, 64, 64, 64, 64, 64, 96, 96, 96, 96, 128,
    };
    try std.testing.expectEqual(128, fourLevelErrorFloors(peaks, 128).general);
}

test "BC7 four-group bound agrees with every placement of three cuts" {
    // Compare the paired prefix calculation with a direct search. Include ties and uneven group
    // sizes so the two sequences need not agree on the location of the cuts.
    var prng = std.Random.DefaultPrng.init(1234);
    for (0..256) |_| {
        var samples: [16]i16 = undefined;
        for (&samples) |*sample| sample.* = prng.random().int(u8);
        std.mem.sort(i16, &samples, {}, std.sort.asc(i16));
        var expected: u32 = 0;
        for (0..2) |offset| {
            var best: u32 = std.math.maxInt(u32);
            for (1..6) |a| {
                for (a + 1..7) |b| {
                    for (b + 1..8) |c| {
                        var sum: u32 = 0;
                        for ([_]usize{ 0, a, b, c }, [_]usize{ a, b, c, 8 }) |first, end| {
                            const gap: u32 = @intCast(
                                samples[offset + 2 * (end - 1)] - samples[offset + 2 * first],
                            );
                            sum += (gap * gap + 1) / 2;
                        }
                        best = @min(best, sum);
                    }
                }
            }
            expected += best;
        }
        try std.testing.expectEqual(expected, fourGroupErrorFloor(samples));
    }
}

test "BC7 four-level spacing accounts for a displaced extreme" {
    // The gap count alone allows all four colors. A single palette cannot place its first interior
    // entry at 40 while keeping the other three entries.
    const uneven: ComponentVector = .{
        0, 0, 0, 0, 40, 40, 40, 40, 171, 171, 171, 171, 255, 255, 255, 255,
    };
    const floors = fourLevelErrorFloors(uneven, 255);
    try std.testing.expectEqual(0, floors.general);
    try std.testing.expect(floors.with_spacing > 0);

    // The palette 0, 84, 171, 255 only needs to move one outlier back to zero.
    const outlier: ComponentVector = .{
        0, 0, 0, 32, 84, 84, 84, 84, 171, 171, 171, 171, 255, 255, 255, 255,
    };
    const cost = spacingErrorFloor(outlier);
    try std.testing.expect(cost > 0 and cost <= 32 * 32);

    // With the first endpoint missing, the two remaining steps straddle the midpoint.
    const partial: ComponentVector = .{
        84, 84, 84, 84, 171, 171, 171, 171, 171, 171, 171, 171, 255, 255, 255, 255,
    };
    try std.testing.expectEqual(0, spacingErrorFloor(partial));
}

test "BC7 four-level error rounds up each odd gap independently" {
    // Each group has two copies of a palette entry and two samples one unit away. The palette 0, 8,
    // 17, 25 attains the bound.
    const samples: ComponentVector = .{ 0, 0, 1, 1, 8, 8, 9, 9, 16, 16, 17, 17, 24, 24, 25, 25 };
    try std.testing.expectEqual(8, fourLevelErrorFloors(samples, 25).general);
}

test "BC7 four-level bounds allow exact palettes across every endpoint grid" {
    inline for (5..9) |bits| {
        for (0..1 << bits) |i| {
            const first = bc7.expand(@intCast(i), bits);
            for (i..1 << bits) |j| {
                const last = bc7.expand(@intCast(j), bits);
                var samples: [16]i16 = undefined;
                for (bptc.interpolationWeights(2), 0..) |weight, level|
                    @memset(
                        samples[level * 4 ..][0..4],
                        bc7.interpolateComponent(first, last, weight),
                    );
                const floors = fourLevelErrorFloors(samples, @floatFromInt(last - first));
                try std.testing.expectEqual(0, floors.with_spacing);
                try std.testing.expectEqual(0, floors.groups);
                if (bits == 5) try std.testing.expectEqual(0, floors.mode4_color);
            }
        }
    }
}

test "BC7 one-component tiles reuse the range seed in either stream" {
    const valid = 0x0092;
    var texels: [16][4]u8 = @splat(.{ 255, 128, 200, 255 });
    texels[1] = .{ 23, 60, 61, 19 };
    texels[4] = .{ 23, 60, 61, 212 };
    texels[7] = .{ 23, 60, 61, 91 };
    inline for (.{ .{ 6, 0 }, .{ 5, 0 }, .{ 5, 1 } }) |layout| {
        const mode, const rotation = layout;
        var estimates: TileEstimates = .{ .texels = &texels, .valid = valid };
        var source = SourceTile.init(&texels);
        source.tile_estimates = &estimates;
        var rotated = source;
        rotated.rotate(rotation);
        var seeds = Seeds.init(&rotated, valid);
        const actual = seeds.principalAxis(&rotated, valid, bc7.modes[mode]);
        try std.testing.expect(estimates.rgba == null);
        const projected = principalEndpoints(&rotated, valid, bc7.modes[mode], seeds.bounds);
        try std.testing.expectEqual(projected, actual);
    }
}

test "BC7 rotated principal estimates match a physically rotated clipped tile" {
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, index| {
        pixel.* = .{
            @truncate(index * 37 + 2),
            @truncate(index * 19 + 53),
            @truncate(index * 91 + 23),
            @truncate(index * 17 + 139),
        };
    }
    const valid = 0x667d;
    var covariance: TileEstimates = .{ .texels = &texels, .valid = valid };
    var source = SourceTile.init(&texels);
    source.tile_estimates = &covariance;

    for (0..4) |rotation| {
        var permuted = texels;
        if (rotation != 0) {
            for (&permuted) |*pixel|
                std.mem.swap(u8, &pixel[rotation - 1], &pixel[3]);
        }
        const direct = SourceTile.init(&permuted);
        var rotated = source;
        rotated.rotate(@intCast(rotation));
        const bounds = Seeds.init(&direct, valid).bounds;
        inline for (.{ bc7.modes[4], bc7.modes[5] }) |mode| {
            const endpoints = principalEndpoints(&rotated, valid, mode, bounds);
            try std.testing.expectEqual(
                principalEndpoints(&direct, valid, mode, bounds),
                endpoints,
            );
            for (endpoints, bounds) |endpoint, limit|
                try std.testing.expectEqual(limit[3], endpoint[3]);
        }
    }
}

test "BC7 reuses the line bounds only when centered products sum exactly" {
    // Half the samples at each extreme give a centered sum of squares of 4 * span². The limit for
    // exact accumulation is 2^16, reached at a span of 128.
    var texels: [16][4]u8 = undefined;
    for ([_]u8{ 128, 129 }) |span| {
        for (&texels, 0..) |*pixel, i| {
            const red: u8 = if (i < 8) 0 else span;
            pixel.* = .{ red, 255 - red, @intCast(i), 255 };
        }
        var source = SourceTile.init(&texels);
        var estimates: TileEstimates = .{ .texels = &texels, .valid = 0xffff };
        source.tile_estimates = &estimates;
        _ = singleSubsetErrorFloors(&source, estimates.valid, true);
        try std.testing.expectEqual(span == 128, estimates.rgba != null);
        try std.testing.expectEqualDeep(
            SampleCovariance.init(&texels, estimates.valid, 4),
            estimates.covariance().*,
        );
    }
}

test "BC7 single-subset error bounds include every jointly indexed channel" {
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, index| {
        pixel.* = .{
            if (index & 1 == 0) 0 else 255,
            if (index & 2 == 0) 0 else 255,
            if (index & 4 == 0) 0 else 255,
            if (index & 8 == 0) 0 else 255,
        };
    }
    // The color samples occupy a cube. Each of the two axes perpendicular to the best line
    // contributes 16 times the squared distance of 127.5 from the center.
    const scatter = 2 * 16 * 127.5 * 127.5 - 1.0 / 16.0;
    const expected = roundedLineErrorFloor(scatter, eight_color_rounding * @sqrt(3.0 * 16.0));
    const actual = singleSubsetErrorFloors(&SourceTile.init(&texels), 0xffff, true);
    try std.testing.expectEqual(@as([4]u32, @splat(expected)), actual.color);
    const joint_scatter = 3 * 16 * 127.5 * 127.5 - 1.0 / 16.0;
    try std.testing.expectEqual(
        roundedLineErrorFloor(joint_scatter, sixteen_color_rounding * 8),
        actual.joint,
    );
}

test "BC7 mode 6 uses the tighter error bound of a varying channel pair" {
    // Four corners of a square have equal variance along both axes. Fitting one line leaves the
    // full variance of the other axis. The two constant channels add no rounding error to this
    // projection, regardless of which channels carry the square.
    const scatter = 16 * 127.5 * 127.5 - 1.0 / 16.0;
    const expected = roundedLineErrorFloor(scatter, sixteen_color_rounding * @sqrt(2.0 * 16.0));
    for (0..3) |first| {
        for (first + 1..4) |second| {
            var texels: [16][4]u8 = @splat(@splat(255));
            for (&texels, 0..) |*pixel, index| {
                pixel[first] = if (index & 1 == 0) 0 else 255;
                pixel[second] = if (index & 2 == 0) 0 else 255;
            }
            const floors = singleSubsetErrorFloors(&SourceTile.init(&texels), 0xffff, true);
            try std.testing.expectEqual(expected, floors.joint);
        }
    }
}

test "BC7 separate-channel bounds admit legal palettes in every rotation" {
    var prng = std.Random.DefaultPrng.init(0x740bc7);
    const rng = prng.random();
    inline for (.{ 4, 5 }) |number| {
        const mode = bc7.modes[number];
        for (0..4) |rotation| {
            for (0..128) |_| {
                var wire: [16]u8 = undefined;
                rng.bytes(&wire);
                // Set the unary mode prefix and the two rotation bits. Mode 4 keeps its random
                // index selection bit, so both color palette widths are exercised.
                const selection_bit = if (number == 4) wire[0] & 0x80 else 0;
                const rotation_bits: u8 = @intCast(rotation << (number + 1));
                wire[0] = selection_bit | rotation_bits | (1 << number);
                var texels: [16][4]u8 = undefined;
                bc7.decode(&wire, &texels);
                const valid = rng.int(u16) | 1;
                const floors = singleSubsetErrorFloors(&SourceTile.init(&texels), valid, true);
                const selection: u1 = @truncate(selection_bit >> 7);
                const bits = mode.colorIndexBits(selection);
                const floor = if (bits == 2) floors.four_colors[rotation] else floors
                    .color[rotation];
                try std.testing.expectEqual(0, floor);
            }
        }
    }
}

test "BC7 refined rotation pruning preserves the winner of all thirteen single-subset fits" {
    var prng = std.Random.DefaultPrng.init(0xbc74);
    const random = prng.random();
    for (0..64) |trial| {
        var texels: [16][4]u8 = undefined;
        random.bytes(std.mem.asBytes(&texels));
        for (&texels) |*texel| {
            switch (trial % 4) {
                0 => texel[3] = 255,
                1 => texel.* = .{ 128, texel[1], texel[1], texel[3] },
                2 => {
                    for (texel[0..3]) |*channel| channel.* = 120 + channel.* % 16;
                    texel[3] = 255;
                },
                else => {},
            }
        }
        const valid: u16 = if (trial % 8 < 4) 0xffff else 0x0777;
        var estimates: TileEstimates = .{ .texels = &texels, .valid = valid };
        var source = SourceTile.init(&texels);
        source.tile_estimates = &estimates;
        var search_state: Search = .{
            .valid = valid,
            .iterations = 8,
            .best = .{ .encoding = .{ .mode = 6 }, .error_sum = no_error_limit },
        };
        _ = search_state.fitSingleSubsetModes(&source, .refined);

        // Fit each layout independently in tie order. No other layout supplies a cutoff.
        const original = SourceTile.init(&texels);
        var best = fit(&original, valid, 6, .{}, 8, null, .{}, no_error_limit, null).?;
        for (0..4) |index| {
            const rotation: u2 = @intCast(index);
            var pixels = texels;
            if (rotation != 0) {
                for (&pixels) |*pixel|
                    std.mem.swap(u8, &pixel[rotation - 1], &pixel[3]);
            }
            const rotated = SourceTile.init(&pixels);
            inline for (.{ 4, 4, 5 }, 0..) |mode, layout| {
                const options: ModeOptions = .{
                    .rotation = rotation,
                    .selection = @intFromBool(layout == 1),
                };
                const candidate = fit(
                    &rotated,
                    valid,
                    mode,
                    options,
                    8,
                    null,
                    .{},
                    no_error_limit,
                    null,
                ).?;
                if (candidate.error_sum < best.error_sum) best = candidate;
            }
        }
        try std.testing.expectEqual(best.error_sum, search_state.best.error_sum);
        var expected: [16]u8 = undefined;
        var actual: [16]u8 = undefined;
        best.encoding.write(&expected);
        search_state.best.encoding.write(&actual);
        try std.testing.expectEqual(expected, actual);
    }
}

test "BC7 favors earlier single-subset palettes on equal error" {
    var texels: [16][4]u8 = @splat(.{ 10, 20, 30, 100 });
    @memset(texels[8..], .{ 40, 50, 60, 120 });
    const source = SourceTile.init(&texels);
    var rotated = source;
    rotated.rotate(3);
    const valid = 0xffff;
    const incumbent = fit(
        &rotated,
        valid,
        5,
        .{ .rotation = 3 },
        4,
        null,
        .{},
        no_error_limit,
        null,
    ).?;
    try std.testing.expectEqual(0, incumbent.error_sum);

    var candidates: Search = .{ .valid = valid, .iterations = 4, .best = incumbent };
    try std.testing.expectEqual(1, candidates.rotationErrorLimit(2));
    try std.testing.expectEqual(0, candidates.rotationErrorLimit(3));
    var seeds = Seeds.init(&source, valid);
    try std.testing.expect(candidates.fitJointPalette(&source, &seeds));
    try std.testing.expectEqual(6, candidates.best.encoding.mode);
}

test "BC7 rotation bound allows a rounded palette to reconstruct exactly" {
    const weights = bptc.interpolationWeights(2);
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, index| {
        const color = weights[index % 4];
        const alpha = weights[index / 4];
        pixel.* = .{
            bc7.interpolateComponent(0, bc7.expand(110, 7), color),
            bc7.interpolateComponent(0, bc7.expand(113, 7), color),
            0,
            bc7.interpolateComponent(0, 255, alpha),
        };
    }

    const valid = 0xffff;
    const floors = singleSubsetErrorFloors(&SourceTile.init(&texels), valid, false).color;
    // The rounded red and green samples lie off their exact line. Separating red would also force
    // the independent green and alpha samples to share selectors.
    try std.testing.expectEqual(0, floors[0]);
    try std.testing.expect(floors[1] > 0);

    var wire: [16]u8 = undefined;
    encode(&wire, &texels, valid, .balanced);
    var decoded: [16][4]u8 = undefined;
    bc7.decode(&wire, &decoded);
    try std.testing.expectEqual(texels, decoded);
}

test "BC7 projected extremes choose the first visible texel on ties" {
    var texels: [16][4]u8 = @splat(@splat(128));
    texels[0] = @splat(0);
    texels[1] = @splat(255);
    texels[2] = @splat(129);
    texels[3] = @splat(127);
    texels[8] = texels[3];
    texels[15] = texels[2];

    const source = SourceTile.init(&texels);
    const valid = 0xfffc;
    inline for (.{ 3, 4 }) |channels| {
        const geometry = SampleCovariance.init(&texels, valid, channels);
        const extremes = projectSamples(&source, valid, channels, geometry);
        try std.testing.expectEqual(3, extremes.first_index);
        try std.testing.expectEqual(2, extremes.second_index);
        try std.testing.expectEqual(-extremes.low, extremes.high);
    }
}

test "BC7 rotated palettes preserve the principal direction with constant alpha" {
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, i| {
        // Red and blue have equal variance and negative covariance. Green varies less.
        const red: u8 = @intCast(i * 17);
        pixel.* = .{ red, @intCast(i * i), 255 - red, 255 };
    }
    texels[15][3] = 0;
    const source = SourceTile.init(&texels);
    for ([_]u16{ 0x7fff, 0x0123, 0xffff }) |valid| {
        const rgba = SampleCovariance.init(&texels, valid, 4);
        for (1..4) |index| {
            const rotation: u2 = @intCast(index);
            var rotated = source;
            rotated.rotate(rotation);
            const colors = rgba.colorChannels(rotation);
            const projection = projectSamples(&rotated, valid, 3, colors);
            try std.testing.expectEqual(colors.principalDirection(3), projection.direction);
        }
    }
}

test "BC7 principal direction starts on the first channel with maximum variance" {
    // Independent channels keep their axes when squared. Green and blue tie in RGB, while alpha has
    // the largest variance in RGBA. The scale factor makes their variances 1 and 2.
    const geometry: SampleCovariance = .{
        .mean = @splat(0),
        .matrix = .{
            .{ 512, 0, 0, 0 },
            .{ 0, 1024, 0, 0 },
            .{ 0, 0, 1024, 0 },
            .{ 0, 0, 0, 2048 },
        },
    };
    try std.testing.expectEqual(
        SampleCovariance.Rgba{ 0, 1, 0, 0 },
        geometry.principalDirection(3),
    );
    try std.testing.expectEqual(
        SampleCovariance.Rgba{ 0, 0, 0, 256 },
        geometry.principalDirection(4),
    );
}

test "BC7 principal direction preserves faint differences and full contrast" {
    var texels: [16][4]u8 = @splat(@splat(255));
    texels[0][2] = 254;
    const faint = SampleCovariance.init(&texels, 3, 4);
    try std.testing.expectEqual(
        SampleCovariance.Rgba{ 0, 0, 0x1p-88, 0 },
        faint.principalDirection(4),
    );

    const low = [4]u8{ 0, 255, 0, 255 };
    const high = [4]u8{ 255, 0, 255, 0 };
    @memset(texels[0..8], high);
    @memset(texels[8..], low);
    const source = SourceTile.init(&texels);
    const bounds = Seeds.init(&source, 0xffff).bounds;
    const endpoints = principalEndpoints(&source, 0xffff, bc7.modes[6], bounds);
    try std.testing.expectEqual(rgbaValues(low), @as(SampleCovariance.Rgba, endpoints[0]));
    try std.testing.expectEqual(rgbaValues(high), @as(SampleCovariance.Rgba, endpoints[1]));
}

test "BC7 aligned RGB extremes respect visibility and reject opposing gradients" {
    const low = [4]u8{ 20, 40, 60, 255 };
    const high = [4]u8{ 110, 130, 150, 255 };
    const middle = [4]u8{ 65, 85, 105, 255 };
    var texels: [16][4]u8 = @splat(middle);
    texels[0] = low;
    texels[1] = high;
    // Each span is 90. Seven doubled spreads of 90 meet the bound exactly. An eighth deviation of
    // just one byte puts the sum above the limit.
    for (texels[2..9]) |*pixel| pixel[0] += 45;
    texels[9][0] += 1;
    const source = SourceTile.init(&texels);
    const bounds = Seeds.init(&source, 0xffff).bounds;
    try std.testing.expect(hasAlignedRgbExtremes(&source, 0xfdff, bounds));
    try std.testing.expect(!hasAlignedRgbExtremes(&source, 0xffff, bounds));
    try std.testing.expect(!hasAlignedRgbExtremes(&source, 0xfdfe, bounds));

    // Both corners still occur, but most texels now lie on a different diagonal.
    @memset(texels[2..9], .{ 110, 40, 60, 255 });
    @memset(texels[9..], .{ 20, 130, 150, 255 });
    const opposed = SourceTile.init(&texels);
    try std.testing.expect(!hasAlignedRgbExtremes(&opposed, 0xffff, bounds));
    const endpoints = principalEndpoints(&opposed, 0xffff, bc7.modes[1], bounds);
    try std.testing.expect(!std.meta.eql(endpoints, bounds));
}

test "BC7 single-channel partition extrema agree with the projected colors" {
    inline for (0..3) |channel| {
        var texels: [16][4]u8 = @splat(.{ 17, 31, 47, 255 });
        texels[1][channel] -= 1;
        texels[4][channel] += 1;
        texels[5] = @splat(0);
        const valid = 0xffdf;
        const source = SourceTile.init(&texels);
        const bounds = Seeds.init(&source, valid).bounds;
        try std.testing.expect(hasAlignedRgbExtremes(&source, valid, bounds));
        const geometry = SampleCovariance.init(&texels, valid, 3);
        const projected = projectSamples(&source, valid, 3, geometry);
        try std.testing.expectEqual(source.bounds(valid), projected.extremes(&source));
    }
}

test "BC7 opaque RGB and RGBA fits share the same principal seed" {
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, index| {
        pixel.* = .{ @truncate(index * 43), @truncate(index * 17 + 11), 73, 255 };
    }
    const source = SourceTile.init(&texels);
    for ([_]u16{ 0xffff, 0x10b3, 0x6554 }) |valid| {
        const seeds = Seeds.init(&source, valid);
        const rgb = principalEndpoints(&source, valid, bc7.modes[1], seeds.bounds);
        const rgba = principalEndpoints(&source, valid, bc7.modes[7], seeds.bounds);
        try std.testing.expectEqual(rgb, rgba);
    }
}

test "BC7 balanced tries separate palettes for two independently varying channels" {
    // Each row is one color. Fitting mode 6 first sets a cutoff that screens out the better mode 5
    // rotation on this narrow range.
    const rows = [4][2]u8{ .{ 237, 136 }, .{ 246, 137 }, .{ 245, 141 }, .{ 239, 136 } };
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, i| {
        const rg = rows[i / 4];
        pixel.* = .{ rg[0], rg[1], 0, 255 };
    }
    const source = SourceTile.init(&texels);
    var candidates: Search = .{
        .valid = 0xffff,
        .iterations = 4,
        .best = .{ .encoding = .{ .mode = 6 }, .error_sum = no_error_limit },
    };
    _ = candidates.fitSingleSubsetModes(&source, .balanced);
    try std.testing.expectEqual(5, candidates.best.encoding.mode);
    try std.testing.expectEqual(12, candidates.best.error_sum);
}

test "BC7 balanced refits a rotated palette that can still be exact" {
    // Only an exact fit can beat the current error of one. Refitting the eight-color palette in
    // mode 4 eliminates all 62 units of squared color error in the better starting estimate.
    const original = [16]u8{
        240, 102, 152, 241, 255, 114, 248, 255, 255, 255, 179, 109, 219, 182, 109, 219,
    };
    var texels: [16][4]u8 = undefined;
    bc7.decode(&original, &texels);
    var encoded: [16]u8 = undefined;
    encode(&encoded, &texels, 0xffff, .balanced);
    var decoded: [16][4]u8 = undefined;
    bc7.decode(&encoded, &decoded);
    try std.testing.expectEqualDeep(texels, decoded);
}

test "BC7 balanced keeps refitting an over-budget color palette while selectors change" {
    // Mode 5 needs another color update after the first refit changes selectors. Stopping on color
    // error alone leaves 277 squared error units instead of an exact fit.
    try expectExactOpaqueFit(.{
        96, 255, 255, 103, 233, 65, 69, 143, 172, 2, 130, 72, 250, 137, 59, 47,
    });
}

test "BC7 balanced keeps the unrotated palette for a slightly edited opaque gradient" {
    // Mode 4 puts all eight colors along the RGB line. Alternating the red component moves samples
    // off that line, but the original palette still beats the sixteen colors of mode 6.
    const original = [16]u8{ 144, 50, 185, 14, 204, 255, 3, 0, 0, 0, 50, 168, 136, 236, 41, 66 };
    try expectEditedPalette(original, 0);
}

test "BC7 balanced keeps eight entries for a narrow red channel after a green edit" {
    // Red spans only 117 through 121. Its separate palette still pays off when the four green and
    // blue pairs move slightly off their line.
    const original = [16]u8{
        48, 255, 35, 129, 129, 215, 101, 217, 86, 57, 160, 13, 249, 160, 72, 67,
    };
    try expectEditedPalette(original, 1);
}

fn expectEditedPalette(original: [16]u8, channel: usize) !void {
    var gradient: [16][4]u8 = undefined;
    bc7.decode(&original, &gradient);
    var edited = gradient;
    for (&edited, 0..) |*texel, i| {
        texel[channel] = if (i % 2 == 0) texel[channel] - 2 else texel[channel] + 2;
    }
    var encoded: [16]u8 = undefined;
    encode(&encoded, &edited, 0xffff, .balanced);
    var decoded: [16][4]u8 = undefined;
    bc7.decode(&encoded, &decoded);
    try std.testing.expectEqualDeep(gradient, decoded);
}

test "BC7 balanced keeps an exact eight-color gradient even at low contrast" {
    const red_green = [8]u8{ 8, 10, 13, 15, 17, 20, 22, 24 };
    const blue = [8]u8{ 8, 16, 24, 32, 42, 50, 58, 66 };
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, i| {
        const level = i % 8;
        pixel.* = .{ red_green[level], red_green[level], blue[level], 255 };
    }
    try std.testing.expectEqual(0, balancedBlockError(&texels));
}

test "BC7 balanced keeps the eight-color trial near saturated red and green endpoints" {
    // Mode 4 can represent both the lowest red and the highest green exactly. Screening out every
    // inexact trial raises the block error from 102 to 120.
    const red = [2]u8{ 0, 6 };
    const green = [2]u8{ 255, 247 };
    const blue = [8]u8{ 57, 58, 59, 60, 62, 63, 64, 65 };
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, i| {
        pixel.* = .{ red[i % 2], green[i / 2 % 2], blue[i % 8], 255 };
    }
    try std.testing.expect(balancedBlockError(&texels) <= 102);
}

test "BC7 balanced preserves tiny color differences across all three channels" {
    // Each channel spans just two units. Demanding a larger gain from mode 5 leaves 12 squared
    // units of error instead of 8.
    const rows = [4][4]u8{
        .{ 41, 82, 151, 255 },
        .{ 40, 80, 152, 255 },
        .{ 42, 81, 152, 255 },
        .{ 41, 82, 150, 255 },
    };
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, i| pixel.* = rows[i / 4];
    try std.testing.expect(balancedBlockError(&texels) <= 8);
}

test "BC7 balanced keeps a separate palette when only two channels vary" {
    // Mode 5 fits red and green together while blue stays constant. Applying the three-channel
    // margin here would double the error.
    const rows = [4][2]u8{ .{ 48, 88 }, .{ 40, 82 }, .{ 44, 86 }, .{ 46, 85 } };
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, i| pixel.* = rows[i / 4] ++ .{ 150, 255 };
    try std.testing.expect(balancedBlockError(&texels) <= 12);
}

test "BC7 balanced keeps alternative rotations for a narrow gradient" {
    // Red and green move in opposite directions along a single line. Separating blue lets mode 5
    // reduce the squared error from 16 to 6 despite the small range.
    const ramp = [5]u8{ 0, 2, 4, 1, 3 };
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, i| {
        const offset = ramp[i % ramp.len];
        pixel.* = .{ 40 + offset, 84 - offset, 142, 255 };
    }
    try std.testing.expect(balancedBlockError(&texels) <= 6);
}

test "BC7 balanced can separate green after one texel leaves the palette" {
    // The original mode 4 block separates red. Editing one green sample makes a separate green
    // palette worthwhile. Screening out that rotation raises the squared error from 275 to 484.
    const original = [16]u8{
        48, 255, 27, 43, 148, 157, 35, 249, 238, 62, 204, 148, 25, 6, 162, 251,
    };
    var texels: [16][4]u8 = undefined;
    bc7.decode(&original, &texels);
    texels[11][1] = 138;
    try std.testing.expect(balancedBlockError(&texels) <= 275);
}

test "BC7 balanced lets a separate red palette recover from twice its error budget" {
    // Mode 6 scores 150. Mode 5 needs a scalar refit before the color fit can bring it to 142.
    const colors = [8][4]u8{
        .{ 65, 150, 60, 255 },
        .{ 180, 235, 115, 255 },
        .{ 125, 195, 90, 255 },
        .{ 175, 235, 115, 255 },
        .{ 175, 235, 120, 255 },
        .{ 10, 105, 30, 255 },
        .{ 175, 235, 120, 255 },
        .{ 175, 235, 120, 255 },
    };
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, i| pixel.* = colors[i / 2];
    try std.testing.expect(balancedBlockError(&texels) <= 142);
}

test "BC7 balanced keeps small second-region gains on a single color axis" {
    // Only red varies. Screening the second region would miss a one-unit improvement.
    const red = [4]u8{ 49, 40, 46, 56 };
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, i| pixel.* = .{ red[i / 4], 80, 150, 255 };
    try std.testing.expect(balancedBlockError(&texels) <= 19);
}

test "BC7 balanced scales the second-region margin down on low-error splits" {
    // A fixed margin of 16 skips the mode 1 split that reduces the error from 28 to 12.
    const rows = [4][4]u8{
        .{ 43, 80, 150, 255 },
        .{ 40, 84, 150, 255 },
        .{ 42, 82, 153, 255 },
        .{ 43, 83, 153, 255 },
    };
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, i| pixel.* = rows[i / 4];
    try std.testing.expect(balancedBlockError(&texels) <= 12);
}

test "BC7 balanced keeps the second RGB split when a conflict still permits improvement" {
    // The leading split leaves the squared error at 39. Split 56 ranks second and reaches 27.
    const colors = [16][3]u8{
        .{ 51, 48, 49 },
        .{ 50, 52, 50 },
        .{ 48, 52, 48 },
        .{ 52, 48, 48 },
        .{ 48, 48, 50 },
        .{ 48, 51, 48 },
        .{ 51, 51, 48 },
        .{ 52, 49, 50 },
        .{ 48, 52, 49 },
        .{ 49, 48, 52 },
        .{ 50, 52, 51 },
        .{ 50, 50, 52 },
        .{ 49, 49, 52 },
        .{ 50, 50, 50 },
        .{ 50, 51, 50 },
        .{ 48, 49, 51 },
    };
    var texels: [16][4]u8 = undefined;
    for (&texels, colors) |*pixel, rgb| pixel.* = rgb ++ .{255};
    try std.testing.expect(balancedBlockError(&texels) <= 27);
}

fn balancedBlockError(texels: *const [16][4]u8) u32 {
    var encoded: [16]u8 = undefined;
    encode(&encoded, texels, 0xffff, .balanced);
    var decoded: [16][4]u8 = undefined;
    bc7.decode(&encoded, &decoded);
    var total: u32 = 0;
    for (texels, decoded) |original, pixel| {
        for (original, pixel) |a, b| {
            const delta = @as(i32, a) - b;
            total += @intCast(delta * delta);
        }
    }
    return total;
}

test "BC7 fitting the right region first preserves mode 1 subset assignments" {
    // Shape zero splits the left and right halves. Red spans 20 on the left. On the right, red and
    // green each span 12, so their combined range gives the right half priority.
    const ramp = [4]u8{ 40, 43, 49, 52 };
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, i| {
        const value = ramp[i / 4];
        pixel.* = if (i % 4 < 2) .{
            if (i < 8) 40 else 60,
            40,
            60,
            255,
        } else .{ value, value, 80, 255 };
    }
    const source = SourceTile.init(&texels);
    const masks = subsetMasks(2, 0);
    const left = Seeds.init(&source, masks[0]);
    const right = Seeds.init(&source, masks[1]);
    const mode = bc7.modes[1];
    try std.testing.expect(right.fitPriority(mode, 8) > left.fitPriority(mode, 8));

    const candidate = fit(&source, 0xffff, 1, .{}, 4, null, .{}, 1, null).?;
    var wire: [16]u8 = undefined;
    candidate.encoding.write(&wire);
    var decoded: [16][4]u8 = undefined;
    bc7.decode(&wire, &decoded);
    try std.testing.expectEqualDeep(texels, decoded);
}

test "BC7 two RGB lines can fit exactly when one line cannot improve a smooth tile" {
    // Each half has a different red level. Both green ramps use selectors 0, 2, 5 and 7 between 40
    // and 52, exactly representable in mode 1.
    const green = [4]u8{ 40, 43, 49, 52 };
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, i| {
        pixel.* = .{ if (i % 4 < 2) 40 else 80, green[i / 4], 60, 255 };
    }
    var source = SourceTile.init(&texels);
    var candidates: Search = .{
        .valid = 0xffff,
        .iterations = 4,
        .best = .{ .encoding = .{ .mode = 6 }, .error_sum = no_error_limit },
    };
    try std.testing.expect(!candidates.fitSingleSubsetModes(&source, .balanced));
    try std.testing.expect(
        candidates.best.error_sum < 16 * PartitionLineBounds.minimum_error_per_texel,
    );
    try std.testing.expect(candidates.rgb_line_floor >= candidates.best.error_sum);
    candidates.fitPartitions(&source, .balanced);
    try std.testing.expectEqual(1, candidates.best.encoding.mode);
    try std.testing.expectEqual(0, candidates.best.error_sum);
}

test "BC7 mode 1 allows opposite channel orders in separate regions" {
    // Shape zero splits the left and right halves. Red and green rise together on the left and move
    // apart on the right. Changing one sample introduces a conflict on the right.
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, i| {
        const red: u8 = @intCast((i / 4) * 85);
        pixel.* = .{ red, if (i % 4 < 2) red else 255 - red, 0, 255 };
    }
    const shapes = [4]u6{ 0, 0, 0, 0 };
    const separate = mode1OrderConflicts(&SourceTile.init(&texels), &shapes);
    try std.testing.expectEqual(@as([4]bool, @splat(false)), separate);
    texels[6][1] = 0;
    const source = SourceTile.init(&texels);
    const mixed = mode1OrderConflicts(&source, &shapes);
    try std.testing.expectEqual(@as([4]bool, @splat(true)), mixed);

    // A conflict never excludes the leader. The runner-up depends on the error left after it.
    try std.testing.expect(Mode1Screen.init(&source, &shapes, 49, 0) == null);
    const screen = Mode1Screen.init(&source, &shapes, 48, 0).?;
    try std.testing.expect(!screen.skip(0, 1));
    try std.testing.expect(!screen.skip(1, 25));
    try std.testing.expect(screen.skip(1, 24));
    try std.testing.expect(screen.skip(2, 48));
    const strong = Mode1Screen.init(&source, &shapes, 160, 960).?;
    try std.testing.expect(strong.skip(1, 48));
    try std.testing.expect(!strong.skip(1, 49));
}

test "BC7 mode 1 palettes satisfy the channel order for every partition" {
    var prng = std.Random.DefaultPrng.init(0xBC7);
    const random = prng.random();
    for (0..64) |shape| {
        var wire: [16]u8 = undefined;
        random.bytes(&wire);
        wire[0] = @intCast((shape << 2) | 2);
        var texels: [16][4]u8 = undefined;
        bc7.decode(&wire, &texels);
        var shapes = [4]u6{ 0, 1, 2, 3 };
        shapes[shape % 4] = @intCast(shape);
        const conflicts = mode1OrderConflicts(&SourceTile.init(&texels), &shapes);
        try std.testing.expect(!conflicts[shape % 4]);
    }
}

test "BC7 balanced keeps possible exact fits and distinct opaque regions" {
    // Partition zero divides the tile into left and right halves. Alternating rows give the halves
    // the same mean. Changing the right half makes that split useful.
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, i| pixel.* = .{ @intCast((i / 4) & 1), 0, 0, 255 };
    const source = SourceTile.init(&texels);
    const weak = SubsetSums.init(&source);
    try std.testing.expectEqual(.none, opaqueMode7Shapes(&source, &weak, 0, 1, 1));
    try std.testing.expectEqual(.all, opaqueMode7Shapes(&source, &weak, 0, 0, 1));
    try std.testing.expectEqual(.none, opaqueMode7Shapes(&source, &weak, 0, 1, 65));
    try std.testing.expectEqual(.leading_and_rgb, opaqueMode7Shapes(&source, &weak, 0, 1, 66));
    try std.testing.expectEqual(.leading_and_rgb, opaqueMode7Shapes(&source, &weak, 0, 1, 256));
    try std.testing.expectEqual(.all, opaqueMode7Shapes(&source, &weak, 0, 1, 257));

    for (&texels, 0..) |*pixel, i| {
        if (i % 4 >= 2) pixel[0] += 32;
    }
    const separated = SourceTile.init(&texels);
    const strong = SubsetSums.init(&separated);
    try std.testing.expectEqual(.leading_and_rgb, opaqueMode7Shapes(&separated, &strong, 0, 1, 65));
}

test "BC7 balanced keeps all mode 7 splits through eight distinct color bins" {
    // Each pair differs only in the two low bits of blue.
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, i| {
        pixel.* = .{ @intCast(4 * (i % 8)), 0, @intCast(3 * (i / 8)), 255 };
    }
    const eight = SourceTile.init(&texels);
    const sums = SubsetSums.init(&eight);
    try std.testing.expectEqual(.all, opaqueMode7Shapes(&eight, &sums, 0, 0, 256));

    texels[15][2] = 4;
    const nine = SourceTile.init(&texels);
    const more = SubsetSums.init(&nine);
    try std.testing.expectEqual(.leading_and_rgb, opaqueMode7Shapes(&nine, &more, 0, 0, 256));
    try std.testing.expectEqual(.all, opaqueMode7Shapes(&nine, &more, 0, 0, 257));
}

test "BC7 spacing estimates preserve exact mode 7 palettes with missing endpoints" {
    const weights = bptc.interpolationWeights(2);
    for (0..64) |a| {
        for (0..64) |b| {
            const first = bc7.expand(@intCast(a), 6);
            const last = bc7.expand(@intCast(b), 6);
            var colors: [4]u8 = undefined;
            for (&colors, weights) |*color, weight| {
                color.* = bc7.interpolateComponent(first, last, weight);
            }
            // The first region uses the full palette. The second omits one endpoint.
            for (0..2) |start| {
                var texels: [16][4]u8 = undefined;
                for (&texels, 0..) |*pixel, i| {
                    const value = if (i < 8) colors[i % 4] else colors[start + i % 3];
                    pixel.* = .{ value, value, value, 255 };
                }
                const source = SourceTile.init(&texels);
                const full = Seeds.init(&source, 0x00ff);
                const partial = Seeds.init(&source, 0xff00);
                for ([_]Mode7Spacing{ .independent, .shared }) |spacing| {
                    const estimate = mode7SpacingError(
                        &source,
                        0xff00,
                        &full,
                        &partial,
                        spacing,
                        0,
                    );
                    try std.testing.expect(estimate <= 16 * 3 * 4);
                }
            }
        }
    }
}

test "BC7 shared spacing needs conflicting selectors in both regions" {
    // The red channel needs an endpoint while green and blue need interior selectors. Both regions
    // span black to white. One region alone cannot rule out the split.
    var texels: [16][4]u8 = @splat(.{ 0, 0, 0, 255 });
    texels[0] = @splat(255);
    texels[8] = @splat(255);
    const mixed = [4]u8{ 0, 84, 171, 255 };
    texels[1] = mixed;
    for (0..2) |i| {
        if (i == 1) texels[9] = mixed;
        const source = SourceTile.init(&texels);
        const first = Seeds.init(&source, 0x00ff);
        const second = Seeds.init(&source, 0xff00);
        const independent = mode7SpacingError(&source, 0xff00, &first, &second, .independent, 0);
        const shared = mode7SpacingError(&source, 0xff00, &first, &second, .shared, 0);
        try std.testing.expectEqual(0, independent);
        try std.testing.expectEqual(@as(u32, if (i == 0) 0 else 2 * 84 * 84), shared);
    }
}

test "BC7 balanced groups nearby mode 7 colors across bin boundaries" {
    // The two halves differ by six in blue. Each red level still needs its own group.
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*pixel, i| {
        pixel.* = .{ @intCast(16 * (i % 8)), 0, if (i < 8) 3 else 9, 255 };
    }
    const eight = SourceTile.init(&texels);
    const sums = SubsetSums.init(&eight);
    try std.testing.expectEqual(.all, opaqueMode7Shapes(&eight, &sums, 0, 0, 257));

    texels[15][2] = 10;
    const nine = SourceTile.init(&texels);
    const more = SubsetSums.init(&nine);
    try std.testing.expectEqual(.leading_and_rgb, opaqueMode7Shapes(&nine, &more, 0, 0, 768));
    try std.testing.expectEqual(.all, opaqueMode7Shapes(&nine, &more, 0, 0, 769));
}

test "BC7 balanced recovers an exact mode 1 fit after three refits" {
    // On split 58 the first region must beat 15 squared error units to try the second. Its initial
    // error of 18 falls to 17, then 16. The third refit makes the region exact.
    try expectExactOpaqueFit(.{
        234, 188, 207, 243, 220, 166, 109, 145, 4, 65, 147, 36, 88, 186, 141, 98,
    });
}

test "BC7 balanced recovers an exact mode 7 fit after two refits" {
    // The incumbent has 92 squared error units. On split 43 the first region alone starts at 360
    // after projection and still costs 210 after one refit. The next refit is exact.
    try expectExactOpaqueFit(.{
        128, 43, 133, 212, 205, 91, 119, 106, 103, 253, 255, 255, 59, 133, 69, 160,
    });
}

test "BC7 balanced recovers an exact opaque fit outside the preferred splits" {
    // Split 27 ranks first and wins mode 1 with 46 squared error units. Split 42 ranks third but
    // reconstructs these colors exactly in mode 7.
    try expectExactOpaqueFit(.{
        128, 234, 222, 91, 47, 198, 88, 49, 167, 252, 255, 255, 227, 78, 48, 71,
    });
}

fn expectExactOpaqueFit(original: [16]u8) !void {
    var texels: [16][4]u8 = undefined;
    bc7.decode(&original, &texels);
    for (texels) |texel|
        try std.testing.expectEqual(255, texel[3]);

    var encoded: [16]u8 = undefined;
    encode(&encoded, &texels, 0xffff, .balanced);
    var decoded: [16][4]u8 = undefined;
    bc7.decode(&encoded, &decoded);
    try std.testing.expectEqualDeep(texels, decoded);
}

test "BC7 full contrast requires both RGB extremes in the same texel" {
    var texels: [16][4]u8 = @splat(.{ 0, 12, 254, 255 });
    texels[0] = .{ 1, 12, 255, 255 };
    try std.testing.expectEqual(0, fullContrastErrorFloor(&SourceTile.init(&texels)));

    texels[1] = .{ 0, 255, 255, 255 };
    texels[6] = .{ 120, 0, 255, 255 };
    texels[15] = .{ 255, 210, 0, 255 };
    try std.testing.expectEqual(12, fullContrastErrorFloor(&SourceTile.init(&texels)));

    for (&texels, 0..) |*pixel, i| pixel.* = .{ 0, @intCast(i * 17), 255, 255 };
    try std.testing.expectEqual(64, fullContrastErrorFloor(&SourceTile.init(&texels)));
}

test "BC7 mode 1 constant-channel bound covers every byte and both precision bits" {
    for (0..256) |value| {
        const byte: u8 = @intCast(value);
        var texels: [16][4]u8 = undefined;
        for (&texels, 0..) |*pixel, i| {
            pixel.* = .{ byte, @intCast(i * 13), @intCast(255 - i * 9), 255 };
        }
        const source = SourceTile.init(&texels);
        var seeds = Seeds.init(&source, 0xffff);
        const floor = mode1ConstantError(seeds.bounds);
        const expanded = (byte & 0xfe) | (byte >> 7);
        try std.testing.expectEqual(if (byte == expanded) @as(u32, 0) else 16, floor);
        const pair = fitPair(&source, 0xffff, 1, .{}, 4, &seeds, no_error_limit).?;
        try std.testing.expect(pair.error_sum >= floor);
    }
    try std.testing.expectEqual(
        32,
        mode1ConstantError(.{ .{ 1, 12, 254, 255 }, .{ 1, 45, 254, 255 } }),
    );
    try std.testing.expectEqual(
        0,
        mode1ConstantError(.{ .{ 0, 12, 254, 255 }, .{ 0, 45, 255, 255 } }),
    );
}

test "BC7 opaque mode 7 error floor includes every endpoint bit pairing" {
    const weights = bptc.interpolationWeights(bc7.modes[7].index_bits);
    const valid: u16 = 0xc65b;
    for (0..4) |bits| {
        const first_bit: u8 = @truncate(bits & 1);
        const second_bit: u8 = @truncate(bits >> 1);
        const first = [4]u8{ first_bit, 28 | first_bit, 56 | first_bit, 62 | first_bit };
        const second = [4]u8{ 62 | second_bit, 4 | second_bit, second_bit, 62 | second_bit };
        var texels: [16][4]u8 = undefined;
        var actual_error: u32 = 0;
        for (&texels, 0..) |*texel, index| {
            for (texel, first, second) |*value, a, b| {
                value.* = bc7.interpolateComponent(
                    bc7.expand(a, 6),
                    bc7.expand(b, 6),
                    weights[index % 4],
                );
            }
            const alpha_error: u32 = 255 - @as(u32, texel[3]);
            if (valid & (@as(u16, 1) << @as(u4, @intCast(index))) != 0) {
                actual_error += alpha_error * alpha_error;
            }
            texel[3] = 255;
        }
        const floor = OpaqueMode7Floor.blockError(&SourceTile.init(&texels), valid);
        try std.testing.expect(floor <= actual_error);
    }
    const extreme = [4]u8{ 0, 0, 255, 255 };
    const texels: [16][4]u8 = @splat(extreme);
    try std.testing.expectEqual(20, OpaqueMode7Floor.blockError(&SourceTile.init(&texels), 1));
}

test "BC7 mode 7 pairing uses rows or columns independently in each square" {
    // Shape zero splits the block between columns one and two. Each 2×2 square stays in one region.
    // Identical pairs cost zero here, while a mixed pair costs nine.
    const shapes = [4]u6{ 0, 0, 0, 0 };
    const a = [4]u8{ 32, 32, 32, 255 };
    const b = [4]u8{ 36, 30, 34, 255 };
    const texels: [16][4]u8 = .{ b, b, b, a, a, a, b, a, a, a, a, a, a, a, a, a };
    // The top left square contributes two vertical pairs and the top right two horizontal pairs.
    // Using one direction across the whole block would give only half this bound.
    const errors = OpaqueMode7Floor.partitionErrors(&SourceTile.init(&texels), &shapes);
    try std.testing.expectEqual(36, errors[0]);
}

test "BC7 opaque mode 7 pair bounds respect partition membership and endpoint precision" {
    const Bound = OpaqueMode7Floor;
    var prng = std.Random.DefaultPrng.init(0x7b07);
    const random = prng.random();
    var saw_positive = false;
    for (0..64) |shape| {
        const partition: u6 = @intCast(shape);
        const masks = subsetMasks(2, partition);
        var texels: [16][4]u8 = undefined;
        var error_sum: u32 = 0;
        for (masks, 0..) |mask, subset| {
            const parity = (shape + subset) % 4;
            var ends: [2][4]u8 = undefined;
            for (&ends, 0..) |*color, i| {
                const bit: u8 = @intCast((parity >> @intCast(i)) & 1);
                for (color) |*value| value.* = bc7.expand((random.int(u8) & 62) | bit, 6);
                color[3] = bc7.expand(62 | bit, 6);
            }
            for (&texels, 0..) |*texel, lane| {
                if (mask & (@as(u16, 1) << @intCast(lane)) == 0) continue;
                const weight = Bound.weights[random.int(u2)];
                for (texel, ends[0], ends[1], 0..) |*value, a, b, channel| {
                    const exact = bc7.interpolateComponent(a, b, weight);
                    value.* = if (channel == 3) 255 else exact +| random.int(u2);
                    const delta = @as(u32, value.*) - exact;
                    error_sum += delta * delta;
                }
            }
        }
        var shapes = [4]u6{ 0, 1, 2, 3 };
        shapes[shape % 4] = partition;
        const errors = Bound.partitionErrors(&SourceTile.init(&texels), &shapes);
        try std.testing.expect(errors[shape % 4] <= error_sum);
        saw_positive = saw_positive or errors[shape % 4] != 0;
    }
    try std.testing.expect(saw_positive);
}

test "BC7 eight- and sixteen-color palettes stay within the line bounds" {
    inline for (.{ 3, 4 }) |width| {
        const weights = bptc.interpolationWeights(width);
        const radius = if (width == 3) eight_color_rounding else sixteen_color_rounding;
        // Changing the endpoint difference by 64 changes each interpolant by an integer. For each
        // residue, find a slope whose residuals fit inside a strip of width twice the radius.
        // Translating the line to the strip's center halves that width.
        for (0..64) |delta| {
            var slope: i32 = -64;
            while (slope <= 64) : (slope += 1) {
                var low: i32 = 0;
                var high: i32 = 0;
                for (weights) |weight| {
                    const product: i32 = @intCast(weight * delta);
                    const error_units = @divFloor(product + 32, 64) * 64 - product;
                    // Measure residuals in units of 1/4096 byte.
                    const residual = 64 * error_units - slope * @as(i32, weight);
                    low = @min(low, residual);
                    high = @max(high, residual);
                }
                if (@as(f64, @floatFromInt(high - low)) <= 8192 * radius) break;
            } else return error.TestUnexpectedResult;
        }
    }
}

test "BC7 batched RGB line bounds match each split evaluated separately" {
    var prng = std.Random.DefaultPrng.init(0x7bc);
    const random = prng.random();
    var texels: [16][4]u8 = @splat(.{ 255, 255, 255, 255 });
    for (0..32) |_| {
        const source = SourceTile.init(&texels);
        const sums = SubsetSums.init(&source);
        var bounds: PartitionLineBounds = .{
            .source = &source,
            .sums = &sums,
            .valid = 0xffff,
            .opaque_alpha_error = 0,
            .minimum_error = 0,
        };
        for (0..16) |first| {
            var shapes: [4]u6 = undefined;
            for (&shapes, 0..) |*shape, i| shape.* = @intCast(first + 16 * i);
            bounds.prepareShortlist(&shapes);
            for (shapes) |shape| {
                const single = bounds.partitionFloors(1, .{shape}, 2, 3)[0];
                try std.testing.expect(
                    bounds.rgb_two_subsets.present & (@as(u64, 1) << shape) != 0,
                );
                try std.testing.expectEqual(single, bounds.rgb_two_subsets.errors[shape]);
            }
        }
        for (&texels) |*pixel|
            random.bytes(pixel[0..3]);
    }
}

test "BC7 mode 7 palette colors lie within the adjusted line" {
    const weights = bptc.interpolationWeights(2);
    for (0..511) |index| {
        const delta = @as(i32, @intCast(index)) - 255;
        // Express each rounding error in 1/64 of a byte code.
        const first = @divFloor(21 * delta + 32, 64) * 64 - 21 * delta;
        const second = @divFloor(43 * delta + 32, 64) * 64 - 43 * delta;
        for (weights) |raw_weight| {
            const weight: i32 = raw_weight;
            const error_scaled = @divFloor(weight * delta + 32, 64) * 64 - weight * delta;
            // Express the change to the original line in 1/(64 * 86) of a byte code.
            const adjustment = if (first == second) 43 * first else 2 * first * (32 - weight);
            const residual: f64 = @floatFromInt(@abs(86 * error_scaled - adjustment));
            try std.testing.expect(residual <= four_color_rounding * (64 * 86));
        }
    }
}

test "BC7 partition line bounds include rounding of an exact palette" {
    inline for ([_]u3{ 1, 2, 7 }) |number| {
        const mode = bc7.modes[number];
        var encoding: bc7.Encoding = .{ .mode = number, .partition = 19 };
        for (encoding.endpoints[0 .. @as(usize, mode.subsets) * 2], 0..) |*endpoint, index| {
            for (endpoint, 0..) |*component, channel| {
                const precision = mode.precision(channel);
                if (precision == 0) continue;
                const mask = (@as(u16, 1) << precision) - 1;
                const value = (index * 29 + channel * 17 + 13) & mask;
                component.* = @intCast(if (mode.pbits == .none) value else value & ~@as(usize, 1));
            }
        }
        for (&encoding.indices[0], 0..) |*selector, index| {
            selector.* = @intCast(index % (@as(usize, 1) << mode.index_bits));
        }
        var wire: [16]u8 = undefined;
        encoding.writeMode(number, &wire);
        var texels: [16][4]u8 = undefined;
        bc7.decode(&wire, &texels);
        const source = SourceTile.init(&texels);
        const sums = SubsetSums.init(&source);
        for ([_]u16{ 0xffff, 0x3777, 0x0001 }) |valid| {
            var bounds: PartitionLineBounds = .{
                .source = &source,
                .sums = &sums,
                .valid = valid,
                .opaque_alpha_error = opaqueAlphaError(&source, valid),
                .minimum_error = 0,
            };
            bounds.prepare();
            const channels: usize = if (mode.alpha_bits == 0) 3 else 4;
            try std.testing.expectEqual(
                0,
                bounds.cachedFloors(encoding.partition, mode.subsets, channels).sum(),
            );
            try std.testing.expect(
                null != bounds.floorsBelowLimit(mode, .{ .partition = encoding.partition }, 1),
            );
        }
    }
}

test "BC7 serialization preserves scored pixels in every mode, partition and rotation" {
    const valid: u16 = 0x0777;
    var texels: [16][4]u8 = undefined;
    for (&texels, 0..) |*texel, index| {
        const red: u8 = @intCast(index * 17);
        texel.* = .{ red, 255 - red, @truncate(index * 43), @truncate(index * 61) };
    }
    inline for (bc7.modes, 0..) |mode, number| {
        for (0..@as(usize, 1) << mode.partition_bits) |partition| {
            for (0..if (mode.has_rotation) @as(usize, 4) else 1) |rotation| {
                var rotated = texels;
                if (rotation != 0) {
                    for (&rotated) |*texel|
                        std.mem.swap(u8, &texel[rotation - 1], &texel[3]);
                }
                for (0..if (mode.has_index_selection) @as(usize, 2) else 1) |selection| {
                    const candidate = fit(
                        &SourceTile.init(&rotated),
                        valid,
                        number,
                        .{
                            .partition = @intCast(partition),
                            .rotation = @intCast(rotation),
                            .selection = @intCast(selection),
                        },
                        0,
                        null,
                        .{},
                        no_error_limit,
                        null,
                    ).?;
                    var wire: [16]u8 = undefined;
                    candidate.encoding.write(&wire);
                    var decoded: [16][4]u8 = undefined;
                    bc7.decode(&wire, &decoded);
                    var error_sum: u32 = 0;
                    for (texels, decoded, 0..) |source, result, index| {
                        if (valid & (@as(u16, 1) << @intCast(index)) == 0) continue;
                        for (source, result) |a, b| {
                            const difference = @as(i32, a) - b;
                            error_sum += @intCast(difference * difference);
                        }
                    }
                    try std.testing.expectEqual(candidate.error_sum, error_sum);
                }
            }
        }
    }
}

test {
    _ = Endpoint;
}
