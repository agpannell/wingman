//! Converts native samples from a sequential Huffman scan to selected RGBA rows. A band is one scan
//! row of minimum coded units. Interpolation near a band boundary can use samples from both sides,
//! so the working window carries needed rows from the preceding band. The owning decoder controls
//! when the destination can be written.

const std = @import("std");
const ImageRegion = @import("../common/ImageRegion.zig");
const RgbaRenderer = @import("RgbaRenderer.zig");
const dct = @import("dct.zig");
const FrameLayout = @import("FrameLayout.zig");
const RgbaBands = @This();

plan: Plan,
converter: *const RgbaRenderer,
region: ImageRegion,
pixels: [][4]u8,
stride: usize,
samples: []u8,
horizontal: [4][]const RgbaRenderer.Tap,
next_row: usize,
windows: [4]RgbaRenderer.PlaneWindow = undefined,

pub const Plan = struct {
    band_height: usize,
    component_count: usize,
    planes: [4]Plane = undefined,
    sample_count: usize = 0,
    first_band: usize,
    last_band: usize = 0,
    first_column: usize,
    column_limit: usize = 0,
    /// The full image uses complete 4:2:0 bands with centered chroma.
    complete_420: bool = false,

    const Plane = struct {
        band_rows: usize,
        carry_rows: usize = 0,
        first_column: usize = 0,
        width: usize = 0,
        offset: usize = 0,

        fn place(self: Plane, plane: *FrameLayout.Plane) void {
            plane.sample_offset = self.offset + self.carry_rows * self.width;
            plane.width = self.width;
            // The window allocates whole MCU rows, including at the bottom edge.
            plane.height = self.band_rows;
        }
    };

    pub fn init(converter: *const RgbaRenderer, region: ImageRegion) Plan {
        const layout = &converter.layout;
        if (region.x == 0 and region.y == 0 and region.width == layout.width and region.height ==
            layout.height and converter.supports420Bands())
        {
            return complete420(layout);
        }
        const single_component = layout.count == 1;
        var plan: Plan = .{
            .component_count = layout.count,
            .band_height = if (single_component) 8 else 8 * @as(usize, layout.maximum_vertical),
            .first_band = layout.height,
            .first_column = layout.width,
        };
        const planes = plan.planes[0..layout.count];
        for (layout.components[0..layout.count], planes, 0..) |component, *plane, index| {
            const height = if (single_component) 8 else 8 * @as(
                usize,
                component.declaration.vertical_sampling,
            );
            plane.* = .{ .band_rows = height };
            const range = converter.componentRowRange(index, region);
            plan.first_band = @min(plan.first_band, range[0] / height);
            plan.last_band = @max(plan.last_band, range[1] / height);
            const column_samples = columnSamples(component, single_component);
            const columns = converter.componentColumnRange(index, region);
            plan.first_column = @min(plan.first_column, columns[0] / column_samples);
            plan.column_limit = @max(plan.column_limit, columns[1] / column_samples + 1);
        }

        // Count the exact overlap for the selected crop. At the first pending row all earlier
        // samples are retired. The largest overlap across bands determines each plane's prefix.
        var next_row: usize = region.y;
        for (plan.first_band..plan.last_band) |band| {
            next_row = plan.readyLimit(converter, region, band, next_row);
            for (planes, 0..) |*plane, index| {
                const next_band = (band + 1) * plane.band_rows;
                const first_sample = converter.firstComponentRow(index, next_row);
                plane.carry_rows = @max(plane.carry_rows, next_band -| first_sample);
            }
        }
        plan.placeColumns(layout, false);
        return plan;
    }

    /// Extends each plane through the last coded block column.
    pub fn withPaddedColumns(self: Plan, layout: *const FrameLayout) Plan {
        var plan = self;
        plan.placeColumns(layout, true);
        return plan;
    }

    fn placeColumns(self: *Plan, layout: *const FrameLayout, padded: bool) void {
        self.sample_count = 0;
        for (layout.components[0..layout.count], self.planes[0..layout.count]) |component, *plane| {
            const column_samples = columnSamples(component, layout.count == 1);
            const coded_limit = self.column_limit * column_samples;
            const limit = if (padded) coded_limit else @min(component.width, coded_limit);
            plane.first_column = self.first_column * column_samples;
            plane.width = limit - plane.first_column;
            plane.offset = self.sample_count;
            self.sample_count += (plane.band_rows + plane.carry_rows) * plane.width;
        }
    }

    fn complete420(layout: *const FrameLayout) Plan {
        const width: usize = layout.width;
        const pitches = [3]usize{ width, width / 2, width / 2 };
        const rows = [3]usize{ 16, 8, 8 };
        var plan: Plan = .{
            .band_height = rows[0],
            .component_count = 3,
            .first_band = 0,
            .last_band = layout.mcu_rows - 1,
            .first_column = 0,
            .column_limit = layout.mcu_columns,
            .complete_420 = true,
        };
        for (plan.planes[0..3], pitches, rows) |*plane, pitch, height| {
            plane.* = .{
                .band_rows = height,
                .carry_rows = 1,
                .width = pitch,
                .offset = plan.sample_count,
            };
            plan.sample_count += (height + 1) * pitch;
        }
        return plan;
    }

    /// Places a complete band in its private sample window, leaving room for the previous rows.
    pub fn placeCompleteBand(self: *const Plan, layout: *FrameLayout) void {
        for (layout.components[0..layout.count], self.planes[0..layout.count]) |*plane, window|
            window.place(plane);
    }

    fn columnSamples(component: FrameLayout.Plane, single_component: bool) usize {
        return if (single_component) 8 else 8 * @as(
            usize,
            component.declaration.horizontal_sampling,
        );
    }

    /// Checks the worst case of validating the frame and replaying every contributing band.
    pub fn canValidateAndReplay(self: *const Plan, layout: FrameLayout, visits: usize) bool {
        const single = layout.count == 1;
        const first = layout.components[0];
        const rows = if (single) first.blockRows() else layout.mcu_rows;
        const columns = if (single) first.blockColumns() else layout.mcu_columns;
        var units: usize = if (single) 1 else 0;
        if (!single) {
            for (layout.components[0..layout.count]) |plane| {
                units += @as(
                    usize,
                    plane.declaration.horizontal_sampling,
                ) * plane.declaration.vertical_sampling;
            }
        }
        const replay_rows = self.last_band + 1 - self.first_band;
        return rows + replay_rows <= visits / columns / units;
    }

    fn readyLimit(
        self: *const Plan,
        converter: *const RgbaRenderer,
        region: ImageRegion,
        band: usize,
        first: usize,
    ) usize {
        var limit = @min(region.y + region.height, (band + 1) * self.band_height);
        if (limit <= first) return first;
        for (self.planes[0..converter.layout.count], 0..) |plane, index| {
            const decoded_rows = (band + 1) * plane.band_rows;
            while (limit > first and converter.lastComponentRow(
                index,
                limit - 1,
            ) >= decoded_rows) limit -= 1;
        }
        return limit;
    }
};

