//! Chooses temporary storage and decodes a selected RGBA raster from an admitted JPEG. Owned output
//! can be rendered as samples arrive. Caller storage is published after the picture is accepted.
//! Sequential Huffman scans can stage a pixel crop, native samples or compact coefficient records,
//! with replay for bands whose reconstruction data does not fit.

const std = @import("std");
const CodingTables = @import("CodingTables.zig");
const decode = @import("decode.zig");
const FrameDecoder = @import("FrameDecoder.zig");
const FrameLayout = @import("FrameLayout.zig");
const ImageRegion = @import("../common/ImageRegion.zig");
const PictureDecoder = @import("PictureDecoder.zig");
const RgbaBands = @import("RgbaBands.zig");
const RgbaRenderer = @import("RgbaRenderer.zig");
const SequentialBlocks = @import("SequentialBlocks.zig");
const Source = @import("Source.zig");
const RgbaDecoder = @This();

renderer: RgbaRenderer,
target: Target,
// Available for suitable sequential Huffman scans. Other scans use native planes.
bands: ?BandDecode,

/// Destination ownership determines when the renderer can start writing pixels.
pub const Destination = enum { owned, caller };

/// Selected output region and the caller storage it occupies.
pub const Target = struct {
    region: ImageRegion,
    /// Distance between row starts, in pixels.
    stride: usize,
    /// Span through the last visible pixel, including inter-row padding.
    pixel_span: usize,

    pub fn prepare(
        comptime Channel: type,
        width: u32,
        height: u32,
        stride: usize,
        options: decode.RgbaOptions,
    ) decode.Error!Target {
        const limits = options.decode.limits;
        try FrameLayout.checkPixelBudget(width, height, limits.maximum_source_pixels);
        const region = try FrameLayout.selectImageRegion(width, height, options.region);
        const row_stride = if (stride == 0) region.width else stride;
        if (row_stride < region.width) return error.InvalidStride;
        const preceding_rows = try multiply(region.height - 1, row_stride);
        const pixel_span = std.math.add(
            usize,
            preceding_rows,
            region.width,
        ) catch return error.SizeOverflow;
        const output_bytes = try multiply(pixel_span, @sizeOf([4]Channel));
        if (output_bytes > limits.maximum_output_bytes) return error.OutputBudgetExceeded;
        return .{ .region = region, .stride = row_stride, .pixel_span = pixel_span };
    }

    pub fn view(
        self: Target,
        comptime Channel: type,
        pixels: []const [4]Channel,
    ) decode.RgbaImage(Channel).View {
        std.debug.assert(pixels.len == self.pixel_span);
        return .{
            .width = @intCast(self.region.width),
            .height = @intCast(self.region.height),
            .stride = self.stride,
            .pixels = pixels,
        };
    }
};

const BandDecode = struct {
    window: RgbaBands.Plan,
    prefer_native_planes: bool = false,
    output: union(enum) {
        direct,
        staged_pixels: usize,
        // Null means the full coefficient-record bound fits.
        staged_blocks: ?usize,
    },

    fn withPaddedReplayWindow(
        self: BandDecode,
        layout: *const FrameLayout,
        maximum_visits: usize,
    ) ?BandDecode {
        if (self.output != .staged_blocks or self.window.complete_420) return null;
        const budget = self.output.staged_blocks orelse return null;
        const plan = self.window.withPaddedColumns(layout);
        const padding = plan.sample_count - self.window.sample_count;
        if (padding == 0 or padding > budget) return null;
        const remaining = budget - padding;
        // Preserve the staging capacity. A refused staging allocation can still need replay.
        const segments = SequentialBlocks.segmentCapacity(budget);
        const retained_bands = RgbaBands.RetainedBands.capacity(&self.window, budget);
        if (SequentialBlocks.segmentCapacity(remaining) != segments) return null;
        if (RgbaBands.RetainedBands.capacity(&plan, remaining) != retained_bands) return null;
        if (!plan.canValidateAndReplay(layout.*, maximum_visits)) return null;
        return .{ .window = plan, .output = .{ .staged_blocks = remaining } };
    }
};

