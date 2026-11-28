//! Describes native planes and coded units for both JPEG readers and writers. Sampling factors
//! determine each component's logical extent. Interleaved scans can code additional units at the
//! right and bottom edges to complete their minimum coded unit (MCU) groups.

const std = @import("std");
const dct = @import("dct.zig");
const FrameDeclaration = @import("FrameDeclaration.zig");
const ImageRegion = @import("../common/ImageRegion.zig");
const Source = @import("Source.zig");
const FrameLayout = @This();

width: usize,
height: usize,
precision: u8,
process: Source.Process,
count: u8,
maximum_horizontal: u8,
maximum_vertical: u8,
mcu_columns: usize,
mcu_rows: usize,
components: [4]Plane = undefined,
native_samples: usize = 0,
coefficient_blocks: usize = 0,

pub const SizeError = error{SizeOverflow};
pub const Error = SizeError || error{UnsupportedJpeg};
pub const PixelBudgetError = SizeError || error{PixelBudgetExceeded};

/// Validates the whole stored grid before selecting a crop.
pub fn checkPixelBudget(width: usize, height: usize, maximum_pixels: usize) PixelBudgetError!void {
    if (try multiply(width, height) > maximum_pixels) return error.PixelBudgetExceeded;
}

/// Selects and checks a rectangle on a stored picture grid. Null selects the full grid.
pub fn selectImageRegion(
    width: u32,
    height: u32,
    requested: ?ImageRegion,
) ImageRegion.Error!ImageRegion {
    const region = requested orelse ImageRegion{ .x = 0, .y = 0, .width = width, .height = height };
    try region.validate(width, height);
    return region;
}

pub fn fromSource(source: Source) Error!FrameLayout {
    const header = source.header;
    var layout = try init(
        .{
            .width = header.width,
            .height = header.height,
            .precision = header.precision,
            .component_records = source.component_records,
        },
        header.first_process,
    );
    if (header.hierarchical) layout.coefficient_blocks = 0;
    return layout;
}

pub fn init(frame: FrameDeclaration, process: Source.Process) Error!FrameLayout {
    const count = frame.componentCount();
    if (count > 4) return error.UnsupportedJpeg;
    var maximum_horizontal: u8 = 0;
    var maximum_vertical: u8 = 0;
    for (0..count) |index| {
        const component = FrameDeclaration.componentAt(frame.component_records, index).?;
        maximum_horizontal = @max(maximum_horizontal, component.horizontal_sampling);
        maximum_vertical = @max(maximum_vertical, component.vertical_sampling);
    }
    const span = unitSpan(process);
    var layout: FrameLayout = .{
        .width = frame.width,
        .height = frame.height,
        .precision = frame.precision,
        .process = process,
        .count = count,
        .maximum_horizontal = maximum_horizontal,
        .maximum_vertical = maximum_vertical,
        .mcu_columns = divideCeil(frame.width, span * maximum_horizontal),
        .mcu_rows = divideCeil(frame.height, span * maximum_vertical),
    };
    for (layout.components[0..layout.count], 0..) |*component, index| {
        const declaration = FrameDeclaration.componentAt(frame.component_records, index).?;
        const horizontal = declaration.horizontal_sampling;
        const vertical = declaration.vertical_sampling;
        const width = divideCeil(layout.width * horizontal, maximum_horizontal);
        const height = divideCeil(layout.height * vertical, maximum_vertical);
        const block_columns = layout.mcu_columns * horizontal;
        component.* = .{
            .declaration = declaration,
            .width = width,
            .height = height,
            .sample_offset = layout.native_samples,
            .block_offset = 0,
            .padded_block_columns = block_columns,
        };
        const pixels = try multiply(width, height);
        layout.native_samples = std.math.add(
            usize,
            layout.native_samples,
            pixels,
        ) catch return error.SizeOverflow;
    }
    if (FrameDeclaration.isProgressive(process)) try layout.planBlocks();
    return layout;
}

/// Sizes storage for quantized coefficients, including blocks beyond each visible plane edge. A
/// progressive reader and an encoder use these offsets to revisit blocks by scan.
pub fn planBlocks(self: *FrameLayout) SizeError!void {
    var offset: usize = 0;
    for (self.components[0..self.count]) |*component| {
        component.block_offset = offset;
        const rows = self.mcu_rows * component.declaration.vertical_sampling;
        const blocks = try multiply(component.padded_block_columns, rows);
        offset = std.math.add(usize, offset, blocks) catch return error.SizeOverflow;
    }
    self.coefficient_blocks = offset;
}

