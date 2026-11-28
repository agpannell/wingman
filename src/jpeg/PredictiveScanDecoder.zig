//! Reconstructs coded sample differences using T.81 Annex H. Predictors use already decoded
//! neighbors in the point-transformed domain. The first sample of each restart interval uses the
//! midpoint of that domain. A hierarchical correction supplies differences directly.

const ArithmeticConditioning = @import("ArithmeticConditioning.zig");
const arithmetic_coder = @import("arithmetic_coder.zig");
const arithmetic_models = @import("arithmetic_models.zig");
const CodingTables = @import("CodingTables.zig");
const EntropyReader = @import("EntropyReader.zig");
const FrameDeclaration = @import("FrameDeclaration.zig");
const HuffmanTable = @import("HuffmanTable.zig");
const PredictiveScanDecoder = @This();

header: Header,
reader: EntropyReader,
state: State,
restart_interval: u16,

pub const Error = CodingTables.Error || EntropyReader.Error;

pub const State = struct {
    mcus_until_restart: u16,
    restart_index: u3 = 0,
    first_mcu_row: usize = 0,
};

const Selection = struct { component: u8, dc: ?*const HuffmanTable, slot: u2 };

pub const Header = struct {
    selections: [4]Selection = undefined,
    count: u8,
    predictor: u3,
    point_transform: u4,
    effective_precision: u8,

    pub fn parse(
        frame: FrameDeclaration,
        process: FrameDeclaration.Process,
        tables: *CodingTables,
        payload: []const u8,
    ) Error!Header {
        // Frame declaration admission has checked component order and the payload extent.
        const count = payload[0];
        const parameters = payload[1 + 2 * @as(usize, count) ..][0..3];
        const predictor = parameters[0];
        const point_transform = parameters[2];
        const differential = FrameDeclaration.isDifferential(process);
        const predicts_neighbor = predictor >= 1 and predictor <= 7;
        const valid_predictor = if (differential) predictor == 0 else predicts_neighbor;
        if (parameters[1] != 0 or point_transform >= frame.precision or !valid_predictor)
            return error.InvalidJpeg;

        var header: Header = .{
            .count = count,
            .predictor = @intCast(predictor),
            .point_transform = @intCast(point_transform),
            .effective_precision = frame.precision - point_transform,
        };
        var component: u8 = 0;
        for (header.selections[0..count], 0..) |*selection, index| {
            const id = payload[1 + 2 * index];
            while (FrameDeclaration.componentAt(
                frame.component_records,
                component,
            ).?.id != id) component += 1;
            const tables_byte = payload[2 + 2 * index];
            if (tables_byte & 15 != 0) return error.InvalidJpeg;
            const slot: u2 = @intCast(tables_byte >> 4);
            selection.* = .{
                .component = component,
                .dc = if (FrameDeclaration.isArithmetic(process)) null else try tables.dc(slot),
                .slot = slot,
            };
        }
        return header;
    }
};

pub fn init(
    header: Header,
    bytes: []const u8,
    offset: usize,
    columns: usize,
    restart_interval: u16,
) Error!PredictiveScanDecoder {
    // A lossless restart begins a new MCU row, with a fresh set of neighbor predictions.
    if (restart_interval % columns != 0) return error.InvalidJpeg;
    return .{
        .header = header,
        .reader = .{ .bytes = bytes, .offset = offset },
        .state = .{ .mcus_until_restart = restart_interval },
        .restart_interval = restart_interval,
    };
}

pub inline fn beginMcu(self: *PredictiveScanDecoder, row: usize) Error!void {
    try self.beginUnits(row, 1);
}

inline fn beginUnits(self: *PredictiveScanDecoder, row: usize, count: usize) Error!void {
    if (self.restart_interval == 0) return;
    if (self.state.mcus_until_restart == 0) {
        try self.reader.restart(self.state.restart_index);
        self.state.restart_index +%= 1;
        self.state.mcus_until_restart = self.restart_interval;
        self.state.first_mcu_row = row;
    }
    self.state.mcus_until_restart -= @intCast(count);
}

pub fn readDifference(self: *PredictiveScanDecoder, selection: u8) Error!i32 {
    return difference(&self.reader, self.header.selections[selection].dc.?);
}

inline fn difference(reader: *EntropyReader, table: *const HuffmanTable) Error!i32 {
    const category = try table.symbol(reader, .dc);
    if (category > 16) return error.InvalidJpeg;
    // Category 16 represents the half-range difference modulo 65536 and has no extra bits.
    return if (category == 16) 32768 else reader.magnitude(@intCast(category));
}

