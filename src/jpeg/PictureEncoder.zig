//! Admits scan order and tables, then writes one complete JPEG. Prepared and multi-pass encoding
//! retain quantized blocks. Single-scan owned arithmetic encoding transforms blocks during output.

const std = @import("std");
const ArithmeticConditioning = @import("ArithmeticConditioning.zig");
const byte_ranges = @import("../common/byte_ranges.zig");
const dct = @import("dct.zig");
const encode = @import("encode.zig");
const FrameDeclaration = @import("FrameDeclaration.zig");
const HuffmanCodebook = @import("HuffmanCodebook.zig");
const ImageInput = @import("ImageInput.zig");
const PictureWriter = @import("PictureWriter.zig");
const ProgressiveHuffmanTables = @import("ProgressiveHuffmanTables.zig");
const ScanEncoder = @import("ScanEncoder.zig");
const ScanPlan = @import("ScanPlan.zig");
const Source = @import("Source.zig");
const PictureEncoder = @This();

/// Admitted planes and owned quantized blocks. Use `deinit` to release them.
encoder: ScanEncoder,
/// Validated scan order and restart policy.
scans: ScanPlan,
/// Quantizers copied at preparation, in wire destination order.
quantizers: [4]?dct.Quantization,
/// Entropy definitions copied or built at preparation.
entropy: EntropyTables,
/// Borrowed metadata emitted before the frame.
metadata: encode.Metadata,

const EntropyTables = union(enum) { huffman: HuffmanTables, arithmetic: ArithmeticConditioning };

const HuffmanTables = struct {
    initial: HuffmanCodebook.Tables = @splat(@splat(null)),
    progressive: ProgressiveHuffmanTables = .{},
};

pub const Output = enum { owned, prepared };

pub fn init(
    allocator: std.mem.Allocator,
    image: ImageInput,
    options: encode.Options,
    output: Output,
) encode.AllocError!PictureEncoder {
    if (image.components.len == 0 or image.components.len > 4) return error.InvalidImage;
    const process = try selectProcess(image, options.coding, options.entropy == .arithmetic);
    const ac_rounding = switch (options.coding) {
        .dct => |coding| coding.ac_rounding,
        .predictive => .nearest,
    };
    var encoder = try ScanEncoder.init(image, process, options.limits, ac_rounding);
    var scans = try ScanPlan.init(&encoder.layout, options);
    var metadata_count = PictureWriter.counting(options.limits.maximum_metadata_bytes);
    metadata_count.metadata(image, options.metadata) catch |err| switch (err) {
        error.OutputBudgetExceeded => return error.MetadataLimitExceeded,
        error.InvalidMetadata => return error.InvalidMetadata,
        error.OutOfMemory => unreachable,
    };
    const quantizers = try admitQuantizers(image, options.coding);
    if (output == .owned and process == .arithmetic_sequential and scans.count == 1) {
        try encoder.validateSamples();
    } else {
        try encoder.prepare(allocator, &quantizers, options.limits);
    }
    errdefer allocator.free(encoder.blocks);
    const automatic_progression = process == .progressive and options.coding.dct.scans ==
        .automatic;
    const room_for_scan = scans.count < options.limits.maximum_scans;
    if (automatic_progression and room_for_scan and options.entropy.huffman == .optimized) {
        const endings = encoder.bandEnds();
        const sparse = scans.sparseAcSplits(&endings);
        var splits = sparse;
        try encoder.chooseAcSplits(&splits, &endings, scans.restart_interval);
        const selected = scans.withAcSplits(splits, &encoder.layout, options.limits);
        scans = if (selected.coding == .spectral_split) selected else scans.withAcSplits(
            sparse,
            &encoder.layout,
            options.limits,
        );
    }

    var picture: PictureEncoder = .{
        .encoder = encoder,
        .scans = scans,
        .quantizers = quantizers,
        .entropy = switch (options.entropy) {
            .huffman => .{ .huffman = .{} },
            .arithmetic => |tables| .{ .arithmetic = tables },
        },
        .metadata = options.metadata,
    };
    switch (options.entropy) {
        .huffman => |policy| try picture.prepareHuffman(
            allocator,
            policy,
            options.limits.maximum_scratch_bytes,
        ),
        .arithmetic => |tables| {
            for (
                tables.dc,
            ) |bounds| if (bounds.lower > bounds.upper) return error.InvalidConditioning;
            for (tables.ac) |limit| if (limit == 0) return error.InvalidConditioning;
        },
    }

    return picture;
}