pub fn prepare(
    comptime Channel: type,
    source: Source,
    stride: usize,
    options: decode.RgbaOptions,
    destination: Destination,
) decode.Error!RgbaDecoder {
    const transactional = destination == .caller;
    const layout = try FrameLayout.fromSource(source);
    const limits = options.decode.limits;
    const target = try Target.prepare(
        Channel,
        source.header.width,
        source.header.height,
        stride,
        options,
    );

    const converter = try RgbaRenderer.prepare(source, layout, options.color, options.upsampling);
    const native_bytes = try layout.nativeBytes();
    const tap_bytes = try multiply(
        converter.tapCount(target.region.width),
        @sizeOf(RgbaRenderer.Tap),
    );
    // Reconstruction releases its coefficient storage before interpolation allocates taps.
    const native_work_bytes = @max(tap_bytes, try layout.coefficientBytes());
    const native_scratch = std.math.add(usize, native_bytes, native_work_bytes) catch null;
    var required_scratch: ?usize = native_scratch;
    var bands: ?BandDecode = null;
    const single_scan = !source.header.hierarchical and source.header.scan_count == 1;
    const sequential = layout.process == .baseline or layout.process == .extended_sequential;
    if (Channel == u8 and layout.precision == 8 and single_scan and sequential) {
        const plan = RgbaBands.Plan.init(&converter, target.region);
        // An owned result can accept converted rows immediately. A caller result can stage cropped
        // pixels or decoded blocks until the frame and trailing tables are accepted. Target has
        // already checked the region's area and capacity in bytes.
        const area = @as(usize, target.region.width) * target.region.height;
        const staged_pixel_count = if (transactional) area else 0;
        const staging_bytes = staged_pixel_count * @sizeOf([4]u8);
        const window_bytes = plan.sample_count + tap_bytes;
        const full_width = target.region.width == layout.width;
        const full_frame = full_width and target.region.height == layout.height;
        const band_scratch = std.math.add(usize, window_bytes, staging_bytes) catch null;
        if (band_scratch) |size| {
            if (required_scratch == null or size < required_scratch.?) {
                bands = .{
                    .window = plan,
                    .output = if (transactional) .{
                        .staged_pixels = staged_pixel_count,
                    } else .direct,
                };
                required_scratch = size;
            }
        }
        if (transactional) {
            if (SequentialBlocks.scratchBound(layout, source.bytes.len)) |block_bytes| {
                if (std.math.add(usize, window_bytes, block_bytes) catch null) |size| {
                    if (required_scratch == null or size < required_scratch.?) {
                        // Full sample planes avoid writing and reloading coefficient records. Keep
                        // compact staging if its bound fits in a quarter of that space, or if the
                        // allocator refuses the sample planes.
                        const prefer_native = full_frame and if (native_scratch) |bytes| size >
                            bytes / 4 and bytes <= limits.maximum_scratch_bytes else false;
                        bands = .{
                            .window = plan,
                            .prefer_native_planes = prefer_native,
                            .output = .{ .staged_blocks = null },
                        };
                        required_scratch = size;
                    }
                }
            }
            // Crops can stage blocks within the same space reserved for pixels. Keep the one-pass
            // pixel route when the work limit cannot also cover a replay.
            if (bands) |*band| {
                if (band.output == .staged_pixels and !full_frame and SequentialBlocks.fitsSegment(
                    staging_bytes,
                ) and plan.canValidateAndReplay(layout, limits.maximum_unit_visits)) {
                    band.output = .{ .staged_blocks = staging_bytes };
                }
            }
        }
        // Keep the row window and use remaining scratch for bands that supply the crop.
        const scratch_limit = limits.maximum_scratch_bytes;
        const needs_replay = required_scratch == null or required_scratch.? > scratch_limit;
        if (transactional and needs_replay and window_bytes <= scratch_limit) {
            bands = .{
                .window = plan,
                .output = .{ .staged_blocks = limits.maximum_scratch_bytes - window_bytes },
            };
            required_scratch = window_bytes;
        }
    }
    if ((required_scratch orelse return error.ScratchBudgetExceeded) > limits.maximum_scratch_bytes)
        return error.ScratchBudgetExceeded;
    return .{ .renderer = converter, .target = target, .bands = bands };
}

