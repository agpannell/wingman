//! Resamples native component planes on the stored picture grid and converts them to opaque RGBA.
//! Component centers and the color model are separate choices. General horizontal taps are shared
//! across rows. Conversion clips in native precision before scaling the output channels.
//! Specialized byte paths tile common YCbCr layouts. Fixed half-rate centers give quarter weights.
//! Odd logical extents give weights that vary across the picture. Both paths clamp at the same
//! sample edges as the general path and round once after interpolation.

const std = @import("std");
const builtin = @import("builtin");
const color_conversion = @import("color_conversion.zig");
const ImageRegion = @import("../common/ImageRegion.zig");
const FrameLayout = @import("FrameLayout.zig");
const Source = @import("Source.zig");
const RgbaRenderer = @This();

const lane_count = color_conversion.lane_count;
const ByteLanes = color_conversion.ByteLanes;
const ColorWords = color_conversion.ColorWords;
const ChromaWeights = color_conversion.ChromaWeights;
const ColorProducts = color_conversion.ColorProducts;
const has_sse2 = color_conversion.has_sse2;
const use_sse2_color_words = color_conversion.use_sse2_color_words;
const use_avx2_color_words = color_conversion.use_avx2_color_words;
const use_avx512_color_words = color_conversion.use_avx512_color_words;
const cb_matrix_offset = color_conversion.cb_matrix_offset;
const cr_matrix_offset = color_conversion.cr_matrix_offset;

layout: FrameLayout,
color: color_conversion.Model,
horizontal: [4]Axis = undefined,
vertical: [4]Axis = undefined,

/// How to fill in missing values when a component has fewer samples than the picture has pixels.
/// Both linear methods blend neighboring samples. They can differ when a plane rounds up to a whole
/// sample, such as three samples covering five pixels at half the horizontal rate.
pub const Upsampling = enum {
    /// Space sample centers evenly across the full picture. Repeat the outermost values at the
    /// edges.
    linear_extent,
    /// Use the declared spacing even for a partial final interval. Repeat values at the edges.
    linear_sampling,
    /// Copy the closest sample using the declared spacing, without blending.
    nearest,
};

pub const Error = Source.Jfif.Error || Source.Adobe.Error || error{
    ConflictingColorDeclarations,
    UnsupportedColor,
};

pub fn prepare(
    source: Source,
    layout: FrameLayout,
    requested: color_conversion.Model,
    sampling: Upsampling,
) Error!RgbaRenderer {
    const color = if (requested != .automatic) requested else if (layout.count == 1)
        .grayscale
    else
        try inferColor(
            layout,
            (try source.jfif()) != null,
            try source.adobe(),
        );
    return prepareColor(layout, color, sampling);
}

pub fn prepareColor(
    layout: FrameLayout,
    color: color_conversion.Model,
    sampling: Upsampling,
) Error!RgbaRenderer {
    const required: u8 = switch (color) {
        .grayscale => 1,
        .rgb, .ycbcr => 3,
        .cmyk, .adobe_cmyk, .ycck => 4,
        .automatic => unreachable,
    };
    if (required != layout.count) return error.UnsupportedColor;
    var converter: RgbaRenderer = .{ .layout = layout, .color = color };
    for (layout.components[0..layout.count], 0..) |component, index| {
        const declaration = component.declaration;
        converter.horizontal[index] = Axis.init(
            component.width,
            layout.width,
            declaration.horizontal_sampling,
            layout.maximum_horizontal,
            sampling,
        );
        converter.vertical[index] = Axis.init(
            component.height,
            layout.height,
            declaration.vertical_sampling,
            layout.maximum_vertical,
            sampling,
        );
    }
    return converter;
}

pub fn inferColor(
    layout: FrameLayout,
    jfif: bool,
    adobe: ?Source.Adobe,
) Error!color_conversion.Model {
    const count = layout.count;
    if (count == 1) return .grayscale;
    if (count == 4) {
        if (jfif) return error.ConflictingColorDeclarations;
        const fields = adobe orelse return .cmyk;
        return switch (fields.transform) {
            0 => .adobe_cmyk,
            2 => .ycck,
            else => error.UnsupportedColor,
        };
    }
    if (count != 3) return error.UnsupportedColor;
    if (jfif) {
        if (adobe) |fields| if (fields.transform != 1) return error.ConflictingColorDeclarations;
        return .ycbcr;
    }
    if (adobe) |fields| return switch (fields.transform) {
        0 => .rgb,
        1 => .ycbcr,
        else => error.UnsupportedColor,
    };
    const components = &layout.components;
    const ids = [3]u8{
        components[0].declaration.id,
        components[1].declaration.id,
        components[2].declaration.id,
    };
    if (std.mem.eql(u8, &ids, "RGB")) return .rgb;
    if (std.mem.eql(u8, &ids, &.{ 1, 2, 3 })) return .ycbcr;
    return error.UnsupportedColor;
}

/// Two native sample indices for an output coordinate. The second sample's weight is measured in
/// units of the reciprocal of the axis scale.
pub const Tap = struct { first: u16, second: u16, weight: u32 };

const Axis = struct {
    extent: usize,
    numerator: i64,
    denominator: u32,
    geometry: Geometry,

    const Geometry = enum { nearest, linear, centered_half_rate, odd_half_extent };

    fn init(extent: usize, grid: usize, factor: u8, largest_factor: u8, policy: Upsampling) Axis {
        // Reducing the fraction keeps the common 2:1 interpolation denominator at four even for
        // actual extents. Full-size planes take the identity route.
        if (extent == grid) return .{
            .extent = extent,
            .numerator = 1,
            .denominator = 1,
            .geometry = .nearest,
        };
        const from: usize = if (policy == .linear_extent) extent else factor;
        const to: usize = if (policy == .linear_extent) grid else largest_factor;
        const divisor = std.math.gcd(from, to);
        const numerator = from / divisor;
        const denominator = 2 * (to / divisor);
        const geometry: Geometry = classify: {
            if (policy == .nearest) break :classify .nearest;
            if (numerator == 1 and denominator == 4) break :classify .centered_half_rate;
            if (policy == .linear_extent and 2 * extent == grid + 1)
                break :classify .odd_half_extent;
            break :classify .linear;
        };
        return .{
            .extent = extent,
            .numerator = @intCast(numerator),
            .denominator = @intCast(denominator),
            .geometry = geometry,
        };
    }

    fn tap(self: Axis, index: usize) Tap {
        if (self.isHalfRate()) return halfRateTap(index, self.denominator, self.extent);
        const center = @as(i64, @intCast(index * 2 + 1)) * self.numerator;
        if (self.geometry == .nearest) {
            const sample: u16 = if (self.denominator == 1) @intCast(
                index,
            ) else @intCast(@min(
                @as(i64, @intCast(self.extent - 1)),
                @divTrunc(center, self.denominator),
            ));
            return .{ .first = sample, .second = sample, .weight = 0 };
        }
        // Map (x + 0.5) into the component grid before subtracting 0.5 to index its samples.
        const numerator = center - self.denominator / 2;
        const first = @divFloor(numerator, self.denominator);
        const maximum: i64 = @intCast(self.extent - 1);
        return .{
            .first = @intCast(std.math.clamp(first, 0, maximum)),
            .second = @intCast(std.math.clamp(first + 1, 0, maximum)),
            .weight = @intCast(numerator - first * self.denominator),
        };
    }

    fn scale(self: Axis) u32 {
        return if (self.geometry == .nearest) 1 else self.denominator;
    }

    fn isCenteredHalfRate(self: Axis) bool {
        return self.geometry == .centered_half_rate;
    }

    fn isHalfRate(self: Axis) bool {
        return self.geometry == .centered_half_rate or self.geometry == .odd_half_extent;
    }

    fn needsTapTable(self: Axis, grid: usize) bool {
        return self.extent != grid and !self.isHalfRate();
    }
};

pub fn tapCount(self: *const RgbaRenderer, width: usize) usize {
    var count: usize = 0;
    for (self.horizontal[0..self.layout.count], 0..) |axis, index| {
        if (axis.needsTapTable(
            self.layout.width,
        ) and self.sharedHorizontalAxis(index) == null) count += width;
    }
    return count;
}

pub fn prepareTaps(self: *const RgbaRenderer, region: ImageRegion, taps: []Tap) [4][]const Tap {
    var horizontal: [4][]const Tap = @splat(&.{});
    var next_tap: usize = 0;
    for (self.horizontal[0..self.layout.count], 0..) |axis, index| {
        if (!axis.needsTapTable(self.layout.width)) continue;
        if (self.sharedHorizontalAxis(index)) |earlier| {
            horizontal[index] = horizontal[earlier];
            continue;
        }
        const span = taps[next_tap..][0..region.width];
        for (span, @as(usize, region.x)..) |*tap, x| tap.* = axis.tap(x);
        horizontal[index] = span;
        next_tap += span.len;
    }
    return horizontal;
}

fn sharedHorizontalAxis(self: *const RgbaRenderer, component: usize) ?usize {
    const axis = self.horizontal[component];
    for (self.horizontal[0..component], 0..) |earlier, index| {
        if (std.meta.eql(axis, earlier)) return index;
    }
    return null;
}

pub fn write(
    self: *const RgbaRenderer,
    comptime Channel: type,
    comptime Native: type,
    native: []const Native,
    destination: [][4]Channel,
    stride: usize,
    region: ImageRegion,
    taps: []Tap,
) void {
    const horizontal = self.prepareTaps(region, taps);
    self.writeRows(Channel, Native, native, destination, stride, region, &horizontal, null);
}

/// Converts a region using prepared horizontal taps. Windows map component coordinates into a
/// sample ring. The destination begins at the first output row.
pub fn writeRows(
    self: *const RgbaRenderer,
    comptime Channel: type,
    comptime Native: type,
    native: []const Native,
    destination: [][4]Channel,
    stride: usize,
    region: ImageRegion,
    horizontal: *const [4][]const Tap,
    windows: ?*const [4]PlaneWindow,
) void {
    switch (self.color) {
        .automatic => unreachable,
        inline else => |model| {
            const byte_ycbcr = Channel == u8 and Native == u8 and model == .ycbcr;
            // Fixed 2:1 centers share quarter-weight pairs across rows. Try the horizontal-only and
            // variable-weight filters for other half-rate grids before selecting row loops.
            const paired_span = if (byte_ycbcr and self.layout.precision == 8 and self
                .hasPairedChromaRows()) ChromaSpan.init(
                region.x,
                region.width,
                @min(self.layout.components[1].width, self.layout.components[2].width),
            ) else null;
            if (byte_ycbcr and paired_span == null and self.layout.precision == 8) {
                if (self.writeHorizontalChromaRows(
                    native,
                    destination,
                    stride,
                    region,
                    windows,
                )) return;
                if (self.writeVariableWeightChromaRows(
                    native,
                    destination,
                    stride,
                    region,
                    horizontal,
                    windows,
                )) return;
            }
            const full_width = region.x == 0 and region.width == self.layout.width;
            if (byte_ycbcr and paired_span != null and full_width and region.height >= 4 and !self
                .supports420Bands())
            {
                self.writeFixedWeightChromaRows(
                    native,
                    destination,
                    stride,
                    region,
                    horizontal,
                    windows,
                    paired_span.?,
                );
                return;
            }
            var row: usize = 0;
            while (row < region.height) {
                const y = @as(usize, region.y) + row;
                const output = destination[row * stride ..][0..region.width];
                if (byte_ycbcr) {
                    if (y % 2 == 1 and row + 1 < region.height and paired_span != null) {
                        const next = destination[(row + 1) * stride ..][0..region.width];
                        const identical = self.writeChromaRowPair(
                            native,
                            .{ output, next },
                            y,
                            paired_span.?,
                            horizontal,
                            windows,
                        );
                        row += 2;
                        if (identical and row + 1 < region.height) {
                            row = self.copyMatchingChromaPairs(
                                native,
                                destination,
                                stride,
                                region,
                                row,
                                horizontal,
                                windows,
                            );
                        }
                        continue;
                    }
                }
                self.writeColorRow(
                    Channel,
                    Native,
                    model,
                    native,
                    output,
                    region.x,
                    y,
                    horizontal,
                    windows,
                );
                row += 1;
            }
        },
    }
}

pub fn writeRow(
    self: *const RgbaRenderer,
    comptime Channel: type,
    comptime Native: type,
    native: []const Native,
    output: [][4]Channel,
    x: usize,
    y: usize,
    horizontal: *const [4][]const Tap,
) void {
    if (Channel == u8 and Native == u8) {
        if (self.color == .ycbcr and self.layout.precision == 8 and output.len != 0) {
            const region: ImageRegion = .{
                .x = @intCast(x),
                .y = @intCast(y),
                .width = @intCast(output.len),
                .height = 1,
            };
            if (self.writeHorizontalChromaRows(native, output, output.len, region, null)) return;
            if (self.writeVariableWeightChromaRows(
                native,
                output,
                output.len,
                region,
                horizontal,
                null,
            )) return;
        }
    }
    switch (self.color) {
        .automatic => unreachable,
        inline else => |model| self.writeColorRow(
            Channel,
            Native,
            model,
            native,
            output,
            x,
            y,
            horizontal,
            null,
        ),
    }
}

/// Returns the component rows that can contribute to the selected output lines.
pub fn componentRowRange(self: *const RgbaRenderer, index: usize, region: ImageRegion) [2]usize {
    return .{
        self.firstComponentRow(index, region.y),
        self.lastComponentRow(index, region.y + region.height - 1),
    };
}

/// Returns the component columns that can contribute to the selected output pixels.
pub fn componentColumnRange(self: *const RgbaRenderer, index: usize, region: ImageRegion) [2]usize {
    const axis = self.horizontal[index];
    return .{ axis.tap(region.x).first, axis.tap(@as(usize, region.x) + region.width - 1).second };
}

/// First native row that can contribute to the given output line.
pub fn firstComponentRow(self: *const RgbaRenderer, component: usize, y: usize) usize {
    return self.vertical[component].tap(y).first;
}

/// Last native row that can contribute to the given output line.
pub fn lastComponentRow(self: *const RgbaRenderer, component: usize, y: usize) usize {
    return self.vertical[component].tap(y).second;
}

/// Stored rectangle within one native plane, with rows and columns in that plane's sample grid.
pub const PlaneWindow = struct {
    /// Start of the window in the shared native sample buffer, measured in samples.
    sample_offset: usize,
    first_column: usize = 0,
    /// Samples per stored row, including any padding at the right edge.
    width: usize,
    first_row: usize = 0,
    /// Number of stored rows, including any carry from the preceding band.
    rows: usize,
};

inline fn componentWindow(
    self: *const RgbaRenderer,
    index: usize,
    windows: ?*const [4]PlaneWindow,
) PlaneWindow {
    if (windows) |planes| return planes[index];
    const component = self.layout.components[index];
    return .{
        .sample_offset = component.sample_offset,
        .width = component.width,
        .rows = component.height,
    };
}

fn writeColorRow(
    self: *const RgbaRenderer,
    comptime Channel: type,
    comptime Native: type,
    comptime model: color_conversion.Model,
    native: []const Native,
    output: [][4]Channel,
    x_origin: usize,
    y: usize,
    horizontal: *const [4][]const Tap,
    windows: ?*const [4]PlaneWindow,
) void {
    const count = switch (model) {
        .grayscale => 1,
        .rgb, .ycbcr => 3,
        .cmyk, .adobe_cmyk, .ycck => 4,
        .automatic => unreachable,
    };
    const maximum = (@as(u32, 1) << @as(u5, @intCast(self.layout.precision))) - 1;
    const rows = self.sampleRows(
        Native,
        count,
        native,
        output.len,
        x_origin,
        y,
        horizontal,
        windows,
        false,
    );
    const start = if (Channel == u8 and Native == u8 and maximum == 255) self.writeBytePrefix(
        model,
        &rows,
        output,
        x_origin,
    ) else 0;
    for (
        output[start..],
        start..,
    ) |*pixel, x| pixel.* = convertPixel(Channel, Native, model, count, &rows, x, maximum);
}

