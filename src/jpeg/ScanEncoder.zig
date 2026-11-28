//! Traverses the same MCU grids for symbol counting and entropy emission. Huffman progressive scans
//! accumulate end-of-band runs and correction bits. Arithmetic scans adapt their contexts with each
//! unit. Predictive scans use original planes as reconstructed neighbors.

const std = @import("std");
const ArithmeticConditioning = @import("ArithmeticConditioning.zig");
const arithmetic_coder = @import("arithmetic_coder.zig");
const arithmetic_models = @import("arithmetic_models.zig");
const dct = @import("dct.zig");
const encode = @import("encode.zig");
const FrameDeclaration = @import("FrameDeclaration.zig");
const FrameLayout = @import("FrameLayout.zig");
const HuffmanCodebook = @import("HuffmanCodebook.zig");
const ImageInput = @import("ImageInput.zig");
const PictureWriter = @import("PictureWriter.zig");
const PredictiveScanDecoder = @import("PredictiveScanDecoder.zig");
const ScanPlan = @import("ScanPlan.zig");
const Source = @import("Source.zig");
const ScanEncoder = @This();

image: ImageInput,
layout: FrameLayout,
ac_rounding: encode.Dct.AcRounding,
planes: [4]Plane = undefined,
blocks: []QuantizedBlock = &.{},

const Kind = HuffmanCodebook.Kind;

const QuantizedBlock = struct {
    coefficients: dct.Block,
    // Each set bit identifies a nonzero AC coefficient in zigzag order.
    nonzero_ac: u64,

    fn bandEnd(self: *const QuantizedBlock) u8 {
        return 64 - @as(u8, @clz(self.nonzero_ac | 1));
    }

    inline fn setPadding(self: *QuantizedBlock, dc: i16) void {
        self.* = .{ .coefficients = @splat(0), .nonzero_ac = 0 };
        self.coefficients[0] = dc;
    }
};

const Plane = struct {
    input: ImageInput.Component,
    width: usize,
    height: usize,
    stride: usize,

    fn init(
        component: ImageInput.Component,
        geometry: FrameLayout.Plane,
        precision: u8,
    ) encode.Error!Plane {
        const width = geometry.width;
        const height = geometry.height;
        const available = switch (component.samples) {
            .bytes => |values| if (precision <= 8) values.len else return error.InvalidImage,
            .words => |values| values.len,
        };
        if (component.pixel_stride == 0) return error.InvalidImage;
        const row_span = try add(try multiply(width - 1, component.pixel_stride), 1);
        const stride = if (component.row_stride == 0) try multiply(
            width,
            component.pixel_stride,
        ) else component.row_stride;
        if (stride < row_span or available < try add(
            try multiply(height - 1, stride),
            row_span,
        )) return error.InvalidImage;
        return .{ .input = component, .width = width, .height = height, .stride = stride };
    }

    inline fn sample(self: Plane, x: usize, y: usize) u16 {
        const offset = @min(
            y,
            self.height - 1,
        ) * self.stride + @min(x, self.width - 1) * self.input.pixel_stride;
        return switch (self.input.samples) {
            inline else => |values| values[offset],
        };
    }

    fn validate(self: Plane, precision: u8) encode.Error!void {
        if (precision == 16 or (precision == 8 and self.input.samples == .bytes)) return;
        const limit = @as(u32, 1) << @as(u5, @intCast(precision));
        for (0..self.height) |y| {
            for (0..self.width) |x| {
                if (self.sample(x, y) >= limit) return error.InvalidSample;
            }
        }
    }

    inline fn block(self: Plane, left: usize, top: usize) [64]u16 {
        var samples: [64]u16 = undefined;
        switch (self.input.samples) {
            inline else => |values| {
                for (0..8) |y| {
                    const row = samples[y * 8 ..][0..8];
                    const input = values[@min(top + y, self.height - 1) * self.stride ..];
                    if (self.input.pixel_stride == 1 and left + 8 <= self.width) {
                        const lanes: @Vector(8, @TypeOf(values[0])) = input[left..][0..8].*;
                        const expanded: @Vector(8, u16) = @intCast(lanes);
                        row.* = expanded;
                    } else {
                        for (row, 0..) |*code, x| {
                            const column = @min(left + x, self.width - 1);
                            code.* = input[column * self.input.pixel_stride];
                        }
                    }
                }
            },
        }
        return samples;
    }

    inline fn transformBlock(
        self: Plane,
        quantizer: *const dct.ForwardQuantizer,
        x: usize,
        y: usize,
        destination: *QuantizedBlock,
        comptime inline_transform: bool,
        comptime wider_zero_bin: bool,
    ) void {
        // Keep the immediate transform in the arithmetic loop so it can feed the block directly.
        destination.nonzero_ac = @call(
            if (inline_transform) .always_inline else .auto,
            dct.forwardZigzag,
            .{ &self.block(x * 8, y * 8), quantizer, &destination.coefficients, wider_zero_bin },
        );
    }
};

