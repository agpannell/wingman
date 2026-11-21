//! Maps checked scanlines to selected logical rows. Y-major pictures reuse a single converted row.
//! X-major pictures accumulate the selected rectangle before lending its rows.

const std = @import("std");
const byte_ranges = @import("../common/byte_ranges.zig");
const Limits = @import("Limits.zig");
const RasterSelection = @import("RasterSelection.zig");
const SampleConverter = @import("SampleConverter.zig");
const Source = @import("Source.zig");
const RowReader = @import("RowReader.zig");

const RowBuffer = @This();
const Options = RowReader.Options;
const PlanError = RowReader.PlanError;
const Requirements = RowReader.Requirements;
const Row = RowReader.Row;
const Storage = RowReader.Storage;
const StorageError = RowReader.StorageError;

plan: Plan,
storage: Storage,
next_row: u32 = 0,

pub const Plan = struct {
    selection: RasterSelection,
    converter: SampleConverter,
    sizes: Requirements,
    packet_budget: usize,

    pub fn init(header: Source.Header, limits: Limits, options: Options) PlanError!Plan {
        const layout = header.layout;
        const selection: RasterSelection = try .init(layout, options.region, limits);
        const output_bytes = std.math.mul(
            usize,
            selection.pixel_count,
            @sizeOf([3]f32),
        ) catch return error.SizeOverflow;
        if (output_bytes > limits.maximum_decoded_bytes) return error.OutputBudgetExceeded;

        const sizes: Requirements = .{
            .scanline_pixels = layout.scanlineLength(),
            .row_storage_pixels = if (layout.order.scanlines == .rows) selection.region
                .width else selection.pixel_count,
        };
        const scanline_bytes = std.math.mul(
            usize,
            sizes.scanline_pixels,
            @sizeOf([4]u8),
        ) catch return error.SizeOverflow;
        const row_bytes = sizes.row_storage_pixels * @sizeOf([3]f32);
        const scratch_bytes = std.math.add(
            usize,
            scanline_bytes,
            row_bytes,
        ) catch return error.SizeOverflow;
        if (scratch_bytes > limits.maximum_scratch_bytes) return error.ScratchBudgetExceeded;

        // Reserve the fixed work before any packets are consumed. Only the packet bytes are metered
        // during traversal.
        const fixed_work = @as(
            u128,
            header.pixel_data_offset,
        ) + layout.pixelCount() + selection.pixel_count;
        if (fixed_work > limits.maximum_work_units) return error.WorkBudgetExceeded;
        return .{
            .selection = selection,
            .converter = try .prepare(header, options.interpretation),
            .sizes = sizes,
            .packet_budget = limits.maximum_work_units - @as(usize, @intCast(fixed_work)),
        };
    }
};

pub fn init(plan: Plan, storage: Storage) StorageError!RowBuffer {
    if (storage.scanline.len < plan.sizes.scanline_pixels) return error.ScratchTooSmall;
    if (storage.pixels.len < plan.sizes.row_storage_pixels) return error.PixelStorageTooSmall;
    if (byte_ranges.overlaps(
        std.mem.sliceAsBytes(storage.scanline),
        std.mem.sliceAsBytes(storage.pixels),
    )) return error.OverlappingStorage;
    return .{ .plan = plan, .storage = storage };
}

pub fn overlaps(self: *const RowBuffer, bytes: []const u8) bool {
    return byte_ranges.overlaps(
        bytes,
        std.mem.sliceAsBytes(self.storage.scanline),
    ) or byte_ranges.overlaps(bytes, std.mem.sliceAsBytes(self.storage.pixels));
}

pub fn scanline(self: *const RowBuffer) [][4]u8 {
    return self.storage.scanline[0..self.plan.sizes.scanline_pixels];
}

/// Interprets a reconstructed scanline. Only a Y-major scanline can lend a row immediately.
pub fn accept(self: *RowBuffer, index: u32) SampleConverter.TransformError!?Row {
    const selection = self.plan.selection;
    const span = selection.select(index, self.scanline()) orelse return null;
    const pixels = self.storage.pixels[0..self.plan.sizes.row_storage_pixels];
    if (selection.layout.order.scanlines == .rows) {
        try self.plan.converter.writeSpan(span.words, pixels, 1, span.reversed);
        return self.row(@intCast(span.index), pixels, true);
    }
    try self.plan.converter.writeSpan(
        span.words,
        pixels[span.index..],
        selection.region.width,
        span.reversed,
    );
    return null;
}

/// Lends assembled rows from an X-major picture in ascending order after verified EOF.
pub fn drain(self: *RowBuffer) ?Row {
    const selection = self.plan.selection;
    if (selection.layout.order.scanlines == .rows or self.next_row == selection.region.height)
        return null;
    const y = self.next_row;
    self.next_row += 1;
    const width = selection.region.width;
    const offset = @as(usize, y) * width;
    return self.row(y, self.storage.pixels[offset..][0..width], false);
}

fn row(self: *const RowBuffer, y: u32, pixels: []const [3]f32, provisional: bool) Row {
    const region = self.plan.selection.region;
    return .{
        .x = region.x,
        .y = region.y + y,
        .pixels = pixels,
        .color = self.plan.converter.color,
        .provisional = provisional,
    };
}