/// Releases any retained coefficients and progressive table updates.
pub fn deinit(self: *PictureEncoder, allocator: std.mem.Allocator) void {
    if (self.entropy == .huffman) self.entropy.huffman.progressive.deinit(allocator);
    allocator.free(self.encoder.blocks);
    self.* = undefined;
}

pub fn overlaps(self: *const PictureEncoder, destination: []const u8) bool {
    if (self.entropy == .huffman and byte_ranges.overlaps(
        std.mem.sliceAsBytes(self.entropy.huffman.progressive.storage),
        destination,
    )) return true;
    if (byte_ranges.overlaps(
        std.mem.sliceAsBytes(self.encoder.blocks),
        destination,
    ) or byte_ranges.overlaps(
        std.mem.sliceAsBytes(self.encoder.image.components),
        destination,
    ) or self.scans.overlaps(
        destination,
    ) or PictureWriter.metadataOverlaps(self.metadata, destination)) return true;
    for (self.encoder.image.components) |component| {
        const storage = switch (component.samples) {
            inline else => |samples| std.mem.sliceAsBytes(samples),
        };
        if (byte_ranges.overlaps(storage, destination)) return true;
    }
    return false;
}

fn selectProcess(
    image: ImageInput,
    coding: encode.Options.Coding,
    arithmetic: bool,
) encode.Error!Source.Process {
    return switch (coding) {
        .predictive => if (arithmetic) .arithmetic_lossless else .lossless,
        .dct => |options| switch (options.process) {
            .extended_sequential,
            => if (arithmetic) .arithmetic_sequential else .extended_sequential,
            .progressive => if (arithmetic) .arithmetic_progressive else .progressive,
            .automatic, .baseline => {
                if (arithmetic) {
                    if (options.process == .baseline) return error.InvalidImage;
                    return .arithmetic_sequential;
                }
                var fits = image.precision == 8;
                for (image.components) |component| {
                    fits = fits and component.dc_table <= 1 and component.ac_table <= 1;
                }
                if (fits) return .baseline;
                if (options.process == .baseline) return error.InvalidImage;
                return .extended_sequential;
            },
        },
    };
}

fn admitQuantizers(
    image: ImageInput,
    coding: encode.Options.Coding,
) encode.Error![4]?dct.Quantization {
    var selected: [4]?dct.Quantization = @splat(null);
    if (coding != .dct) return selected;
    const all = coding.dct.quantization_tables;
    if (all.len == 0 or all.len > 4) return error.InvalidQuantization;
    for (image.components) |component| {
        const slot = component.quantization_table;
        if (selected[slot] != null) continue;
        if (slot >= all.len) return error.InvalidQuantization;
        for (all[slot]) |value| {
            if (value == 0 or (image.precision == 8 and value > 255))
                return error.InvalidQuantization;
        }
        selected[slot] = all[slot];
    }
    return selected;
}

fn prepareHuffman(
    self: *PictureEncoder,
    allocator: std.mem.Allocator,
    policy: encode.Huffman,
    scratch_limit: usize,
) encode.AllocError!void {
    const process = self.encoder.layout.process;
    const tables = &self.entropy.huffman.initial;
    switch (policy) {
        .optimized => try self.optimizeHuffman(allocator, scratch_limit),
        .custom => |definitions| {
            for (0..self.scans.count) |index| {
                const scan = try self.scans.get(index);
                const dc = scan.spectral_start == 0 and scan.previous_bit == 0;
                const ac = process != .lossless and scan.spectral_end != 0;
                for (scan.selections[0..scan.count]) |selection| {
                    const component = self.encoder.image.components[selection.component];
                    if (dc and tables[0][component.dc_table] == null) {
                        const definition = definitions.dc[component.dc_table] orelse
                            return error.MissingHuffmanSymbol;
                        tables[0][component.dc_table] = try self.customCodebook(definition, .dc);
                    }
                    if (ac and tables[1][component.ac_table] == null) {
                        const definition = definitions.ac[component.ac_table] orelse
                            return error.MissingHuffmanSymbol;
                        tables[1][component.ac_table] = try self.customCodebook(definition, .ac);
                    }
                }
            }
        },
    }
}

