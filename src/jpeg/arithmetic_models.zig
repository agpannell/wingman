//! Decision models for JPEG's binary arithmetic coder. T.81 Annex F codes DC differences and AC
//! bands, Annex G adds successive approximation, and Annex H conditions predictive differences on
//! the samples to the left and above.

const std = @import("std");
const Conditioning = @import("ArithmeticConditioning.zig");
const coder = @import("arithmetic_coder.zig");
const dct = @import("dct.zig");
const PictureWriter = @import("PictureWriter.zig");

pub const ReadError = coder.Decoder.Error;
pub const WriteError = PictureWriter.Error || error{InvalidSample};

pub const DifferenceClass = enum(u8) {
    zero,
    small_positive,
    small_negative,
    large_positive,
    large_negative,

    fn isLarge(self: DifferenceClass) bool {
        return self == .large_positive or self == .large_negative;
    }
};

pub fn classify(value: i32, bounds: Conditioning.Difference) DifferenceClass {
    const magnitude = @abs(value);
    const low = (@as(u32, 1) << bounds.lower) >> 1;
    if (magnitude <= low) return .zero;
    if (magnitude <= @as(
        u32,
        1,
    ) << bounds.upper) return if (value < 0) .small_negative else .small_positive;
    return if (value < 0) .large_negative else .large_positive;
}

// Magnitudes are coded as |value| − 1. Up to two decisions use local bins, then successive
// category decisions use a contiguous bank. The bin for the terminating zero also selects the
// probability for every remaining low bit.
const Magnitude = struct {
    first: usize,
    second: usize,
    higher: usize,

    fn read(self: Magnitude, reader: *coder.Decoder, bins: []coder.Context) ReadError!i32 {
        if (!try reader.decision(&bins[self.first])) return 1;
        var leading: u16 = 1;
        var context = self.second;
        if (try reader.decision(&bins[context])) {
            leading = 2;
            context = self.higher;
            while (try reader.decision(&bins[context])) {
                if (leading == 16384) return error.InvalidJpeg;
                leading <<= 1;
                context += 1;
            }
        }
        var value: u16 = leading;
        var bit = leading >> 1;
        while (bit != 0) : (bit >>= 1) {
            if (try reader.decision(&bins[context + 14])) value |= bit;
        }
        return @as(i32, value) + 1;
    }

    fn write(
        self: Magnitude,
        writer: *coder.Encoder,
        bins: []coder.Context,
        magnitude: u32,
    ) WriteError!void {
        if (magnitude > 32768) return error.InvalidSample;
        const value = magnitude - 1;
        try writer.decision(&bins[self.first], value != 0);
        if (value == 0) return;
        var bound: u32 = 2;
        var context = self.second;
        if (value >= bound) {
            try writer.decision(&bins[context], true);
            bound = 4;
            context = self.higher;
            while (value >= bound) : (bound <<= 1) {
                try writer.decision(&bins[context], true);
                context += 1;
            }
        }
        try writer.decision(&bins[context], false);
        var bit = bound >> 2;
        while (bit != 0) : (bit >>= 1) {
            try writer.decision(&bins[context + 14], (value & bit) != 0);
        }
    }
};

fn readDifference(
    reader: *coder.Decoder,
    bins: []coder.Context,
    group: usize,
    category: usize,
) ReadError!i32 {
    if (!try reader.decision(&bins[group])) return 0;
    const negative = try reader.decision(&bins[group + 1]);
    const layout: Magnitude = .{
        .first = group + 2 + @as(usize, @intFromBool(negative)),
        .second = category,
        .higher = category + 1,
    };
    const magnitude = try layout.read(reader, bins);
    return if (negative) -magnitude else magnitude;
}

fn writeDifference(
    writer: *coder.Encoder,
    bins: []coder.Context,
    group: usize,
    category: usize,
    value: i32,
) WriteError!void {
    try writer.decision(&bins[group], value != 0);
    if (value == 0) return;
    const negative = value < 0;
    try writer.decision(&bins[group + 1], negative);
    const layout: Magnitude = .{
        .first = group + 2 + @as(usize, @intFromBool(negative)),
        .second = category,
        .higher = category + 1,
    };
    try layout.write(writer, bins, @abs(value));
}