fn sampleRows(
    self: *const RgbaRenderer,
    comptime Native: type,
    comptime count: usize,
    native: []const Native,
    output_width: usize,
    x_origin: usize,
    y: usize,
    horizontal: *const [4][]const Tap,
    windows: ?*const [4]PlaneWindow,
    comptime first_of_pair: bool,
) [count]SampleRow(Native) {
    var rows: [count]SampleRow(Native) = undefined;
    inline for (0..count) |index| {
        const component = self.layout.components[index];
        const luma = index == 0;
        const tap = if (first_of_pair) if (luma) Tap{
            .first = @intCast(y),
            .second = @intCast(y),
            .weight = 0,
        } else Tap{
            .first = @intCast(y / 2),
            .second = @intCast(@min(y / 2 + 1, component.height - 1)),
            .weight = 1,
        } else self.vertical[index].tap(y);
        const window = self.componentWindow(index, windows);
        const plane = native[window.sample_offset..][0 .. window.width * window.rows];
        const top = tap.first - window.first_row;
        const bottom = tap.second - window.first_row;
        const vertical_scale = if (first_of_pair) (if (luma) @as(
            u32,
            1,
        ) else 4) else self.vertical[index].scale();
        const axis = self.horizontal[index];
        const half_rate = if (first_of_pair) !luma else axis.isHalfRate();
        const horizontal_scale = if (first_of_pair) vertical_scale else axis.scale();
        const divisor = @as(u64, vertical_scale) * horizontal_scale;
        const shift: ?u6 = if (std.math.isPowerOfTwo(divisor)) @intCast(@ctz(divisor)) else null;
        const mapped = if (first_of_pair) !luma else component.width != self.layout.width;
        const left = if (mapped) 0 else x_origin - window.first_column;
        const width = if (mapped) @min(
            window.width,
            component.width - window.first_column,
        ) else output_width;
        rows[index] = .{
            .top = plane[top * window.width + left ..][0..width],
            .bottom = plane[bottom * window.width + left ..][0..width],
            .column_origin = if (mapped) window.first_column else 0,
            .horizontal = horizontal[index],
            .half_rate_origin = if (half_rate) x_origin else null,
            .horizontal_scale = horizontal_scale,
            .vertical_scale = vertical_scale,
            .vertical_weight = tap.weight,
            .divisor = divisor,
            .shift = shift,
            .reciprocal = if (shift == null) upperSampleReciprocal(divisor) else 0,
        };
    }
    return rows;
}

/// Checks the sample grid required by a full-width 4:2:0 band.
pub fn supports420Bands(self: *const RgbaRenderer) bool {
    const layout = &self.layout;
    return self.color == .ycbcr and layout.precision == 8 and layout.maximum_horizontal == 2 and
        layout.maximum_vertical == 2 and layout.height >= 32 and layout.height % 16 == 0 and layout
        .width >= 2 * ChromaSpan.group and layout.width % ChromaSpan.group == 0 and self
        .hasPairedChromaRows();
}

/// Converts a complete 4:2:0 band. Each plane starts with one carry row, skipped on the first band.
/// Output starts at the first available luma row. An interior band's final row waits for the next
/// band's chroma.
pub noinline fn write420Band(
    width: usize,
    luma: []const u8,
    cb: []const u8,
    cr: []const u8,
    first: bool,
    output: [][4]u8,
    stride: usize,
    last: bool,
) void {
    const chroma_pitch = width / 2;
    const first_pair: usize = @intFromBool(first);
    const active_luma = if (first) luma[width..] else luma;
    var x: usize = 0;
    while (x < width) : (x += ChromaSpan.group) {
        const center = x / 2;
        const edge: ChromaGroup = if (x == 0) .left_edge else if (x + ChromaSpan.group == width)
            .right_edge
        else
            .interior;
        var cb_top = horizontalChromaComplements(
            cb_matrix_offset,
            cb[first_pair * chroma_pitch ..][0..chroma_pitch],
            center,
            edge,
        );
        var cr_top = horizontalChromaComplements(
            cr_matrix_offset,
            cr[first_pair * chroma_pitch ..][0..chroma_pitch],
            center,
            edge,
        );
        if (first_pair == 1) writeHorizontalChromaPixels(
            active_luma[0..width],
            output[0..width],
            x,
            cb_top,
            cr_top,
        );
        for (first_pair..8) |pair| {
            const next = (pair + 1) * chroma_pitch;
            const cb_bottom = horizontalChromaComplements(
                cb_matrix_offset,
                cb[next..][0..chroma_pitch],
                center,
                edge,
            );
            const cr_bottom = horizontalChromaComplements(
                cr_matrix_offset,
                cr[next..][0..chroma_pitch],
                center,
                edge,
            );
            const blue = blendChromaRows(cb_top, cb_bottom);
            const red = blendChromaRows(cr_top, cr_bottom);
            const row_index = 2 * pair - first_pair;
            const first_y = active_luma[row_index * width ..][0..width];
            const second_y = active_luma[(row_index + 1) * width ..][0..width];
            const row = row_index * stride;
            color_conversion.writePairs(1, first_y, .{output[row..][0..width]}, x, blue[0], red[0]);
            color_conversion.writePairs(
                1,
                second_y,
                .{output[row + stride ..][0..width]},
                x,
                blue[1],
                red[1],
            );
            // The next pair's first chroma row has the same unrounded horizontal sums.
            cb_top = cb_bottom;
            cr_top = cr_bottom;
        }
        if (last) {
            const row = (16 - first_pair) * stride;
            writeHorizontalChromaPixels(
                luma[16 * width ..][0..width],
                output[row..][0..width],
                x,
                cb_top,
                cr_top,
            );
        }
    }
}

inline fn writeHorizontalChromaPixels(
    luma: []const u8,
    output: [][4]u8,
    x: usize,
    blue: [2]ChromaWeights,
    red: [2]ChromaWeights,
) void {
    color_conversion.writePairs(
        1,
        luma,
        .{output},
        x,
        .{ roundChromaComplement(blue[0], 2), roundChromaComplement(blue[1], 2) },
        .{ roundChromaComplement(red[0], 2), roundChromaComplement(red[1], 2) },
    );
}

fn hasPairedChromaRows(self: *const RgbaRenderer) bool {
    if (self.horizontal[0].scale() != 1 or self.vertical[0].scale() != 1) return false;
    for (1..3) |component| {
        const x = self.horizontal[component];
        const y = self.vertical[component];
        if (!x.isCenteredHalfRate() or !y.isCenteredHalfRate()) return false;
    }
    return true;
}

noinline fn writeFixedWeightChromaRows(
    self: *const RgbaRenderer,
    native: []const u8,
    output: [][4]u8,
    stride: usize,
    region: ImageRegion,
    horizontal: *const [4][]const Tap,
    windows: ?*const [4]PlaneWindow,
    span: ChromaSpan,
) void {
    const first_pair_row: usize = 1 - region.y % 2;
    const pair_count = (region.height - first_pair_row) / 2;
    if (first_pair_row == 1) {
        self.writeColorRow(
            u8,
            u8,
            .ycbcr,
            native,
            output[0..region.width],
            0,
            region.y,
            horizontal,
            windows,
        );
    }
    const pitches: [3]usize = .{
        if (windows) |planes| planes[0].width else self.layout.components[0].width,
        if (windows) |planes| planes[1].width else self.layout.components[1].width,
        if (windows) |planes| planes[2].width else self.layout.components[2].width,
    };
    var pair: usize = 0;
    while (pair < pair_count) {
        const start = first_pair_row + 2 * pair;
        const rows = self.sampleRows(
            u8,
            3,
            native,
            region.width,
            0,
            @as(usize, region.y) + start,
            horizontal,
            windows,
            true,
        );
        const luma = rows[0].top;
        const next_luma = (luma.ptr + pitches[0])[0..luma.len];
        if (matchingChromaPair(&rows, next_luma)) {
            const first = output[start * stride ..][0..region.width];
            const second = output[(start + 1) * stride ..][0..region.width];
            writeMatchingChromaPair(&rows, .{ first, second }, span);
            const next = self.copyMatchingChromaPairs(
                native,
                output,
                stride,
                region,
                start + 2,
                horizontal,
                windows,
            );
            pair = (next - first_pair_row) / 2;
            continue;
        }
        // Two pairs reuse the middle chroma row. Check for matching rows every four lines.
        const count: usize = @min(pair_count - pair, 2);
        const span_output = output[start * stride ..];
        if (count == 2) {
            writeCenteredChromaTile(rows, pitches, span_output, stride, 2, region.width);
        } else {
            writeCenteredChromaTile(rows, pitches, span_output, stride, 1, region.width);
        }
        if (region.width % 2 != 0) {
            writeCenteredOddColumn(rows, pitches, output[start * stride ..], stride, count);
        }
        pair += count;
    }
    const last = first_pair_row + 2 * pair_count;
    if (last < region.height) {
        self.writeColorRow(
            u8,
            u8,
            .ycbcr,
            native,
            output[last * stride ..][0..region.width],
            0,
            @as(usize, region.y) + last,
            horizontal,
            windows,
        );
    }
}

noinline fn writeCenteredOddColumn(
    first: [3]SampleRow(u8),
    pitches: [3]usize,
    output: [][4]u8,
    stride: usize,
    count: usize,
) void {
    const luma = first[0].top;
    const x = luma.len - 1;
    for (0..count) |pair| {
        const cb = interpolateLastChromaColumn(first[1], pair * pitches[1]);
        const cr = interpolateLastChromaColumn(first[2], pair * pitches[2]);
        inline for (0..2) |line| {
            const row = 2 * pair + line;
            const value = (luma.ptr + row * pitches[0])[x];
            const rgb = color_conversion.ycbcrMatrix(i32, value, cb[line], cr[line], 255);
            output[row * stride + x] = .{
                @intCast(rgb[0]),
                @intCast(rgb[1]),
                @intCast(rgb[2]),
                255,
            };
        }
    }
}

inline fn interpolateLastChromaColumn(row: SampleRow(u8), offset: usize) [2]i32 {
    const last = row.top.len - 1;
    const top = row.top.ptr + offset;
    const bottom = row.bottom.ptr + offset;
    // The last pixel in an odd width is on the even phase, which uses the left neighbor.
    const upper = 3 * @as(u32, top[last]) + top[last - 1];
    const lower = 3 * @as(u32, bottom[last]) + bottom[last - 1];
    return .{ @intCast((3 * upper + lower + 8) / 16), @intCast((upper + 3 * lower + 8) / 16) };
}

inline fn matchingChromaPair(rows: *const [3]SampleRow(u8), next_luma: []const u8) bool {
    return equalSampleRows(
        rows[0].top,
        next_luma,
    ) and equalSampleRows(
        rows[1].top,
        rows[1].bottom,
    ) and equalSampleRows(rows[2].top, rows[2].bottom);
}

fn writeMatchingChromaPair(
    rows: *const [3]SampleRow(u8),
    output: [2][][4]u8,
    span: ChromaSpan,
) void {
    writeChromaSpan(2, .horizontal, rows, output, span);
    for (span.limit..output[0].len) |x| {
        const pixel = convertPixel(u8, u8, .ycbcr, 3, rows, x, 255);
        output[0][x] = pixel;
        output[1][x] = pixel;
    }
}

inline fn writeCenteredChromaTile(
    rows: [3]SampleRow(u8),
    pitches: [3]usize,
    output: [][4]u8,
    stride: usize,
    comptime count: usize,
    width: usize,
) void {
    const paired_width = width & ~@as(usize, 1);
    const last = paired_width - ChromaSpan.group;
    var x: usize = 0;
    while (true) {
        const group: ChromaGroup = if (x == 0) .left_edge else if (x == last and paired_width ==
            width) .right_edge else .interior;
        const center = x / 2;
        const cb_center = center - rows[1].column_origin;
        const cr_center = center - rows[2].column_origin;
        const cb_top = rows[1].top;
        const cr_top = rows[2].top;
        const luma = rows[0].top;
        var cb_above = horizontalChromaComplements(cb_matrix_offset, cb_top, cb_center, group);
        var cr_above = horizontalChromaComplements(cr_matrix_offset, cr_top, cr_center, group);
        inline for (0..count) |pair| {
            const cb_next = (rows[1].bottom.ptr + pair * pitches[1])[0..cb_top.len];
            const cr_next = (rows[2].bottom.ptr + pair * pitches[2])[0..cr_top.len];
            const cb_below = horizontalChromaComplements(
                cb_matrix_offset,
                cb_next,
                cb_center,
                group,
            );
            const cr_below = horizontalChromaComplements(
                cr_matrix_offset,
                cr_next,
                cr_center,
                group,
            );
            const blue = blendChromaRows(cb_above, cb_below);
            const red = blendChromaRows(cr_above, cr_below);
            const top_y = (luma.ptr + (2 * pair) * pitches[0])[0..luma.len];
            const bottom_y = (top_y.ptr + pitches[0])[0..luma.len];
            color_conversion.writePairs(
                1,
                top_y,
                .{output[(2 * pair) * stride ..]},
                x,
                blue[0],
                red[0],
            );
            color_conversion.writePairs(
                1,
                bottom_y,
                .{output[(2 * pair + 1) * stride ..]},
                x,
                blue[1],
                red[1],
            );
            // The following pair starts with this unrounded horizontal sum.
            cb_above = cb_below;
            cr_above = cr_below;
        }
        if (x == last) break;
        x = @min(x + ChromaSpan.group, last);
    }
}

// Returns true when both rows had the same luma and their chroma taps were equal.
fn writeChromaRowPair(
    self: *const RgbaRenderer,
    native: []const u8,
    output: [2][][4]u8,
    y: usize,
    span: ChromaSpan,
    horizontal: *const [4][]const Tap,
    windows: ?*const [4]PlaneWindow,
) bool {
    const width = output[0].len;
    // The odd row and the following even row use the same chroma taps in opposite proportions.
    const first = self.sampleRows(u8, 3, native, width, span.origin, y, horizontal, windows, true);
    const luma = self.layout.components[0];
    const luma_window = if (windows) |planes| planes[0] else PlaneWindow{
        .sample_offset = luma.sample_offset,
        .width = luma.width,
        .rows = luma.height,
    };
    const next_offset = luma_window.sample_offset + (y + 1 - luma_window.first_row) * luma_window
        .width + span.origin - luma_window.first_column;
    const next_luma = native[next_offset..][0..width];
    var second = first;
    second[0].top = next_luma;
    second[0].bottom = next_luma;
    second[1].vertical_weight = first[1].vertical_scale - first[1].vertical_weight;
    second[2].vertical_weight = first[2].vertical_scale - first[2].vertical_weight;
    const rows = [2][3]SampleRow(u8){ first, second };
    // Identical chroma rows interpolate to the same samples at both vertical weights. Reuse the
    // converted samples when the two luma rows also match.
    if (matchingChromaPair(&rows[0], next_luma)) {
        writeMatchingChromaPair(&rows[0], output, span);
        return true;
    }
    if (vector_chroma_edges and span.origin == 0 and width == self.layout.width and width %
        ChromaSpan.group == 0)
    {
        writeFullWidthChromaPair(&rows, output);
        return false;
    }
    var x = span.first;
    // Odd and following even luma rows share the same chroma taps with opposite quarter weights.
    while (x + ChromaSpan.group <= span.limit) : (x += ChromaSpan.group) writeChromaRowPairBlock(
        &rows,
        output,
        x,
        (span.origin + x) / 2,
        .interior,
    );
    // Overlap the last vector to reach the right edge without loading past the plane.
    if (x < span.limit) {
        const last = span.limit - ChromaSpan.group;
        writeChromaRowPairBlock(&rows, output, last, (span.origin + last) / 2, .interior);
    }
    for (output, &rows) |pixels, *samples| {
        for (
            pixels[0..span.first],
            0..,
        ) |*pixel, column| pixel.* = convertPixel(u8, u8, .ycbcr, 3, samples, column, 255);
        for (
            pixels[span.limit..],
            span.limit..,
        ) |*pixel, column| pixel.* = convertPixel(u8, u8, .ycbcr, 3, samples, column, 255);
    }
    return false;
}

// Consecutive pairs share a chroma row. Matching the next pair's two chroma taps preserves the
// anchor pair's chroma. Compare both new luma rows with the anchor as well.
noinline fn copyMatchingChromaPairs(
    self: *const RgbaRenderer,
    native: []const u8,
    destination: [][4]u8,
    stride: usize,
    region: ImageRegion,
    start: usize,
    horizontal: *const [4][]const Tap,
    windows: ?*const [4]PlaneWindow,
) usize {
    const luma = self.layout.components[0];
    const luma_window = if (windows) |planes| planes[0] else PlaneWindow{
        .sample_offset = luma.sample_offset,
        .width = luma.width,
        .rows = luma.height,
    };
    const y = @as(usize, region.y) + start;
    const start_offset = luma_window.sample_offset + (y - luma_window.first_row) * luma_window
        .width + region.x - luma_window.first_column;
    const prior = destination[(start - 1) * stride ..][0..region.width];
    const anchor = native[start_offset - luma_window.width ..][0..region.width];
    var row = start;
    var offset = start_offset;
    while (row + 1 < region.height) : ({
        row += 2;
        offset += 2 * luma_window.width;
    }) {
        const first = native[offset..][0..region.width];
        const second = native[offset + luma_window.width ..][0..region.width];
        if (!equalSampleRows(anchor, first) or !equalSampleRows(first, second)) break;
        const samples = self.sampleRows(
            u8,
            3,
            native,
            region.width,
            region.x,
            @as(usize, region.y) + row,
            horizontal,
            windows,
            true,
        );
        if (!equalSampleRows(
            samples[1].top,
            samples[1].bottom,
        ) or !equalSampleRows(samples[2].top, samples[2].bottom)) break;
        @memcpy(destination[row * stride ..][0..region.width], prior);
        @memcpy(destination[(row + 1) * stride ..][0..region.width], prior);
    }
    return row;
}