// The first scan can narrow a reserved height. Offsets and allocation lengths still describe the
// reservation, so earlier blocks and samples retain their addresses.
pub fn setHeight(self: *FrameLayout, height: u16) void {
    self.height = height;
    self.mcu_rows = divideCeil(height, unitSpan(self.process) * self.maximum_vertical);
    for (self.components[0..self.count]) |*component| {
        const factor = component.declaration.vertical_sampling;
        component.height = divideCeil(@as(usize, height) * factor, self.maximum_vertical);
    }
}

pub fn coefficientBytes(self: FrameLayout) Error!usize {
    return multiply(self.coefficient_blocks, @sizeOf(dct.Block));
}

pub fn nativeBytes(self: FrameLayout) Error!usize {
    return multiply(self.native_samples, if (self.precision <= 8) 1 else 2);
}

// Native samples are tightly packed. The coefficient grid additionally includes the complete
// interleaved MCU at the right and bottom edges.
pub const Plane = struct {
    declaration: Source.Component,
    width: usize,
    height: usize,
    sample_offset: usize,
    block_offset: usize,
    padded_block_columns: usize,

    pub fn samples(self: Plane, comptime Sample: type, all: []const Sample) []const Sample {
        return all[self.sample_offset..][0 .. self.width * self.height];
    }

    pub fn blockColumns(self: Plane) usize {
        return divideCeil(self.width, 8);
    }

    pub fn blockRows(self: Plane) usize {
        return divideCeil(self.height, 8);
    }
};

/// The MCU grid and the ordered blocks or predictive samples within each MCU.
pub const ScanGrid = struct {
    columns: usize,
    rows: usize,
    units: [10]Unit = undefined,
    unit_count: u8 = 0,

    pub const Unit = struct {
        /// Index into this scan's component selections.
        selection: u8,
        /// Number of this component's units across one MCU.
        horizontal: u8,
        /// Number of this component's units down one MCU.
        vertical: u8,
        /// Component unit's column inside the MCU.
        x: u8,
        /// Component unit's row inside the MCU.
        y: u8,
    };

    pub const WorkError = error{WorkBudgetExceeded};

    pub fn charge(self: ScanGrid, remaining: *usize) WorkError!void {
        if (self.rows > remaining.* / self.columns / self.unit_count)
            return error.WorkBudgetExceeded;
        remaining.* -= self.rows * self.columns * self.unit_count;
    }
};

// Selections and the interleaved unit count are checked before forming this grid.
pub fn scanGrid(layout: *const FrameLayout, header: anytype) ScanGrid {
    if (header.count == 1) {
        const component = layout.components[header.selections[0].component];
        const span = unitSpan(layout.process);
        var grid: ScanGrid = .{
            .columns = divideCeil(component.width, span),
            .rows = divideCeil(component.height, span),
            .unit_count = 1,
        };
        grid.units[0] = .{ .selection = 0, .x = 0, .y = 0, .horizontal = 1, .vertical = 1 };
        return grid;
    }
    var grid: ScanGrid = .{ .columns = layout.mcu_columns, .rows = layout.mcu_rows };
    for (header.selections[0..header.count], 0..) |selected, index| {
        const component = layout.components[selected.component].declaration;
        const horizontal = component.horizontal_sampling;
        const vertical = component.vertical_sampling;
        for (0..vertical) |y| {
            for (0..horizontal) |x| {
                grid.units[grid.unit_count] = .{
                    .selection = @intCast(index),
                    .horizontal = horizontal,
                    .vertical = vertical,
                    .x = @intCast(x),
                    .y = @intCast(y),
                };
                grid.unit_count += 1;
            }
        }
    }
    return grid;
}

fn unitSpan(process: Source.Process) usize {
    return if (FrameDeclaration.isLossless(process)) 1 else 8;
}

fn divideCeil(value: usize, divisor: usize) usize {
    return (value + divisor - 1) / divisor;
}

fn multiply(left: usize, right: usize) error{SizeOverflow}!usize {
    return std.math.mul(usize, left, right) catch error.SizeOverflow;
}