pub const Dct = struct {
    dc: [4][49]coder.Context = @splat(@splat(.{})),
    ac: [4][245]coder.Context = @splat(@splat(.{})),
    previous_difference: [4]DifferenceClass = @splat(.zero),

    pub fn readDc(
        self: *Dct,
        reader: *coder.Decoder,
        tables: Conditioning,
        component: u8,
        slot: u2,
    ) ReadError!i32 {
        const previous = &self.previous_difference[component];
        const value = try readDifference(
            reader,
            &self.dc[slot],
            4 * @as(usize, @backingInt(previous.*)),
            20,
        );
        previous.* = classify(value, tables.dc[slot]);
        return value;
    }

    pub fn writeDc(
        self: *Dct,
        writer: *coder.Encoder,
        tables: Conditioning,
        component: u8,
        slot: u2,
        value: i32,
    ) WriteError!void {
        const previous = &self.previous_difference[component];
        try writeDifference(
            writer,
            &self.dc[slot],
            4 * @as(usize, @backingInt(previous.*)),
            20,
            value,
        );
        previous.* = classify(value, tables.dc[slot]);
    }

    fn acMagnitude(position: usize, first: usize, limit: u6) Magnitude {
        return .{ .first = first, .second = first, .higher = if (position <= limit) 189 else 217 };
    }

    pub fn readAc(
        self: *Dct,
        reader: *coder.Decoder,
        slot: u2,
        limit: u6,
        band: Band,
        comptime refinement: bool,
        coefficients: *dct.Block,
    ) ReadError!void {
        const bins = &self.ac[slot];
        var fixed = coder.fixed_context;
        var position = band.first;
        var previous_end = band.first;
        if (refinement) {
            var tail = band.end;
            while (tail > band.first) {
                if (coefficients[dct.zigzag[tail - 1]] != 0) {
                    previous_end = tail;
                    break;
                }
                tail -= 1;
            }
        }
        const increment = @as(i16, 1) << band.point;
        while (position < band.end) {
            if (position >= previous_end and try reader.decision(&bins[3 * (position - 1)])) return;
            while (position < band.end) : (position += 1) {
                const context = 3 * (position - 1);
                const coefficient = &coefficients[dct.zigzag[position]];
                if (refinement and coefficient.* != 0) {
                    if (try reader.decision(&bins[context + 2])) {
                        const correction = if (coefficient.* < 0) -increment else increment;
                        coefficient.* = std.math.add(
                            i16,
                            coefficient.*,
                            correction,
                        ) catch return error.InvalidJpeg;
                    }
                    break;
                }
                if (!try reader.decision(&bins[context + 1])) continue;
                const negative = try reader.decision(&fixed);
                const magnitude: i32 = if (refinement) 1 else try acMagnitude(
                    position,
                    context + 2,
                    limit,
                ).read(reader, bins);
                const signed = if (negative) -magnitude else magnitude;
                coefficient.* = std.math.cast(
                    i16,
                    signed * increment,
                ) orelse return error.InvalidJpeg;
                break;
            } else return error.InvalidJpeg;
            position += 1;
        }
    }

    pub fn writeAc(
        self: *Dct,
        writer: *coder.Encoder,
        slot: u2,
        limit: u6,
        band: Band,
        comptime refinement: bool,
        coefficients: []const i16,
    ) WriteError!void {
        // The encoder stores blocks in zigzag order and omits known zeroes beyond the slice.
        const bins = &self.ac[slot];
        const present = @max(band.first, @min(band.end, coefficients.len));
        var end = band.first;
        var previous_end = band.first;
        var tail = present;
        while (tail > band.first) {
            const magnitude = @abs(coefficients[tail - 1]) >> band.point;
            if (end == band.first and magnitude != 0) end = tail;
            if (refinement and magnitude > 1) {
                previous_end = tail;
                break;
            }
            if (!refinement and end != band.first) break;
            tail -= 1;
        }
        var fixed = coder.fixed_context;
        var position = band.first;
        while (position < band.end) {
            const end_of_band = position == end;
            if (position >= previous_end) try writer.decision(
                &bins[3 * (position - 1)],
                end_of_band,
            );
            if (end_of_band) return;
            while (position < end) : (position += 1) {
                const context = 3 * (position - 1);
                const value = coefficients[position];
                const magnitude = @abs(value) >> band.point;
                if (refinement and magnitude > 1) {
                    try writer.decision(&bins[context + 2], magnitude & 1 != 0);
                    break;
                }
                try writer.decision(&bins[context + 1], magnitude != 0);
                if (magnitude == 0) continue;
                try writer.decision(&fixed, value < 0);
                if (!refinement) try acMagnitude(
                    position,
                    context + 2,
                    limit,
                ).write(writer, bins, magnitude);
                break;
            }
            position += 1;
        }
    }
};