fn equalSampleRows(first: []const u8, second: []const u8) bool {
    if (first.ptr == second.ptr) return true;
    const Group = @Vector(32, u8);
    const size = @sizeOf(Group);
    var offset: usize = 0;
    while (first.len - offset >= size) : (offset += size) {
        const a: *align(1) const Group = @ptrCast(first[offset..][0..size]);
        const b: *align(1) const Group = @ptrCast(second[offset..][0..size]);
        if (!@reduce(.And, a.* == b.*)) return false;
    }
    return std.mem.eql(u8, first[offset..], second[offset..]);
}

const vector_chroma_edges = switch (builtin.cpu.arch) {
    .x86, .x86_64 => std.Target.x86.featureSetHas(
        builtin.cpu.features,
        .sse2,
    ) and !std.Target.x86.featureSetHas(builtin.cpu.features, .avx512bw),
    else => false,
};

const ChromaGroup = enum { left_edge, interior, right_edge };

noinline fn writeFullWidthChromaPair(rows: *const [2][3]SampleRow(u8), output: [2][][4]u8) void {
    const last = output[0].len - ChromaSpan.group;
    std.debug.assert(last >= ChromaSpan.group);
    writeChromaRowPairBlock(rows, output, 0, 0, .left_edge);
    var x: usize = ChromaSpan.group;
    while (x < last) : (x += ChromaSpan.group) {
        writeChromaRowPairBlock(rows, output, x, x / 2, .interior);
    }
    writeChromaRowPairBlock(rows, output, last, last / 2, .right_edge);
}

inline fn writeChromaRowPairBlock(
    rows: *const [2][3]SampleRow(u8),
    output: [2][][4]u8,
    x: usize,
    center: usize,
    comptime group: ChromaGroup,
) void {
    const cb = interpolateRowPair(cb_matrix_offset, rows[0][1], center, group);
    const cr = interpolateRowPair(cr_matrix_offset, rows[0][2], center, group);
    inline for (0..2) |row| {
        color_conversion.writePairs(1, rows[row][0].top, .{output[row]}, x, cb[row], cr[row]);
    }
}

inline fn interpolateRowPair(
    comptime offset: i16,
    row: SampleRow(u8),
    center: usize,
    comptime group: ChromaGroup,
) [2][2]ColorWords {
    const local = center - row.column_origin;
    return blendChromaRows(
        horizontalChromaComplements(offset, row.top, local, group),
        horizontalChromaComplements(offset, row.bottom, local, group),
    );
}

inline fn blendChromaRows(top: [2]ChromaWeights, bottom: [2]ChromaWeights) [2][2]ColorWords {
    // Two upward averages give ceil((3 * top + bottom) / 4) and its opposite weighting. Shifting
    // off two more bits gives the complement of the rounded sample.
    var rows: [2][2]ColorWords = undefined;
    inline for (0..2) |column| {
        const middle = averageRoundedUp(top[column], bottom[column]);
        rows[0][column] = roundChromaComplement(averageRoundedUp(middle, top[column]), 2);
        rows[1][column] = roundChromaComplement(averageRoundedUp(middle, bottom[column]), 2);
    }
    return rows;
}

const use_vex_word_average = switch (builtin.cpu.arch) {
    .x86, .x86_64 => std.Target.x86.featureSetHas(
        builtin.cpu.features,
        if (lane_count == 8) .avx else .avx2,
    ),
    else => false,
};

inline fn averageRoundedUp(a: ChromaWeights, b: ChromaWeights) ChromaWeights {
    if (use_vex_word_average) {
        return asm ("vpavgw %[second], %[first], %[result]"
            : [result] "=x" (-> ChromaWeights),
            : [first] "x" (a),
              [second] "x" (b),
        );
    }
    if (has_sse2 and lane_count == 8) {
        return asm ("pavgw %[second], %[result]"
            : [result] "=x" (-> ChromaWeights),
            : [first] "0" (a),
              [second] "x" (b),
        );
    }
    const Wide = @Vector(lane_count, u32);
    const sum = @as(Wide, @intCast(a)) + @as(Wide, @intCast(b));
    return @truncate((sum + @as(Wide, @splat(1))) >> @splat(1));
}

inline fn horizontalChromaComplements(
    comptime offset: i16,
    bytes: []const u8,
    x: usize,
    group: ChromaGroup,
) [2]ChromaWeights {
    const middle: ByteLanes = bytes[x..][0..lane_count].*;
    // Duplicate the boundary sample in the outside lane of an edge group.
    const left: ByteLanes = if (group == .left_edge) std.simd.shiftElementsRight(
        middle,
        1,
        middle[0],
    ) else bytes[x - 1 ..][0..lane_count].*;
    const right: ByteLanes = if (group == .right_edge) std.simd.shiftElementsLeft(
        middle,
        1,
        middle[lane_count - 1],
    ) else bytes[x + 1 ..][0..lane_count].*;
    // Both output rows use these complemented horizontal sums before vertical rounding.
    const bias: ChromaWeights = @splat(chromaComplementBias(offset, 2));
    const center = bias - @as(ChromaWeights, @intCast(middle)) * @as(ChromaWeights, @splat(3));
    return .{
        center - @as(ChromaWeights, @intCast(left)),
        center - @as(ChromaWeights, @intCast(right)),
    };
}

const ChromaSpan = struct {
    origin: usize,
    // These limits are relative to the first pixel of the output row.
    first: usize,
    limit: usize,

    const group = 2 * lane_count;

    fn init(origin: usize, width: usize, centers: usize) ?ChromaSpan {
        // Each pair is even-aligned in the picture and needs both neighboring chroma samples.
        const first = @max(2, std.mem.alignForward(usize, origin, 2));
        const limit = @min((origin + width) & ~@as(usize, 1), 2 * (centers - 1));
        if (limit -| first < group) return null;
        return .{ .origin = origin, .first = first - origin, .limit = limit - origin };
    }
};

fn writeBytePrefix(
    self: *const RgbaRenderer,
    comptime model: color_conversion.Model,
    rows: []const SampleRow(u8),
    output: [][4]u8,
    x_origin: usize,
) usize {
    if (model != .grayscale and model != .rgb and model != .ycbcr) return 0;
    for (rows) |row| {
        if (row.horizontal.len != 0 or row.divisor != 1) {
            if (model != .ycbcr) return 0;
            if (verticalFilter(rows[0..3])) |filter| switch (filter) {
                inline else => |mode| return writeVerticallyInterpolatedRow(
                    mode,
                    rows[0..3],
                    output,
                ),
            };
            return self.writeChromaPairs(rows[0..3], output, x_origin);
        }
    }
    var x: usize = 0;
    while (output.len - x >= lane_count) : (x += lane_count) {
        const first: ByteLanes = rows[0].top[x..][0..lane_count].*;
        const pixels = output[x..][0..lane_count];
        switch (model) {
            .grayscale => color_conversion.writeRgb(pixels, first, first, first),
            .rgb => color_conversion.writeRgb(
                pixels,
                first,
                rows[1].top[x..][0..lane_count].*,
                rows[2].top[x..][0..lane_count].*,
            ),
            .ycbcr => color_conversion.writeYcbcr(
                pixels,
                first,
                rows[1].top[x..][0..lane_count].*,
                rows[2].top[x..][0..lane_count].*,
            ),
            else => unreachable,
        }
    }
    return x;
}

const VerticalFilter = enum { shift, fixed_weights, wide };

fn verticalFilter(rows: *const [3]SampleRow(u8)) ?VerticalFilter {
    var shift = true;
    var fixed_weights = true;
    for (rows) |row| {
        if (row.horizontal.len != 0 or row.horizontal_scale != 1) return null;
        shift = shift and row.shift != null and row.vertical_scale <= std.math.maxInt(u16) / 256;
        fixed_weights = fixed_weights and row.vertical_scale <= VerticalWeights.maximum_denominator;
    }
    return if (shift) .shift else if (fixed_weights) .fixed_weights else .wide;
}

noinline fn writeVerticallyInterpolatedRow(
    comptime filter: VerticalFilter,
    rows: *const [3]SampleRow(u8),
    output: [][4]u8,
) usize {
    const weights = if (filter == .fixed_weights) [3]VerticalWeights{
        .init(rows[0]),
        .init(rows[1]),
        .init(rows[2]),
    } else {};
    var x: usize = 0;
    while (output.len - x >= lane_count) : (x += lane_count) {
        var samples: [3]ByteLanes = undefined;
        inline for (rows, 0..) |row, index| {
            samples[index] = switch (filter) {
                .shift => interpolateByteRow(row, x),
                .fixed_weights => weights[index].interpolate(row, x),
                .wide => roundWideSamples(u8, row, weightedVerticalSamples(f64, row, x)),
            };
        }
        color_conversion.writeYcbcr(output[x..][0..lane_count], samples[0], samples[1], samples[2]);
    }
    return x;
}

inline fn interpolateByteRow(row: SampleRow(u8), x: usize) ByteLanes {
    if (row.divisor == 1 or row.top.ptr == row.bottom.ptr) return row.top[x..][0..lane_count].*;
    const sum = verticalBlend(row, x);
    const rounding: ChromaWeights = @splat(@intCast(row.vertical_scale / 2));
    const shift: @Vector(lane_count, u4) = @splat(@intCast(row.shift.?));
    return @truncate((sum + rounding) >> shift);
}

// Rounding both weights upward in Q20 adds less than 510 / 2^20 to the sample. With an even
// denominator at most 2,048, this is smaller than the distance 1 / denominator between the exact
// sum and a rounding boundary.
const VerticalWeights = struct {
    low: @Vector(lane_count * 2, i32),
    top_high: ColorWords,
    bottom_high: ColorWords,

    const maximum_denominator = 2048;

    fn init(row: SampleRow(u8)) VerticalWeights {
        const unit: u32 = 1 << 20;
        const denominator = row.vertical_scale;
        const weight = row.vertical_weight;
        std.debug.assert(denominator == 1 or denominator % 2 == 0);
        const top = ((denominator - weight) * unit + denominator - 1) / denominator;
        const bottom = (weight * unit + denominator - 1) / denominator;
        const top_low: i16 = @bitCast(@as(u16, @truncate(top)));
        const bottom_low: i16 = @bitCast(@as(u16, @truncate(bottom)));
        return .{
            .low = @intCast(std.simd.repeat(
                lane_count * 2,
                @as(@Vector(2, i16), .{ top_low, bottom_low }),
            )),
            .top_high = @splat(@intCast((@as(i32, @intCast(top)) - top_low) >> 16)),
            .bottom_high = @splat(@intCast((@as(i32, @intCast(bottom)) - bottom_low) >> 16)),
        };
    }

    inline fn interpolate(self: VerticalWeights, row: SampleRow(u8), x: usize) ByteLanes {
        const top: ByteLanes = row.top[x..][0..lane_count].*;
        if (row.divisor == 1 or row.top.ptr == row.bottom.ptr) return top;
        const bottom: ByteLanes = row.bottom[x..][0..lane_count].*;
        const a: ColorWords = @intCast(top);
        const b: ColorWords = @intCast(bottom);
        const samples = std.simd.interlace(.{ a, b });
        const products = @as(@Vector(lane_count * 2, i32), @intCast(samples)) * self.low;
        const pairs = std.simd.deinterlace(2, products);
        const lower: ColorWords = @truncate((pairs[0] + pairs[1]) >> @splat(16));
        const upper = a * self.top_high + b * self.bottom_high;
        // The weighted sum rounds within the unsigned byte range.
        const rounded = (lower + upper + @as(ColorWords, @splat(8))) >> @splat(4);
        return @truncate(@as(ChromaWeights, @bitCast(rounded)));
    }
};

const ChromaInterpolation = enum { horizontal, bilinear };

fn extentChromaSpan(rows: *const [3]SampleRow(u8), origin: usize, width: usize) ?ChromaSpan {
    const first_center = @max(rows[1].column_origin, rows[2].column_origin);
    const center_limit = @min(
        rows[1].column_origin + rows[1].top.len,
        rows[2].column_origin + rows[2].top.len,
    );
    var span = ChromaSpan.init(origin, width, center_limit) orelse return null;
    // A cropped window may begin at the current sample when its first tap is on the right.
    span.first = @max(span.first, 2 * (first_center + 1) -| origin);
    if (span.limit -| span.first < ChromaSpan.group) return null;
    return span;
}

fn writeVariableWeightChromaRows(
    self: *const RgbaRenderer,
    native: []const u8,
    output: [][4]u8,
    stride: usize,
    region: ImageRegion,
    horizontal: *const [4][]const Tap,
    windows: ?*const [4]PlaneWindow,
) bool {
    const luma_is_full_size = self.horizontal[0].extent == self.layout.width and self.vertical[0]
        .extent == self.layout.height;
    if (!luma_is_full_size) return false;
    const x = self.horizontal[1];
    if (!x.isHalfRate() or !std.meta.eql(x, self.horizontal[2])) return false;
    const cb = self.vertical[1].scale();
    const cr = self.vertical[2].scale();
    // Centered quarter weights already have a packed word loop.
    if (x.isCenteredHalfRate() and (cb == 1 or cb == 4) and (cr == 1 or cr == 4)) return false;
    const first = self.sampleRows(
        u8,
        3,
        native,
        region.width,
        region.x,
        region.y,
        horizontal,
        windows,
        false,
    );
    const span = extentChromaSpan(&first, region.x, region.width) orelse return false;
    const columns = ExtentPhases.init(x);
    const interpolation: ChromaInterpolation = if (cb == 1 and cr == 1) .horizontal else .bilinear;
    const divisor = @max(first[1].divisor, first[2].divisor);
    const signed_weights = x.denominator <= std.math.maxInt(i16);
    const packed_interval = use_word_extent_filter and signed_weights;
    // Only the row taps vary with y. Bind the plane views and normalization once for this span.
    var sources: [3]ExtentRowSource = undefined;
    for (&sources, first, 0..) |*destination, sample, index| {
        const window = self.componentWindow(index, windows);
        const column = if (index == 0) region.x - window.first_column else 0;
        destination.* = .init(native, window, column, self.vertical[index], sample);
    }
    switch (interpolation) {
        inline else => |kind| {
            const exact_float = if (use_avx2_extent_float) packed_interval else !packed_interval and
                builtin.cpu.has(
                    .x86,
                    .avx512bw,
                ) and kind == .bilinear and x.denominator <= FloatExtentWeights.exact_scale_limit;
            const filter: ExtentFilter = if (divisor <= ExtentRounding.direct_limit)
                .direct
            else if (exact_float) .interval_exact_float else if (packed_interval)
                .interval_words
            else
                .interval_float;
            switch (filter) {
                inline else => |mode| {
                    const rounding: [2]ExtentRounding = .{
                        .init(kind, mode, first[1]),
                        .init(kind, mode, first[2]),
                    };
                    writeExtentTiles(
                        kind,
                        mode,
                        columns,
                        rounding,
                        &sources,
                        output,
                        stride,
                        region,
                        windows != null,
                        span,
                    );
                },
            }
        },
    }
    return true;
}

const ExtentRowSource = struct {
    samples: []const u8,
    pitch: usize,
    first_row: usize,
    vertical: Axis,
    template: SampleRow(u8),

    fn init(
        native: []const u8,
        window: PlaneWindow,
        column: usize,
        vertical: Axis,
        template: SampleRow(u8),
    ) ExtentRowSource {
        return .{
            .samples = native[window.sample_offset..][0 .. window.width * window.rows][column..],
            .pitch = window.width,
            .first_row = window.first_row,
            .vertical = vertical,
            .template = template,
        };
    }

    // The extent path requires a full-resolution luma plane.
    inline fn lumaRow(self: *const ExtentRowSource, y: usize) SampleRow(u8) {
        var sample = self.template;
        const offset = (y - self.first_row) * self.pitch;
        sample.top = self.samples[offset..][0..sample.top.len];
        sample.bottom = sample.top;
        sample.vertical_weight = 0;
        return sample;
    }

    inline fn rowForTap(self: *const ExtentRowSource, tap: Tap) SampleRow(u8) {
        var sample = self.template;
        const top = (tap.first - self.first_row) * self.pitch;
        const bottom = (tap.second - self.first_row) * self.pitch;
        sample.top = self.samples[top..][0..sample.top.len];
        sample.bottom = self.samples[bottom..][0..sample.bottom.len];
        sample.vertical_weight = tap.weight;
        return sample;
    }
};