// Reuse one transformed block and keep the current MCU's visible DC values for padding blocks.
const McuBlocks = struct {
    quantizers: [4]dct.ForwardQuantizer = undefined,
    dc: [10]i16 = undefined,
    current: QuantizedBlock = undefined,

    fn next(
        self: *McuBlocks,
        plane: Plane,
        layout: FrameLayout.Plane,
        unit: FrameLayout.ScanGrid.Unit,
        position: usize,
        x: usize,
        y: usize,
        comptime wider_zero_bin: bool,
    ) *const QuantizedBlock {
        const columns = layout.blockColumns();
        const rows = layout.blockRows();
        if (x < columns and y < rows) {
            const quantizer = &self.quantizers[plane.input.quantization_table];
            plane.transformBlock(quantizer, x, y, &self.current, true, wider_zero_bin);
            self.dc[position] = self.current.coefficients[0];
        } else {
            // Every interleaved MCU contains a visible block of each component. Units are in row
            // order, so the clamped coordinates name an earlier visible block in this MCU.
            const past_bottom = y -| (rows - 1);
            const past_right = x -| (columns - 1);
            const nearest = position - past_bottom * unit.horizontal - past_right;
            self.current.setPadding(self.dc[nearest]);
        }
        return &self.current;
    }
};

fn multiply(a: usize, b: usize) error{SizeOverflow}!usize {
    return std.math.mul(usize, a, b) catch error.SizeOverflow;
}

fn add(a: usize, b: usize) error{SizeOverflow}!usize {
    return std.math.add(usize, a, b) catch error.SizeOverflow;
}

pub fn init(
    image: ImageInput,
    process: Source.Process,
    limits: encode.Limits,
    ac_rounding: encode.Dct.AcRounding,
) encode.Error!ScanEncoder {
    const count = image.components.len;
    const color_count: usize = switch (image.color) {
        .unspecified => count,
        .grayscale => 1,
        .rgb, .ycbcr => 3,
        .cmyk, .adobe_cmyk, .ycck => 4,
    };
    if (count != color_count) return error.InvalidImage;
    var header: [18]u8 = undefined;
    header[0] = image.precision;
    std.mem.writeInt(u16, header[1..3], image.height, .big);
    std.mem.writeInt(u16, header[3..5], image.width, .big);
    header[5] = @intCast(count);
    for (image.components, 0..) |component, index| {
        if (component.horizontal_sampling == 0 or component.horizontal_sampling > 4 or component
            .vertical_sampling == 0 or component.vertical_sampling > 4) return error.InvalidImage;
        const offset = 6 + index * 3;
        header[offset..][0..3].* = .{
            component.id,
            (component.horizontal_sampling << 4) | component.vertical_sampling,
            if (FrameDeclaration.isLossless(process)) 0 else component.quantization_table,
        };
    }
    const declaration = FrameDeclaration.parse(
        header[0 .. 6 + count * 3],
        process,
        limits.maximum_dimension,
    ) catch |err| switch (err) {
        error.InvalidJpeg => return error.InvalidImage,
        error.DimensionBudgetExceeded => return error.DimensionBudgetExceeded,
    };
    if (image.height == 0) return error.InvalidImage;
    if (@as(
        usize,
        image.width,
    ) > limits.maximum_pixels / image.height) return error.PixelBudgetExceeded;
    var result: ScanEncoder = .{
        .image = image,
        .ac_rounding = ac_rounding,
        .layout = FrameLayout.init(declaration, process) catch |err| switch (err) {
            error.UnsupportedJpeg => return error.InvalidImage,
            error.SizeOverflow => return error.SizeOverflow,
        },
    };
    for (
        image.components,
        result.layout.components[0..count],
        result.planes[0..count],
    ) |component, geometry, *plane| {
        plane.* = try Plane.init(component, geometry, image.precision);
    }

    // Sequential replay also retains the quantized blocks.
    if (!FrameDeclaration.isLossless(
        process,
    ) and !FrameDeclaration.isProgressive(process)) try result.layout.planBlocks();
    return result;
}

pub fn prepare(
    self: *ScanEncoder,
    allocator: std.mem.Allocator,
    quantizers: *const [4]?dct.Quantization,
    limits: encode.Limits,
) encode.AllocError!void {
    if (try multiply(
        self.layout.coefficient_blocks,
        @sizeOf(QuantizedBlock),
    ) > limits.maximum_scratch_bytes) return error.ScratchBudgetExceeded;
    try self.validateSamples();
    if (FrameDeclaration.isLossless(self.layout.process)) return;
    self.blocks = try allocator.alloc(QuantizedBlock, self.layout.coefficient_blocks);
    switch (self.ac_rounding) {
        inline else => |rounding| self.prepareBlocks(quantizers, rounding == .wider_zero_bin),
    }
}

fn prepareBlocks(
    self: *ScanEncoder,
    quantizers: *const [4]?dct.Quantization,
    comptime wider_zero_bin: bool,
) void {
    for (
        self.planes[0..self.layout.count],
        self.layout.components[0..self.layout.count],
    ) |plane, geometry| {
        const needed = &quantizers[plane.input.quantization_table].?;
        const quantizer = dct.ForwardQuantizer.init(needed, self.layout.precision);
        const columns = geometry.blockColumns();
        const rows = geometry.blockRows();
        for (0..self.layout.mcu_rows * geometry.declaration.vertical_sampling) |y| {
            for (0..geometry.padded_block_columns) |x| {
                const offset = geometry.block_offset;
                const block = &self.blocks[offset + y * geometry.padded_block_columns + x];
                if (y < rows and x < columns) {
                    plane.transformBlock(&quantizer, x, y, block, false, wider_zero_bin);
                } else {
                    // A dummy block preserves the closest visible DC and carries zero AC.
                    const nearest = @min(
                        y,
                        rows - 1,
                    ) * geometry.padded_block_columns + @min(x, columns - 1);
                    block.setPadding(self.blocks[offset + nearest].coefficients[0]);
                }
            }
        }
    }
}