pub fn includesBand(self: *const RgbaBands, band: usize) bool {
    return band >= self.plan.first_band and band <= self.plan.last_band;
}

/// Preserves the previous band's needed rows and sets the block writer's destination.
pub fn prepareBand(self: *RgbaBands, layout: *FrameLayout, band: usize) void {
    self.prepareBandWithCarry(layout, band, false);
}

fn prepareBandWithCarry(
    self: *RgbaBands,
    layout: *FrameLayout,
    band: usize,
    comptime complete_420: bool,
) void {
    std.debug.assert(self.includesBand(band));
    if (complete_420) std.debug.assert(self.plan.complete_420);
    for (
        layout.components[0..layout.count],
        self.converter.layout.components[0..layout.count],
        self.plan.planes[0..layout.count],
        0..,
    ) |*plane, source, plan, index| {
        const first = band * plan.band_rows;
        const carry: usize = if (complete_420) @intFromBool(
            band != 0,
        ) else first -| self.converter.firstComponentRow(index, self.next_row);
        const rows = if (complete_420) plan.band_rows else @min(
            plan.band_rows,
            source.height - first,
        );
        const offset = plan.offset + (plan.carry_rows - carry) * plan.width;
        if (carry != 0) {
            // Complete bands reserve a single row before their decoded samples.
            const tail = if (complete_420) plan.offset + plan.band_rows * plan.width else tail: {
                const previous = self.windows[index];
                break :tail previous.sample_offset + (previous.rows - carry) * plan.width;
            };
            const bytes = carry * plan.width;
            const carry_samples = self.samples[offset..][0..bytes];
            const last_samples = self.samples[tail..][0..bytes];
            if (complete_420) {
                @memcpy(carry_samples, last_samples);
            } else {
                @memmove(carry_samples, last_samples);
            }
        }
        self.windows[index] = .{
            .sample_offset = offset,
            .first_column = plan.first_column,
            .width = plan.width,
            .first_row = first - carry,
            .rows = carry + rows,
        };
        plan.place(plane);
    }
}

