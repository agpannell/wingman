//! Combines the frames of a hierarchical JPEG on its final component grids (T.81 Annex J). Each
//! component has a reference plane that persists across frames. Expansion doubles selected axes
//! before adding a differential plane modulo 65536. DCT references keep signed excursions until the
//! final picture, so an intermediate overshoot can be corrected by a later frame.

const std = @import("std");
const FrameDeclaration = @import("FrameDeclaration.zig");
const FrameLayout = @import("FrameLayout.zig");
const Source = @import("Source.zig");
const HierarchyDecoder = @This();

layout: FrameLayout,
declared_height: u16,
samples: []u16,
references: [4]?Reference = @splat(null),
processes: FrameDeclaration.HierarchyProcesses = .{},
tallest_frame: u16 = 0,
expansion: ?Source.Frame.Expansion = null,

const Reference = struct { width: usize, height: usize, corrected_losslessly: bool };

pub const Error = error{ InvalidJpeg, WorkBudgetExceeded };

pub fn accept(
    self: *HierarchyDecoder,
    frame: FrameLayout,
    samples: []const u16,
    remaining: *usize,
) Error!void {
    const lossless = FrameDeclaration.isLossless(frame.process);
    const differential = FrameDeclaration.isDifferential(frame.process);
    if (frame.precision != self.layout.precision or frame.width > self.layout.width or frame
        .height > self.layout.height or (self.declared_height != 0 and frame.height > self
        .declared_height)) return error.InvalidJpeg;
    try self.processes.admit(frame.process);
    if (!differential and self.expansion != null) return error.InvalidJpeg;
    const expansion = self.expansion orelse Source.Frame.Expansion{
        .horizontal = false,
        .vertical = false,
    };
    const initial_lossless = self.processes.initial_lossless.?;

    for (frame.components[0..frame.count]) |component| {
        const index = self.componentIndex(component.declaration.id) orelse return error.InvalidJpeg;
        const target = self.layout.components[index];
        const width = component.width;
        const height = component.height;
        if (width > target.width or height > target.height) return error.InvalidJpeg;
        const previous = self.references[index];
        if (differential != (previous != null)) return error.InvalidJpeg;
        if (previous) |reference| {
            if (reference.corrected_losslessly or reference.width != reducedExtent(
                width,
                expansion.horizontal,
            ) or reference.height != reducedExtent(
                height,
                expansion.vertical,
            )) return error.InvalidJpeg;
        }
        const visits = width * height;
        if (visits > remaining.*) return error.WorkBudgetExceeded;
        remaining.* -= visits;
    }

    for (frame.components[0..frame.count]) |component| {
        const index = self.componentIndex(component.declaration.id).?;
        const corrected = component.samples(u16, samples);
        const target = self.samples[self.layout.components[index].sample_offset..][0..corrected
            .len];
        if (self.references[index]) |reference| {
            addCorrection(
                target,
                component.width,
                reference,
                expansion,
                corrected,
                !initial_lossless,
            );
        } else @memcpy(target, corrected);
        self.references[index] = .{
            .width = component.width,
            .height = component.height,
            .corrected_losslessly = differential and lossless and !initial_lossless,
        };
    }
    self.tallest_frame = @max(self.tallest_frame, @as(u16, @intCast(frame.height)));
    self.expansion = null;
}

/// Checks that every component has reached its declared final size and normalizes its words.
pub fn finish(self: *HierarchyDecoder) Error!void {
    const lossless = self.processes.initial_lossless orelse return error.InvalidJpeg;
    if (self.expansion != null) return error.InvalidJpeg;
    const height = if (self.declared_height == 0) self.tallest_frame else self.declared_height;
    self.layout.setHeight(height);
    const maximum: u16 = @intCast((@as(u32, 1) << @as(u5, @intCast(self.layout.precision))) - 1);
    for (self.layout.components[0..self.layout.count], 0..) |component, index| {
        const reference = self.references[index] orelse return error.InvalidJpeg;
        if (reference.width != component.width or reference.height != component.height)
            return error.InvalidJpeg;
        const plane = self.samples[component.sample_offset..][0 .. reference.width * reference
            .height];
        if (lossless) {
            for (plane) |value| if (value > maximum) return error.InvalidJpeg;
        } else {
            for (
                plane,
            ) |*word| word.* = @intCast(std.math.clamp(signedValue(word.*, true), 0, maximum));
        }
    }
}

fn componentIndex(self: *const HierarchyDecoder, id: u8) ?usize {
    for (self.layout.components[0..self.layout.count], 0..) |component, index| {
        if (component.declaration.id == id) return index;
    }
    return null;
}

fn reducedExtent(extent: usize, expanded: bool) usize {
    return if (expanded) (extent + 1) / 2 else extent;
}

fn addCorrection(
    target: []u16,
    width: usize,
    reference: Reference,
    expansion: Source.Frame.Expansion,
    correction: []const u16,
    signed: bool,
) void {
    if (!expansion.horizontal and !expansion.vertical) {
        for (target, correction) |*sample, delta| sample.* +%= delta;
        return;
    }
    // Each source index is at or before its destination index. Walk backward to expand the
    // reference in place. Horizontal averages precede vertical averages, both with floor halves.
    var y = target.len / width;
    while (y != 0) {
        y -= 1;
        const top_row = if (expansion.vertical) y / 2 else y;
        const bottom_row = @min(top_row + 1, reference.height - 1);
        var x = width;
        while (x != 0) {
            x -= 1;
            const position = y * width + x;
            const top = horizontal(
                target,
                reference.width,
                expansion.horizontal,
                x,
                top_row,
                signed,
            );
            const value = if (expansion.vertical and y % 2 != 0) average(
                top,
                horizontal(target, reference.width, expansion.horizontal, x, bottom_row, signed),
            ) else top;
            const expanded: u16 = @truncate(@as(u32, @bitCast(value)));
            target[position] = expanded +% correction[position];
        }
    }
}

fn horizontal(
    plane: []const u16,
    width: usize,
    expand: bool,
    x: usize,
    y: usize,
    signed: bool,
) i32 {
    const column = if (expand) x / 2 else x;
    const row = plane[y * width ..][0..width];
    const left = signedValue(row[column], signed);
    if (!expand or x % 2 == 0) return left;
    return average(left, signedValue(row[@min(column + 1, width - 1)], signed));
}

fn signedValue(word: u16, signed: bool) i32 {
    return if (signed) @as(i16, @bitCast(word)) else word;
}

fn average(first: i32, second: i32) i32 {
    return (first + second) >> 1;
}