pub fn validateSamples(self: *const ScanEncoder) encode.Error!void {
    for (self.planes[0..self.layout.count]) |plane|
        try plane.validate(self.layout.precision);
}

/// Counts the exclusive zigzag ends of visible blocks. AC scans omit the interleaved padding.
pub fn bandEnds(self: *const ScanEncoder) ScanPlan.BandEnds {
    var endings: ScanPlan.BandEnds = @splat(@splat(0));
    for (
        self.layout.components[0..self.layout.count],
        endings[0..self.layout.count],
    ) |plane, *ends| {
        const columns = plane.blockColumns();
        for (0..plane.blockRows()) |y| {
            const start = plane.block_offset + y * plane.padded_block_columns;
            for (self.blocks[start..][0..columns]) |*block| ends[block.bandEnd()] += 1;
        }
    }
    return endings;
}

/// Tests full-precision band boundaries on short contiguous samples of the visible blocks.
pub fn chooseAcSplits(
    self: *const ScanEncoder,
    splits: *[4]u6,
    endings: *const ScanPlan.BandEnds,
    restart: u16,
) encode.AllocError!void {
    for (
        self.layout.components[0..self.layout.count],
        splits[0..self.layout.count],
        0..,
    ) |plane, *split, index| {
        if (split.* != 0) continue;
        const count = plane.blockColumns() * plane.blockRows();
        // Small planes offer little room to recover table and scan overhead. Sparse planes use the
        // short-band estimate already stored in `splits`.
        if (count < 4 * ac_sample_blocks) continue;
        var blocks_with_high_ac: usize = 0;
        for (endings[index][9..]) |occurrences| blocks_with_high_ac += occurrences;
        if (blocks_with_high_ac < count / 4) continue;

        const whole = try self.sampleAcBits(plane, 1, 63, restart);
        var best = whole;
        for ([_]u6{ 8, 20 }) |end| {
            const low = try self.sampleAcBits(plane, 1, end, restart);
            const high = try self.sampleAcBits(plane, end + 1, 63, restart);
            const split_bits = low + high;
            if (split_bits < best) {
                best = split_bits;
                split.* = end;
            }
        }
        // The margin accounts for variation outside the sampled regions.
        if (whole - best < whole / 32) split.* = 0;
    }
}

const ac_sample_strips = 4;
const ac_strip_blocks = 16;
const ac_sample_blocks = ac_sample_strips * ac_strip_blocks;

fn sampleAcBits(
    self: *const ScanEncoder,
    plane: FrameLayout.Plane,
    first: u6,
    last: u6,
    restart: u16,
) encode.AllocError!u64 {
    const columns = plane.blockColumns();
    const count = columns * plane.blockRows();
    const band = HuffmanProgression.Band.init(.{
        .count = 1,
        .spectral_start = first,
        .spectral_end = last,
        .restart_interval = restart,
    });
    var stats: AcSample = .{};
    for (0..ac_sample_strips) |strip| {
        var progress: HuffmanProgression = .{};
        const region = count / ac_sample_strips;
        const start = strip * region + (region - ac_strip_blocks) / 2;
        for (start..start + ac_strip_blocks) |unit| {
            if (restart != 0 and unit % restart == 0) try progress.flushEob(&stats, 0);
            const offset = plane.block_offset + unit / columns * plane.padded_block_columns;
            try progress.acFirst(&stats, 0, band, &self.blocks[offset + unit % columns]);
        }
        try progress.flushEob(&stats, 0);
    }
    const book = try HuffmanCodebook.optimized(&stats.frequencies);
    const data = stats.payload_bits + book.symbolBits(&stats.frequencies);
    // Count the standalone SOS and DHT records. A restart adds a two-byte marker and alignment.
    const framing = 8 * (@as(u64, book.definitionSize()) + 14);
    const intervals = if (restart == 0) 0 else (count - 1) / restart;
    return (data * count) / ac_sample_blocks + framing + 20 * @as(u64, intervals);
}

/// Counts AC symbols and their amplitude bits across a sample of blocks.
const AcSample = struct {
    frequencies: HuffmanCodebook.Frequencies = @splat(0),
    payload_bits: u64 = 0,

    inline fn symbol(self: *AcSample, _: Kind, _: u2, value: u8) encode.Error!void {
        self.frequencies[value] += 1;
    }

    inline fn amplitude(
        self: *AcSample,
        kind: Kind,
        slot: u2,
        value: u8,
        _: u16,
        count: u5,
    ) encode.Error!void {
        try self.symbol(kind, slot, value);
        self.payload_bits += count;
    }
};