/// Converts the pending output rows supported by the decoded bands.
pub fn writeReadyRows(self: *RgbaBands, band: usize) void {
    self.writeRowsThroughBand(band, self.samples, &self.windows);
}

inline fn writeRowsThroughBand(
    self: *RgbaBands,
    band: usize,
    samples: []const u8,
    windows: *const [4]RgbaRenderer.PlaneWindow,
) void {
    const first = self.next_row;
    const limit = self.plan.readyLimit(self.converter, self.region, band, first);
    if (first == limit) return;
    self.converter.writeRows(
        u8,
        u8,
        samples,
        self.pixels[(first - self.region.y) * self.stride ..],
        self.stride,
        .{
            .x = self.region.x,
            .y = @intCast(first),
            .width = self.region.width,
            .height = @intCast(limit - first),
        },
        &self.horizontal,
        windows,
    );
    self.next_row = limit;
}

/// The paired converter needs complete MCU bands and a carry row for each plane.
pub fn canShareChromaRows(self: *const RgbaBands) bool {
    return self.plan.complete_420;
}

/// Places a full 4:2:0 band and preserves one preceding sample row per component.
pub fn prepare420Band(self: *RgbaBands, layout: *FrameLayout, band: usize) void {
    self.prepareBandWithCarry(layout, band, true);
}

/// Converts rows backed by a complete 4:2:0 band and its retained luma and chroma rows.
pub fn write420ReadyRows(self: *RgbaBands, band: usize) void {
    const width: usize = self.region.width;
    const planes = self.plan.planes[0..3];
    self.write420Rows(
        band,
        self.samples[planes[0].offset..][0 .. 17 * width],
        self.samples[planes[1].offset..][0 .. 9 * (width / 2)],
        self.samples[planes[2].offset..][0 .. 9 * (width / 2)],
    );
}

inline fn write420Rows(
    self: *RgbaBands,
    band: usize,
    luma: []const u8,
    cb: []const u8,
    cr: []const u8,
) void {
    const first = self.next_row;
    const last = band == self.plan.last_band;
    const width: usize = self.region.width;
    std.debug.assert(self.plan.complete_420 and first == 16 * band -| 1);
    RgbaRenderer.write420Band(
        width,
        luma,
        cb,
        cr,
        first == 0,
        self.pixels[first * self.stride ..],
        self.stride,
        last,
    );
    // An interior band's final luma row needs the next band's first chroma row.
    self.next_row = if (last) self.region.height else (band + 1) * 16 - 1;
}