pub fn read(
    self: *const RgbaDecoder,
    comptime Channel: type,
    allocator: std.mem.Allocator,
    source: Source,
    destination: [][4]Channel,
    options: decode.Options,
) decode.AllocError!void {
    if (Channel == u8) {
        if (self.bands) |plan| {
            if (plan.prefer_native_planes) {
                return self.readWithNativePlanes(
                    u8,
                    u8,
                    allocator,
                    source,
                    destination,
                    options,
                    plan,
                );
            }
            return self.readBanded(allocator, source, destination, options, plan);
        }
    }
    if (self.renderer.layout.precision <= 8) {
        try self.readWithNativePlanes(Channel, u8, allocator, source, destination, options, null);
    } else try self.readWithNativePlanes(
        Channel,
        u16,
        allocator,
        source,
        destination,
        options,
        null,
    );
}

fn readBanded(
    self: *const RgbaDecoder,
    allocator: std.mem.Allocator,
    source: Source,
    destination: [][4]u8,
    options: decode.Options,
    band_plan: BandDecode,
) decode.AllocError!void {
    var bands = band_plan;
    const region = self.target.region;
    const staging = switch (bands.output) {
        .staged_pixels => |size| try allocator.alloc([4]u8, size),
        else => null,
    };
    defer if (staging) |pixels| allocator.free(pixels);
    const taps = try allocator.alloc(RgbaRenderer.Tap, self.renderer.tapCount(region.width));
    defer allocator.free(taps);
    const maximum_visits = options.limits.maximum_unit_visits;
    const full_frame = region.width == self.renderer.layout.width and region.height == self.renderer
        .layout.height;
    const samples = allocate: {
        if (full_frame) {
            if (band_plan.withPaddedReplayWindow(&self.renderer.layout, maximum_visits)) |padded| {
                if (allocator.alloc(u8, padded.window.sample_count) catch null) |buffer| {
                    bands = padded;
                    break :allocate buffer;
                }
            }
        }
        break :allocate try allocator.alloc(u8, bands.window.sample_count);
    };
    defer allocator.free(samples);
    var output: RgbaBands = .{
        .plan = bands.window,
        .converter = &self.renderer,
        .region = region,
        .pixels = staging orelse destination,
        .stride = if (staging != null) region.width else self.target.stride,
        .samples = samples,
        .horizontal = self.renderer.prepareTaps(region, taps),
        .next_row = region.y,
    };
    var tables: CodingTables = undefined;
    try tables.init(if (options.tables) |retained| retained.* else .{});
    var frame: FrameDecoder = .{ .layout = self.renderer.layout };
    if (bands.output == .staged_blocks) {
        const block_budget = bands.output.staged_blocks;
        const scratch_limit = options.limits.maximum_scratch_bytes;
        // A sample prefix can still save work when compact records fit and the full sample planes
        // exceed the scratch limit. Keep the same coefficient fallback.
        const planes_fit = self.renderer.layout.native_samples <= scratch_limit;
        const window_bytes = samples.len + taps.len * @sizeOf(RgbaRenderer.Tap);
        const sample_prefix_budget = block_budget orelse if (planes_fit) 0 else scratch_limit -
            window_bytes;
        var staged: FrameDecoder.StagedScan = .{
            .blocks = SequentialBlocks.init(block_budget),
            .first_band = bands.window.first_band,
            .band_limit = bands.window.last_band + 1,
            .first_column = bands.window.first_column,
            .column_limit = bands.window.column_limit,
            .sample_window = if (full_frame) .{
                .plan = &output.plan,
                .bytes = samples,
                .sample_prefix_budget = sample_prefix_budget,
            } else null,
        };
        defer staged.deinit(allocator);
        try frame.read(
            u8,
            allocator,
            source,
            &tables,
            &.{},
            maximum_visits,
            0,
            .{ .staged_blocks = &staged },
        );
        frame.renderStagedScan(&staged, &output);
        if (options.tables) |retained| retained.* = tables.definitions;
        return;
    }
    try frame.read(u8, allocator, source, &tables, &.{}, maximum_visits, 0, .{ .bands = &output });
    if (staging) |pixels| {
        for (0..region.height) |y|
            @memcpy(
                destination[y * self.target.stride ..][0..region.width],
                pixels[y * region.width ..][0..region.width],
            );
    }
    if (options.tables) |retained| retained.* = tables.definitions;
}