/// Counts Huffman symbols by class and table slot using the same scan traversal as writing.
pub const HuffmanHistogram = struct {
    frequencies: [2][4]HuffmanCodebook.Frequencies = @splat(@splat(@splat(0))),

    inline fn symbol(self: *HuffmanHistogram, kind: Kind, slot: u2, value: u8) encode.Error!void {
        self.frequencies[@backingInt(kind)][slot][value] += 1;
    }

    inline fn amplitude(
        self: *HuffmanHistogram,
        kind: Kind,
        slot: u2,
        value: u8,
        _: u16,
        _: u5,
    ) encode.Error!void {
        try self.symbol(kind, slot, value);
    }

    inline fn bits(_: *HuffmanHistogram, _: u16, _: u5) encode.Error!void {}
    fn restart(_: *HuffmanHistogram, _: u3) encode.Error!void {}
    fn finish(_: *HuffmanHistogram) encode.Error!void {}
};

/// Emits codes from the active Huffman tables and sends the resulting bits to the writer.
pub const HuffmanOutput = struct {
    picture: *PictureWriter,
    tables: *const HuffmanCodebook.References,

    inline fn symbol(self: HuffmanOutput, kind: Kind, slot: u2, value: u8) encode.AllocError!void {
        const code = try self.lookup(kind, slot, value);
        try self.picture.bits(code.bits, code.length);
    }

    inline fn lookup(
        self: HuffmanOutput,
        kind: Kind,
        slot: u2,
        value: u8,
    ) encode.Error!HuffmanCodebook.Code {
        const table = if (self.tables[
            @backingInt(
                kind,
            )
        ][slot]) |selected| selected else return error.MissingHuffmanSymbol;
        const code = table.codes[value];
        if (code.length == 0) return error.MissingHuffmanSymbol;
        return code;
    }

    inline fn amplitude(
        self: HuffmanOutput,
        kind: Kind,
        slot: u2,
        value: u8,
        additional: u16,
        size: u5,
    ) encode.AllocError!void {
        const code = try self.lookup(kind, slot, value);
        const combined = (@as(u32, code.bits) << size) | additional;
        try self.picture.bits(combined, code.length + size);
    }

    inline fn bits(self: HuffmanOutput, value: u16, count: u5) encode.AllocError!void {
        try self.picture.bits(value, count);
    }

    fn restart(self: HuffmanOutput, index: u3) encode.AllocError!void {
        try self.picture.finishEntropy();
        try self.picture.marker(0xd0 + @as(u8, index));
    }

    fn finish(self: HuffmanOutput) encode.AllocError!void {
        try self.picture.finishEntropy();
    }
};

pub const ArithmeticOutput = struct {
    coder: arithmetic_coder.Encoder,
    conditioning: ArithmeticConditioning,

    fn restart(self: *ArithmeticOutput, index: u3) encode.AllocError!void {
        try self.coder.restart(index);
    }

    fn finish(self: *ArithmeticOutput) encode.AllocError!void {
        try self.coder.finish();
    }
};

const Mode = enum { sequential, dc_first, dc_refine, ac_first, ac_refine, predictive };

pub fn write(self: *const ScanEncoder, scan: ScanPlan.Scan, sink: anytype) encode.AllocError!void {
    const predictive = FrameDeclaration.isLossless(self.layout.process);
    if (@TypeOf(sink) != *ArithmeticOutput) {
        if (predictive and scan.count == 1) {
            const plane = self.planes[scan.selections[0].component];
            try writePredictivePlane(plane, self.layout.precision, scan, sink);
            return sink.finish();
        }
        if (scan.spectral_start != 0) {
            return if (scan.previous_bit == 0) self.writeHuffmanAc(
                false,
                scan,
                sink,
            ) else self.writeHuffmanAc(true, scan, sink);
        }
    }
    const mode: Mode = if (predictive) .predictive else if (!FrameDeclaration.isProgressive(
        self.layout.process,
    )) .sequential else if (scan.spectral_start == 0) if (scan.previous_bit == 0)
        .dc_first
    else
        .dc_refine else if (scan.previous_bit == 0) .ac_first else .ac_refine;
    switch (mode) {
        inline else => |coding| try self.writeScan(coding, scan, sink, {}, false),
    }
}

/// Transforms blocks in scan order for an owned, single-scan sequential arithmetic image. The
/// combined transform and entropy loop compiles separately from the buffered scan driver.
pub noinline fn writeSequentialArithmetic(
    self: *const ScanEncoder,
    scan: ScanPlan.Scan,
    sink: *ArithmeticOutput,
    quantizers: *const [4]?dct.Quantization,
) encode.AllocError!void {
    var blocks: McuBlocks = .{};
    for (quantizers, &blocks.quantizers) |*slot, *destination| {
        if (slot.*) |*values| destination.* = dct.ForwardQuantizer.init(
            values,
            self.layout.precision,
        );
    }
    switch (self.ac_rounding) {
        inline else => |rounding| try self.writeScan(
            .sequential,
            scan,
            sink,
            &blocks,
            rounding == .wider_zero_bin,
        ),
    }
}