fn optimizeHuffman(
    self: *PictureEncoder,
    allocator: std.mem.Allocator,
    scratch_limit: usize,
) encode.AllocError!void {
    const tables = &self.entropy.huffman;
    if (self.encoder.layout.process == .progressive) {
        if (try ProgressiveHuffmanTables.prepare(
            allocator,
            &self.encoder,
            self.scans,
            scratch_limit,
            &tables.initial,
        )) |progressive| {
            tables.progressive = progressive;
            return;
        }
    }
    var histogram: ScanEncoder.HuffmanHistogram = .{};
    for (0..self.scans.count) |index|
        try self.encoder.write(try self.scans.get(index), &histogram);
    for (&tables.initial, &histogram.frequencies) |*slots, *frequencies| {
        for (
            slots,
            frequencies,
        ) |*slot, *frequency| slot.* = try HuffmanCodebook.optimizedIfUsed(frequency);
    }
}

fn customCodebook(
    self: *const PictureEncoder,
    definition: encode.HuffmanDefinition,
    kind: HuffmanCodebook.Kind,
) encode.Error!HuffmanCodebook {
    const table = try HuffmanCodebook.init(definition);
    const layout = &self.encoder.layout;
    for (table.definition.symbols[0..table.symbol_count]) |symbol| {
        switch (kind) {
            .dc => if (symbol > (if (layout.process == .lossless) @as(
                u8,
                16,
            ) else layout.precision + 3)) return error.InvalidHuffmanTable,
            .ac => {
                const category = symbol & 15;
                if (category > layout.precision + 2 or (category == 0 and layout.process !=
                    .progressive and symbol != 0 and symbol != 0xf0))
                    return error.InvalidHuffmanTable;
            },
        }
    }
    return table;
}

pub fn write(self: *const PictureEncoder, writer: *PictureWriter) encode.AllocError!void {
    const image = self.encoder.image;
    const process = self.encoder.layout.process;
    try writer.marker(0xd8);
    try writer.metadata(image, self.metadata);
    try self.writeQuantizers(writer);
    try self.writeFrame(writer);
    const predictive = FrameDeclaration.isLossless(process);
    var active: HuffmanCodebook.References = undefined;
    var updates: []const ProgressiveHuffmanTables.Update = &.{};
    switch (self.entropy) {
        .huffman => |*tables| {
            try writeHuffman(writer, &tables.initial);
            active = HuffmanCodebook.references(&tables.initial);
            updates = tables.progressive.updates();
        },
        .arithmetic => |tables| try self.writeConditioning(writer, tables, predictive),
    }

    var interval: u16 = 0;
    for (0..self.scans.count) |index| {
        const scan = try self.scans.get(index);
        if (scan.restart_interval != interval) {
            interval = scan.restart_interval;
            try writer.segment(0xdd, 2);
            try writer.write(&.{ @intCast(interval >> 8), @truncate(interval) });
        }
        if (updates.len != 0 and updates[0].scan_index == index) {
            const update = &updates[0];
            try writer.segment(0xc4, update.table.definitionSize());
            try writeHuffmanDefinition(writer, &update.table, 0x10 | @as(u8, update.destination));
            active[1][update.destination] = &update.table;
            updates = updates[1..];
        }
        try self.writeScanHeader(writer, scan, predictive);
        switch (self.entropy) {
            .huffman => try self.encoder.write(
                scan,
                ScanEncoder.HuffmanOutput{ .picture = writer, .tables = &active },
            ),
            .arithmetic => |tables| {
                var output: ScanEncoder.ArithmeticOutput = .{
                    .coder = .{ .writer = writer },
                    .conditioning = tables,
                };
                if (process == .arithmetic_sequential and self.encoder.blocks.len == 0) {
                    try self.encoder.writeSequentialArithmetic(scan, &output, &self.quantizers);
                } else {
                    try self.encoder.write(scan, &output);
                }
            },
        }
    }
    try writer.marker(0xd9);
}

fn writeQuantizers(self: *const PictureEncoder, writer: *PictureWriter) encode.AllocError!void {
    const wide = self.encoder.image.precision > 8;
    const length: usize = if (wide) 129 else 65;
    var payload: usize = 0;
    for (&self.quantizers) |*selected| {
        if (selected.* != null) payload += length;
    }
    if (payload == 0) return;
    try writer.segment(0xdb, payload);
    for (&self.quantizers, 0..) |*selected, slot| {
        const table = if (selected.*) |*values| values else continue;
        var bytes: [129]u8 = undefined;
        bytes[0] = @as(u8, @intCast(slot)) | (if (wide) @as(u8, 0x10) else 0);
        for (dct.zigzag, 0..) |index, order| {
            const value = table[index];
            if (wide) {
                std.mem.writeInt(u16, bytes[1 + 2 * order ..][0..2], value, .big);
            } else bytes[1 + order] = @intCast(value);
        }
        try writer.write(bytes[0..length]);
    }
}