const ExtentFilter = enum {
    direct,
    // Signed word weights allow an exact horizontal dot product and a fixed-point interval check.
    interval_words,
    // Binary32 also represents the horizontal sums exactly at sufficiently small scales.
    interval_exact_float,
    interval_float,

    fn usesSignedBins(self: ExtentFilter) bool {
        return self == .interval_words or self == .interval_exact_float;
    }

    fn prebiasesHorizontal(self: ExtentFilter) bool {
        return (self == .interval_words and has_sse2 and lane_count == 8) or (self ==
            .interval_exact_float and use_avx2_extent_float);
    }

    fn fusesVerticalBias(self: ExtentFilter) bool {
        const has_fma = builtin.cpu.has(.x86, .fma);
        return has_fma and self.usesSignedBins() and !self.prebiasesHorizontal();
    }

    fn usesShortBandTiles(self: ExtentFilter) bool {
        return self == .interval_words or (self == .interval_exact_float and use_avx2_extent_float);
    }
};

const extent_tile_rows = 8;
const full_plane_opening_rows = 6;
const opening_band_tile_rows = 4;
const closing_band_tile_rows = 12;
const wide_band_tile_rows = 16;
const use_word_extent_filter = (has_sse2 and lane_count == 8) or use_avx2_color_words;
// At a signed-word scale, every horizontal integer product and sum fits exactly in binary32.
const use_avx2_extent_float = use_avx2_color_words and builtin.cpu.has(.x86, .fma);
const extent_tile_capacity = if (use_avx512_color_words or use_avx2_extent_float)
    wide_band_tile_rows
else if (use_word_extent_filter) closing_band_tile_rows else extent_tile_rows;

const ExtentPlaneRows = struct {
    source_count: usize,
    first_row: []const u8,
    pitch: usize,
    weights: [extent_tile_capacity]Weights,
    // SSE2's vector weights need a separate array of row indices to avoid alignment padding.
    taps: if (broadcast_weights) [extent_tile_capacity]RowPair else void,

    // SSE2 reuses a broadcast across column groups. Wider x86 targets can broadcast from memory.
    const broadcast_weights = has_sse2 and lane_count == 8;
    const Weight = if (broadcast_weights) @Vector(4, f32) else f32;
    const RowPair = struct { top: u8, bottom: u8 };
    const Weights = struct {
        taps: if (broadcast_weights) void else RowPair,
        top: Weight,
        bottom: Weight,
    };

    inline fn prepareWeight(weight: f32) Weight {
        return if (Weight == f32) weight else @splat(weight);
    }

    inline fn weightVector(weight: Weight) SampleSums(f32) {
        return if (Weight == f32) @splat(weight) else std.simd.repeat(lane_count, weight);
    }

    fn init(
        comptime filter: ExtentFilter,
        component: usize,
        rows: []const [3]SampleRow(u8),
        pitch: usize,
        inverse_divisor: f32,
    ) ExtentPlaneRows {
        var plane: ExtentPlaneRows = .{
            .source_count = undefined,
            .first_row = rows[0][component].top,
            .pitch = pitch,
            .weights = undefined,
            .taps = if (broadcast_weights) undefined else {},
        };
        const precise_weight_scale = comptime filter.prebiasesHorizontal();
        const WeightScale = if (precise_weight_scale) f64 else f32;
        const weight_scale: WeightScale = if (precise_weight_scale) scale: {
            // Round after scaling the tap. The reciprocal grows by 4u before the weight cast,
            // multiply and add each introduce at most u of relative error, with u = 2^-24. The
            // biased magnitude stays above its exact value by less than eight bins.
            const reciprocal = rows[0][component].normalizingReciprocal();
            break :scale -reciprocal * (1.0 + 0x1p-22);
        } else if (filter == .direct) 1 else inverse_divisor;
        // Each output row advances by at most one source row. These indices address both the
        // pitched samples and the horizontal sums computed for them.
        var previous_top = rows[0][component].top.ptr;
        var top: u8 = 0;
        var bottom: u8 = 0;
        for (rows, plane.weights[0..rows.len], 0..) |samples, *weights, index| {
            const row = samples[component];
            top += @intFromBool(previous_top != row.top.ptr);
            bottom = top + @intFromBool(row.top.ptr != row.bottom.ptr);
            previous_top = row.top.ptr;
            std.debug.assert(row.top.ptr == plane.first_row.ptr + @as(usize, top) * pitch);
            std.debug.assert(row.bottom.ptr == plane.first_row.ptr + @as(usize, bottom) * pitch);
            const taps: RowPair = .{ .top = top, .bottom = bottom };
            if (broadcast_weights) plane.taps[index] = taps;
            const top_weight: WeightScale = @floatFromInt(row.vertical_scale - row.vertical_weight);
            const bottom_weight: WeightScale = @floatFromInt(row.vertical_weight);
            weights.* = .{
                .taps = if (broadcast_weights) {} else taps,
                .top = prepareWeight(@floatCast(top_weight * weight_scale)),
                .bottom = prepareWeight(@floatCast(bottom_weight * weight_scale)),
            };
        }
        plane.source_count = @as(usize, bottom) + 1;
        return plane;
    }

    inline fn sourceRow(plane: *const ExtentPlaneRows, index: usize) []const u8 {
        return (plane.first_row.ptr + index * plane.pitch)[0..plane.first_row.len];
    }

    inline fn matchesGroup(plane: *const ExtentPlaneRows, center: usize) bool {
        // Include both neighbors so one comparison covers either even phase.
        const first = center - 1;
        const reference = plane.first_row[first..][0 .. lane_count + 2];
        for (1..plane.source_count) |index| {
            const samples = plane.sourceRow(index);
            if (!std.mem.eql(u8, reference, samples[first..][0 .. lane_count + 2])) return false;
        }
        return true;
    }
};

// Keep the horizontal sums for each source row across the output tile. Vertical blending combines
// those sums before rounding. The fast rounding intervals use the exact path for samples close to a
// boundary, so changing tile shape cannot change the output bytes.
noinline fn writeExtentTiles(
    comptime interpolation: ChromaInterpolation,
    comptime filter: ExtentFilter,
    columns: ExtentPhases,
    rounding: [2]ExtentRounding,
    sources: *const [3]ExtentRowSource,
    output: [][4]u8,
    stride: usize,
    region: ImageRegion,
    windowed: bool,
    span: ChromaSpan,
) void {
    // Matching chroma axes use the same tap indices and weight. Each plane binds its own rows.
    const shared_chroma_axis = std.meta.eql(sources[1].vertical, sources[2].vertical);
    const sample_minus_bias = comptime use_sse2_color_words and interpolation == .bilinear and
        filter.prebiasesHorizontal();
    const short_band_tiles = interpolation == .bilinear and filter.usesShortBandTiles();
    const repeated_rounding = if (short_band_tiles) ExtentRounding.initHorizontal(
        sources[1].template.horizontal_scale,
    ) else null;
    const reuse_rows = interpolation == .bilinear and (filter.usesSignedBins() or (filter ==
        .interval_float and has_sse2 and lane_count > 8));
    // Keep the horizontal sums for a pending band together on the wide float path.
    const full_band_tile = extent_tile_capacity == wide_band_tile_rows and interpolation ==
        .bilinear and filter == .interval_exact_float and windowed;
    const tile_height: usize = if (full_band_tile) wide_band_tile_rows else extent_tile_rows;
    // A short opening tile lets a pending band of up to sixteen rows complete in two tiles.
    const split_band = short_band_tiles and windowed and !full_band_tile and region.height >=
        closing_band_tile_rows and region.height <= opening_band_tile_rows + closing_band_tile_rows;
    // Six opening rows offset the full-plane tiles so more equal source rows can share a result.
    const first_rows: usize = if (split_band) opening_band_tile_rows else if (short_band_tiles and
        !windowed) full_plane_opening_rows else tile_height;
    const later_rows: usize = if (split_band) closing_band_tile_rows else tile_height;
    var y: usize = 0;
    while (y < region.height) {
        const tile_rows = @min(region.height - y, if (y == 0) first_rows else later_rows);
        var rows: [extent_tile_capacity][3]SampleRow(u8) = undefined;
        for (rows[0..tile_rows], y..) |*samples, row| {
            const absolute_y = @as(usize, region.y) + row;
            const cb_tap = sources[1].vertical.tap(absolute_y);
            samples.* = .{
                sources[0].lumaRow(absolute_y),
                sources[1].rowForTap(cb_tap),
                sources[2].rowForTap(
                    if (shared_chroma_axis) cb_tap else sources[2].vertical.tap(absolute_y),
                ),
            };
        }
        // A run of identical inputs can continue from the preceding tile.
        const first_to_convert: usize = if (reuse_rows and y != 0) repeatedExtentPrefix(
            sources,
            shared_chroma_axis,
            @as(usize, region.y) + y,
            rows[0..tile_rows],
        ) else 0;
        if (first_to_convert != 0) {
            const previous = output[(y - 1) * stride ..][0..region.width];
            for (y..y + first_to_convert) |row|
                @memcpy(output[row * stride ..][0..region.width], previous);
            if (first_to_convert == tile_rows) {
                y += tile_rows;
                continue;
            }
        }
        const remaining = rows[first_to_convert..tile_rows];
        // Equal source rows give the same chroma at every vertical tap.
        const shared_cb = matchingExtentPlane(interpolation, 1, remaining);
        const shared_cr = matchingExtentPlane(interpolation, 2, remaining);
        const repeat_color = shared_cb and shared_cr and matchingLuma(remaining);
        const count = if (repeat_color) 1 else if (reuse_rows) extentConversionCount(
            remaining,
            .{ shared_cb, shared_cr },
        ) else remaining.len;
        const selected_rows = remaining[0..count];
        const component_rows = [2]usize{ if (shared_cb) 1 else count, if (shared_cr) 1 else count };
        writeExtentEdges(
            selected_rows,
            output[(y + first_to_convert) * stride ..],
            stride,
            region.width,
            span,
        );
        // For interval rounding, scale the vertical taps once per tile.
        const planes: [2]ExtentPlaneRows = if (interpolation == .bilinear) .{
            .init(
                filter,
                1,
                selected_rows[0..component_rows[0]],
                sources[1].pitch,
                rounding[0].inverse[0],
            ),
            .init(
                filter,
                2,
                selected_rows[0..component_rows[1]],
                sources[2].pitch,
                rounding[1].inverse[0],
            ),
        } else undefined;

        // Hold the horizontal sums for one column group while writing its output rows.
        var x = span.first;
        const last = span.limit - ChromaSpan.group;
        while (true) {
            const center = (span.origin + x) / 2;
            const first_even = columns.firstEvenPhase(center);
            const even, const odd = columns.weightsFrom(first_even);
            const divisor = rows[0][1].horizontal_scale;
            const ColumnWeights = ExtentColumnFilter(filter);
            const weights = if (ColumnWeights == WordExtentWeights) ColumnWeights.init(
                divisor,
                even,
                odd,
                columns.evenNeighbor(first_even),
            ) else ColumnWeights.init(divisor, even, odd);
            var cb: [extent_tile_capacity][2]ColorWords = undefined;
            var cr: [extent_tile_capacity][2]ColorWords = undefined;
            const cb_repeated = filterExtentPlane(
                interpolation,
                filter,
                1,
                cb_matrix_offset,
                selected_rows[0..component_rows[0]],
                cb[0..component_rows[0]],
                center,
                even,
                odd,
                weights,
                rounding[0],
                &planes[0],
                repeated_rounding,
                sample_minus_bias,
            );
            const cr_repeated = filterExtentPlane(
                interpolation,
                filter,
                2,
                cr_matrix_offset,
                selected_rows[0..component_rows[1]],
                cr[0..component_rows[1]],
                center,
                even,
                odd,
                weights,
                rounding[1],
                &planes[1],
                repeated_rounding,
                sample_minus_bias,
            );
            const cb_step: usize = @intFromBool(!shared_cb and !cb_repeated);
            const cr_step: usize = @intFromBool(!shared_cr and !cr_repeated);
            if (sample_minus_bias and selected_rows.len > 1 and (cb_step == 0 or cr_step == 0)) {
                writeExtentColorWithSharedChroma(
                    selected_rows,
                    output[(y + first_to_convert) * stride ..],
                    stride,
                    x,
                    &cb,
                    &cr,
                    cb_step == 0,
                    cr_step == 0,
                );
            } else {
                var cb_index: usize = 0;
                var cr_index: usize = 0;
                for (selected_rows, y + first_to_convert..) |samples, row| {
                    const pixels = output[row * stride ..][0..region.width];
                    color_conversion.writeBiasedPairs(
                        1,
                        samples[0].top,
                        .{pixels},
                        x,
                        cb[cb_index],
                        cr[cr_index],
                        sample_minus_bias,
                    );
                    cb_index += cb_step;
                    cr_index += cr_step;
                }
            }
            if (x == last) break;
            x = @min(x + ChromaSpan.group, last);
        }
        const end = y + first_to_convert + count;
        if (end < y + tile_rows) {
            const tail = output[(end - 1) * stride ..][0..region.width];
            for (end..y + tile_rows) |row|
                @memcpy(output[row * stride ..][0..region.width], tail);
        }
        y += tile_rows;
    }
}

// Share scalar edge conversion across the specialized extent filters.
noinline fn writeExtentEdges(
    rows: []const [3]SampleRow(u8),
    output: [][4]u8,
    stride: usize,
    width: usize,
    span: ChromaSpan,
) void {
    const vertical_reciprocals = [2]f64{
        upperSampleReciprocal(rows[0][1].vertical_scale),
        upperSampleReciprocal(rows[0][2].vertical_scale),
    };
    writeExtentEdgeColumns(rows, output, stride, 0, span.first, vertical_reciprocals);
    writeExtentEdgeColumns(rows, output, stride, span.limit, width, vertical_reciprocals);
}

inline fn writeExtentEdgeColumns(
    rows: []const [3]SampleRow(u8),
    output: [][4]u8,
    stride: usize,
    first: usize,
    limit: usize,
    vertical_reciprocals: [2]f64,
) void {
    for (first..limit) |column| {
        const cb_tap = rows[0][1].horizontalTap(column);
        const cr_tap = rows[0][2].horizontalTap(column);
        const cb_single = cb_tap.weight == 0 or cb_tap.first == cb_tap.second;
        const cr_single = cr_tap.weight == 0 or cr_tap.first == cr_tap.second;
        if (cb_single and cr_single) {
            // At a clamped edge the horizontal divisor cancels.
            for (rows, 0..) |*samples, row| {
                const cb = verticalEdgeSample(samples[1], cb_tap.first, vertical_reciprocals[0]);
                const cr = verticalEdgeSample(samples[2], cr_tap.first, vertical_reciprocals[1]);
                output[row * stride + column] = color_conversion.ycbcrPixel(
                    samples[0].top[column],
                    cb,
                    cr,
                );
            }
        } else {
            for (rows, 0..) |*samples, row| {
                const cb: u8 = @intCast(samples[1].sampleTap(cb_tap));
                const cr: u8 = @intCast(samples[2].sampleTap(cr_tap));
                output[row * stride + column] = color_conversion.ycbcrPixel(
                    samples[0].top[column],
                    cb,
                    cr,
                );
            }
        }
    }
}

inline fn verticalEdgeSample(row: SampleRow(u8), column: u16, reciprocal: f64) u8 {
    const index = column - row.column_origin;
    const top: u32 = row.top[index];
    const bottom: u32 = row.bottom[index];
    const top_weight = row.vertical_scale - row.vertical_weight;
    const sum = top * top_weight + bottom * row.vertical_weight;
    const rounded = sum + row.vertical_scale / 2;
    return @intFromFloat(@as(f64, @floatFromInt(rounded)) * reciprocal);
}

// Convert the first row of a trailing run once. If all vertical taps use the same samples, their
// weights do not change the rounded chroma.
noinline fn extentConversionCount(rows: []const [3]SampleRow(u8), shared: [2]bool) usize {
    const last = &rows[rows.len - 1];
    var count = rows.len;
    while (count > 1) : (count -= 1) {
        const previous = &rows[count - 2];
        if (!equalSampleRows(last[0].top, previous[0].top)) break;
        const matches = for (1..3) |component| {
            if (shared[component - 1]) continue;
            const reference = last[component].top;
            if (!equalSampleRows(
                reference,
                last[component].bottom,
            ) or !chromaTapsMatch(reference, previous[component])) break false;
        } else true;
        if (!matches) break;
    }
    return count;
}

noinline fn repeatedExtentPrefix(
    sources: *const [3]ExtentRowSource,
    shared_chroma_axis: bool,
    first_y: usize,
    rows: []const [3]SampleRow(u8),
) usize {
    const previous_y = first_y - 1;
    const luma = sources[0].lumaRow(previous_y).top;
    if (!equalSampleRows(luma, rows[0][0].top)) return 0;
    const cb_tap = sources[1].vertical.tap(previous_y);
    const cb = sources[1].rowForTap(cb_tap);
    if (!equalSampleRows(cb.top, cb.bottom)) return 0;
    const cr = sources[2].rowForTap(
        if (shared_chroma_axis) cb_tap else sources[2].vertical.tap(previous_y),
    );
    if (!equalSampleRows(cr.top, cr.bottom)) return 0;
    var last_cb_match = @intFromPtr(cb.bottom.ptr);
    var last_cr_match = @intFromPtr(cr.bottom.ptr);
    for (rows, 0..) |*sample, i| {
        if (i != 0 and !equalSampleRows(luma, sample[0].top)) return i;
        if (!matchExtentTaps(.bilinear, cb.top, sample[1], &last_cb_match)) return i;
        if (!matchExtentTaps(.bilinear, cr.top, sample[2], &last_cr_match)) return i;
    }
    return rows.len;
}