fn writePredictivePlane(
    plane: Plane,
    precision: u8,
    scan: ScanPlan.Scan,
    sink: anytype,
) encode.AllocError!void {
    // A single component's MCU grid is its sample grid. Select the predictor once and borrow direct
    // rows for the current and preceding samples.
    const point = scan.current_bit;
    const midpoint = @as(u16, 1) << @as(u4, @intCast(precision - @as(u8, point) - 1));
    const restart_rows = scan.restart_interval / plane.width;
    var interval_start: usize = 0;
    var restart_index: u3 = 0;
    switch (plane.input.samples) {
        inline else => |samples| switch (scan.predictor) {
            inline 1...7 => |selector| {
                for (0..plane.height) |y| {
                    if (restart_rows != 0 and y - interval_start == restart_rows) {
                        try sink.restart(restart_index);
                        restart_index +%= 1;
                        interval_start = y;
                    }
                    const offset = y * plane.stride;
                    const row = samples[offset..];
                    if (y == interval_start) {
                        try writePredictiveRow(1, plane, sink, row, row, midpoint, point);
                    } else {
                        const above = samples[offset - plane.stride ..];
                        try writePredictiveRow(
                            selector,
                            plane,
                            sink,
                            row,
                            above,
                            @as(u16, above[0]) >> point,
                            point,
                        );
                    }
                }
            },
            0 => unreachable,
        },
    }
}

fn writePredictiveRow(
    comptime selector: u3,
    plane: Plane,
    sink: anytype,
    row: anytype,
    above: @TypeOf(row),
    initial: u16,
    point: u4,
) encode.AllocError!void {
    const slot = plane.input.dc_table;
    var left = @as(u16, row[0]) >> point;
    try writeDifference(sink, slot, @as(i32, left) - initial);
    const step = plane.input.pixel_stride;
    for (1..plane.width) |x| {
        const index = x * step;
        const value = @as(u16, row[index]) >> point;
        const predicted = if (selector == 1) left else PredictiveScanDecoder.predict(
            selector,
            left,
            @as(u16, above[index]) >> point,
            @as(u16, above[index - step]) >> point,
        );
        try writeDifference(sink, slot, @as(i32, value) - predicted);
        left = value;
    }
}

// Progressive AC scans traverse visible blocks of exactly one component.
fn writeHuffmanAc(
    self: *const ScanEncoder,
    comptime refining: bool,
    scan: ScanPlan.Scan,
    sink: anytype,
) encode.AllocError!void {
    const index = scan.selections[0].component;
    const plane = self.layout.components[index];
    const slot = self.planes[index].input.ac_table;
    const band = HuffmanProgression.Band.init(scan);
    const width = plane.blockColumns();
    const period = scan.restart_interval;
    var remaining = period;
    var next_restart: u3 = 0;
    var progress: HuffmanProgression = .{};
    for (0..plane.blockRows()) |y| {
        const start = plane.block_offset + y * plane.padded_block_columns;
        for (self.blocks[start..][0..width]) |*block| {
            if (period != 0) {
                if (remaining == 0) {
                    try progress.flushEob(sink, slot);
                    try sink.restart(next_restart);
                    next_restart +%= 1;
                    remaining = period;
                }
                remaining -= 1;
            }
            if (refining) {
                try progress.acRefine(sink, slot, band, block);
            } else try progress.acFirst(sink, slot, band, block);
        }
    }
    try progress.flushEob(sink, slot);
    try sink.finish();
}

fn writeScan(
    self: *const ScanEncoder,
    comptime mode: Mode,
    scan: ScanPlan.Scan,
    sink: anytype,
    mcu_blocks: anytype,
    comptime wider_zero_bin: bool,
) encode.AllocError!void {
    const arithmetic = @TypeOf(sink) == *ArithmeticOutput;
    const transform_blocks = @TypeOf(mcu_blocks) != void;
    const grid = self.layout.scanGrid(scan);
    const units = grid.units[0..grid.unit_count];
    const ac_slot = self.planes[scan.selections[0].component].input.ac_table;
    var contexts: if (mode == .predictive) arithmetic_models.Predictive else arithmetic_models.Dct =
        .{};
    var dc: [4]i32 = @splat(0);
    var left_differences: [4][4]i16 = undefined;
    const restart = scan.restart_interval;
    var until_restart = restart;
    var restart_index: u3 = 0;
    var first_row: usize = 0;
    for (0..grid.rows) |mcu_y| {
        for (0..grid.columns) |mcu_x| {
            if (restart != 0) {
                if (until_restart == 0) {
                    try sink.restart(restart_index);
                    restart_index +%= 1;
                    dc = @splat(0);
                    if (arithmetic) contexts = .{};
                    first_row = mcu_y;
                    until_restart = restart;
                }
                until_restart -= 1;
            }
            for (units, 0..) |unit, position| {
                const index = scan.selections[unit.selection].component;
                const x = mcu_x * unit.horizontal + unit.x;
                const y = mcu_y * unit.vertical + unit.y;
                const component = self.planes[index];
                if (mode == .predictive) {
                    const initial_row = first_row * unit.vertical;
                    const delta = predictiveDifference(
                        component,
                        self.layout.precision,
                        scan,
                        x,
                        y,
                        initial_row,
                    );
                    const slot = component.input.dc_table;
                    if (arithmetic) {
                        const bounds = sink.conditioning.dc[slot];
                        const left = &left_differences[index][unit.y];
                        const left_class = if (x == 0) .zero else arithmetic_models.classify(
                            left.*,
                            bounds,
                        );
                        // Recover the upper difference from the immutable source. Replay can share
                        // a prepared picture without mutable row storage.
                        const above: i16 = if (y == initial_row) 0 else @truncate(
                            predictiveDifference(
                                component,
                                self.layout.precision,
                                scan,
                                x,
                                y - 1,
                                initial_row,
                            ),
                        );
                        const above_class = arithmetic_models.classify(above, bounds);
                        const value: i16 = @truncate(delta);
                        try contexts.write(&sink.coder, slot, left_class, above_class, value);
                        left.* = value;
                    } else try writeDifference(sink, slot, delta);
                    continue;
                }
                const plane = self.layout.components[index];
                const block = if (transform_blocks) mcu_blocks.next(
                    component,
                    plane,
                    unit,
                    position,
                    x,
                    y,
                    wider_zero_bin,
                ) else &self.blocks[plane.block_offset + y * plane.padded_block_columns + x];
                switch (mode) {
                    .sequential, .dc_first => {
                        const value = @as(i32, block.coefficients[0]) >> scan.current_bit;
                        const delta = value - dc[index];
                        const slot = component.input.dc_table;
                        if (arithmetic) {
                            try contexts.writeDc(
                                &sink.coder,
                                sink.conditioning,
                                index,
                                slot,
                                delta,
                            );
                        } else try writeMagnitude(sink, .dc, slot, 0, delta);
                        dc[index] = value;
                        if (mode == .sequential) {
                            const ac = component.input.ac_table;
                            if (arithmetic) {
                                try writeArithmeticAc(&contexts, sink, ac, scan, 1, false, block);
                            } else try writeSequentialAc(sink, ac, block);
                        }
                    },
                    .dc_refine => {
                        const bit = @as(
                            u16,
                            @bitCast(block.coefficients[0]),
                        ) >> scan.current_bit & 1;
                        if (arithmetic) {
                            var fixed = arithmetic_coder.fixed_context;
                            try sink.coder.decision(&fixed, bit != 0);
                        } else try sink.bits(bit, 1);
                    },
                    .ac_first, .ac_refine => {
                        if (!arithmetic) unreachable;
                        try writeArithmeticAc(
                            &contexts,
                            sink,
                            ac_slot,
                            scan,
                            scan.spectral_start,
                            mode == .ac_refine,
                            block,
                        );
                    },
                    .predictive => unreachable,
                }
            }
        }
    }
    try sink.finish();
}