/// Retained samples in scan order. An MCU starts with two tag bits per block, packed from the low
/// bit of its first byte. Each tag gives the size of the payload that follows.
pub const CompactBands = struct {
    /// Owned allocation for the packed sample prefix.
    bytes: []u8,
    /// Number of retained MCUs in the first band that needs replay. Zero if that band starts from
    /// its first MCU or the prefix covers the entire scan.
    first_column_to_replay: usize = 0,

    pub fn tagBytes(unit_count: usize) usize {
        return (unit_count + 3) / 4;
    }

    /// Expands the next complete or partial band into the prepared sample window.
    pub fn expandBand(
        self: CompactBands,
        layout: *const FrameLayout,
        units: []const FrameLayout.ScanGrid.Unit,
        components: *const [4]u8,
        columns: usize,
        samples: []u8,
        cursor: *usize,
    ) void {
        const source = self.bytes;
        const header_bytes = tagBytes(units.len);
        const Target = struct { offset: usize, stride: usize, column_step: usize, x: usize };
        var targets: [10]Target = undefined;
        var complete_columns = columns;
        for (units, targets[0..units.len]) |unit, *target| {
            const plane = layout.components[components[unit.selection]];
            const column_step = 8 * @as(usize, unit.horizontal);
            const x = 8 * @as(usize, unit.x);
            target.* = .{
                .offset = plane.sample_offset + 8 * @as(usize, unit.y) * plane.width + x,
                .stride = plane.width,
                .column_step = column_step,
                .x = x,
            };
            complete_columns = @min(complete_columns, plane.width / column_step);
        }
        var input = cursor.*;
        inline for (.{ true, false }) |full_width| {
            const first = if (full_width) 0 else complete_columns;
            const limit = if (full_width) complete_columns else columns;
            for (first..limit) |column| {
                var tags: u32 = source[input];
                if (header_bytes >= 2) tags |= @as(u32, source[input + 1]) << 8;
                if (header_bytes == 3) tags |= @as(u32, source[input + 2]) << 16;
                input += header_bytes;
                for (targets[0..units.len]) |target| {
                    const tag: u2 = @truncate(tags);
                    const shape: dct.SampleShape = @fromBackingInt(tag);
                    tags >>= 2;
                    const payload = source[input..][0..shape.byteCount()];
                    input += payload.len;
                    const x = target.x + column * target.column_step;
                    const width = if (full_width) 8 else @min(8, target.stride -| x);
                    if (!full_width and width == 0) continue;
                    const output = samples[target.offset + column * target.column_step ..];
                    switch (shape) {
                        .level => {
                            const row: [8]u8 = @splat(payload[0]);
                            for (0..8) |y|
                                @memcpy(output[y * target.stride ..][0..width], row[0..width]);
                        },
                        .row => {
                            const row = payload[0..width];
                            for (0..8) |y|
                                @memcpy(output[y * target.stride ..][0..width], row);
                        },
                        .column => for (0..8) |y| {
                            const row: [8]u8 = @splat(payload[y]);
                            @memcpy(output[y * target.stride ..][0..width], row[0..width]);
                        },
                        .block => for (0..8) |y| {
                            const row = payload[y * 8 ..][0..width];
                            @memcpy(output[y * target.stride ..][0..width], row);
                        },
                    }
                }
            }
        }
        cursor.* = input;
    }
};