inline fn chromaTapsMatch(reference: []const u8, row: SampleRow(u8)) bool {
    return equalSampleRows(reference, row.top) and equalSampleRows(reference, row.bottom);
}

fn matchingLuma(rows: []const [3]SampleRow(u8)) bool {
    const first = rows[0][0].top;
    for (rows[1..]) |row| {
        if (!equalSampleRows(first, row[0].top)) return false;
    }
    return true;
}

noinline fn matchingExtentPlane(
    comptime interpolation: ChromaInterpolation,
    component: usize,
    rows: []const [3]SampleRow(u8),
) bool {
    const first = rows[0][component].top;
    var last_match = @intFromPtr(first.ptr);
    for (rows) |row| {
        if (!matchExtentTaps(interpolation, first, row[component], &last_match)) return false;
    }
    return true;
}

inline fn matchExtentTaps(
    comptime interpolation: ChromaInterpolation,
    reference: []const u8,
    taps: SampleRow(u8),
    last_match: *usize,
) bool {
    const candidates = if (interpolation == .bilinear) .{ taps.top, taps.bottom } else .{taps.top};
    inline for (candidates) |candidate| {
        // The taps share a row or use adjacent rows. As they advance, a tap at or before the last
        // matched address names a row already checked in this plane.
        const address = @intFromPtr(candidate.ptr);
        if (address > last_match.*) {
            if (!equalSampleRows(reference, candidate)) return false;
            last_match.* = address;
        }
    }
    return true;
}

/// Returns true when the first result supplies every output row in the group.
inline fn filterExtentPlane(
    comptime interpolation: ChromaInterpolation,
    comptime filter: ExtentFilter,
    comptime component: usize,
    comptime offset: i16,
    rows: []const [3]SampleRow(u8),
    results: [][2]ColorWords,
    center: usize,
    even: ChromaPhases,
    odd: ChromaPhases,
    weights: ExtentColumnFilter(filter),
    rounding: ExtentRounding,
    plane: *const ExtentPlaneRows,
    repeated_rounding: ?ExtentRounding,
    comptime sample_minus_bias: bool,
) bool {
    const Float = SampleSums(f32);
    const local = center - rows[0][component].column_origin;
    if (interpolation == .bilinear and filter.usesShortBandTiles()) {
        if (repeated_rounding) |horizontal_rounding| {
            if (plane.matchesGroup(local)) {
                // Equal source samples cancel the vertical divisor for the whole tile.
                results[0] = roundExtentChroma(
                    .horizontal,
                    .direct,
                    offset,
                    rows[0][component],
                    local,
                    even,
                    odd,
                    weights.apply(plane.first_row, local),
                    horizontal_rounding,
                    sample_minus_bias,
                );
                return true;
            }
        }
    }
    var filtered: [extent_tile_capacity + 1][2]Float = undefined;
    if (interpolation == .bilinear) {
        const sums = filtered[0..plane.source_count];
        if (comptime filter.prebiasesHorizontal()) {
            // The even half-rate denominator makes the 256.5-sample bias an integer. At signed word
            // scales even the biased horizontal sum fits exactly in binary32.
            const half_scale: i32 = @intCast(rows[0][component].horizontal_scale / 2);
            weights.applyToRowsWithBias(plane, sums, local, half_scale * (2 * 256 + 1));
        } else {
            for (sums, 0..) |*result, index| {
                result.* = weights.apply(plane.sourceRow(index), local);
            }
        }
    }
    for (rows, results, 0..) |samples, *destination, index| {
        const row = samples[component];
        const sums = if (interpolation == .horizontal) weights.apply(row.top, local) else block: {
            const blend = plane.weights[index];
            const tap = if (ExtentPlaneRows.broadcast_weights) plane.taps[index] else blend.taps;
            const top = filtered[tap.top];
            const bottom = filtered[tap.bottom];
            const low = ExtentPlaneRows.weightVector(blend.top);
            const high = ExtentPlaneRows.weightVector(blend.bottom);
            if (comptime filter.fusesVerticalBias()) {
                break :block .{
                    @mulAdd(Float, top[0], low, @mulAdd(Float, bottom[0], high, rounding.bias)),
                    @mulAdd(Float, top[1], low, @mulAdd(Float, bottom[1], high, rounding.bias)),
                };
            }
            // A fused product and sum remove one rounding within the same error bound.
            if (filter != .direct and builtin.cpu.has(.x86, .fma)) {
                break :block .{
                    @mulAdd(Float, top[0], low, bottom[0] * high),
                    @mulAdd(Float, top[1], low, bottom[1] * high),
                };
            }
            break :block [2]Float{
                top[0] * low + bottom[0] * high,
                top[1] * low + bottom[1] * high,
            };
        };
        destination.* = roundExtentChroma(
            interpolation,
            filter,
            offset,
            row,
            local,
            even,
            odd,
            sums,
            rounding,
            sample_minus_bias,
        );
    }
    return false;
}

fn ExtentColumnFilter(comptime filter: ExtentFilter) type {
    return switch (filter) {
        .direct, .interval_words => WordExtentWeights,
        .interval_exact_float, .interval_float => FloatExtentWeights,
    };
}

const use_sse2_word_dot = has_sse2 and lane_count == 8 and !builtin.cpu.has(.x86, .avx);
const PackedWordPairs = @Vector(2 * lane_count, i16);

const WordExtentWeights = struct {
    from_right: @Vector(lane_count, bool),
    even_neighbor: ExtentPhases.EvenNeighbor,
    even: PackedWordPairs,
    odd: PackedWordPairs,

    fn init(
        denominator: u32,
        even: ChromaPhases,
        odd: ChromaPhases,
        neighbor: ExtentPhases.EvenNeighbor,
    ) WordExtentWeights {
        const denominator_lanes: ColorWords = @splat(@intCast(denominator));
        // This filter is selected only when the horizontal divisor fits a signed word.
        const signed_even: ColorWords = @intCast(even);
        const odd_weight: ColorWords = @intCast(odd);
        const from_right = signed_even >= @as(ColorWords, @splat(0));
        return .{
            .from_right = from_right,
            .even_neighbor = neighbor,
            .even = pairWeights(denominator_lanes, @max(signed_even, -signed_even)),
            .odd = pairWeights(denominator_lanes, odd_weight),
        };
    }

    fn pairWeights(denominator: ColorWords, weight: ColorWords) PackedWordPairs {
        return std.simd.interlace(.{ denominator - weight, weight });
    }

    inline fn apply(self: WordExtentWeights, row: []const u8, center: usize) [2]SampleSums(f32) {
        const even, const odd = self.sumsWithNeighbor(row, center, self.even_neighbor);
        return .{ @floatFromInt(even), @floatFromInt(odd) };
    }

    inline fn applyToRowsWithBias(
        self: WordExtentWeights,
        plane: *const ExtentPlaneRows,
        sums: [][2]SampleSums(f32),
        center: usize,
        bias: i32,
    ) void {
        const bias_lanes: ColorProducts = @splat(bias);
        // Bind the neighbor for the whole group. When it is on the right, both phases can use the
        // same interleaved source samples.
        switch (self.even_neighbor) {
            inline else => |neighbor| for (sums, 0..) |*result, index| {
                const row = plane.sourceRow(index);
                const even, const odd = self.sumsWithNeighbor(row, center, neighbor);
                result.* = .{ @floatFromInt(even + bias_lanes), @floatFromInt(odd + bias_lanes) };
            },
        }
    }

    inline fn sumsWithNeighbor(
        self: WordExtentWeights,
        row: []const u8,
        center: usize,
        neighbor: ExtentPhases.EvenNeighbor,
    ) [2]ColorProducts {
        if (use_sse2_word_dot and builtin.cpu.has(.x86, .ssse3) and neighbor != .per_lane) {
            const right = adjacentSamplePairs(row, center, .right);
            const even = if (neighbor == .right) right else adjacentSamplePairs(row, center, .left);
            return .{ dotWordPairs(even, self.even), dotWordPairs(right, self.odd) };
        }
        const current: ColorWords = @intCast(@as(ByteLanes, row[center..][0..lane_count].*));
        const next: ColorWords = @intCast(@as(ByteLanes, row[center + 1 ..][0..lane_count].*));
        const adjacent = switch (neighbor) {
            .right => next,
            .left => @as(ColorWords, @intCast(@as(ByteLanes, row[center - 1 ..][0..lane_count].*))),
            .per_lane => @select(
                i16,
                self.from_right,
                next,
                @as(ColorWords, @intCast(@as(ByteLanes, row[center - 1 ..][0..lane_count].*))),
            ),
        };
        return .{
            pairedWordProducts(current, adjacent, self.even),
            pairedWordProducts(current, next, self.odd),
        };
    }
};

// A uniform neighbor lets each half of the dot product take its sample pairs from one byte load.
inline fn adjacentSamplePairs(
    row: []const u8,
    center: usize,
    comptime neighbor: ExtentPhases.EvenNeighbor,
) PackedWordPairs {
    const first = switch (neighbor) {
        .left => center - 1,
        .right => center,
        .per_lane => unreachable,
    };
    const low: ByteLanes = row[first..][0..lane_count].*;
    const high: ByteLanes = row[first + 1 ..][0..lane_count].*;
    const order: @Vector(
        8,
        i32,
    ) = if (neighbor == .left) .{ 1, 0, 2, 1, 3, 2, 4, 3 } else .{ 0, 1, 1, 2, 2, 3, 3, 4 };
    // The second load starts one byte later. Its first pair starts at index three.
    const upper_order = order + @as(@Vector(8, i32), @splat(3));
    return @bitCast([2]ColorWords{
        @intCast(@shuffle(u8, low, undefined, order)),
        @intCast(@shuffle(u8, high, undefined, upper_order)),
    });
}

inline fn pairedWordProducts(a: ColorWords, b: ColorWords, weights: PackedWordPairs) ColorProducts {
    const samples = std.simd.interlace(.{ a, b });
    if (use_sse2_word_dot) {
        return dotWordPairs(samples, weights);
    }
    const Wide = @Vector(2 * lane_count, i32);
    const products = @as(Wide, @intCast(samples)) * @as(Wide, @intCast(weights));
    const lanes = std.simd.deinterlace(2, products);
    return lanes[0] + lanes[1];
}

inline fn dotWordPairs(samples: PackedWordPairs, weights: PackedWordPairs) ColorProducts {
    // Keep the coefficient pairs in words through PMADDWD. Widening them in the vector expression
    // makes LLVM reassemble the same pairs inside the SSE2 loop.
    const WordRegister = @Vector(8, i16);
    const ProductRegister = @Vector(4, i32);
    const sample_halves: [2]WordRegister = @bitCast(samples);
    const weight_halves: [2]WordRegister = @bitCast(weights);
    var sums: [2]ProductRegister = undefined;
    inline for (0..2) |half| {
        sums[half] = asm ("pmaddwd %[weights], %[result]"
            : [result] "=x" (-> ProductRegister),
            : [samples] "0" (sample_halves[half]),
              [weights] "x" (weight_halves[half]),
        );
    }
    return @bitCast(sums);
}

const FloatExtentWeights = struct {
    even_from_right: @Vector(lane_count, bool),
    even_neighbor: ExtentPhases.EvenNeighbor,
    scale: SampleSums(f32),
    even: SampleSums(f32),
    odd: SampleSums(f32),

    // The scale times any byte or byte difference stays within the exact integer range.
    const exact_scale_limit = (1 << 24) / std.math.maxInt(u8);

    fn init(denominator: u32, even: ChromaPhases, odd: ChromaPhases) FloatExtentWeights {
        const denominator_lanes: ChromaPhases = @splat(@intCast(denominator));
        return .{
            .even_from_right = even >= @as(ChromaPhases, @splat(0)),
            .even_neighbor = .classify(even),
            .scale = @floatFromInt(denominator_lanes),
            .even = @floatFromInt(@abs(even)),
            .odd = @floatFromInt(odd),
        };
    }

    inline fn apply(self: FloatExtentWeights, row: []const u8, center: usize) [2]SampleSums(f32) {
        return self.applyWithBias(row, center, null);
    }

    inline fn applyToRowsWithBias(
        self: FloatExtentWeights,
        plane: *const ExtentPlaneRows,
        sums: [][2]SampleSums(f32),
        center: usize,
        bias: i32,
    ) void {
        const bias_lanes: SampleSums(f32) = @splat(@floatFromInt(bias));
        for (sums, 0..) |*result, index| {
            result.* = self.applyWithBias(plane.sourceRow(index), center, bias_lanes);
        }
    }

    inline fn applyWithBias(
        self: FloatExtentWeights,
        row: []const u8,
        center: usize,
        bias: ?SampleSums(f32),
    ) [2]SampleSums(f32) {
        const current = loadSamples(f32, row, center);
        const right = loadSamples(f32, row, center + 1);
        // Both phases start from the center sample and blend toward a neighbor.
        const base = if (bias) |value| @mulAdd(
            SampleSums(f32),
            current,
            self.scale,
            value,
        ) else current * self.scale;
        const right_delta = right - current;
        const even_delta = switch (self.even_neighbor) {
            .right => right_delta,
            .left => loadSamples(f32, row, center - 1) - current,
            .per_lane => @select(
                f32,
                self.even_from_right,
                right,
                loadSamples(f32, row, center - 1),
            ) - current,
        };
        if (builtin.cpu.has(.x86, .fma)) {
            return .{
                @mulAdd(SampleSums(f32), even_delta, self.even, base),
                @mulAdd(SampleSums(f32), right_delta, self.odd, base),
            };
        }
        return .{ base + even_delta * self.even, base + right_delta * self.odd };
    }
};

const ChromaPhases = @Vector(lane_count, i32);
const pair_columns: ChromaPhases = columns: {
    var offsets: [lane_count]i32 = undefined;
    for (&offsets, 0..) |*offset, index| offset.* = @intCast(2 * index);
    break :columns offsets;
};

// In output pair j, the even sample is at j plus this phase divided by the horizontal denominator.
// The odd sample adds two numerator units.
const ExtentPhases = struct {
    even_start: i32,
    odd_offset: ChromaPhases,
    advance: i32,
    offsets: ChromaPhases,

    const EvenNeighbor = enum {
        left,
        per_lane,
        right,

        fn classify(even: ChromaPhases) EvenNeighbor {
            // The even phase advances across the group. The odd phase always uses the right sample.
            if (even[0] >= 0) return .right;
            if (even[lane_count - 1] < 0) return .left;
            return .per_lane;
        }
    };

    fn init(axis: Axis) ExtentPhases {
        const numerator: i32 = @intCast(axis.numerator);
        const denominator: i32 = @intCast(axis.denominator);
        const advance = 4 * numerator - denominator;
        std.debug.assert(advance == 0 or advance == 2);
        return .{
            .even_start = numerator - @divTrunc(denominator, 2),
            .odd_offset = @splat(2 * numerator),
            .advance = advance,
            .offsets = if (advance == 0) @splat(0) else pair_columns,
        };
    }

    inline fn weights(self: ExtentPhases, center: usize) [2]ChromaPhases {
        return self.weightsFrom(self.firstEvenPhase(center));
    }

    inline fn firstEvenPhase(self: ExtentPhases, center: usize) i32 {
        return self.even_start + @as(i32, @intCast(center)) * self.advance;
    }

    inline fn evenNeighbor(self: ExtentPhases, first: i32) EvenNeighbor {
        // Phases either stay constant or increase by two across a group.
        if (first >= 0) return .right;
        if (first + self.advance * (lane_count - 1) < 0) return .left;
        return .per_lane;
    }

    inline fn weightsFrom(self: ExtentPhases, first: i32) [2]ChromaPhases {
        const even = self.offsets + @as(ChromaPhases, @splat(first));
        return .{ even, even + self.odd_offset };
    }
};