fn writeArithmeticAc(
    contexts: *arithmetic_models.Dct,
    output: *ArithmeticOutput,
    slot: u2,
    scan: ScanPlan.Scan,
    first: usize,
    comptime refinement: bool,
    block: *const QuantizedBlock,
) encode.AllocError!void {
    try contexts.writeAc(
        &output.coder,
        slot,
        output.conditioning.ac[slot],
        .{ .first = first, .end = @as(usize, scan.spectral_end) + 1, .point = scan.current_bit },
        refinement,
        block.coefficients[0..block.bandEnd()],
    );
}

fn predictiveDifference(
    plane: Plane,
    precision: u8,
    scan: ScanPlan.Scan,
    x: usize,
    y: usize,
    initial_row: usize,
) i32 {
    const point = scan.current_bit;
    const predicted: i32 = if (y == initial_row) if (x == 0) @as(
        i32,
        1,
    ) << @as(
        u5,
        @intCast(precision - @as(u8, point) - 1),
    ) else plane.sample(
        x - 1,
        y,
    ) >> point else if (x == 0) plane.sample(
        x,
        y - 1,
    ) >> point else PredictiveScanDecoder.predict(
        scan.predictor,
        plane.sample(x - 1, y) >> point,
        plane.sample(x, y - 1) >> point,
        plane.sample(x - 1, y - 1) >> point,
    );
    const value: i32 = plane.sample(x, y) >> point;
    return value - predicted;
}

inline fn writeDifference(sink: anytype, slot: u2, delta: i32) encode.AllocError!void {
    const difference: i16 = @truncate(delta);
    if (difference == -32768) return sink.symbol(.dc, slot, 16);
    try writeMagnitude(sink, .dc, slot, 0, difference);
}

fn category(value: u32) u5 {
    return @intCast(32 - @clz(value));
}

inline fn writeMagnitude(
    sink: anytype,
    kind: Kind,
    slot: u2,
    run: u8,
    signed: i32,
) encode.AllocError!void {
    const size = category(@abs(signed));
    if (size > 15) return error.InvalidSample;
    const mask = (@as(u16, 1) << @as(u4, @intCast(size))) - 1;
    const magnitude: u16 = @intCast(@abs(signed));
    const symbol = (run << 4) | @as(u8, size);
    try sink.amplitude(kind, slot, symbol, if (signed < 0) magnitude ^ mask else magnitude, size);
}

fn writeSequentialAc(sink: anytype, slot: u2, block: *const QuantizedBlock) encode.AllocError!void {
    var remaining = block.nonzero_ac;
    var previous: u8 = 0;
    while (remaining != 0) : (remaining &= remaining - 1) {
        const position: u6 = @intCast(@ctz(remaining));
        var zeroes = @as(u8, position) - previous - 1;
        while (zeroes >= 16) : (zeroes -= 16) try sink.symbol(.ac, slot, 0xf0);
        try writeMagnitude(sink, .ac, slot, zeroes, block.coefficients[position]);
        previous = position;
    }
    if (previous != 63) try sink.symbol(.ac, slot, 0);
}