/// Private full-width samples awaiting frame acceptance. Each component is contiguous across the
/// retained bands, with room to carry rows from the preceding band.
pub const RetainedBands = struct {
    /// Index of the first band in the scan, excluding any band in the working window.
    first_band: usize,
    /// Number of consecutive bands stored in `bytes`.
    count: usize,
    /// The sample rows and leading carry space for each component in frame order.
    bytes: []u8,

    pub fn capacity(plan: *const Plan, budget: usize) usize {
        const carry = carryBytes(plan);
        return (budget -| carry) / (plan.sample_count - carry);
    }

    pub fn byteCount(plan: *const Plan, count: usize) usize {
        const carry = carryBytes(plan);
        return carry + count * (plan.sample_count - carry);
    }

    fn carryBytes(plan: *const Plan) usize {
        var bytes: usize = 0;
        for (plan.planes[0..plan.component_count]) |plane| bytes += plane.width * plane.carry_rows;
        return bytes;
    }

    fn planeBytes(self: RetainedBands, plane: Plan.Plane) usize {
        return (plane.carry_rows + self.count * plane.band_rows) * plane.width;
    }

    fn planeStarts(self: RetainedBands, plan: *const Plan) [4]usize {
        var starts: [4]usize = undefined;
        var offset: usize = 0;
        for (plan.planes[0..plan.component_count], 0..) |plane, index| {
            starts[index] = offset;
            offset += self.planeBytes(plane);
        }
        return starts;
    }

    /// Places one retained band's reconstruction inside the contiguous component slices.
    pub fn place(self: RetainedBands, plan: *const Plan, layout: *FrameLayout, index: usize) void {
        std.debug.assert(index < self.count);
        const count = plan.component_count;
        const starts = self.planeStarts(plan);
        for (
            layout.components[0..count],
            plan.planes[0..count],
            starts[0..count],
        ) |*plane, window, start| {
            plane.sample_offset = start + (window.carry_rows + index * window.band_rows) * window
                .width;
            plane.width = window.width;
            plane.height = window.band_rows;
        }
    }
};

/// Converts retained bands after acceptance and restores their final sample rows for replay.
pub fn writeRetainedBands(self: *RgbaBands, retained: RetainedBands) void {
    if (!self.plan.complete_420) return self.writeRetainedPrefix(retained);
    const width: usize = self.region.width;
    const pitch = width / 2;
    const planes = self.plan.planes[0..3];
    const offsets = retained.planeStarts(&self.plan);
    const starts = offsets[0..3];
    if (retained.first_band != 0) {
        for (planes, starts) |plane, start| {
            const tail = plane.offset + plane.band_rows * plane.width;
            @memcpy(retained.bytes[start..][0..plane.width], self.samples[tail..][0..plane.width]);
        }
    }
    for (0..retained.count) |index| {
        const luma = starts[0] + index * 16 * width;
        const cb = starts[1] + index * 8 * pitch;
        const cr = starts[2] + index * 8 * pitch;
        self.write420Rows(
            retained.first_band + index,
            retained.bytes[luma..][0 .. 17 * width],
            retained.bytes[cb..][0 .. 9 * pitch],
            retained.bytes[cr..][0 .. 9 * pitch],
        );
    }
    const next_band = retained.first_band + retained.count;
    if (next_band <= self.plan.last_band) {
        for (planes, starts, self.windows[0..3]) |plane, start, *window| {
            const final_row = next_band * plane.band_rows - 1;
            const tail = start + retained.planeBytes(plane) - plane.width;
            const destination = plane.offset + plane.band_rows * plane.width;
            @memcpy(
                self.samples[destination..][0..plane.width],
                retained.bytes[tail..][0..plane.width],
            );
            window.* = .{
                .sample_offset = destination,
                .first_column = 0,
                .width = plane.width,
                .first_row = final_row,
                .rows = 1,
            };
        }
    }
}