/// Reads one complete noninterleaved plane. Select a predictor once per scan and keep samples in
/// the reduced precision until every prediction is complete.
pub fn readPlane(
    self: *PredictiveScanDecoder,
    comptime Sample: type,
    plane: []Sample,
    width: usize,
    height: usize,
) Error!void {
    const precision: u5 = @intCast(self.header.effective_precision);
    const midpoint = @as(u32, 1) << (precision - 1);
    const maximum = 2 * midpoint - 1;
    const table = self.header.selections[0].dc.?;
    switch (self.header.predictor) {
        inline 1...7 => |selector| {
            for (0..height) |y| {
                try self.beginUnits(y, width);
                const offset = y * width;
                const row = plane[offset..][0..width];
                if (y == self.state.first_mcu_row) {
                    try readRow(Sample, 1, &self.reader, table, row, &.{}, midpoint, maximum);
                } else {
                    const above = plane[offset - width ..][0..width];
                    try readRow(
                        Sample,
                        selector,
                        &self.reader,
                        table,
                        row,
                        above,
                        above[0],
                        maximum,
                    );
                }
            }
        },
        0 => unreachable,
    }
    const point = self.header.point_transform;
    if (point != 0) {
        for (plane) |*sample| sample.* = @intCast(@as(u16, sample.*) << point);
    }
}

fn readRow(
    comptime Sample: type,
    comptime selector: u3,
    reader: *EntropyReader,
    table: *const HuffmanTable,
    row: []Sample,
    above: []const Sample,
    initial: u32,
    maximum: u32,
) Error!void {
    var left: i32 = try addDifference(@intCast(initial), try difference(reader, table), maximum);
    row[0] = @intCast(left);
    for (row[1..], 1..) |*sample, x| {
        const predicted = if (selector == 1) left else predict(
            selector,
            left,
            above[x],
            above[x - 1],
        );
        left = try addDifference(predicted, try difference(reader, table), maximum);
        sample.* = @intCast(left);
    }
}

pub fn reconstruct(
    comptime Sample: type,
    header: *const Header,
    plane: []Sample,
    width: usize,
    x: usize,
    y: usize,
    first_row: usize,
    delta: i32,
) Error!void {
    const position = y * width + x;
    const point = header.point_transform;
    const precision: u5 = @intCast(header.effective_precision);
    const predictor = header.predictor;
    const predicted: i32 = if (predictor == 0) 0 else if (y == first_row) if (x == 0) @as(
        i32,
        1,
    ) << (precision - 1) else reduced(
        Sample,
        plane[position - 1],
        point,
    ) else if (x == 0) reduced(
        Sample,
        plane[position - width],
        point,
    ) else predict(
        predictor,
        reduced(Sample, plane[position - 1], point),
        reduced(Sample, plane[position - width], point),
        reduced(Sample, plane[position - width - 1], point),
    );
    const maximum = if (predictor == 0) 65535 else (@as(u32, 1) << precision) - 1;
    const value = try addDifference(predicted, delta, maximum);
    plane[position] = @intCast(value << point);
}

inline fn addDifference(predicted: i32, delta: i32, maximum: u32) Error!u16 {
    const sample: u16 = @truncate(@as(u32, @bitCast(predicted + delta)));
    if (sample > maximum) return error.InvalidJpeg;
    return sample;
}

inline fn reduced(comptime Sample: type, value: Sample, point: u4) i32 {
    return @as(u16, value) >> point;
}

pub inline fn predict(selector: u3, left: i32, above: i32, diagonal: i32) i32 {
    return switch (selector) {
        1 => left,
        2 => above,
        3 => diagonal,
        4 => left + above - diagonal,
        5 => left + ((above - diagonal) >> 1),
        6 => above + ((left - diagonal) >> 1),
        7 => (left + above) >> 1,
        0 => unreachable,
    };
}

pub const Arithmetic = struct {
    header: Header,
    reader: arithmetic_coder.Decoder,
    state: *Arithmetic.State,
    conditioning: ArithmeticConditioning,
    rows: arithmetic_models.DifferenceRows,
    classes: []arithmetic_models.DifferenceClass,
    restart_interval: u16,

    pub const State = struct {
        interval: arithmetic_coder.RestartInterval,
        contexts: arithmetic_models.Predictive = .{},
        first_mcu_row: usize = 0,
    };

    pub fn beginMcu(self: *Arithmetic, row: usize) Error!void {
        if (try self.state.interval.beginMcu(&self.reader, self.restart_interval)) {
            self.state.contexts = .{};
            self.state.first_mcu_row = row;
        }
    }

    pub fn readDifference(
        self: *Arithmetic,
        selection: u8,
        x: usize,
        y: usize,
        first_row: usize,
    ) Error!i32 {
        const neighbors = self.rows.at(self.classes, selection, x, y, first_row);
        const slot = self.header.selections[selection].slot;
        const delta = try self.state.contexts.read(
            &self.reader,
            slot,
            neighbors.left,
            neighbors.above,
        );
        neighbors.current.* = arithmetic_models.classify(delta, self.conditioning.dc[slot]);
        return delta;
    }
};