const HuffmanProgression = struct {
    eob_run: u16 = 0,
    corrections: Corrections = .{},

    const Band = struct {
        first: u6,
        last: u6,
        point: u4,
        mask: u64,

        fn init(scan: ScanPlan.Scan) Band {
            const first: u6 = @intCast(scan.spectral_start);
            const last: u6 = @intCast(scan.spectral_end);
            return .{
                .first = first,
                .last = last,
                .point = scan.current_bit,
                .mask = (@as(
                    u64,
                    std.math.maxInt(u64),
                ) >> (63 - last)) & (@as(u64, std.math.maxInt(u64)) << first),
            };
        }

        fn classify(self: Band, block: *const QuantizedBlock, comptime refining: bool) Masks {
            if (!refining and self.point == 0) return .{ .active = block.nonzero_ac & self.mask };
            if ((std.simd.suggestVectorLength(i16) orelse 0) < 16) {
                // A short band needs only its leading vectors on narrower targets.
                const end = @min(@as(usize, self.last) + 1, block.bandEnd());
                if (end <= self.first) return .{};
                if (end <= 8) return self.classifyPrefix(block, refining, 8);
                if (end <= 16) return self.classifyPrefix(block, refining, 16);
                if (end <= 32) return self.classifyPrefix(block, refining, 32);
            }
            return self.classifyPrefix(block, refining, 64);
        }

        fn classifyPrefix(
            self: Band,
            block: *const QuantizedBlock,
            comptime refining: bool,
            comptime lanes: usize,
        ) Masks {
            const Coefficients = @Vector(lanes, i16);
            const Magnitudes = @Vector(lanes, u16);
            const Mask = @Int(.unsigned, lanes);
            const coefficients: Coefficients = block.coefficients[0..lanes].*;
            const reduced = @abs(coefficients) >> @as(@Vector(lanes, u4), @splat(self.point));
            if (!refining) {
                const nonzero: Mask = @bitCast(reduced != @as(Magnitudes, @splat(0)));
                return .{ .active = @as(u64, nonzero) & self.mask };
            }
            const ones: Magnitudes = @splat(1);
            const existing: Mask = @bitCast(reduced > ones);
            const fresh: Mask = @bitCast(reduced == ones);
            const corrections: Mask = @bitCast((reduced & ones) != @as(Magnitudes, @splat(0)));
            return .{
                .active = @as(u64, existing) & self.mask,
                .fresh = @as(u64, fresh) & self.mask,
                .corrections = corrections,
            };
        }

        const Masks = struct {
            // Nonzero coefficients on a first scan, or those already introduced on refinement.
            active: u64 = 0,
            fresh: u64 = 0,
            corrections: u64 = 0,
        };
    };

    // Correction bits for a pending EOB run are streamed in order after its run length.
    const Corrections = struct {
        const capacity = 4096;
        words: [capacity / 16]u16 = undefined,
        count: usize = 0,

        fn append(self: *Corrections, value: u64, count: u6) void {
            var left: u8 = count;
            while (left != 0) {
                const word = self.count / 16;
                const used = self.count % 16;
                const take: u5 = @intCast(@min(left, 16 - used));
                left -= take;
                const mask = (@as(u32, 1) << take) - 1;
                const chunk: u32 = @as(u32, @truncate(value >> @as(u6, @intCast(left)))) & mask;
                const prefix = if (used == 0) 0 else @as(u32, self.words[word]) << take;
                self.words[word] = @truncate(prefix | chunk);
                self.count += take;
            }
        }

        fn write(self: *const Corrections, sink: anytype) encode.AllocError!void {
            for (self.words[0 .. self.count / 16]) |word|
                try sink.bits(word, 16);
            const tail: u4 = @truncate(self.count);
            if (tail != 0) try sink.bits(self.words[self.count / 16], tail);
        }
    };

    fn flushEob(self: *HuffmanProgression, sink: anytype, slot: u2) encode.AllocError!void {
        if (self.eob_run == 0) return;
        const rank = category(self.eob_run) - 1;
        const base = @as(u16, 1) << @as(u4, @intCast(rank));
        try sink.amplitude(.ac, slot, @as(u8, rank) << 4, self.eob_run - base, rank);
        if (@TypeOf(
            sink,
        ) != *HuffmanHistogram and @TypeOf(sink) != *AcSample) try self.corrections.write(sink);
        self.eob_run = 0;
        self.corrections.count = 0;
    }

    fn deferEob(self: *HuffmanProgression, sink: anytype, slot: u2) encode.AllocError!void {
        self.eob_run += 1;
        if (self.eob_run == 32767) try self.flushEob(sink, slot);
    }

    fn acFirst(
        self: *HuffmanProgression,
        sink: anytype,
        slot: u2,
        band: Band,
        block: *const QuantizedBlock,
    ) encode.AllocError!void {
        var remaining = band.classify(block, false).active;
        if (remaining != 0) try self.flushEob(sink, slot);
        var previous: u6 = band.first - 1;
        while (remaining != 0) : (remaining &= remaining - 1) {
            const position: u6 = @intCast(@ctz(remaining));
            var zeroes = @as(u8, position) - previous - 1;
            while (zeroes >= 16) : (zeroes -= 16) try sink.symbol(.ac, slot, 0xf0);
            const value = block.coefficients[position];
            const magnitude: i32 = @abs(value) >> band.point;
            try writeMagnitude(sink, .ac, slot, zeroes, if (value < 0) -magnitude else magnitude);
            previous = position;
        }
        if (previous != band.last) try self.deferEob(sink, slot);
    }

    fn acRefine(
        self: *HuffmanProgression,
        sink: anytype,
        slot: u2,
        band: Band,
        block: *const QuantizedBlock,
    ) encode.AllocError!void {
        const masks = band.classify(block, true);
        var fresh = masks.fresh;
        const existing = masks.active;
        const odd = masks.corrections;
        const end = @as(usize, band.last) + 1;
        const present = @min(end, @max(band.first, block.bandEnd()));
        const width = present - band.first;
        if (fresh != 0 or self.corrections.count + width > Corrections.capacity) try self.flushEob(
            sink,
            slot,
        );

        var next: usize = band.first;
        while (fresh != 0) : (fresh &= fresh - 1) {
            const position: u6 = @intCast(@ctz(fresh));
            const prefix = (@as(u64, 1) << position) - 1;
            var between = prefix & (@as(u64, std.math.maxInt(u64)) << @as(u6, @intCast(next)));
            var zeroes = between & ~existing;
            // A zero run carries only the correction bits preceding its sixteenth zero.
            while (@popCount(zeroes) >= 16) {
                var first_run = zeroes;
                for (0..15) |_| first_run &= first_run - 1;
                const last_zero: u6 = @intCast(@ctz(first_run));
                const run = (@as(u64, 2) << last_zero) - 1;
                try sink.symbol(.ac, slot, 0xf0);
                try writeCorrections(sink, between & existing & run, odd);
                between &= ~run;
                zeroes &= ~run;
            }
            try sink.amplitude(
                .ac,
                slot,
                (@as(u8, @popCount(zeroes)) << 4) | 1,
                @intFromBool(block.coefficients[position] > 0),
                1,
            );
            try writeCorrections(sink, between & existing, odd);
            next = @as(usize, position) + 1;
        }

        if (next != end) {
            const tail = existing & (@as(u64, std.math.maxInt(u64)) << @as(u6, @intCast(next)));
            if (@TypeOf(sink) == *HuffmanHistogram) {
                self.corrections.count += @popCount(tail);
            } else {
                self.corrections.append(packCorrections(tail, odd), @intCast(@popCount(tail)));
            }
            try self.deferEob(sink, slot);
        }
    }

    fn packCorrections(positions: u64, odd: u64) u64 {
        var mask = positions;
        var bits: u64 = 0;
        while (mask != 0) : (mask &= mask - 1) bits = (bits << 1) | @intFromBool(
            (mask & (0 -% mask)) & odd != 0,
        );
        return bits;
    }

    fn writeCorrections(sink: anytype, positions: u64, odd: u64) encode.AllocError!void {
        if (@TypeOf(sink) == *HuffmanHistogram or positions == 0) return;
        const bits = packCorrections(positions, odd);
        var count: u6 = @intCast(@popCount(positions));
        while (count > 16) {
            count -= 16;
            try sink.bits(@truncate(bits >> count), 16);
        }
        const mask = (@as(u32, 1) << @as(u5, @intCast(count))) - 1;
        try sink.bits(@truncate(bits & mask), @intCast(count));
    }
};