const ExtentRounding = struct {
    bias: SampleSums(f32),
    inverse: SampleSums(f32),

    const direct_limit = 8192;
    const wide_fraction_bits = 13;
    const wide_exponent_origin: f32 = 0x1p10;
    const wide_fraction_unit: f32 = 1.0 / @as(f32, 1 << wide_fraction_bits);
    const word_fraction_bits = 15;
    const word_exponent_origin: f32 = 0x1p8;
    const word_fraction_unit: f32 = 1.0 / @as(f32, 1 << word_fraction_bits);
    const word_guard_bins = 8;
    const word_bin_origin: i16 = @intCast(
        @as(i32, @bitCast(-word_exponent_origin)) >> word_fraction_bits,
    );
    const wide_guard_bins = 2;
    const wide_bias = wide_exponent_origin + wide_guard_bins * wide_fraction_unit;

    fn init(
        comptime interpolation: ChromaInterpolation,
        comptime filter: ExtentFilter,
        row: SampleRow(u8),
    ) ExtentRounding {
        const reciprocal: f32 = @floatCast(row.normalizingReciprocal());
        const half: f32 = @floatFromInt(row.divisor / 2);
        const bias_bins = (word_guard_bins / 2) * word_fraction_unit;
        const bias = switch (filter) {
            .direct => half,
            .interval_words, .interval_exact_float => -(word_exponent_origin + 0.5 + bias_bins),
            .interval_float => if (interpolation == .bilinear) wide_bias + 0.5 else half,
        };
        return .{
            .bias = @splat(bias),
            .inverse = @splat(switch (filter) {
                .direct => upperBinary32Reciprocal(reciprocal),
                // A negative estimate at exponent eight shifts directly into signed words.
                .interval_words, .interval_exact_float => -reciprocal,
                .interval_float => reciprocal,
            }),
        };
    }

    fn initHorizontal(denominator: u32) ?ExtentRounding {
        if (denominator > direct_limit) return null;
        const reciprocal: f32 = @floatCast(upperSampleReciprocal(denominator));
        return .{
            .bias = @splat(@floatFromInt(denominator / 2)),
            .inverse = @splat(upperBinary32Reciprocal(reciprocal)),
        };
    }

    inline fn estimate(
        rounding: ExtentRounding,
        comptime interpolation: ChromaInterpolation,
        comptime filter: ExtentFilter,
        sums: SampleSums(f32),
    ) SampleSums(f32) {
        if (interpolation == .bilinear) {
            if (comptime filter.prebiasesHorizontal() or filter.fusesVerticalBias()) return sums;
            return sums + rounding.bias;
        }
        if (filter.usesSignedBins()) return sums * rounding.inverse + rounding.bias;
        return (sums + rounding.bias) * rounding.inverse + @as(SampleSums(f32), @splat(wide_bias));
    }

    inline fn directChroma(
        rounding: ExtentRounding,
        comptime offset: i16,
        sums: [2]SampleSums(f32),
        comptime sample_minus_bias: bool,
    ) [2]ColorWords {
        // A short divisor keeps the sums exact below 2^21. The upward reciprocal preserves each
        // integer rounding interval.
        const bias: ColorWords = @splat(offset + 128);
        const even: ColorWords = @intFromFloat((sums[0] + rounding.bias) * rounding.inverse);
        const odd: ColorWords = @intFromFloat((sums[1] + rounding.bias) * rounding.inverse);
        return if (sample_minus_bias) .{
            even - bias,
            odd - bias,
        } else .{ bias - even, bias - odd };
    }

    inline fn wordBinsAreInterior(even: ColorProducts, odd: ColorProducts) bool {
        // At exponent eight each bin spans 2^-15 samples. Prebiasing keeps the estimate within
        // eight bins above the exact value. The remaining paths shift by four bins and have less
        // than four bins of error. In both cases only the lowest eight bins are unsafe.
        const Halves = @Vector(2 * lane_count, i16);
        const mask: Halves = @splat((1 << word_fraction_bits) - word_guard_bins);
        // The high half contains fixed exponent bits covered by the mask, so only the low half can
        // be zero. The masked words fit i16.
        const even_fraction = @as(Halves, @bitCast(even)) & mask;
        const odd_fraction = @as(Halves, @bitCast(odd)) & mask;
        const zero: Halves = @splat(0);
        const fraction = @min(even_fraction, odd_fraction);
        if (comptime has_sse2 and lane_count == 8) {
            // Check both registers with one comparison and reduction.
            const Register = @Vector(8, i16);
            const low, const high = @as([2]Register, @bitCast(fraction));
            return @reduce(.And, @min(low, high) != @as(Register, @splat(0)));
        }
        return @reduce(.And, fraction != zero);
    }

    inline fn unpackWordBins(bits: ColorProducts) ColorWords {
        // The shifted encoding is word_bin_origin plus a byte. Saturation preserves the value and
        // lets SSE2 narrow both halves together.
        const integers = bits >> @splat(word_fraction_bits);
        const minimum: ColorProducts = @splat(std.math.minInt(i16));
        const maximum: ColorProducts = @splat(std.math.maxInt(i16));
        return @intCast(@min(@max(integers, minimum), maximum));
    }
};

inline fn upperBinary32Reciprocal(nearest: f32) f32 {
    return @bitCast(@as(u32, @bitCast(nearest)) + 1);
}

fn SampleSums(comptime Float: type) type {
    return @Vector(lane_count, Float);
}

inline fn roundExtentChroma(
    comptime interpolation: ChromaInterpolation,
    comptime filter: ExtentFilter,
    comptime offset: i16,
    row: SampleRow(u8),
    center: usize,
    even: ChromaPhases,
    odd: ChromaPhases,
    sums: [2]SampleSums(f32),
    rounding: ExtentRounding,
    comptime sample_minus_bias: bool,
) [2]ColorWords {
    if (filter == .direct) return rounding.directChroma(offset, sums, sample_minus_bias);
    const word_base: i16 = if (filter.usesSignedBins()) ExtentRounding.word_bin_origin else 0;
    const bias: ColorWords = @splat(offset + 128 + word_base);
    const first = rounding.estimate(interpolation, filter, sums[0]);
    const second = rounding.estimate(interpolation, filter, sums[1]);
    const samples = if (filter.usesSignedBins()) result: {
        const even_fixed: ColorProducts = @bitCast(first);
        const odd_fixed: ColorProducts = @bitCast(second);
        if (!ExtentRounding.wordBinsAreInterior(even_fixed, odd_fixed)) {
            @branchHint(.unlikely);
            const recovered = exactExtentChroma(interpolation, row, center, even, odd);
            const word_origin: ColorWords = @splat(word_base);
            break :result [2]ColorWords{ recovered[0] + word_origin, recovered[1] + word_origin };
        }
        break :result [2]ColorWords{
            ExtentRounding.unpackWordBins(even_fixed),
            ExtentRounding.unpackWordBins(odd_fixed),
        };
    } else result: {
        // With u = 2^-24, the horizontal products and sum contribute less than 766u of normalized
        // error, including when the delta is negative. Four more roundings at byte scale keep the
        // error below one bin (2048u). Moving to exponent 10 adds at most half a bin. After a
        // two-bin shift, only the first four fractional bins can cross an integer.
        const mask: ColorProducts = @splat(
            (1 << ExtentRounding.wide_fraction_bits) - 2 * ExtentRounding.wide_guard_bins,
        );
        const zero: ColorProducts = @splat(0);
        const even_inside = (@as(ColorProducts, @bitCast(first)) & mask) != zero;
        const odd_inside = (@as(ColorProducts, @bitCast(second)) & mask) != zero;
        const interior = @select(
            bool,
            even_inside,
            odd_inside,
            @as(@Vector(lane_count, bool), @splat(false)),
        );
        if (!@reduce(.And, interior)) {
            @branchHint(.unlikely);
            break :result exactExtentChroma(interpolation, row, center, even, odd);
        }
        const origin: ColorWords = @splat(@intFromFloat(ExtentRounding.wide_exponent_origin));
        break :result [2]ColorWords{
            @as(ColorWords, @intFromFloat(first)) - origin,
            @as(ColorWords, @intFromFloat(second)) - origin,
        };
    };
    return if (sample_minus_bias) .{
        samples[0] - bias,
        samples[1] - bias,
    } else .{ bias - samples[0], bias - samples[1] };
}

noinline fn exactExtentChroma(
    comptime interpolation: ChromaInterpolation,
    row: SampleRow(u8),
    center: usize,
    even: ChromaPhases,
    odd: ChromaPhases,
) [2]ColorWords {
    const sums = extentChromaSums(f64, interpolation, row, center, even, odd);
    return .{ roundWideSamples(i16, row, sums[0]), roundWideSamples(i16, row, sums[1]) };
}

inline fn extentChromaSums(
    comptime Float: type,
    comptime interpolation: ChromaInterpolation,
    row: SampleRow(u8),
    center: usize,
    even: ChromaPhases,
    odd: ChromaPhases,
) [2]SampleSums(Float) {
    const horizontal = interpolation == .horizontal;
    const current = if (horizontal) loadSamples(
        Float,
        row.top,
        center,
    ) else weightedVerticalSamples(Float, row, center);
    const left = if (horizontal) loadSamples(
        Float,
        row.top,
        center - 1,
    ) else std.simd.shiftElementsRight(current, 1, weightedVerticalSample(Float, row, center - 1));
    const right = if (horizontal) loadSamples(
        Float,
        row.top,
        center + 1,
    ) else std.simd.shiftElementsLeft(
        current,
        1,
        weightedVerticalSample(Float, row, center + lane_count),
    );
    const from_right = even >= @as(ChromaPhases, @splat(0));
    const even_left = @select(Float, from_right, current, left);
    const even_right = @select(Float, from_right, right, current);
    const denominator: ChromaPhases = @splat(@intCast(row.horizontal_scale));
    const horizontal_scale: SampleSums(Float) = @floatFromInt(denominator);
    const even_weight: SampleSums(
        Float,
    ) = @floatFromInt(@select(i32, from_right, even, even + denominator));
    const odd_weight: SampleSums(Float) = @floatFromInt(odd);
    return .{
        even_left * (horizontal_scale - even_weight) + even_right * even_weight,
        current * (horizontal_scale - odd_weight) + right * odd_weight,
    };
}

inline fn loadSamples(comptime Float: type, row: []const u8, x: usize) SampleSums(Float) {
    const values: ByteLanes = row[x..][0..lane_count].*;
    return @floatFromInt(@as(ColorWords, @intCast(values)));
}

inline fn weightedVerticalSample(comptime Float: type, row: SampleRow(u8), x: usize) Float {
    return @as(
        Float,
        @floatFromInt(row.top[x]),
    ) * @as(
        Float,
        @floatFromInt(row.vertical_scale - row.vertical_weight),
    ) + @as(Float, @floatFromInt(row.bottom[x])) * @as(Float, @floatFromInt(row.vertical_weight));
}

inline fn weightedVerticalSamples(
    comptime Float: type,
    row: SampleRow(u8),
    x: usize,
) SampleSums(Float) {
    const low: SampleSums(Float) = @splat(@floatFromInt(row.vertical_scale - row.vertical_weight));
    const high: SampleSums(Float) = @splat(@floatFromInt(row.vertical_weight));
    return loadSamples(Float, row.top, x) * low + loadSamples(Float, row.bottom, x) * high;
}

inline fn roundWideSamples(
    comptime Sample: type,
    row: SampleRow(u8),
    sums: SampleSums(f64),
) @Vector(lane_count, Sample) {
    const rounding: SampleSums(f64) = @splat(@floatFromInt(row.divisor / 2));
    const reciprocal: SampleSums(f64) = @splat(row.normalizingReciprocal());
    return @intFromFloat((sums + rounding) * reciprocal);
}

noinline fn writeHorizontalChromaRows(
    self: *const RgbaRenderer,
    native: []const u8,
    output: [][4]u8,
    stride: usize,
    region: ImageRegion,
    windows: ?*const [4]PlaneWindow,
) bool {
    if (region.x != 0 or region.width != self.layout.width or self.horizontal[0].extent != self
        .layout.width) return false;
    for (self.vertical[0..3]) |axis| if (axis.extent != self.layout.height) return false;
    const axis = self.horizontal[1];
    const local_extent = axis.geometry == .odd_half_extent;
    if (local_extent) {
        if (!std.meta.eql(axis, self.horizontal[2])) return false;
        if (axis.denominator > ExtentRounding.direct_limit) return false;
        const last_center = axis.extent - 1;
        if (last_center - last_center / 2 - 1 < lane_count) return false;
    } else {
        for (
            self.horizontal[1..3],
        ) |chroma_axis| if (!chroma_axis.isCenteredHalfRate()) return false;
    }
    const width: usize = region.width;
    if (width < 2 * ChromaSpan.group) return false;
    const paired_width = width & ~@as(usize, 1);
    const last = paired_width - ChromaSpan.group;

    // The planes share the output row grid. Resolve each plane's window and pitch once.
    var first_rows: [3][]const u8 = undefined;
    var pitches: [3]usize = undefined;
    for (&first_rows, &pitches, 0..) |*first, *pitch, index| {
        const component = self.layout.components[index];
        const window = if (windows) |planes| planes[index] else PlaneWindow{
            .sample_offset = component.sample_offset,
            .width = component.width,
            .rows = component.height,
        };
        std.debug.assert(window.first_column == 0);
        const row = region.y - window.first_row;
        first.* = native[window.sample_offset + row * window.width ..][0..component.width];
        pitch.* = window.width;
    }
    if (local_extent) {
        if (comptime HorizontalPairRounding.sample_minus_bias) {
            // These denominators admit exact division with immediate SIMD shifts.
            switch (axis.denominator) {
                inline 1022, 1026, 2046, 2050, 4094, 4098 => |denominator| {
                    writeOddExtentChromaRows(
                        denominator,
                        first_rows,
                        pitches,
                        output,
                        stride,
                        region,
                        axis,
                    );
                    return true;
                },
                else => {},
            }
        }
        writeOddExtentChromaRows(null, first_rows, pitches, output, stride, region, axis);
        return true;
    }
    for (0..region.height) |y| {
        var planes: [3][]const u8 = undefined;
        inline for (&planes, first_rows, pitches) |*plane, first, pitch| {
            plane.* = (first.ptr + pitch * y)[0..first.len];
        }
        const pixels = output[y * stride ..][0..width];
        writeHorizontalChromaGroup(planes, pixels, 0, .left_edge);
        var x: usize = ChromaSpan.group;
        while (x < last) : (x += ChromaSpan.group) {
            writeHorizontalChromaGroup(planes, pixels, x, .interior);
        }
        if (paired_width == width) {
            writeHorizontalChromaGroup(planes, pixels, last, .right_edge);
        } else {
            writeHorizontalChromaGroup(planes, pixels, last, .interior);
            // An odd width ends on the phase that uses the preceding chroma sample.
            const cb = lastHorizontalChroma(planes[1]);
            const cr = lastHorizontalChroma(planes[2]);
            const rgb = color_conversion.ycbcrMatrix(i32, planes[0][paired_width], cb, cr, 255);
            pixels[paired_width] = .{ @intCast(rgb[0]), @intCast(rgb[1]), @intCast(rgb[2]), 255 };
        }
    }
    return true;
}

noinline fn writeOddExtentChromaRows(
    comptime shift_divisor: ?u32,
    first_rows: [3][]const u8,
    pitches: [3]usize,
    output: [][4]u8,
    stride: usize,
    region: ImageRegion,
    axis: Axis,
) void {
    const width: usize = region.width;
    const last_center = axis.extent - 1;
    const middle = last_center / 2;
    const phases = ExtentPhases.init(axis);
    const conversion = HorizontalPairRounding.init(axis.denominator);
    // Left of the phase change, an odd pixel and the next even pixel share their source pair. On
    // the right, use the even pixel and the following odd pixel. Three columns are left outside the
    // runs: the two clamped ends and the odd pixel at the phase change.
    const middle_weight: u32 = @intCast(phases.weights(middle)[1][0]);

    var y: usize = 0;
    while (y < region.height) {
        const limit = @min(y + extent_tile_rows, region.height);
        writeOddExtentPairs(
            true,
            shift_divisor,
            first_rows,
            pitches,
            output,
            stride,
            y,
            limit,
            width,
            0,
            middle,
            phases,
            axis.denominator,
            conversion,
        );
        writeOddExtentPairs(
            false,
            shift_divisor,
            first_rows,
            pitches,
            output,
            stride,
            y,
            limit,
            width,
            middle + 1,
            last_center,
            phases,
            axis.denominator,
            conversion,
        );
        for (y..limit) |row| {
            var planes: [3][]const u8 = undefined;
            inline for (&planes, first_rows, pitches) |*plane, first, pitch| {
                plane.* = (first.ptr + pitch * row)[0..first.len];
            }
            const pixels = output[row * stride ..][0..width];
            pixels[0] = color_conversion.ycbcrPixel(planes[0][0], planes[1][0], planes[2][0]);
            pixels[width - 1] = color_conversion.ycbcrPixel(
                planes[0][width - 1],
                planes[1][last_center],
                planes[2][last_center],
            );
            const cb = horizontalChromaSample(planes[1], middle, axis.denominator, middle_weight);
            const cr = horizontalChromaSample(planes[2], middle, axis.denominator, middle_weight);
            const column = 2 * middle + 1;
            pixels[column] = color_conversion.ycbcrPixel(planes[0][column], cb, cr);
        }
        y = limit;
    }
}