fn readWithNativePlanes(
    self: *const RgbaDecoder,
    comptime Channel: type,
    comptime Sample: type,
    allocator: std.mem.Allocator,
    source: Source,
    destination: [][4]Channel,
    options: decode.Options,
    fallback: ?BandDecode,
) decode.AllocError!void {
    const layout = self.renderer.layout;
    const native = allocator.alloc(Sample, layout.native_samples) catch |err| {
        if (Channel == u8) {
            if (fallback) |plan| return self.readBanded(
                allocator,
                source,
                destination,
                options,
                plan,
            );
        }
        return err;
    };
    defer allocator.free(native);
    var tables: CodingTables = undefined;
    try PictureDecoder.readPlanes(
        Sample,
        allocator,
        source,
        layout,
        native,
        options,
        native.len * @sizeOf(Sample),
        &tables,
    );
    const taps = try allocator.alloc(
        RgbaRenderer.Tap,
        self.renderer.tapCount(self.target.region.width),
    );
    defer allocator.free(taps);
    self.renderer.write(
        Channel,
        Sample,
        native,
        destination,
        self.target.stride,
        self.target.region,
        taps,
    );
    if (options.tables) |retained| retained.* = tables.definitions;
}

fn multiply(left: usize, right: usize) error{SizeOverflow}!usize {
    return std.math.mul(usize, left, right) catch error.SizeOverflow;
}

test "right-edge padding preserves staging capacity and replay visits" {
    const width = 127;
    const height = 255;
    const blocks = ((width + 15) / 16) * ((height + 7) / 8) * 4;
    const layout = try FrameLayout.init(
        .{
            .width = width,
            .height = height,
            .precision = 8,
            .component_records = &.{ 1, 0x21, 0, 2, 0x11, 0, 3, 0x11, 0 },
        },
        .baseline,
    );
    const renderer = try RgbaRenderer.prepareColor(layout, .ycbcr, .linear_sampling);
    const region = try FrameLayout.selectImageRegion(width, height, null);
    const window = RgbaBands.Plan.init(&renderer, region);
    const visible_bytes = 8 * width + 2 * 8 * ((width + 1) / 2);
    const padded_bytes = 2 * 8 * (width + 1);
    const bands: BandDecode = .{
        .window = window,
        .output = .{ .staged_blocks = 2 * padded_bytes - visible_bytes },
    };
    try std.testing.expectEqual(visible_bytes, bands.window.sample_count);
    try std.testing.expectEqual(
        padded_bytes,
        bands.withPaddedReplayWindow(&layout, 2 * blocks).?.window.sample_count,
    );
    try std.testing.expect(bands.withPaddedReplayWindow(&layout, blocks) == null);

    var tight = bands;
    tight.output = .{ .staged_blocks = visible_bytes };
    try std.testing.expect(tight.withPaddedReplayWindow(&layout, 2 * blocks) == null);
    tight.output = .{ .staged_blocks = SequentialBlocks.scratchBound(layout, 1).? };
    try std.testing.expect(tight.withPaddedReplayWindow(&layout, 2 * blocks) == null);
}