test "progressive refinement splits correction bits at zero runs and defers its tail" {
    const Trace = struct {
        const Event = struct { code: ?u8 = null, value: u16 = 0, count: u5 = 0 };

        events: [8]Event = undefined,
        len: usize = 0,

        fn add(self: *@This(), event: Event) void {
            self.events[self.len] = event;
            self.len += 1;
        }

        fn symbol(self: *@This(), _: Kind, _: u2, code: u8) encode.Error!void {
            self.add(.{ .code = code });
        }

        fn amplitude(
            self: *@This(),
            _: Kind,
            _: u2,
            code: u8,
            value: u16,
            count: u5,
        ) encode.Error!void {
            self.add(.{ .code = code, .value = value, .count = count });
        }

        fn bits(self: *@This(), value: u16, count: u5) encode.Error!void {
            self.add(.{ .value = value, .count = count });
        }
    };

    var block: QuantizedBlock = .{
        .coefficients = @splat(0),
        .nonzero_ac = (1 << 3) | (1 << 21) | (1 << 38) | (1 << 50),
    };
    block.coefficients[3] = -6;
    block.coefficients[21] = -4;
    block.coefficients[38] = -2;
    block.coefficients[50] = 6;
    const band = HuffmanProgression.Band.init(.{
        .count = 1,
        .spectral_start = 3,
        .spectral_end = 63,
        .current_bit = 1,
        .previous_bit = 2,
        .restart_interval = 0,
    });
    var trace: Trace = .{};
    var progression: HuffmanProgression = .{};
    try progression.acRefine(&trace, 0, band, &block);
    try std.testing.expectEqual(5, trace.len);
    try std.testing.expectEqual(1, progression.eob_run);
    try progression.flushEob(&trace, 0);
    const expected = [_]Trace.Event{
        .{ .code = 0xf0 },
        .{ .value = 1, .count = 1 },
        .{ .code = 0xf0 },
        .{ .value = 0, .count = 1 },
        .{ .code = 0x11, .value = 0, .count = 1 },
        .{ .code = 0 },
        .{ .value = 1, .count = 1 },
    };
    try std.testing.expectEqualSlices(Trace.Event, &expected, trace.events[0..trace.len]);
}