fn writeFrame(self: *const PictureEncoder, writer: *PictureWriter) encode.AllocError!void {
    const image = self.encoder.image;
    const process = self.encoder.layout.process;
    try writer.segment(@backingInt(process), 6 + image.components.len * 3);
    try writer.write(&.{
        image.precision,
        @intCast(image.height >> 8),
        @truncate(image.height),
        @intCast(image.width >> 8),
        @truncate(image.width),
        @intCast(image.components.len),
    });
    for (image.components) |component|
        try writer.write(&.{
            component.id,
            (component.horizontal_sampling << 4) | component.vertical_sampling,
            if (FrameDeclaration.isLossless(process)) 0 else component.quantization_table,
        });
}

fn writeHuffman(
    writer: *PictureWriter,
    tables: *const HuffmanCodebook.Tables,
) encode.AllocError!void {
    var length: usize = 0;
    for (tables) |*slots| {
        for (slots) |*slot| {
            if (slot.*) |*table| length += table.definitionSize();
        }
    }
    try writer.segment(0xc4, length);
    for (tables, 0..) |*slots, class| {
        for (slots, 0..) |*slot, destination| {
            const table = if (slot.*) |*current| current else continue;
            try writeHuffmanDefinition(writer, table, @intCast((class << 4) | destination));
        }
    }
}

fn writeHuffmanDefinition(
    writer: *PictureWriter,
    table: *const HuffmanCodebook,
    selector: u8,
) encode.AllocError!void {
    try writer.byte(selector);
    try writer.write(&table.definition.counts);
    try writer.write(table.definition.symbols[0..table.symbol_count]);
}

fn writeConditioning(
    self: *const PictureEncoder,
    writer: *PictureWriter,
    tables: ArithmeticConditioning,
    predictive: bool,
) encode.AllocError!void {
    var used_dc: u4 = 0;
    var used_ac: u4 = 0;
    for (self.encoder.image.components) |component| {
        used_dc |= @as(u4, 1) << component.dc_table;
        if (!predictive) used_ac |= @as(u4, 1) << component.ac_table;
    }
    const defaults: ArithmeticConditioning = .{};
    var records: [16]u8 = undefined;
    var length: usize = 0;
    for (0..4) |slot| {
        const mask = @as(u4, 1) << @as(u2, @intCast(slot));
        const bounds = tables.dc[slot];
        if ((used_dc & mask) != 0 and (bounds.lower != defaults.dc[slot].lower or bounds.upper !=
            defaults.dc[slot].upper))
        {
            records[length..][0..2].* = .{
                @intCast(slot),
                (@as(u8, bounds.upper) << 4) | bounds.lower,
            };
            length += 2;
        }
        if ((used_ac & mask) != 0 and tables.ac[slot] != defaults.ac[slot]) {
            records[length..][0..2].* = .{ @intCast(0x10 + slot), tables.ac[slot] };
            length += 2;
        }
    }
    if (length == 0) return;
    try writer.segment(0xcc, length);
    try writer.write(records[0..length]);
}

fn writeScanHeader(
    self: *const PictureEncoder,
    writer: *PictureWriter,
    scan: ScanPlan.Scan,
    predictive: bool,
) encode.AllocError!void {
    try writer.segment(0xda, 4 + 2 * @as(usize, scan.count));
    try writer.byte(scan.count);
    const progressive = FrameDeclaration.isProgressive(self.encoder.layout.process);
    for (scan.selections[0..scan.count]) |selection| {
        const component = self.encoder.image.components[selection.component];
        const dc = if (!progressive or (scan.spectral_start == 0 and scan.previous_bit == 0))
            component.dc_table
        else
            0;
        const ac = if (predictive or (progressive and scan.spectral_end == 0)) 0 else component
            .ac_table;
        try writer.write(&.{ component.id, (@as(u8, dc) << 4) | ac });
    }
    try writer.write(&.{
        if (predictive) scan.predictor else scan.spectral_start,
        if (predictive) 0 else scan.spectral_end,
        (@as(u8, scan.previous_bit) << 4) | scan.current_bit,
    });
}