pub const Band = struct { first: usize, end: usize, point: u4 };

pub const Predictive = struct {
    differences: [4][158]coder.Context = @splat(@splat(.{})),

    fn neighborGroup(left: DifferenceClass, above: DifferenceClass) usize {
        return 4 * (5 * @as(usize, @backingInt(left)) + @backingInt(above));
    }

    pub fn read(
        self: *Predictive,
        reader: *coder.Decoder,
        slot: u2,
        left: DifferenceClass,
        above: DifferenceClass,
    ) ReadError!i32 {
        const category: usize = if (above.isLarge()) 129 else 100;
        return readDifference(
            reader,
            &self.differences[slot],
            neighborGroup(left, above),
            category,
        );
    }

    pub fn write(
        self: *Predictive,
        writer: *coder.Encoder,
        slot: u2,
        left: DifferenceClass,
        above: DifferenceClass,
        value: i16,
    ) WriteError!void {
        const category: usize = if (above.isLarge()) 129 else 100;
        try writeDifference(
            writer,
            &self.differences[slot],
            neighborGroup(left, above),
            category,
            value,
        );
    }
};

/// Stores predictive conditioning classes for the preceding line and the active MCU band. Extra
/// coded units on the right and bottom participate in the context even when no sample is retained.
pub const DifferenceRows = struct {
    planes: [4]Plane = undefined,
    size: usize = 0,

    const Plane = struct { offset: usize, width: usize, rows: u8 };

    pub fn init(grid: anytype) DifferenceRows {
        var result: DifferenceRows = .{};
        for (grid.units[0..grid.unit_count]) |unit| {
            if (unit.x != 0 or unit.y != 0) continue;
            const width = grid.columns * unit.horizontal;
            const rows = unit.vertical + 1;
            result.planes[unit.selection] = .{
                .offset = result.size,
                .width = width,
                .rows = rows,
            };
            result.size += width * rows;
        }
        return result;
    }

    pub const Neighbors = struct {
        left: DifferenceClass,
        above: DifferenceClass,
        current: *DifferenceClass,
    };

    pub fn at(
        self: *const DifferenceRows,
        storage: []DifferenceClass,
        selection: u8,
        x: usize,
        y: usize,
        first_row: usize,
    ) Neighbors {
        const plane = self.planes[selection];
        const row = y % plane.rows;
        const index = plane.offset + row * plane.width + x;
        const above = if (row == 0) plane.rows - 1 else row - 1;
        return .{
            .left = if (x == 0) .zero else storage[index - 1],
            .above = if (y == first_row) .zero else storage[plane.offset + above * plane.width + x],
            .current = &storage[index],
        };
    }
};

test "conditioning classes include their upper threshold and separate sign" {
    const testing = std.testing;
    const bounds: Conditioning.Difference = .{ .lower = 2, .upper = 3 };
    try testing.expectEqual(.zero, classify(-2, bounds));
    try testing.expectEqual(.small_positive, classify(3, bounds));
    try testing.expectEqual(.small_negative, classify(-8, bounds));
    try testing.expectEqual(.large_positive, classify(9, bounds));
    try testing.expectEqual(.large_negative, classify(-32768, bounds));
}