fn writeRetainedPrefix(self: *RgbaBands, retained: RetainedBands) void {
    std.debug.assert(retained.first_band == 0);
    const layout = &self.converter.layout;
    const count = layout.count;
    const offsets = retained.planeStarts(&self.plan);
    const next_band = retained.count;
    var windows: [4]RgbaRenderer.PlaneWindow = undefined;
    for (
        self.plan.planes[0..count],
        layout.components[0..count],
        offsets[0..count],
        0..,
    ) |plane, component, offset, index| {
        const start = offset + plane.carry_rows * plane.width;
        const rows = @min(component.height, next_band * plane.band_rows);
        windows[index] = .{
            .sample_offset = start,
            .first_column = plane.first_column,
            .width = plane.width,
            .first_row = 0,
            .rows = rows,
        };
        if (next_band <= self.plan.last_band) {
            const carry = plane.carry_rows;
            if (carry != 0) {
                const bytes = carry * plane.width;
                const tail = start + (rows - carry) * plane.width;
                const destination = plane.offset + plane.band_rows * plane.width;
                @memcpy(self.samples[destination..][0..bytes], retained.bytes[tail..][0..bytes]);
                self.windows[index] = .{
                    .sample_offset = destination,
                    .first_column = plane.first_column,
                    .width = plane.width,
                    .first_row = rows - carry,
                    .rows = carry,
                };
            }
        }
    }
    self.writeRowsThroughBand(next_band - 1, retained.bytes, &windows);
}

test "retained 4:2:0 bands carry chroma into replay and preserve row padding" {
    const width = 64;
    const height = 48;
    const stride = width + 3;
    const layout = try FrameLayout.init(
        .{
            .width = width,
            .height = height,
            .precision = 8,
            .component_records = &.{ 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1 },
        },
        .baseline,
    );
    const converter = try RgbaRenderer.prepareColor(layout, .ycbcr, .linear_sampling);
    const region: ImageRegion = .{ .x = 0, .y = 0, .width = width, .height = height };
    const horizontal = converter.prepareTaps(region, &.{});
    var native: [width * height * 3 / 2]u8 = undefined;
    for (&native, 0..) |*sample, index| sample.* = @truncate(index * 37 + index / width * 11);
    const guard = [4]u8{ 0x15, 0x26, 0x37, 0x48 };
    var expected: [height * stride][4]u8 = @splat(guard);
    converter.writeRows(u8, u8, &native, &expected, stride, region, &horizontal, null);

    var samples: [26 * width]u8 = undefined;
    var actual: [height * stride][4]u8 = @splat(guard);
    var bands: RgbaBands = .{
        .plan = .init(&converter, region),
        .converter = &converter,
        .region = region,
        .pixels = &actual,
        .stride = stride,
        .samples = &samples,
        .horizontal = horizontal,
        .next_row = 0,
    };
    try std.testing.expect(bands.canShareChromaRows());
    try std.testing.expectEqual(samples.len, bands.plan.sample_count);
    const budget = 2 * samples.len - 2 * width;
    try std.testing.expectEqual(2, RetainedBands.capacity(&bands.plan, budget));
    try std.testing.expectEqual(budget, RetainedBands.byteCount(&bands.plan, 2));
    try std.testing.expectEqual(1, RetainedBands.capacity(&bands.plan, budget - 1));
    // Replay uses either the complete band converter or the general window metadata.
    for ([_]enum {
        general_replay,
        complete_replay,
        all_retained,
    }{ .general_replay, .complete_replay, .all_retained }) |route| {
        @memset(&actual, guard);
        bands.next_row = 0;
        var band_layout = layout;
        var storage: [(3 * 24 + 2) * width]u8 = undefined;
        const first_band: usize = @intFromBool(route == .complete_replay);
        const retained_limit: usize = if (route == .all_retained) 3 else 2;
        const retained_count = retained_limit - first_band;
        const retained: RetainedBands = .{
            .first_band = first_band,
            .count = retained_count,
            .bytes = storage[0..RetainedBands.byteCount(&bands.plan, retained_count)],
        };
        if (first_band != 0) {
            bands.prepare420Band(&band_layout, 0);
            copyBandSamples(&band_layout, &layout, &native, &samples, 0);
            bands.write420ReadyRows(0);
        }
        for (0..retained.count) |index| {
            retained.place(&bands.plan, &band_layout, index);
            copyBandSamples(&band_layout, &layout, &native, retained.bytes, first_band + index);
        }
        bands.writeRetainedBands(retained);
        if (route != .all_retained) {
            try std.testing.expectEqual(31, bands.next_row);
            if (route == .complete_replay) {
                bands.prepare420Band(&band_layout, 2);
            } else {
                bands.prepareBand(&band_layout, 2);
            }
            copyBandSamples(&band_layout, &layout, &native, &samples, 2);
            if (route == .complete_replay) {
                bands.write420ReadyRows(2);
            } else {
                bands.writeReadyRows(2);
            }
        }
        try std.testing.expectEqual(height, bands.next_row);
        try std.testing.expectEqualSlices([4]u8, &expected, &actual);
    }
}