inline fn horizontalChromaSample(row: []const u8, center: usize, divisor: u32, weight: u32) u8 {
    const numerator = (divisor - weight) * row[center] + weight * row[center + 1];
    return @intCast((numerator + divisor / 2) / divisor);
}

inline fn writeOddExtentPairs(
    comptime left_half: bool,
    comptime shift_divisor: ?u32,
    first_rows: [3][]const u8,
    pitches: [3]usize,
    output: [][4]u8,
    stride: usize,
    first_row: usize,
    limit: usize,
    width: usize,
    first_center: usize,
    center_limit: usize,
    phases: ExtentPhases,
    divisor: u32,
    conversion: HorizontalPairRounding,
) void {
    const last = center_limit - lane_count;
    var center = first_center;
    while (true) {
        const even, const odd = phases.weights(center);
        const divisor_lanes: ChromaPhases = @splat(@intCast(divisor));
        const advance: ChromaPhases = @splat(phases.advance);
        const numerators = if (left_half) [2]ChromaPhases{
            odd,
            even + advance + divisor_lanes,
        } else [2]ChromaPhases{ even, odd };
        const first_phase: usize = if (left_half) 1 else 0;
        const x = 2 * center + first_phase;
        const divisor_words: ColorWords = @splat(@intCast(divisor));
        const weights: [2]PackedWordPairs = .{
            WordExtentWeights.pairWeights(divisor_words, @intCast(numerators[0])),
            WordExtentWeights.pairWeights(divisor_words, @intCast(numerators[1])),
        };
        for (first_row..limit) |row| {
            const luma = (first_rows[0].ptr + row * pitches[0])[0..first_rows[0].len];
            const cb_row = (first_rows[1].ptr + row * pitches[1])[0..first_rows[1].len];
            const cr_row = (first_rows[2].ptr + row * pitches[2])[0..first_rows[2].len];
            const cb = interpolateHorizontalPairs(
                cb_matrix_offset,
                shift_divisor,
                cb_row,
                center,
                weights,
                conversion,
            );
            const cr = interpolateHorizontalPairs(
                cr_matrix_offset,
                shift_divisor,
                cr_row,
                center,
                weights,
                conversion,
            );
            const pixels = output[row * stride ..][0..width];
            color_conversion.writeBiasedPairs(
                1,
                luma,
                .{pixels},
                x,
                cb,
                cr,
                HorizontalPairRounding.sample_minus_bias,
            );
        }
        if (center == last) break;
        center = @min(center + lane_count, last);
    }
}

inline fn interpolateHorizontalPairs(
    comptime offset: i16,
    comptime shift_divisor: ?u32,
    row: []const u8,
    center: usize,
    weights: [2]PackedWordPairs,
    conversion: HorizontalPairRounding,
) [2]ColorWords {
    const current: ColorWords = @intCast(@as(ByteLanes, row[center..][0..lane_count].*));
    const next: ColorWords = @intCast(@as(ByteLanes, row[center + 1 ..][0..lane_count].*));
    return conversion.chroma(
        offset,
        shift_divisor,
        .{
            pairedWordProducts(current, next, weights[0]),
            pairedWordProducts(current, next, weights[1]),
        },
    );
}

// The paired horizontal weights give exact integer sums. The floating-point reciprocal biases the
// sum so its exponent stays at eight and the mantissa holds the rounded byte.
const HorizontalPairRounding = struct {
    const use_bins = (use_sse2_color_words and lane_count == 8) or use_avx2_color_words;
    const sample_minus_bias = use_sse2_color_words and lane_count == 8;
    const Float = SampleSums(f32);

    bias: if (use_bins) ColorProducts else Float,
    inverse: Float,

    fn init(denominator: u32) HorizontalPairRounding {
        if (!use_bins) {
            const direct = ExtentRounding.initHorizontal(denominator).?;
            return .{ .bias = direct.bias, .inverse = direct.inverse };
        }
        std.debug.assert(denominator % 2 == 0 and denominator <= ExtentRounding.direct_limit);
        const nearest: f32 = @floatCast(upperSampleReciprocal(denominator));
        // The upward reciprocal and one product add less than 1/8192 to a magnitude below 512.
        // Nonintegral quotients are at least 1/denominator below the next integer. Exact integers
        // stay at or above their boundary.
        const scaled = @as(f64, nearest) * @as(f64, @floatFromInt(denominator));
        const reciprocal = if (scaled >= 1) nearest else upperBinary32Reciprocal(nearest);
        return .{
            .bias = @splat(@intCast((denominator / 2) * (2 * 256 + 1))),
            .inverse = @splat(-reciprocal),
        };
    }

    inline fn roundByShifts(
        comptime divisor: u32,
        comptime offset: i16,
        sum: ColorProducts,
    ) ColorWords {
        const below_power = comptime std.math.isPowerOfTwo(divisor / 2 + 1);
        const power = if (below_power) divisor / 2 + 1 else divisor / 2 - 1;
        const input_shift = comptime std.math.log2_int(u32, power);
        const multiplier = if (below_power) power + 1 else power - 1;
        const output_shift = 2 * input_shift + 1;

        // The divisor times the multiplier is 2^output_shift - 2. Adding 510 covers the lost 2q for
        // every byte quotient q. The largest remainder leaves at least three units before the next
        // quotient, since the multiplier is at least 511.
        const rounding = @as(i64, divisor / 2) * multiplier + 510;
        const sample_bias: i16 = offset + 128;
        // Folding the matrix offset into the numerator saves a subtraction after packing.
        const centered = rounding - @as(i64, sample_bias) * (1 << output_shift);
        const fold_offset = centered >= std.math.minInt(i32);
        const correction: ColorProducts = @splat(@intCast(if (fold_offset) centered else rounding));
        const scaled = sum << @splat(input_shift);
        const product = if (below_power) scaled + sum else scaled - sum;
        const quotients = (product + correction) >> @splat(output_shift);
        const minimum: ColorProducts = @splat(std.math.minInt(i16));
        const maximum: ColorProducts = @splat(std.math.maxInt(i16));
        const values: ColorWords = @intCast(@min(@max(quotients, minimum), maximum));
        return if (fold_offset) values else values - @as(ColorWords, @splat(sample_bias));
    }

    inline fn chroma(
        self: HorizontalPairRounding,
        comptime offset: i16,
        comptime shift_divisor: ?u32,
        sums: [2]ColorProducts,
    ) [2]ColorWords {
        if (shift_divisor) |divisor| return .{
            roundByShifts(divisor, offset, sums[0]),
            roundByShifts(divisor, offset, sums[1]),
        };
        if (use_bins) {
            const bias: ColorWords = @splat(offset + 128 + ExtentRounding.word_bin_origin);
            const even: Float = @floatFromInt(sums[0] + self.bias);
            const odd: Float = @floatFromInt(sums[1] + self.bias);
            const first = ExtentRounding.unpackWordBins(@bitCast(even * self.inverse));
            const second = ExtentRounding.unpackWordBins(@bitCast(odd * self.inverse));
            return if (sample_minus_bias) .{
                first - bias,
                second - bias,
            } else .{ bias - first, bias - second };
        }
        const direct: ExtentRounding = .{ .bias = self.bias, .inverse = self.inverse };
        return direct.directChroma(
            offset,
            .{ @floatFromInt(sums[0]), @floatFromInt(sums[1]) },
            false,
        );
    }
};

inline fn writeHorizontalChromaGroup(
    rows: [3][]const u8,
    output: [][4]u8,
    x: usize,
    group: ChromaGroup,
) void {
    const cb = horizontalChromaComplements(cb_matrix_offset, rows[1], x / 2, group);
    const cr = horizontalChromaComplements(cr_matrix_offset, rows[2], x / 2, group);
    writeHorizontalChromaPixels(rows[0], output, x, cb, cr);
}

inline fn lastHorizontalChroma(row: []const u8) i32 {
    const last = row.len - 1;
    return @intCast((3 * @as(u16, row[last]) + row[last - 1] + 2) / 4);
}

fn writeChromaPairs(
    self: *const RgbaRenderer,
    rows: *const [3]SampleRow(u8),
    output: [][4]u8,
    x_origin: usize,
) usize {
    if (rows[0].horizontal.len != 0 or rows[0].divisor != 1) return 0;
    var centers = rows[1].column_origin + rows[1].top.len;
    for (1..3) |index| {
        const axis = self.horizontal[index];
        const row = rows[index];
        if (!axis.isCenteredHalfRate() or (row.vertical_scale != 1 and row.vertical_scale != 4))
            return 0;
        centers = @min(centers, row.column_origin + row.top.len);
    }
    const span = ChromaSpan.init(x_origin, output.len, centers) orelse return 0;
    if (rows[1].vertical_scale == 1 and rows[2].vertical_scale == 1) {
        writeChromaSpan(1, .horizontal, rows, .{output}, span);
    } else {
        writeChromaSpan(1, .bilinear, rows, .{output}, span);
    }
    return span.limit;
}

fn writeChromaSpan(
    comptime copies: usize,
    comptime interpolation: ChromaInterpolation,
    rows: *const [3]SampleRow(u8),
    outputs: [copies][][4]u8,
    span: ChromaSpan,
) void {
    for (0..span.first) |x| {
        const pixel = convertPixel(u8, u8, .ycbcr, 3, rows, x, 255);
        inline for (outputs) |row| row[x] = pixel;
    }
    var x = span.first;
    // Bilinear chroma uses the same quarter weights as the general center mapping. Round once,
    // after both axes. The first and last pixels still use the scalar clamping rules.
    while (x + ChromaSpan.group <= span.limit) : (x += ChromaSpan.group) writeChromaBlock(
        copies,
        interpolation,
        rows,
        outputs,
        x,
        (span.origin + x) / 2,
    );
    // Overlap the final vector with the preceding one to keep the interior off the scalar path.
    if (x < span.limit) {
        const last = span.limit - ChromaSpan.group;
        writeChromaBlock(copies, interpolation, rows, outputs, last, (span.origin + last) / 2);
    }
}

inline fn writeChromaBlock(
    comptime copies: usize,
    comptime interpolation: ChromaInterpolation,
    rows: *const [3]SampleRow(u8),
    outputs: [copies][][4]u8,
    x: usize,
    center: usize,
) void {
    const cb = interpolatePairs(interpolation, cb_matrix_offset, rows[1], center);
    const cr = interpolatePairs(interpolation, cr_matrix_offset, rows[2], center);
    color_conversion.writePairs(copies, rows[0].top, outputs, x, cb, cr);
}

// A plane whose filtered samples repeat changes the same channel by the same amount in each row.
// Green still combines both planes before rounding.
noinline fn writeExtentColorWithSharedChroma(
    rows: []const [3]SampleRow(u8),
    output: [][4]u8,
    stride: usize,
    x: usize,
    cb: *const [extent_tile_capacity][2]ColorWords,
    cr: *const [extent_tile_capacity][2]ColorWords,
    shared_cb: bool,
    shared_cr: bool,
) void {
    if (shared_cb and shared_cr) {
        const zero: ColorWords = @splat(0);
        const even = color_conversion.ycbcrWordChannels(zero, cb[0][0], cr[0][0], 0, true);
        const odd = color_conversion.ycbcrWordChannels(zero, cb[0][1], cr[0][1], 0, true);
        for (rows, 0..) |samples, row| {
            const luma = color_conversion.lumaPhases(samples[0].top, x);
            color_conversion.writeClippedPhases(
                1,
                .{output[row * stride ..]},
                x,
                color_conversion.addLuma(even, luma[0]),
                color_conversion.addLuma(odd, luma[1]),
            );
        }
    } else if (shared_cb) {
        writeExtentColorWithSharedPlane(.cb, rows, output, stride, x, cb[0], cr);
    } else {
        writeExtentColorWithSharedPlane(.cr, rows, output, stride, x, cr[0], cb);
    }
}

inline fn writeExtentColorWithSharedPlane(
    comptime plane: color_conversion.ChromaChannel,
    rows: []const [3]SampleRow(u8),
    output: [][4]u8,
    stride: usize,
    x: usize,
    shared: [2]ColorWords,
    other: *const [extent_tile_capacity][2]ColorWords,
) void {
    const two: ColorWords = @splat(2);
    const doubled = [2]ColorWords{ shared[0] * two, shared[1] * two };
    const primary = [2]ColorWords{
        color_conversion.signedPrimaryDelta(plane, doubled[0]),
        color_conversion.signedPrimaryDelta(plane, doubled[1]),
    };
    for (rows, 0..) |samples, row| {
        const luma = color_conversion.lumaPhases(samples[0].top, x);
        var channels: [2]color_conversion.WordChannels = undefined;
        inline for (0..2) |phase| {
            const varied = other[row][phase] * two;
            const cb = if (plane == .cb) doubled[phase] else varied;
            const cr = if (plane == .cr) doubled[phase] else varied;
            const delta: color_conversion.WordChannels = .{
                .red = if (plane == .cr) primary[phase] else color_conversion.signedPrimaryDelta(
                    .cr,
                    varied,
                ),
                .green = color_conversion.greenDelta(cb, cr, true),
                .blue = if (plane == .cb) primary[phase] else color_conversion.signedPrimaryDelta(
                    .cb,
                    varied,
                ),
            };
            channels[phase] = color_conversion.addLuma(delta, luma[phase]);
        }
        color_conversion.writeClippedPhases(
            1,
            .{output[row * stride ..]},
            x,
            channels[0],
            channels[1],
        );
    }
}

inline fn interpolatePairs(
    comptime interpolation: ChromaInterpolation,
    comptime offset: i16,
    row: SampleRow(u8),
    center: usize,
) [2]ColorWords {
    const local = center - row.column_origin;
    if (interpolation == .horizontal) {
        // The top row suffices when vertical interpolation preserves its samples.
        const before: ByteLanes = row.top[local - 1 ..][0..lane_count].*;
        const current: ByteLanes = row.top[local..][0..lane_count].*;
        const after: ByteLanes = row.top[local + 1 ..][0..lane_count].*;
        return interpolateHorizontal(
            offset,
            @intCast(before),
            @intCast(current),
            @intCast(after),
            1,
        );
    }
    return interpolateHorizontal(
        offset,
        verticalBlend(row, local - 1),
        verticalBlend(row, local),
        verticalBlend(row, local + 1),
        row.vertical_scale,
    );
}

inline fn interpolateHorizontal(
    comptime offset: i16,
    before: ChromaWeights,
    current: ChromaWeights,
    after: ChromaWeights,
    scale_y: u32,
) [2]ColorWords {
    const three_quarters = current * @as(ChromaWeights, @splat(3));
    const bias: ChromaWeights = @splat(
        if (scale_y == 1) chromaComplementBias(offset, 2) else chromaComplementBias(offset, 4),
    );
    const shift: u4 = if (scale_y == 1) 2 else 4;
    return .{
        roundChromaComplement(bias - three_quarters - before, shift),
        roundChromaComplement(bias - three_quarters - after, shift),
    };
}

// For divisor d and weighted sum s, (bias - s) / d equals the matrix offset plus 128 minus the
// sample rounded to nearest. Complementing the sum makes an upward average exact.
inline fn chromaComplementBias(comptime offset: i16, comptime shift: u4) u16 {
    const denominator: i32 = 1 << shift;
    const bias = (offset + 128) * denominator + denominator / 2 - 1;
    comptime std.debug.assert(bias >= 255 * denominator and bias <= std.math.maxInt(u16));
    return @intCast(bias);
}

inline fn roundChromaComplement(complement: ChromaWeights, shift: u4) ColorWords {
    return @intCast(complement >> @as(@Vector(lane_count, u4), @splat(shift)));
}

inline fn verticalBlend(row: SampleRow(u8), x: usize) ChromaWeights {
    const top: ByteLanes = row.top[x..][0..lane_count].*;
    const bottom: ByteLanes = row.bottom[x..][0..lane_count].*;
    const low: ChromaWeights = @splat(@intCast(row.vertical_scale - row.vertical_weight));
    const high: ChromaWeights = @splat(@intCast(row.vertical_weight));
    return @as(ChromaWeights, @intCast(top)) * low + @as(ChromaWeights, @intCast(bottom)) * high;
}

inline fn convertPixel(
    comptime Channel: type,
    comptime Native: type,
    comptime model: color_conversion.Model,
    comptime count: usize,
    rows: *const [count]SampleRow(Native),
    x: usize,
    maximum: u32,
) [4]Channel {
    var components: [count]u32 = undefined;
    inline for (0..count) |index| components[index] = rows[index].sample(x);
    const rgb = color_conversion.toRgb(model, &components, maximum);
    return .{
        color_conversion.normalize(Channel, rgb[0], maximum),
        color_conversion.normalize(Channel, rgb[1], maximum),
        color_conversion.normalize(Channel, rgb[2], maximum),
        std.math.maxInt(Channel),
    };
}

// JPEG dimensions are 16-bit. The product of two doubled extents is below 2^34, and a rounded
// 16-bit sample sum is below 2^50. The sum is exact in binary64. Raising the reciprocal by one ULP
// preserves integer quotients and adds less than 2^-34 after multiplication, below the smallest
// nonzero distance 1 / divisor to the next integer.
fn upperSampleReciprocal(divisor: u64) f64 {
    const reciprocal: f64 = 1.0 / @as(f64, @floatFromInt(divisor));
    return @bitCast(@as(u64, @bitCast(reciprocal)) + 1);
}

inline fn halfRateTap(column: usize, denominator: u32, limit: usize) Tap {
    const center = column / 2;
    const odd = column % 2 != 0;
    if (denominator == 4) return .{
        .first = @intCast(center -| @intFromBool(!odd)),
        .second = @intCast(@min(center + @intFromBool(odd), limit - 1)),
        .weight = if (odd) 1 else 3,
    };

    const width = denominator / 2;
    const extent = (width + 1) / 2;
    const phase = 2 * center + extent + if (odd) 2 * extent else 0;
    const from_right = phase >= width;
    return .{
        .first = @intCast(center -| @intFromBool(!from_right)),
        .second = @intCast(@min(center + @intFromBool(from_right), limit - 1)),
        .weight = @intCast(if (from_right) phase - width else phase + width),
    };
}

fn SampleRow(comptime Native: type) type {
    return struct {
        const Self = @This();

        top: []const Native,
        bottom: []const Native,
        column_origin: usize,
        horizontal: []const Tap,
        half_rate_origin: ?usize,
        horizontal_scale: u32,
        vertical_scale: u32,
        vertical_weight: u32,
        divisor: u64,
        shift: ?u6,
        reciprocal: f64,

        inline fn normalizingReciprocal(self: Self) f64 {
            return if (self.shift != null) 1.0 / @as(
                f64,
                @floatFromInt(self.divisor),
            ) else self.reciprocal;
        }

        inline fn sample(self: Self, x: usize) u32 {
            if (self.divisor == 1) {
                const index = if (self.horizontal.len == 0) x else self.horizontal[x].first;
                return self.top[index - self.column_origin];
            }
            return self.sampleTap(self.horizontalTap(x));
        }

        inline fn horizontalTap(self: Self, x: usize) Tap {
            return if (self.half_rate_origin) |origin| halfRateTap(
                origin + x,
                self.horizontal_scale,
                self.column_origin + self.top.len,
            ) else if (self.horizontal.len == 0) Tap{
                .first = @intCast(x),
                .second = @intCast(x),
                .weight = 0,
            } else self.horizontal[x];
        }

        inline fn sampleTap(self: Self, tap: Tap) u32 {
            const complement = self.horizontal_scale - tap.weight;
            const Blend = if (Native == u8) u32 else u64;
            const top = @as(
                Blend,
                self.top[tap.first - self.column_origin],
            ) * complement + @as(Blend, self.top[tap.second - self.column_origin]) * tap.weight;
            const bottom = @as(
                Blend,
                self.bottom[tap.first - self.column_origin],
            ) * complement + @as(Blend, self.bottom[tap.second - self.column_origin]) * tap.weight;
            const sum = @as(
                u64,
                top,
            ) * (self.vertical_scale - self.vertical_weight) + @as(
                u64,
                bottom,
            ) * self.vertical_weight + self.divisor / 2;
            if (self.shift) |shift| return @intCast(sum >> shift);
            const value: f64 = @floatFromInt(@as(i64, @intCast(sum)));
            return @intFromFloat(value * self.reciprocal);
        }
    };
}

test "paired chroma averages preserve rounding across both axes" {
    const offset = cb_matrix_offset;
    const bias = chromaComplementBias(offset, 2);
    // Cover all remainders modulo 16 near the darkest, middle and brightest horizontal sums.
    const starts = [_]u16{ 0, 503, 1005 };
    for (starts) |top_start| {
        for (starts) |bottom_start| {
            for (0..16 * 16) |remainders| {
                const top_remainder = remainders / 16;
                const bottom_remainder = remainders % 16;
                const top = top_start + @as(u16, @intCast(top_remainder));
                const bottom = bottom_start + @as(u16, @intCast(bottom_remainder));
                const top_words: ChromaWeights = @splat(bias - top);
                const bottom_words: ChromaWeights = @splat(bias - bottom);
                const rows = blendChromaRows(
                    .{ top_words, bottom_words },
                    .{ bottom_words, top_words },
                );
                const first = offset + 128 - (3 * top + bottom + 8) / 16;
                const second = offset + 128 - (top + 3 * bottom + 8) / 16;
                try std.testing.expectEqual(
                    [2][2]ColorWords{
                        .{ @splat(@intCast(first)), @splat(@intCast(second)) },
                        .{ @splat(@intCast(second)), @splat(@intCast(first)) },
                    },
                    rows,
                );
            }
        }
    }
}

test "actual extents and nominal sampling keep distinct chroma centers on odd grids" {
    const actual = Axis.init(2, 3, 1, 2, .linear_extent);
    const nominal = Axis.init(2, 3, 1, 2, .linear_sampling);
    const nearest = Axis.init(2, 3, 1, 2, .nearest);
    try std.testing.expectEqual(Tap{ .first = 0, .second = 1, .weight = 3 }, actual.tap(1));
    try std.testing.expectEqual(Tap{ .first = 0, .second = 1, .weight = 1 }, nominal.tap(1));
    try std.testing.expectEqual(Tap{ .first = 1, .second = 1, .weight = 0 }, nearest.tap(2));
    try std.testing.expectEqual(6, actual.scale());
    try std.testing.expectEqual(4, nominal.scale());
}

test "implicit half-rate taps match the general center mapping" {
    for ([_]usize{ 3, 17, 511, 1_023, 4_097, 65_535 }) |width| {
        const extent = (width + 1) / 2;
        for ([_]Upsampling{ .linear_sampling, .linear_extent }) |policy| {
            const axis = Axis.init(extent, width, 1, 2, policy);
            var general = axis;
            general.geometry = .linear;
            try std.testing.expect(!axis.needsTapTable(width));
            for (0..width) |column|
                try std.testing.expectEqual(general.tap(column), axis.tap(column));
        }
    }
}

test "packed extent bins detect a boundary in either chroma phase" {
    const rounding = ExtentRounding;
    const first_interior = rounding.word_guard_bins;
    const interior_bits: i32 = @bitCast(
        -(rounding.word_exponent_origin + first_interior * rounding.word_fraction_unit),
    );
    const interior: ColorProducts = @splat(interior_bits);
    for ([_]i16{ 0, 1, 127, 128, 254, 255 }) |sample| {
        const base = rounding.word_exponent_origin + @as(f32, @floatFromInt(sample));
        for (0..first_interior + 2) |bin| {
            const offset = @as(f32, @floatFromInt(bin)) * rounding.word_fraction_unit;
            const bits: i32 = @bitCast(-(base + offset));
            const phase: ColorProducts = @splat(bits);
            const expected: ColorWords = @splat(rounding.word_bin_origin + sample);
            try std.testing.expectEqual(expected, rounding.unpackWordBins(phase));
            const unambiguous = bin >= first_interior;
            for (0..lane_count) |lane| {
                var checked: [lane_count]i32 = @bitCast(interior);
                checked[lane] = bits;
                try std.testing.expectEqual(
                    unambiguous,
                    rounding.wordBinsAreInterior(@bitCast(checked), interior),
                );
                try std.testing.expectEqual(
                    unambiguous,
                    rounding.wordBinsAreInterior(interior, @bitCast(checked)),
                );
            }
        }
    }
}

test "sample reciprocals preserve integer quotients at rounding boundaries" {
    for ([_]u32{ 2, 6, 1_022, 8_184, ExtentRounding.direct_limit }) |divisor| {
        const reciprocal = upperBinary32Reciprocal(@floatCast(upperSampleReciprocal(divisor)));
        for ([_]u32{ 1, 127, 128, 254, 255 }) |boundary| {
            for (0..3) |offset| {
                const sum = boundary * divisor - 1 + @as(u32, @intCast(offset));
                const actual: u32 = @intFromFloat(@as(f32, @floatFromInt(sum)) * reciprocal);
                try std.testing.expectEqual(sum / divisor, actual);
            }
        }
    }

    const maximum_axis: u64 = 2 * std.math.maxInt(u16);
    for ([_]u64{ 3, 6, 1_534, 2_048, 8_392_194, maximum_axis * maximum_axis }) |divisor| {
        const reciprocal = upperSampleReciprocal(divisor);
        for ([_]u32{ 1, 127, 128, 254, 255, 65_534, 65_535 }) |boundary| {
            for (0..3) |offset| {
                const sum = @as(u64, boundary) * divisor - 1 + offset;
                const actual: u32 = @intFromFloat(@as(f64, @floatFromInt(sum)) * reciprocal);
                try std.testing.expectEqual(@as(u32, @intCast(sum / divisor)), actual);
            }
        }
    }
}

test "byte lanes match scalar interpolation through full and cropped rows" {
    try expectByteInterpolation(51, 9, 2, 2, .linear_sampling);
    try expectByteInterpolation(66, 39, 2, 2, .linear_sampling);
    try expectByteInterpolation(67, 39, 2, 2, .linear_sampling);
    try expectByteInterpolation(65, 9, 2, 2, .linear_extent);
    try expectByteInterpolation(65, 37, 2, 2, .linear_extent);
    try expectByteInterpolation(65_535, 3, 2, 2, .linear_extent);
    try expectByteInterpolation(4 * lane_count, 9, 2, 2, .linear_sampling);
    try expectByteInterpolation(4 * lane_count, 9, 2, 2, .linear_extent);
    try expectByteInterpolation(6 * lane_count, 9, 2, 2, .linear_sampling);
    try expectByteInterpolation(51, 9, 1, 2, .linear_sampling);
    try expectByteInterpolation(51, 511, 1, 2, .linear_extent);
    try expectByteInterpolation(4 * lane_count, 9, 1, 2, .linear_sampling);
    try expectByteInterpolation(51, 9, 2, 1, .linear_sampling);
    try expectByteInterpolation(51, 9, 2, 1, .linear_extent);
}

test "byte interpolation preserves rounding across the horizontal scale limits" {
    try expectByteInterpolation(4_095, 3, 2, 1, .linear_extent);
    try expectByteInterpolation(4_097, 3, 2, 1, .linear_extent);
    try expectByteInterpolation(32_895, 3, 2, 2, .linear_extent);
    try expectByteInterpolation(32_897, 3, 2, 2, .linear_extent);
}

test "extent tiles copy repeated rows across tile edges within a strided crop" {
    const width = 65;
    const height = 43;
    const region: ImageRegion = .{ .x = 3, .y = 1, .width = 55, .height = 16 };
    const stride = region.width + 4;
    const layout = try FrameLayout.init(
        .{
            .width = width,
            .height = height,
            .precision = 8,
            .component_records = &.{ 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1 },
        },
        .baseline,
    );
    const converter = try prepareColor(layout, .ycbcr, .linear_extent);
    const taps = converter.prepareTaps(region, &.{});
    const allocator = std.testing.allocator;
    const native = try allocator.alloc(u8, layout.native_samples);
    defer allocator.free(native);
    var windows: [4]PlaneWindow = undefined;
    for (layout.components[0..3], windows[0..3], 0..) |plane, *window, component| {
        window.* = .{
            .sample_offset = plane.sample_offset,
            .width = plane.width,
            .rows = plane.height,
        };
        // Output rows 3 through 8 share the same luma and chroma samples. This run starts inside
        // the first tile and crosses the first tile boundary in either schedule.
        const repeat_start, const repeat_end = if (component == 0) [2]usize{
            3, 8,
        } else [2]usize{ 1, 4 };
        for (0..plane.height) |y| {
            const source_y = if (y >= repeat_start and y <= repeat_end) repeat_start else y;
            const row = native[plane.sample_offset + y * plane.width ..][0..plane.width];
            for (
                row,
                0..,
            ) |*sample, x| sample.* = @truncate(107 + 3 * x + 19 * source_y + 31 * component);
        }
    }
    const guard = [4]u8{ 1, 2, 3, 4 };
    var expected: [stride * region.height][4]u8 = @splat(guard);
    for (0..region.height) |y| {
        const rows = converter.sampleRows(
            u8,
            3,
            native,
            region.width,
            region.x,
            region.y + y,
            &taps,
            null,
            false,
        );
        for (
            expected[y * stride ..][0..region.width],
            0..,
        ) |*pixel, x| pixel.* = convertPixel(u8, u8, .ycbcr, 3, &rows, x, 255);
    }
    for ([_]?*const [4]PlaneWindow{ null, &windows }) |sample_windows| {
        var actual: [stride * region.height][4]u8 = @splat(guard);
        converter.writeRows(u8, u8, native, &actual, stride, region, &taps, sample_windows);
        try std.testing.expectEqualSlices([4]u8, &expected, &actual);
    }
}

fn expectByteInterpolation(
    comptime width: usize,
    comptime height: usize,
    comptime horizontal_sampling: u8,
    comptime vertical_sampling: u8,
    comptime policy: Upsampling,
) !void {
    const stride = width + 3;
    const source: Source = .{
        .bytes = &.{},
        .header = .{
            .width = width,
            .height = height,
            .precision = 8,
            .first_process = .baseline,
            .component_count = 3,
            .frame_count = 1,
            .scan_count = 1,
            .hierarchical = false,
        },
        .component_records = &.{
            1,
            (horizontal_sampling << 4) | vertical_sampling,
            0,
            2,
            0x11,
            1,
            3,
            0x11,
            1,
        },
        .application_span = &.{},
        .first_application_follows_soi = false,
    };
    const layout = try FrameLayout.fromSource(source);
    const converter = try prepare(source, layout, .ycbcr, policy);
    var scalar_converter = converter;
    // Keep the same sample centers and exercise the general tap table.
    if (horizontal_sampling == 2) {
        for (scalar_converter.horizontal[1..3]) |*axis| {
            axis.numerator *= 2;
            axis.denominator *= 2;
            axis.geometry = .linear;
        }
    }
    const chroma_width = (width + horizontal_sampling - 1) / horizontal_sampling;
    const chroma_height = (height + vertical_sampling - 1) / vertical_sampling;
    const sample_count = width * height + 2 * chroma_width * chroma_height;
    var bytes: [sample_count]u8 = undefined;
    var words: [sample_count]u16 = undefined;
    const guard = [4]u8{ 1, 2, 3, 4 };
    var vector_output: [stride * height][4]u8 = @splat(guard);
    var scalar_output: [stride * height][4]u8 = @splat(guard);
    var byte_taps: [width]Tap = undefined;
    var scalar_taps: [width]Tap = undefined;
    const regions = [_]ImageRegion{
        try FrameLayout.selectImageRegion(width, height, null),
        .{ .x = 1, .y = 1, .width = width - 2, .height = height - 1 },
        .{ .x = 8, .y = 1, .width = width - 8, .height = height - 1 },
        .{ .x = width - 1, .y = 1, .width = 1, .height = height - 1 },
        .{ .x = 0, .y = height / 2, .width = width, .height = 1 },
    };
    const Pattern = enum { varying, repeated, luma_changes, cb_changes, cr_changes };
    for (std.enums.values(Pattern)) |pattern| {
        for (layout.components[0..layout.count], 0..) |plane, component| {
            for (0..plane.width * plane.height) |i| {
                const offset = plane.sample_offset + i;
                const row = i / plane.width;
                const sample_row = switch (pattern) {
                    .varying => row,
                    .repeated => 0,
                    .luma_changes => @intFromBool(component == 0 and row >= 5),
                    .cb_changes => @intFromBool(component == 1 and row >= 3),
                    .cr_changes => @intFromBool(component == 2 and row >= 3),
                };
                const sample = plane.sample_offset + sample_row * plane.width + i % plane.width;
                bytes[offset] = @truncate(sample * 41 + sample / 7);
                words[offset] = bytes[offset];
            }
        }
        for (regions) |region| {
            @memset(&vector_output, guard);
            @memset(&scalar_output, guard);
            try std.testing.expectEqual(0, converter.tapCount(region.width));
            try std.testing.expectEqual(
                if (horizontal_sampling == 2) region.width else 0,
                scalar_converter.tapCount(region.width),
            );
            // A single output row requires no padding beyond the visible pixels.
            const single_extent_edge_row = region.height == 1 and horizontal_sampling == 2 and
                policy == .linear_extent and width % 2 != 0;
            const region_stride = if (single_extent_edge_row) std.math.maxInt(usize) else stride;
            converter.write(u8, u8, &bytes, &vector_output, region_stride, region, &byte_taps);
            scalar_converter.write(
                u8,
                u16,
                &words,
                &scalar_output,
                region_stride,
                region,
                &scalar_taps,
            );
            try std.testing.expectEqualSlices([4]u8, &scalar_output, &vector_output);
            try std.testing.expectEqual(guard, vector_output[region.width]);
        }
    }
}