test "retained odd 4:2:0 bands cover clipped rows and hand off chroma to replay" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const width = 65;
    const height = 43;
    const stride = width + 3;
    const layout = try FrameLayout.init(
        .{
            .width = width,
            .height = height,
            .precision = 8,
            .component_records = &.{ 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1 },
        },
        .baseline,
    );
    const converter = try RgbaRenderer.prepareColor(layout, .ycbcr, .linear_sampling);
    const region: ImageRegion = .{ .x = 0, .y = 0, .width = width, .height = height };
    const horizontal = converter.prepareTaps(region, &.{});
    const native = try allocator.alloc(u8, layout.native_samples);
    defer allocator.free(native);
    for (native, 0..) |*sample, index| sample.* = @truncate(index * 37 + index / width * 11);
    const guard = [4]u8{ 0x15, 0x26, 0x37, 0x48 };
    var expected: [height * stride][4]u8 = @splat(guard);
    converter.writeRows(u8, u8, native, &expected, stride, region, &horizontal, null);

    const plan = Plan.init(&converter, region);
    try testing.expect(!plan.complete_420);
    const samples = try allocator.alloc(u8, plan.sample_count);
    defer allocator.free(samples);
    for ([_]usize{ 2, 3 }) |count| {
        var pixels: [height * stride][4]u8 = @splat(guard);
        var bands: RgbaBands = .{
            .plan = plan,
            .converter = &converter,
            .region = region,
            .pixels = &pixels,
            .stride = stride,
            .samples = samples,
            .horizontal = horizontal,
            .next_row = 0,
        };
        const bytes = try allocator.alloc(u8, RetainedBands.byteCount(&plan, count));
        defer allocator.free(bytes);
        var band_layout = layout;
        const retained: RetainedBands = .{ .first_band = 0, .count = count, .bytes = bytes };
        for (0..count) |band| {
            retained.place(&plan, &band_layout, band);
            copyBandSamples(&band_layout, &layout, native, bytes, band);
        }
        bands.writeRetainedBands(retained);
        if (count == 2) {
            try testing.expectEqual(31, bands.next_row);
            bands.prepareBand(&band_layout, 2);
            copyBandSamples(&band_layout, &layout, native, samples, 2);
            bands.writeReadyRows(2);
        }
        try testing.expectEqual(height, bands.next_row);
        try testing.expectEqualSlices([4]u8, &expected, &pixels);
    }
}

fn copyBandSamples(
    band_layout: *const FrameLayout,
    layout: *const FrameLayout,
    native: []const u8,
    samples: []u8,
    band: usize,
) void {
    for (band_layout.components[0..3], layout.components[0..3]) |window, plane| {
        const band_rows = 8 * @as(usize, plane.declaration.vertical_sampling);
        const first_row = band * band_rows;
        const visible_rows = @min(window.height, plane.height - first_row);
        const visible_bytes = visible_rows * window.width;
        const start = plane.sample_offset + first_row * plane.width;
        const window_samples = samples[window.sample_offset..][0 .. window.width * window.height];
        @memcpy(window_samples[0..visible_bytes], native[start..][0..visible_bytes]);
        @memset(window_samples[visible_bytes..], 0xeb);
    }
}
