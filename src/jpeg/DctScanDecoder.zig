//! Decodes the frequency blocks of one DCT scan. Each component predicts DC from its previous
//! block. Progressive scans add a new band or refine earlier bits. Huffman coding can group several
//! blocks in an end-of-band run. Arithmetic coding makes decisions within each block.

const std = @import("std");
const builtin = @import("builtin");
const ArithmeticConditioning = @import("ArithmeticConditioning.zig");
const arithmetic_coder = @import("arithmetic_coder.zig");
const arithmetic_models = @import("arithmetic_models.zig");
const CodingTables = @import("CodingTables.zig");
const dct = @import("dct.zig");
const EntropyReader = @import("EntropyReader.zig");
const FrameDeclaration = @import("FrameDeclaration.zig");
const FrameLayout = @import("FrameLayout.zig");
const HuffmanTable = @import("HuffmanTable.zig");
const SequentialBlocks = @import("SequentialBlocks.zig");
const Source = @import("Source.zig");
const DctScanDecoder = @This();

header: Header,
reader: EntropyReader,
precision: u8,
restart_interval: u16,
state: State,

/// State restored with the entropy cursor at a replay boundary.
pub const State = struct {
    /// Remaining minimum coded units before the next restart marker.
    mcus_until_restart: u16,
    restart_index: u3 = 0,
    /// Previous DC value in frame component order.
    dc_predictors: [4]i32 = @splat(0),
    /// Blocks still covered by a progressive end-of-band run.
    eob_blocks: u32 = 0,
};

/// Entropy position and predictors within this scan. Input and tables belong to the scan.
pub const Checkpoint = struct { offset: usize, bits: u64, bit_count: u6, state: State };

pub fn checkpoint(self: *const DctScanDecoder) Checkpoint {
    return .{
        .offset = self.reader.offset,
        .bits = self.reader.bits,
        .bit_count = self.reader.bit_count,
        .state = self.state,
    };
}

pub fn restore(self: *DctScanDecoder, position: Checkpoint) void {
    self.reader.offset = position.offset;
    self.reader.bits = position.bits;
    self.reader.bit_count = position.bit_count;
    self.state = position.state;
}

/// The start and end of an accepted interval in this sequential scan.
pub const AcceptedSpan = struct {
    start: Checkpoint,
    end: Checkpoint,

    /// Consumes identical entropy with the same starting DC predictors. A miss keeps the reader and
    /// predictors in their original position. Both positions come from this scan.
    pub fn consumeIfMatching(self: AcceptedSpan, scan: *DctScanDecoder) bool {
        std.debug.assert(scan.restart_interval == 0 and scan.header.mode == .sequential);
        if (!std.mem.eql(
            i32,
            &scan.state.dc_predictors,
            &self.start.state.dc_predictors,
        )) return false;
        const input = scan.reader.bytes;
        var previous: EntropyReader = .{
            .bytes = input,
            .offset = self.start.offset,
            .bits = self.start.bits,
            .bit_count = self.start.bit_count,
        };
        var candidate = scan.reader;
        // Compare half of the ordinary 48-bit refill at a time. Check the first bits before
        // counting escapes in the accepted span.
        const compare_bits = 24;
        const first_bits = previous.read(compare_bits) catch return false;
        if (first_bits != (candidate.read(compare_bits) catch return false)) return false;

        const raw = input[self.start.offset..self.end.offset];
        const unstuffed = raw.len - std.mem.count(u8, raw, &.{0xff});
        // The reader consumes a stuffed zero together with each FF and stops before a marker.
        const raw_bits = std.math.mul(usize, unstuffed, 8) catch return false;
        const buffered = std.math.add(usize, raw_bits, self.start.bit_count) catch return false;
        const bit_count = buffered - self.end.bit_count;
        if (bit_count < compare_bits) return false;
        var remaining = bit_count - compare_bits;
        while (remaining >= compare_bits) : (remaining -= compare_bits) {
            const expected = previous.read(compare_bits) catch return false;
            if (expected != (candidate.read(compare_bits) catch return false)) return false;
        }
        if (remaining != 0) {
            const end: u5 = @intCast(remaining);
            const expected = previous.read(end) catch return false;
            if (expected != (candidate.read(end) catch return false)) return false;
        }
        scan.reader = candidate;
        scan.state = self.end.state;
        return true;
    }
};

/// Recognizes two successive DC-only blocks from a short buffered prefix.
pub const DcOnlyPairLookup = struct {
    pub const lookahead_bits = 8;

    entries: [1 << lookahead_bits]Entry,

    const Entry = packed struct(u32) {
        span: u8 = 0,
        first: i8 = 0,
        second: i8 = 0,
        padding: u8 = 0,
    };

    pub fn prepare(self: *DcOnlyPairLookup, first: Selection, second: Selection) void {
        for (&self.entries, 0..) |*entry, index| {
            entry.* = .{};
            const bits = @as(u64, index) << (64 - lookahead_bits);
            const a = dcOnlyPrefix(first, bits, lookahead_bits) orelse continue;
            const b = dcOnlyPrefix(second, bits << a.span, lookahead_bits - a.span) orelse continue;
            entry.* = .{ .span = @as(u8, a.span) + b.span, .first = a.value, .second = b.value };
        }
    }

    fn dcOnlyPrefix(
        selection: Selection,
        bits: u64,
        available: u8,
    ) ?struct { span: u6, value: i8 } {
        const dc = selection.dc.?.prefix(bits);
        const end = selection.ac.?.zero_code;
        const span = @as(u8, dc.combined_bits) + end.length;
        if (dc.combined_bits == 0 or end.length == 0 or span > available) return null;
        if ((bits << dc.combined_bits) & end.mask != end.bits) return null;
        // The DC prefix and end code use at least one bit each, leaving at most six amplitude bits.
        return .{ .span = @intCast(span), .value = @intCast(dc.dcDifference()) };
    }

    /// Advances both predictors on a match. The two blocks belong to distinct components.
    pub inline fn consume(
        self: *const DcOnlyPairLookup,
        scan: *DctScanDecoder,
        first: u8,
        second: u8,
    ) Error!bool {
        std.debug.assert(first != second);
        if (scan.reader.bit_count < lookahead_bits) return false;
        const index: usize = @intCast(scan.reader.bits >> (64 - lookahead_bits));
        const entry = self.entries[index];
        if (entry.span == 0) return false;
        const predictors = &scan.state.dc_predictors;
        const a = std.math.cast(
            i16,
            predictors[first] + entry.first,
        ) orelse return error.InvalidJpeg;
        const b = std.math.cast(
            i16,
            predictors[second] + entry.second,
        ) orelse return error.InvalidJpeg;
        predictors[first] = a;
        predictors[second] = b;
        scan.reader.consume(@intCast(entry.span));
        return true;
    }
};

/// Builds a lookahead for long runs of validation without coefficient storage.
pub const Validation = struct {
    lookups: [4]HuffmanTable.ValidationLookup = undefined,
    ready: bool = false,
    buffered_blocks: bool = false,

    pub fn prepare(
        self: *Validation,
        scan: *const DctScanDecoder,
        block_count: usize,
        split_scan: bool,
    ) void {
        // A scan split between retained samples and replay benefits from the lookup on a shorter
        // run.
        const prefixes = 1 << HuffmanTable.ValidationLookup.lookahead_bits;
        const minimum_blocks: usize = if (split_scan) prefixes / 2 else prefixes;
        if (self.ready or block_count < minimum_blocks) return;
        var seen: u4 = 0;
        for (scan.header.selections[0..scan.header.count]) |selection| {
            const bit = @as(u4, 1) << selection.ac_slot;
            if (seen & bit != 0) continue;
            self.lookups[selection.ac_slot] = HuffmanTable.ValidationLookup.init(selection.ac.?);
            seen |= bit;
        }
        self.ready = true;
        // Short blocks often finish through ordinary word refills. The unread span gives a
        // conservative estimate even when markers and tables follow the scan.
        const coded_bytes = scan.reader.bytes.len - scan.reader.offset;
        self.buffered_blocks = coded_bytes / block_count < 10;
    }

    pub inline fn lookup(
        self: *const Validation,
        ac_slot: u2,
    ) ?*const HuffmanTable.ValidationLookup {
        return if (self.ready) &self.lookups[ac_slot] else null;
    }
};

pub const Error = CodingTables.Error || EntropyReader.Error;

/// Builds the prefix for consecutive blocks with unchanged DC predictors and no AC coefficients.
pub fn repeatedDcPrefix(
    self: *const DctScanDecoder,
    units: []const FrameLayout.ScanGrid.Unit,
) ?EntropyReader.Prefix {
    std.debug.assert(
        self.header.mode == .sequential and self.precision == 8 and !self.header.differential,
    );
    std.debug.assert(units.len != 0);
    var bits: u64 = 0;
    var length: u6 = 0;
    for (units) |unit| {
        const selection = self.header.selections[unit.selection];
        const dc = selection.dc.?.zero_code;
        const ac = selection.ac.?.zero_code;
        if (dc.length == 0 or ac.length == 0) return null;
        if (length + dc.length + ac.length > EntropyReader.Prefix.maximum_length) return null;
        bits |= dc.bits >> length;
        length += dc.length;
        bits |= ac.bits >> length;
        length += ac.length;
    }
    return .init(bits, length);
}

pub const Selection = struct {
    component: u8,
    dc: ?*const HuffmanTable,
    ac: ?*const HuffmanTable,
    dc_slot: u2,
    ac_slot: u2,
};

pub const Header = struct {
    selections: [4]Selection = undefined,
    count: u8,
    spectral_start: u8,
    spectral_end: u8,
    previous_bit: u4,
    current_bit: u4,
    mode: Mode,
    differential: bool,

    const Mode = enum { sequential, dc_first, dc_refine, ac_first, ac_refine };

    pub fn parse(
        process: Source.Process,
        component_records: []const u8,
        tables: *CodingTables,
        payload: []const u8,
    ) Error!Header {
        // FrameDeclaration already checks the selector order and payload extents.
        const count = payload[0];
        const parameters = payload[1 + 2 * @as(usize, count) ..][0..3];
        const first = parameters[0];
        const last = parameters[1];
        const high: u4 = @truncate(parameters[2] >> 4);
        const low: u4 = @truncate(parameters[2]);
        const mode: Mode = if (!FrameDeclaration.isProgressive(process)) sequential: {
            if (first != 0 or last != 63 or high != 0 or low != 0) return error.InvalidJpeg;
            break :sequential .sequential;
        } else progressive: {
            if (first > last or last > 63 or low > 13 or high > 13 or (high != 0 and high != low +
                1)) return error.InvalidJpeg;
            if (first == 0) {
                if (last != 0) return error.InvalidJpeg;
                break :progressive if (high == 0) .dc_first else .dc_refine;
            }
            if (count != 1) return error.InvalidJpeg;
            break :progressive if (high == 0) .ac_first else .ac_refine;
        };
        var header: Header = .{
            .count = count,
            .spectral_start = first,
            .spectral_end = last,
            .previous_bit = high,
            .current_bit = low,
            .mode = mode,
            .differential = FrameDeclaration.isDifferential(process),
        };
        const huffman = !FrameDeclaration.isArithmetic(process);
        var component_index: u8 = 0;
        for (header.selections[0..count], 0..) |*selection, index| {
            const id = payload[1 + 2 * index];
            while (FrameDeclaration.componentAt(
                component_records,
                component_index,
            ).?.id != id) component_index += 1;
            const selectors = payload[2 + 2 * index];
            const dc_id = selectors >> 4;
            const ac_id = selectors & 15;
            if (process == .baseline and (dc_id > 1 or ac_id > 1)) return error.InvalidJpeg;
            selection.* = .{
                .component = component_index,
                .dc = if (huffman and (mode == .sequential or mode == .dc_first)) try tables.dc(
                    dc_id,
                ) else null,
                .ac = if (huffman and (mode == .sequential or mode == .ac_first or mode ==
                    .ac_refine)) try tables.ac(
                    ac_id,
                ) else null,
                .dc_slot = @intCast(dc_id),
                .ac_slot = @intCast(ac_id),
            };
        }
        return header;
    }
};

pub fn init(
    header: Header,
    bytes: []const u8,
    entropy_offset: usize,
    precision: u8,
    restart_interval: u16,
) DctScanDecoder {
    return .{
        .header = header,
        .reader = .{ .bytes = bytes, .offset = entropy_offset },
        .precision = precision,
        .restart_interval = restart_interval,
        .state = .{ .mcus_until_restart = restart_interval },
    };
}

pub inline fn beginMcu(self: *DctScanDecoder) Error!void {
    if (self.restart_interval == 0) return;
    if (self.state.mcus_until_restart == 0) try self.restart();
    self.state.mcus_until_restart -= 1;
}

fn restart(self: *DctScanDecoder) Error!void {
    if (self.state.eob_blocks != 0) return error.InvalidJpeg;
    try self.reader.restart(self.state.restart_index);
    self.state.restart_index +%= 1;
    self.state.mcus_until_restart = self.restart_interval;
    self.state.dc_predictors = @splat(0);
}

pub fn finish(self: *DctScanDecoder) Error!usize {
    if (self.state.eob_blocks != 0) return error.InvalidJpeg;
    return self.reader.scanEnd();
}

/// Reads a sequential block in natural order and returns its exclusive zigzag bound. A bound of one
/// initializes only DC. Progressive scans update a retained zigzag-ordered block and return null.
pub fn readBlock(self: *DctScanDecoder, selection: Selection, coefficients: *dct.Block) Error!?u7 {
    switch (self.header.mode) {
        .sequential => {
            coefficients[0] = try self.readDc(selection);
            return try self.readSequentialAc(
                selection.ac.?,
                coefficients,
                null,
                null,
                false,
                .natural,
            );
        },
        .dc_first => coefficients[0] = try self.readDc(selection),
        .dc_refine => {
            const bit: i16 = @intCast(try self.reader.read(1));
            coefficients[0] |= bit << self.header.current_bit;
        },
        .ac_first => _ = try self.readAcBand(
            selection.ac.?,
            self.header.spectral_start,
            .progressive,
            coefficients,
            .natural,
        ),
        .ac_refine => try self.refineAcBand(selection.ac.?, coefficients),
    }
    return null;
}

/// Reads a non-differential eight-bit sequential block in the requested order. When requested,
/// reports the union of the stored AC indices for the occupied-axis shortcut.
pub inline fn readSequentialByteBlock(
    self: *DctScanDecoder,
    selection: Selection,
    coefficients: *dct.Block,
    ac_axis_bits: ?*u6,
    pairs: ?*const HuffmanTable.BandAcLookup,
    comptime group_without_coordinates: bool,
    comptime order: dct.CoefficientOrder,
) Error!u7 {
    coefficients[0] = try self.readSequentialByteDc(selection);
    return self.readSequentialAc(
        selection.ac.?,
        coefficients,
        ac_axis_bits,
        pairs,
        group_without_coordinates,
        order,
    );
}

/// Reads a complete band block in the requested coefficient order using its decoded DC value.
pub inline fn readSequentialByteBlockAfterDc(
    self: *DctScanDecoder,
    table: *const HuffmanTable,
    dc: i16,
    coefficients: *dct.Block,
    ac_axis_bits: ?*u6,
    pairs: ?*const HuffmanTable.BandAcLookup,
    comptime order: dct.CoefficientOrder,
) Error!u7 {
    coefficients[0] = dc;
    return self.readSequentialAc(table, coefficients, ac_axis_bits, pairs, true, order);
}

inline fn readSequentialAc(
    self: *DctScanDecoder,
    table: *const HuffmanTable,
    coefficients: *dct.Block,
    ac_axis_bits: ?*u6,
    pairs: ?*const HuffmanTable.BandAcLookup,
    comptime group_without_coordinates: bool,
    comptime order: dct.CoefficientOrder,
) Error!u7 {
    if (table.consumeEndOfBlock(&self.reader)) {
        if (ac_axis_bits) |coordinates| coordinates.* = 0;
        return 1;
    }
    @memset(coefficients[1..], 0);
    if (ac_axis_bits) |coordinates| return @call(
        sparse_ac_call,
        readAcBand,
        .{
            self,
            table,
            1,
            .banded,
            BandedTarget{
                .coefficients = coefficients,
                .ac_axis_bits = coordinates,
                .pairs = pairs,
            },
            order,
        },
    );
    if (group_without_coordinates) return @call(
        dense_ac_call,
        readAcBand,
        .{
            self,
            table,
            1,
            .dense_banded,
            DenseBandedTarget{ .coefficients = coefficients, .pairs = pairs },
            order,
        },
    );
    return self.readAcBand(table, 1, .sequential, coefficients, order);
}

/// Records the DC value and nonzero AC values of one eight-bit sequential block.
pub inline fn recordBlock(
    self: *DctScanDecoder,
    selection: Selection,
    writer: *SequentialBlocks.BlockWriter,
    lookup: ?*const HuffmanTable.AcPairLookup,
) Error!u7 {
    writer.setDc(try self.readSequentialByteDc(selection));
    const table = selection.ac.?;
    if (table.consumeEndOfBlock(&self.reader)) return 1;
    return self.readAcBand(table, 1, .record, .{ .writer = writer, .lookup = lookup }, .natural);
}

/// Checks a block in a grouped run, handing off at the next unread code when needed.
pub inline fn validateGroupedByteBlock(
    self: *DctScanDecoder,
    selection: *const Selection,
    lookup: ?*const HuffmanTable.ValidationLookup,
) Error!void {
    const reader = &self.reader;
    const groups = lookup orelse return self.validateSequentialByteBlock(selection, null);
    if (!reader.bufferOrdinaryBytes(
        HuffmanTable.prefix_bits,
    )) return self.validateSequentialByteBlock(selection, groups);
    const dc = selection.dc.?.prefix(reader.bits);
    if (dc.combined_bits == 0) return self.validateSequentialByteBlock(selection, groups);
    const predictor = &self.state.dc_predictors[selection.component];
    const coefficient = std.math.cast(
        i16,
        predictor.* + dc.dcDifference(),
    ) orelse return error.InvalidJpeg;
    predictor.* = coefficient;
    reader.consume(dc.combined_bits);

    return self.validateGroupedAc(selection.ac.?, groups);
}

/// Checks consecutive blocks with the same Huffman tables and DC predictor.
pub noinline fn validateGroupedByteRun(
    self: *DctScanDecoder,
    selection: *const Selection,
    groups: *const HuffmanTable.ValidationLookup,
    count: usize,
) Error!void {
    std.debug.assert(
        self.header.mode == .sequential and self.precision == 8 and !self.header.differential,
    );
    const predictor = &self.state.dc_predictors[selection.component];
    const dc = selection.dc.?;
    const ac = selection.ac.?;
    // A component run advances one predictor and one entropy cursor across several blocks.
    var reader = self.reader;
    var level = predictor.*;
    defer {
        self.reader = reader;
        predictor.* = level;
    }
    for (0..count) |_| {
        _ = try advanceSequentialByteDc(&reader, dc, &level);
        try self.validateAcWithCursor(&reader, ac, groups);
    }
}

/// Checks four successive blocks of one component. Matching pairs share the validation of both AC
/// streams and the second DC difference. The first DC value is read for each pair.
pub noinline fn validateRepeatedBlockPairs(
    self: *DctScanDecoder,
    selection: *const Selection,
    groups: *const HuffmanTable.ValidationLookup,
) Error!void {
    std.debug.assert(
        self.header.mode == .sequential and self.precision == 8 and !self.header.differential,
    );
    var reader = self.reader;
    const predictor = &self.state.dc_predictors[selection.component];
    var level = predictor.*;
    defer {
        self.reader = reader;
        predictor.* = level;
    }
    const ac = selection.ac.?;
    const dc = selection.dc.?;
    _ = try advanceSequentialByteDc(&reader, dc, &level);
    const first_pair_start = reader;
    const first_dc = level;
    try self.validateAcWithCursor(&reader, ac, groups);
    _ = try advanceSequentialByteDc(&reader, dc, &level);
    try self.validateAcWithCursor(&reader, ac, groups);
    const first_pair_end = reader;
    const second_difference = level - first_dc;

    _ = try advanceSequentialByteDc(&reader, dc, &level);
    if (reader.consumeMatchingPlainSpan(first_pair_start, first_pair_end)) {
        // Apply the checked difference to this pair's predictor and check the resulting value.
        level = std.math.cast(i16, level + second_difference) orelse return error.InvalidJpeg;
        return;
    }
    try self.validateAcWithCursor(&reader, ac, groups);
    _ = try advanceSequentialByteDc(&reader, dc, &level);
    try self.validateAcWithCursor(&reader, ac, groups);
}

inline fn validateAcWithCursor(
    self: *DctScanDecoder,
    reader: *EntropyReader,
    ac: *const HuffmanTable,
    groups: *const HuffmanTable.ValidationLookup,
) Error!void {
    if (bufferedAcSuffix(reader, groups)) |first| {
        self.reader = reader.*;
        const result = self.validateAcSuffix(ac, first, groups);
        reader.* = self.reader;
        try result;
    }
}

inline fn validateGroupedAc(
    self: *DctScanDecoder,
    table: *const HuffmanTable,
    groups: *const HuffmanTable.ValidationLookup,
) Error!void {
    if (bufferedAcSuffix(&self.reader, groups)) |first| {
        try self.validateAcSuffix(table, first, groups);
    }
}

// Return the first unchecked coefficient, or null when the buffered groups complete the block.
inline fn bufferedAcSuffix(
    reader: *EntropyReader,
    groups: *const HuffmanTable.ValidationLookup,
) ?usize {
    var remaining: isize = 62;
    const span = HuffmanTable.ValidationLookup.maximum_span;
    while (reader.bufferOrdinaryBytes(span)) {
        if (validateBufferedGroups(reader, groups, &remaining)) return null;
        // An unmatched group leaves enough buffered bits for the ordinary symbol reader.
        if (reader.bit_count >= span) break;
    }
    return 63 - @as(usize, @intCast(remaining));
}

noinline fn validateAcSuffix(
    self: *DctScanDecoder,
    table: *const HuffmanTable,
    first: usize,
    lookup: *const HuffmanTable.ValidationLookup,
) Error!void {
    _ = try self.readAcBand(table, first, .validate, lookup, .natural);
}

// A terminal group subtracts an extra 128 so the same bound detects completion and overrun.
inline fn validateBufferedGroups(
    reader: *EntropyReader,
    lookup: *const HuffmanTable.ValidationLookup,
    remaining: *isize,
) bool {
    var bits = reader.bits;
    var count: u8 = reader.bit_count;
    while (true) {
        const index = HuffmanTable.ValidationLookup.prefixIndex(bits);
        const span = lookup.spans[index];
        const shifted = bits << @as(u6, @intCast(span));
        const advance = lookup.advances[index];
        const next = remaining.* - advance;
        if (next < 0) {
            const after = remaining.* - (advance & 127);
            // A group that fills coefficient 63 cannot also consume an apparent end code.
            const complete = if (advance >= 128) after >= 0 else after == -1;
            if (!complete) break;
            reader.bits = shifted;
            reader.bit_count = @intCast(count - span);
            remaining.* = after;
            return true;
        }
        bits = shifted;
        count -= span;
        remaining.* = next;
        if (count < HuffmanTable.ValidationLookup.maximum_span) break;
    }
    reader.bits = bits;
    reader.bit_count = @intCast(count);
    return false;
}

// Align the bounded validator's entry for instruction fetch on the hot block loop.
/// Checks a non-differential eight-bit sequential block without storing coefficients.
pub fn validateSequentialByteBlock(
    self: *DctScanDecoder,
    selection: *const Selection,
    lookup: ?*const HuffmanTable.ValidationLookup,
) align(64) Error!void {
    _ = try self.readSequentialByteDc(selection.*);
    const table = selection.ac.?;
    // Grouped validation already recognizes an end-of-block code.
    if (lookup == null and table.consumeEndOfBlock(&self.reader)) return;
    // Keep the ordinary DC and AC check together even when a run can resume partway through AC.
    _ = try @call(.always_inline, readAcBand, .{ self, table, 1, .validate, lookup, .natural });
}

inline fn readDc(self: *DctScanDecoder, selection: Selection) Error!i16 {
    const difference = try readDcDifference(&self.reader, selection.dc.?, self.precision + 3);
    return dcCoefficient(&self.header, &self.state.dc_predictors[selection.component], difference);
}

/// Reads a sequential byte block's DC coefficient and advances its component predictor.
pub inline fn readSequentialByteDc(self: *DctScanDecoder, selection: Selection) Error!i16 {
    return self.readSequentialByteDcWithPredictor(
        selection.dc.?,
        &self.state.dc_predictors[selection.component],
    );
}

/// Reads the sequential byte DC value through the predictor bound to this block.
pub inline fn readSequentialByteDcWithPredictor(
    self: *DctScanDecoder,
    table: *const HuffmanTable,
    predictor: *i32,
) Error!i16 {
    std.debug.assert(
        self.header.mode == .sequential and self.precision == 8 and !self.header.differential,
    );
    return advanceSequentialByteDc(&self.reader, table, predictor);
}

inline fn advanceSequentialByteDc(
    reader: *EntropyReader,
    table: *const HuffmanTable,
    predictor: *i32,
) Error!i16 {
    const difference = try readDcDifference(reader, table, 11);
    // The preceding unscaled DC fits i16 and the difference uses at most eleven bits.
    const coefficient = std.math.cast(
        i16,
        predictor.* + difference,
    ) orelse return error.InvalidJpeg;
    predictor.* = coefficient;
    return coefficient;
}

inline fn readDcDifference(
    reader: *EntropyReader,
    table: *const HuffmanTable,
    maximum_bits: u8,
) Error!i32 {
    const prefix = if (try reader.ensure(
        HuffmanTable.prefix_bits,
    )) table.prefix(reader.bits) else HuffmanTable.Prefix{};
    if (prefix.combined_bits != 0) {
        // A combined DC prefix fits at most ten amplitude bits.
        reader.consume(prefix.combined_bits);
        return prefix.dcDifference();
    }
    const bits = try table.symbolFromPrefix(prefix, reader, .dc);
    if (bits > maximum_bits) return error.InvalidJpeg;
    return reader.magnitude(@intCast(bits));
}

fn dcCoefficient(header: *const Header, predictor: *i32, difference: i32) Error!i16 {
    const dc = if (header.differential) difference else predicted: {
        predictor.* = std.math.add(i32, predictor.*, difference) catch return error.InvalidJpeg;
        break :predicted predictor.*;
    };
    const value = @as(i64, dc) << header.current_bit;
    return std.math.cast(i16, value) orelse return error.InvalidJpeg;
}

// Compact staging and band replay share this reader in natural order. Keep the cursor and
// coefficient state in their column loops.
const sparse_ac_call: std.builtin.CallModifier = if (dct.sequential_band_order == .natural)
    .always_inline
else
    .auto;

// Keep dense decoding separate on x86 without independent variable shifts.
const dense_ac_call: std.builtin.CallModifier = switch (builtin.cpu.arch) {
    .x86, .x86_64 => if (std.Target.x86.featureSetHas(
        builtin.cpu.features,
        .bmi2,
    )) .auto else .never_inline,
    else => .auto,
};

const AcRead = enum { sequential, progressive, validate, record, banded, dense_banded };
const BandedTarget = struct {
    coefficients: *dct.Block,
    ac_axis_bits: *u6,
    pairs: ?*const HuffmanTable.BandAcLookup,
};
const DenseBandedTarget = struct {
    coefficients: *dct.Block,
    pairs: ?*const HuffmanTable.BandAcLookup,
};
const RecordTarget = struct {
    writer: *SequentialBlocks.BlockWriter,
    lookup: ?*const HuffmanTable.AcPairLookup,
};

fn readAcBand(
    self: *DctScanDecoder,
    table: *const HuffmanTable,
    start: usize,
    comptime mode: AcRead,
    target: switch (mode) {
        .sequential, .progressive => *dct.Block,
        .banded => BandedTarget,
        .dense_banded => DenseBandedTarget,
        .record => RecordTarget,
        .validate => ?*const HuffmanTable.ValidationLookup,
    },
    comptime order: dct.CoefficientOrder,
) Error!u7 {
    const stored_indices = order.indices();
    const banded = mode == .banded or mode == .dense_banded;
    const sequential = mode != .progressive;
    if (!sequential and self.state.eob_blocks != 0) {
        self.state.eob_blocks -= 1;
        return @intCast(start);
    }
    // Keep the cursor local across refills and lookups, then publish its final position.
    var reader = self.reader;
    defer {
        self.reader.bits = reader.bits;
        self.reader.bit_count = reader.bit_count;
        self.reader.offset = reader.offset;
    }
    // Combine natural-order indices as bytes and narrow the result once per block.
    var ac_axis_bits: u8 = 0;
    defer if (mode == .banded) {
        target.ac_axis_bits.* = @truncate(ac_axis_bits);
    };
    var position = start;
    const end: usize = if (sequential) 63 else self.header.spectral_end;
    const maximum_size = self.precision + 2 + @intFromBool(self.header.differential);
    // Refilling below the longest group leaves room for the six-byte append.
    const grouped_validation = mode == .validate and target != null;
    // Keep enough bits buffered for the extended amplitudes in dense replay.
    const dense_groups = mode == .dense_banded and target.pairs != null;
    const refill_bits: u5 = if (grouped_validation) HuffmanTable.ValidationLookup
        .maximum_span else if (dense_groups) HuffmanTable.BandAcLookup.Entry
        .maximum_span else HuffmanTable.prefix_bits;
    band: while (position <= end) {
        const has_refill_bits = try reader.ensure(refill_bits);
        const prefix = if (reader.bit_count >= HuffmanTable.prefix_bits) buffered: {
            // Combined AC prefixes carry a signed byte, valid at either DCT precision. Keep the
            // reservoir local until the next refill.
            var bits = reader.bits;
            var bit_count: u8 = reader.bit_count;
            if (mode == .validate and has_refill_bits) {
                if (target) |lookup| {
                    var remaining: isize = @intCast(end - position);
                    if (validateBufferedGroups(
                        &reader,
                        lookup,
                        &remaining,
                    )) return @intCast(@as(isize, @intCast(end)) - remaining);
                    position = end - @as(usize, @intCast(remaining));
                    if (reader.bit_count < refill_bits) continue;
                    break :buffered table.prefix(reader.bits);
                }
            }
            if (mode == .record) {
                if (target.lookup) |lookup| {
                    while (bit_count >= HuffmanTable.AcPairLookup.lookahead_bits) {
                        const group = lookup.prefix(bits);
                        if (group.bits == 0) break;
                        const first = position + group.first_run;
                        const last = position + group.last_offset;
                        // Read a single coefficient when the pair may consume the next block's DC.
                        if (last > end) break;
                        target.writer.addAcPrefix(
                            first,
                            group.first_amplitude,
                            last,
                            group.second_amplitude,
                        );
                        bits <<= group.bits;
                        bit_count -= group.bits;
                        position = last + 1;
                        if (position > end) break;
                    }
                }
                if (position > end or bit_count < HuffmanTable.prefix_bits) {
                    reader.bits = bits;
                    reader.bit_count = @intCast(bit_count);
                    if (position > end) return @intCast(position);
                    continue;
                }
            }
            if (banded) {
                if (target.pairs) |lookup| {
                    if (mode == .dense_banded and bit_count < refill_bits) break :buffered table
                        .prefix(
                        bits,
                    );
                    // The first refill covers the initial group. When tracking axes, each group
                    // must return to the refill loop if too few bits remain for its successor.
                    var group = lookup.prefix(bits);
                    while (mode == .banded or bit_count >= refill_bits) {
                        if (group.bits == 0) {
                            if (mode == .dense_banded) {
                                const amplitude = group.extendedAmplitude();
                                if (amplitude.span != 0) {
                                    const last = position + amplitude.run;
                                    if (last > end) break;
                                    target.coefficients[stored_indices[last]] = amplitude.amplitude(
                                        bits,
                                    );
                                    position = last + 1;
                                    bits <<= amplitude.span;
                                    bit_count -= amplitude.span;
                                    if (position > end) {
                                        reader.bits = bits;
                                        reader.bit_count = @intCast(bit_count);
                                        return @intCast(position);
                                    }
                                    if (bit_count < refill_bits) {
                                        reader.bits = bits;
                                        reader.bit_count = @intCast(bit_count);
                                        continue :band;
                                    }
                                    group = lookup.prefix(bits);
                                    continue;
                                }
                            }
                            const prefix = group.ungroupedPrefix();
                            const length = prefix.endOfBlockLength();
                            if (length != 0) {
                                reader.bits = bits << length;
                                reader.bit_count = @intCast(bit_count - length);
                                return @intCast(position);
                            }
                            reader.bits = bits;
                            reader.bit_count = @intCast(bit_count);
                            break :buffered prefix;
                        }
                        if (mode == .dense_banded) std.debug.assert(!group.end_of_block);
                        // Start the next lookup before storing this group's coefficients.
                        const signed_remainder = mode == .banded and HuffmanTable.BandAcLookup.Entry
                            .signed_remainder;
                        const shifted = bits << group.length();
                        const following = lookup.prefix(shifted);
                        const last = position + group.last_offset;
                        // After coefficient 63, the table may see bits from the following DC.
                        if (signed_remainder) {
                            if (last > end or (last == end and group.end_of_block)) break;
                        } else if (last > end or (mode == .banded and group.end_of_block and last ==
                            end)) break;
                        const last_index = stored_indices[last];
                        if (mode == .banded) ac_axis_bits |= last_index;
                        // For one value, both indices coincide. Store the unused zero first.
                        target.coefficients[last_index] = group.second_amplitude;
                        const first_index = stored_indices[position + group.first_run];
                        if (mode == .banded) ac_axis_bits |= first_index;
                        target.coefficients[first_index] = group.first_amplitude;
                        bits = shifted;
                        if (signed_remainder) {
                            position = last + 1;
                            const remaining = group.remainingBits(bit_count);
                            if (remaining < refill_bits or position > end) {
                                reader.bits = bits;
                                reader.bit_count = @truncate(@as(u8, @bitCast(remaining)));
                                if (remaining < 0 or position > end) return @intCast(position);
                                continue :band;
                            }
                            bit_count = @intCast(remaining);
                            group = following;
                            continue;
                        }
                        bit_count -= group.bits;
                        position = last + 1;
                        if (mode == .banded) {
                            if (position > end or group.end_of_block) {
                                reader.bits = bits;
                                reader.bit_count = @intCast(bit_count);
                                return @intCast(position);
                            }
                            if (bit_count < HuffmanTable.prefix_bits) {
                                reader.bits = bits;
                                reader.bit_count = @intCast(bit_count);
                                continue :band;
                            }
                        } else if (position > end) break;
                        group = following;
                    }
                    reader.bits = bits;
                    reader.bit_count = @intCast(bit_count);
                    if (mode == .dense_banded) {
                        if (position > end) return @intCast(position);
                        if (bit_count < refill_bits) continue;
                    }
                    break :buffered table.prefix(bits);
                }
            }
            var entry = table.prefix(bits);
            while (entry.combined_bits != 0) {
                bits <<= entry.combined_bits;
                bit_count -= entry.combined_bits;
                const ac = entry.acValue();
                position += ac.zeroes;
                if (mode != .validate and position > end) return error.InvalidJpeg;
                switch (mode) {
                    .sequential, .banded, .dense_banded => {
                        const index = stored_indices[position];
                        const coefficients = if (banded) target.coefficients else target;
                        if (mode == .banded) ac_axis_bits |= index;
                        coefficients[index] = ac.amplitude;
                    },
                    .progressive => {
                        const scaled = @as(i32, ac.amplitude) << self.header.current_bit;
                        target[position] = std.math.cast(
                            i16,
                            scaled,
                        ) orelse return error.InvalidJpeg;
                    },
                    .record => target.writer.addShortAc(position, ac.amplitude),
                    .validate => {},
                }
                position += 1;
                if (banded) {
                    if (position > end) {
                        reader.bits = bits;
                        reader.bit_count = @intCast(bit_count);
                        return @intCast(position);
                    }
                    if (bit_count < HuffmanTable.prefix_bits) {
                        reader.bits = bits;
                        reader.bit_count = @intCast(bit_count);
                        continue :band;
                    }
                } else if (position > end or bit_count < HuffmanTable.prefix_bits) break;
                entry = table.prefix(bits);
            }
            // Banded reads return or refill before this check with a consumed prefix. A progressive
            // end-of-block run of one has no remainder.
            const end_of_block = entry.endOfBlockLength();
            if ((banded or position <= end and bit_count >= HuffmanTable.prefix_bits) and
                end_of_block != 0)
            {
                reader.bits = bits << end_of_block;
                reader.bit_count = @intCast(bit_count - end_of_block);
                return @intCast(position);
            }
            reader.bits = bits;
            reader.bit_count = @intCast(bit_count);
            if (position > end) {
                if (mode == .validate and position > end + 1) return error.InvalidJpeg;
                return @intCast(position);
            }
            if (bit_count < HuffmanTable.prefix_bits) continue;
            break :buffered entry;
        } else HuffmanTable.Prefix{};
        const symbol = try table.symbolFromPrefix(prefix, &reader, .ac);
        const zeroes: usize = symbol >> 4;
        const size = symbol & 15;
        if (size == 0) {
            if (zeroes == 15) {
                if (position + 16 > end + 1) return error.InvalidJpeg;
                position += 16;
                continue;
            }
            if (sequential) {
                if (zeroes != 0) return error.InvalidJpeg;
            } else self.state.eob_blocks = (try readEobRun(&reader, @intCast(zeroes))) - 1;
            return @intCast(position);
        }
        if (size > maximum_size) return error.InvalidJpeg;
        position += zeroes;
        if (position > end) return error.InvalidJpeg;
        if (mode == .validate) {
            _ = try reader.read(@intCast(size));
        } else {
            const amplitude = try reader.magnitude(@intCast(size));
            // Sequential amplitudes fit i16. Check the range after shifting progressive values.
            switch (mode) {
                .sequential, .banded, .dense_banded => {
                    const index = stored_indices[position];
                    const coefficients = if (banded) target.coefficients else target;
                    if (mode == .banded) ac_axis_bits |= index;
                    coefficients[index] = @intCast(amplitude);
                },
                .progressive => {
                    const scaled = amplitude << self.header.current_bit;
                    target[position] = std.math.cast(i16, scaled) orelse return error.InvalidJpeg;
                },
                .record => target.writer.addAc(position, @intCast(amplitude)),
                .validate => unreachable,
            }
        }
        position += 1;
    }
    return @intCast(position);
}

test "accepted entropy spans compare across bit alignments and preserve a missed cursor" {
    const original = [_]u8{ 0xff, 0x00, 0xa6, 0x93, 0x38, 0x25, 0xaa };
    const shifted = [_]u8{ 0xbf, 0xf4, 0xd2, 0x67, 0x04, 0xa6, 0xa0 };
    const changed = [_]u8{ 0xbf, 0xf4, 0xd2, 0x67, 0x04, 0x8e, 0x60 };
    const input = original ++ shifted ++ changed;
    var scan: DctScanDecoder = .{
        .header = .{
            .count = 1,
            .spectral_start = 0,
            .spectral_end = 63,
            .previous_bit = 0,
            .current_bit = 0,
            .mode = .sequential,
            .differential = false,
        },
        .reader = .{ .bytes = &input, .offset = 0 },
        .precision = 8,
        .restart_interval = 0,
        .state = .{ .mcus_until_restart = 0, .dc_predictors = .{ 1, 2, 3, 0 } },
    };
    const start = scan.checkpoint();
    try std.testing.expectEqual(0xffa693, try scan.reader.read(24));
    try std.testing.expectEqual(0x3825, try scan.reader.read(16));
    scan.state.dc_predictors[0] = 12;
    const accepted: AcceptedSpan = .{ .start = start, .end = scan.checkpoint() };

    scan.restore(start);
    scan.reader.offset = original.len;
    try std.testing.expectEqual(5, try scan.reader.read(3));
    const repeated = scan.checkpoint();
    scan.state.dc_predictors[0] = 3;
    const different_predictor = scan.checkpoint();
    try std.testing.expect(!accepted.consumeIfMatching(&scan));
    try std.testing.expectEqualDeep(different_predictor, scan.checkpoint());

    scan.restore(repeated);
    try std.testing.expect(accepted.consumeIfMatching(&scan));
    try std.testing.expectEqual(accepted.end.state.dc_predictors, scan.state.dc_predictors);
    try std.testing.expectEqual(0x35, try scan.reader.read(8));

    scan.restore(start);
    scan.reader.offset = original.len + shifted.len;
    try std.testing.expectEqual(5, try scan.reader.read(3));
    const different_bits = scan.checkpoint();
    try std.testing.expect(!accepted.consumeIfMatching(&scan));
    try std.testing.expectEqualDeep(different_bits, scan.checkpoint());
}

test "DC-only pair validation keeps both predictors and the cursor on failure" {
    var definition: HuffmanTable.Definition = .{ .counts = @splat(0) };
    definition.counts[0..2].* = .{ 1, 1 };
    definition.symbols[0..2].* = .{ 0, 1 };
    var dc: HuffmanTable = undefined;
    var ac: HuffmanTable = undefined;
    try dc.compile(&definition, .dc);
    try ac.compile(&definition, .ac);
    const first: Selection = .{ .component = 0, .dc = &dc, .ac = &ac, .dc_slot = 0, .ac_slot = 0 };
    var second = first;
    second.component = 1;
    var lookup: DcOnlyPairLookup = undefined;
    lookup.prepare(first, second);

    var scan = init(
        .{
            .count = 2,
            .spectral_start = 0,
            .spectral_end = 63,
            .previous_bit = 0,
            .current_bit = 0,
            .mode = .sequential,
            .differential = false,
        },
        &.{},
        0,
        8,
        0,
    );
    // 1010 encodes +1 then EOB. 1000 encodes -1 then EOB.
    scan.reader.bits = 0xa846_0000_0000_0000;
    scan.reader.bit_count = 16;
    try std.testing.expect(try lookup.consume(&scan, 0, 1));
    try std.testing.expectEqual([4]i32{ 1, -1, 0, 0 }, scan.state.dc_predictors);
    try std.testing.expectEqual(@as(u32, 0x46), try scan.reader.read(8));

    // Reading the first pair would exceed the bit count or encounter an AC coefficient.
    for ([_]struct {
        bits: u8,
        count: u6,
    }{ .{ .bits = 0xa8, .count = 7 }, .{ .bits = 0xb8, .count = 8 } }) |miss| {
        scan.reader.bits = @as(u64, miss.bits) << 56;
        scan.reader.bit_count = miss.count;
        const before = scan.checkpoint();
        try std.testing.expect(!try lookup.consume(&scan, 0, 1));
        try std.testing.expectEqualDeep(before, scan.checkpoint());
    }

    scan.reader.bits = 0xa800_0000_0000_0000;
    scan.reader.bit_count = 8;
    scan.state.dc_predictors[1] = std.math.minInt(i16);
    const before = scan.checkpoint();
    try std.testing.expectError(error.InvalidJpeg, lookup.consume(&scan, 0, 1));
    try std.testing.expectEqualDeep(before, scan.checkpoint());
}

test "banded AC reads preserve the next block at the spectral boundary" {
    var definition: HuffmanTable.Definition = .{ .counts = @splat(0) };
    definition.counts[0..2].* = .{ 1, 1 };
    definition.symbols[0..2].* = .{ 0x01, 0x00 };
    var ac: HuffmanTable = undefined;
    try ac.compile(&definition, .ac);
    var lookup: HuffmanTable.BandAcLookup = undefined;

    const cases = [_]struct {
        start: usize,
        bits: u16,
        count: u6 = 16,
        end: u7,
        following: u32,
        first_amplitude: i16 = 1,
    }{
        // The code for +1 is 01. At position 63 the following 10 belongs to the next block.
        .{ .start = 63, .bits = 0b0110_1100_0000_0000, .end = 64, .following = 2 },
        // At position 62 the lookup can consume 01 and the end-of-block code 10.
        .{ .start = 62, .bits = 0b0110_1100_0000_0000, .end = 63, .following = 3 },
        // The leading amplitude can be negative.
        .{
            .start = 62,
            .bits = 0b0010_1100_0000_0000,
            .end = 63,
            .following = 3,
            .first_amplitude = -1,
        },
        // A pair consumes 01 and 00 (+1 and -1) before the end-of-block code.
        .{ .start = 61, .bits = 0b0100_1011_0000_0000, .end = 63, .following = 3 },
        // Fewer than eleven bits remain after the coefficients, with EOB before the marker.
        .{ .start = 61, .bits = 0b0100_1011_0000_0000, .count = 13, .end = 63, .following = 3 },
    };
    inline for (.{ AcRead.banded, AcRead.dense_banded }) |mode| {
        try std.testing.expect(lookup.prepare(&ac, mode == .banded));
        for ([_]?*const HuffmanTable.BandAcLookup{ null, &lookup }) |pairs| {
            for (cases) |fixture| {
                var scan = init(
                    .{
                        .count = 1,
                        .spectral_start = 0,
                        .spectral_end = 63,
                        .previous_bit = 0,
                        .current_bit = 0,
                        .mode = .sequential,
                        .differential = false,
                    },
                    &.{ 0xff, 0xd9 },
                    0,
                    8,
                    0,
                );
                scan.reader.bits = @as(u64, fixture.bits) << 48;
                scan.reader.bit_count = fixture.count;
                var coefficients: dct.Block = @splat(0);
                var coordinates: u6 = undefined;
                const end = try scan.readAcBand(
                    &ac,
                    fixture.start,
                    mode,
                    if (mode == .banded) .{
                        .coefficients = &coefficients,
                        .ac_axis_bits = &coordinates,
                        .pairs = pairs,
                    } else .{ .coefficients = &coefficients, .pairs = pairs },
                    .natural,
                );
                const first = dct.zigzag[fixture.start];
                try std.testing.expectEqual(fixture.end, end);
                try std.testing.expectEqual(fixture.first_amplitude, coefficients[first]);
                var index_union = first;
                if (fixture.start == 61) {
                    const second = dct.zigzag[62];
                    try std.testing.expectEqual(@as(i16, -1), coefficients[second]);
                    index_union |= second;
                }
                if (mode == .banded) try std.testing.expectEqual(
                    @as(u6, @truncate(index_union)),
                    coordinates,
                );
                try std.testing.expectEqual(fixture.following, try scan.reader.read(2));
            }
        }
    }
}

fn readEobRun(reader: *EntropyReader, bits: u5) Error!u32 {
    return (@as(u32, 1) << bits) + try reader.read(bits);
}

test "sequential blocks report the consumed zigzag prefix" {
    var dc_definition: HuffmanTable.Definition = .{ .counts = @splat(0) };
    dc_definition.counts[0] = 1;
    var dc: HuffmanTable = undefined;
    try dc.compile(&dc_definition, .dc);
    var ac_definition: HuffmanTable.Definition = .{ .counts = @splat(0) };
    ac_definition.counts[1] = 3;
    ac_definition.symbols[0..3].* = .{ 0, 1, 0xf0 };
    var ac: HuffmanTable = undefined;
    try ac.compile(&ac_definition, .ac);
    const selection: Selection = .{
        .component = 0,
        .dc = &dc,
        .ac = &ac,
        .dc_slot = 0,
        .ac_slot = 0,
    };
    var header: Header = .{
        .count = 1,
        .spectral_start = 0,
        .spectral_end = 63,
        .previous_bit = 0,
        .current_bit = 0,
        .mode = .sequential,
        .differential = false,
    };
    header.selections[0] = selection;

    const Case = struct { wire: []const u8, end: u7, horizontal: i16 = 0, vertical: i16 = 0 };
    const cases = [_]Case{
        .{ .wire = &[_]u8{ 0x1f, 0xff, 0xd9 }, .end = 1 },
        .{ .wire = &[_]u8{ 0x34, 0x7f, 0xff, 0xd9 }, .end = 3, .horizontal = 1, .vertical = -1 },
        .{ .wire = &[_]u8{ 0x47, 0xff, 0xd9 }, .end = 17 },
    };
    for (cases) |case| {
        var scan = init(header, case.wire, 0, 8, 0);
        var block: dct.Block = undefined;
        try std.testing.expectEqual(@as(?u7, case.end), try scan.readBlock(selection, &block));
        var expected: dct.Block = @splat(0);
        expected[1] = case.horizontal;
        expected[8] = case.vertical;
        if (case.end == 1) {
            try std.testing.expectEqual(expected[0], block[0]);
        } else try std.testing.expectEqual(expected, block);
        try std.testing.expectEqual(case.wire.len - 2, try scan.finish());

        inline for (.{ dct.CoefficientOrder.natural, .horizontal_pairs }) |order| {
            var coordinates: u6 = undefined;
            var banded = init(header, case.wire, 0, 8, 0);
            const end = try banded.readSequentialByteBlock(
                selection,
                &block,
                &coordinates,
                null,
                false,
                order,
            );
            const first_horizontal = if (order == .natural) 1 else 2;
            const horizontal: u6 = if (case.horizontal != 0) first_horizontal else 0;
            const vertical: u6 = if (case.vertical != 0) 8 else 0;
            try std.testing.expectEqual(case.end, end);
            try std.testing.expectEqual(horizontal | vertical, coordinates);
            if (end != 1) {
                var ordered: dct.Block = @splat(0);
                ordered[first_horizontal] = case.horizontal;
                ordered[8] = case.vertical;
                try std.testing.expectEqual(ordered, block);
            }
            try std.testing.expectEqual(case.wire.len - 2, try banded.finish());
        }
    }
}

test "buffered end-of-block leaves the following progressive run unread" {
    var definition: HuffmanTable.Definition = .{ .counts = @splat(0) };
    definition.counts[1] = 3;
    definition.symbols[0..3].* = .{ 0, 1, 0x10 };
    var ac: HuffmanTable = undefined;
    try ac.compile(&definition, .ac);
    const selection: Selection = .{
        .component = 0,
        .dc = null,
        .ac = &ac,
        .dc_slot = 0,
        .ac_slot = 0,
    };
    var header: Header = .{
        .count = 1,
        .spectral_start = 1,
        .spectral_end = 63,
        .previous_bit = 0,
        .current_bit = 0,
        .mode = .ac_first,
        .differential = false,
    };
    header.selections[0] = selection;
    // A nonzero AC and EOB, a two-block EOB run, then another nonzero AC and EOB.
    const wire = [_]u8{ 0x64, 0x47, 0xff, 0xd9 };
    var scan = init(header, &wire, 0, 8, 0);
    var block: dct.Block = @splat(0);
    _ = try scan.readBlock(selection, &block);
    try std.testing.expectEqual(1, block[1]);
    try std.testing.expectEqual(0, scan.state.eob_blocks);
    try std.testing.expectEqual(11, scan.reader.bit_count);
    for (0..2) |_| {
        block = @splat(0);
        _ = try scan.readBlock(selection, &block);
        try std.testing.expectEqual(@as(dct.Block, @splat(0)), block);
        try std.testing.expectEqual(8, scan.reader.bit_count);
    }
    _ = try scan.readBlock(selection, &block);
    try std.testing.expectEqual(-1, block[1]);
    try std.testing.expectEqual(wire.len - 2, try scan.finish());
}

test "dense replay completes signed amplitudes beyond the lookup prefix" {
    var definition: HuffmanTable.Definition = .{ .counts = @splat(0) };
    definition.counts[0..3].* = .{ 1, 1, 1 };
    definition.symbols[0..3].* = .{ 0x01, 0x00, 0x19 };
    var table: HuffmanTable = undefined;
    try table.compile(&definition, .ac);
    var groups: HuffmanTable.BandAcLookup = undefined;
    try std.testing.expect(groups.prepare(&table, false));

    const header: Header = .{
        .count = 1,
        .spectral_start = 0,
        .spectral_end = 63,
        .previous_bit = 0,
        .current_bit = 0,
        .mode = .sequential,
        .differential = false,
    };
    // Prefix 110 skips one coefficient and reads nine amplitude bits. Its last bit follows the
    // lookup prefix. Prefix 01 carries +1 and prefix 10 ends the block.
    const cases = [_]struct {
        wire: [4]u8,
        value: i16,
        next: i16,
        end: u7,
    }{
        .{ .wire = .{ 0xd0, 0x16, 0xff, 0xd9 }, .value = 257, .next = 1, .end = 4 },
        .{ .wire = .{ 0xc0, 0x1b, 0xff, 0xd9 }, .value = -510, .next = 0, .end = 3 },
    };
    for (cases) |case| {
        var scan = init(header, &case.wire, 0, 8, 0);
        var coefficients: dct.Block = @splat(0);
        const end = try scan.readAcBand(
            &table,
            1,
            .dense_banded,
            .{ .coefficients = &coefficients, .pairs = &groups },
            .natural,
        );
        var expected: dct.Block = @splat(0);
        expected[dct.zigzag[2]] = case.value;
        expected[dct.zigzag[3]] = case.next;
        try std.testing.expectEqual(expected, coefficients);
        try std.testing.expectEqual(case.end, end);
        try std.testing.expectEqual(2, try scan.finish());
    }
}

test "grouped AC validation and staging stop before the next block's DC" {
    var dc_definition: HuffmanTable.Definition = .{ .counts = @splat(0) };
    dc_definition.counts[0] = 1;
    var ac_definition = dc_definition;
    ac_definition.counts[1] = 1;
    ac_definition.symbols[0] = 1;
    dc_definition.counts[1] = 1;
    dc_definition.symbols[1] = 1;
    var dc: HuffmanTable = undefined;
    var ac: HuffmanTable = undefined;
    try dc.compile(&dc_definition, .dc);
    try ac.compile(&ac_definition, .ac);
    var header: Header = .{
        .count = 1,
        .spectral_start = 0,
        .spectral_end = 63,
        .previous_bit = 0,
        .current_bit = 0,
        .mode = .sequential,
        .differential = false,
    };
    const selection: Selection = .{
        .component = 0,
        .dc = &dc,
        .ac = &ac,
        .dc_slot = 0,
        .ac_slot = 0,
    };
    header.selections[0] = selection;
    // A DC bit, 63 AC values coded as "01", then a DC-only block and byte padding.
    const wire = [_]u8{0x2a} ++ @as([15]u8, @splat(0xaa)) ++ [_]u8{ 0xbf, 0xff, 0xd9 };
    var lookup = HuffmanTable.ValidationLookup.init(&ac);
    var scan = init(header, &wire, 0, 8, 0);
    try scan.validateSequentialByteBlock(&selection, &lookup);
    var block: dct.Block = undefined;
    try std.testing.expectEqual(
        1,
        try scan.readSequentialByteBlock(selection, &block, null, null, false, .natural),
    );
    try std.testing.expectEqual(0, block[0]);
    try std.testing.expectEqual(wire.len - 2, try scan.finish());

    // Coefficient 63 is 01. The following DC begins with 10, which the AC table reads as EOB. The
    // next four blocks are DC-only with differences 1, 0, 0 and 0.
    const final_coefficient = [_]u8{ 0x6c, 0x92, 0xff, 0xd9 };
    scan = init(header, &final_coefficient, 0, 8, 0);
    try std.testing.expectEqual(64, try scan.readAcBand(&ac, 63, .validate, &lookup, .natural));
    for (0..4) |_| {
        try std.testing.expectEqual(
            1,
            try scan.readSequentialByteBlock(selection, &block, null, null, false, .natural),
        );
        try std.testing.expectEqual(1, block[0]);
    }
    try std.testing.expectEqual(final_coefficient.len - 2, try scan.finish());

    // Complement the second amplitude to exercise sign extension within a pair.
    var signed_wire = wire;
    signed_wire[0] ^= 1 << 3;
    var pairs: HuffmanTable.AcPairLookup = undefined;
    try std.testing.expect(pairs.prepare(&ac, false));
    scan = init(header, &signed_wire, 0, 8, 0);
    var staged: SequentialBlocks = .{};
    defer staged.deinit(std.testing.allocator);
    var writer = try staged.beginBlock(std.testing.allocator);
    const end = try scan.recordBlock(selection, &writer, &pairs);
    try std.testing.expectEqual(64, end);
    staged.finishBlock(writer, end);
    var reader = staged.reader();
    var expected: dct.Block = @splat(1);
    expected[0] = 0;
    expected[dct.zigzag[2]] = -1;
    try std.testing.expectEqual(end, reader.readBlock(&block));
    try std.testing.expectEqual(expected, block);
    try std.testing.expectEqual(
        1,
        try scan.readSequentialByteBlock(selection, &block, null, null, false, .natural),
    );
    try std.testing.expectEqual(0, block[0]);
    try std.testing.expectEqual(signed_wire.len - 2, try scan.finish());

    // With one zero preceding each amplitude, the same codes overrun the first block.
    ac_definition.symbols[0] = 0x11;
    try ac.compile(&ac_definition, .ac);
    lookup = HuffmanTable.ValidationLookup.init(&ac);
    scan = init(header, &wire, 0, 8, 0);
    try std.testing.expectError(
        error.InvalidJpeg,
        scan.validateSequentialByteBlock(&selection, &lookup),
    );
    try std.testing.expect(pairs.prepare(&ac, false));
    scan = init(header, &wire, 0, 8, 0);
    writer = try staged.beginBlock(std.testing.allocator);
    try std.testing.expectError(error.InvalidJpeg, scan.recordBlock(selection, &writer, &pairs));
}

test "repeated block validation checks the matched pair's DC predictor" {
    var dc_definition: HuffmanTable.Definition = .{ .counts = @splat(0) };
    dc_definition.counts[0] = 1;
    dc_definition.counts[1] = 1;
    dc_definition.symbols[1] = 2;
    var ac_definition: HuffmanTable.Definition = .{ .counts = @splat(0) };
    ac_definition.counts[0] = 1;
    var dc: HuffmanTable = undefined;
    var ac: HuffmanTable = undefined;
    try dc.compile(&dc_definition, .dc);
    try ac.compile(&ac_definition, .ac);
    const selection: Selection = .{
        .component = 0,
        .dc = &dc,
        .ac = &ac,
        .dc_slot = 0,
        .ac_slot = 0,
    };
    var header: Header = .{
        .count = 1,
        .spectral_start = 0,
        .spectral_end = 63,
        .previous_bit = 0,
        .current_bit = 0,
        .mode = .sequential,
        .differential = false,
    };
    header.selections[0] = selection;
    const groups = HuffmanTable.ValidationLookup.init(&ac);
    // End each block after the DC differences +2, +3, -2 and +3.
    const wire = [_]u8{ 0xa5, 0xa5, 0x6f, 0xff, 0xd9 };
    var scan = init(header, &wire, 0, 8, 0);
    try std.testing.expect(try scan.reader.ensure(24));
    try scan.validateRepeatedBlockPairs(&selection, &groups);
    try std.testing.expectEqual(6, scan.state.dc_predictors[0]);
    try std.testing.expectEqual(3, try scan.finish());

    scan = init(header, &wire, 0, 8, 0);
    scan.state.dc_predictors[0] = std.math.maxInt(i16) - 5;
    try std.testing.expect(try scan.reader.ensure(24));
    try std.testing.expectError(
        error.InvalidJpeg,
        scan.validateRepeatedBlockPairs(&selection, &groups),
    );
}

test "grouped AC validation checks amplitudes past the lookup prefix" {
    var dc_definition: HuffmanTable.Definition = .{ .counts = @splat(0) };
    dc_definition.counts[5] = 1;
    var ac_definition: HuffmanTable.Definition = .{ .counts = @splat(0) };
    ac_definition.counts[1] = 2;
    ac_definition.symbols[0] = 0x0a;
    var dc: HuffmanTable = undefined;
    var ac: HuffmanTable = undefined;
    try dc.compile(&dc_definition, .dc);
    try ac.compile(&ac_definition, .ac);
    const selection: Selection = .{
        .component = 0,
        .dc = &dc,
        .ac = &ac,
        .dc_slot = 0,
        .ac_slot = 0,
    };
    var header: Header = .{
        .count = 1,
        .spectral_start = 0,
        .spectral_end = 63,
        .previous_bit = 0,
        .current_bit = 0,
        .mode = .sequential,
        .differential = false,
    };
    header.selections[0] = selection;

    const lookup = HuffmanTable.ValidationLookup.init(&ac);
    try std.testing.expectEqual(12, lookup.spans[0]);
    // Six DC bits, a two-bit AC code with a ten-bit amplitude, then EOB and one-fill padding.
    const wire = [_]u8{ 0x00, 0x80, 0x1f, 0xff, 0xd9 };
    inline for (.{ validateSequentialByteBlock, validateGroupedByteBlock }) |validate| {
        for ([_]bool{ false, true }) |prefill| {
            var scan = init(header, &wire, 0, 8, 0);
            if (prefill) try std.testing.expect(try scan.reader.ensure(20));
            try validate(&scan, &selection, &lookup);
            try std.testing.expectEqual(3, try scan.finish());
        }
        // Ten buffered bits after DC do not contain the complete AC amplitude.
        const truncated = [_]u8{ 0x00, 0x80, 0xff, 0xd9 };
        var scan = init(header, &truncated, 0, 8, 0);
        try std.testing.expect(try scan.reader.ensure(16));
        try std.testing.expectError(error.InvalidJpeg, validate(&scan, &selection, &lookup));
    }

    // A ten-bit DC code leaves fourteen valid AC bits before the marker.
    dc_definition.counts[5] = 0;
    dc_definition.counts[9] = 1;
    try dc.compile(&dc_definition, .dc);
    const short_reservoir = [_]u8{ 0x00, 0x08, 0x01, 0xff, 0xd9 };
    inline for (.{ validateSequentialByteBlock, validateGroupedByteBlock }) |validate| {
        var scan = init(header, &short_reservoir, 0, 8, 0);
        try std.testing.expect(try scan.reader.ensure(20));
        try validate(&scan, &selection, &lookup);
        try std.testing.expectEqual(3, try scan.finish());
    }

    // Each complete block occupies three bytes, including its end code.
    const encoded_block = short_reservoir[0..3].*;
    const complete = encoded_block ++
        encoded_block ++
        encoded_block ++
        encoded_block ++
        [_]u8{ 0xff, 0xd9 };
    var run = init(header, &complete, 0, 8, 0);
    run.state.dc_predictors[0] = -98;
    try run.validateGroupedByteRun(&selection, &lookup, 4);
    try std.testing.expectEqual(-98, run.state.dc_predictors[0]);
    try std.testing.expectEqual(complete.len - 2, try run.finish());

    const truncated = complete[0..11].* ++ [_]u8{ 0xff, 0xd9 };
    run = init(header, &truncated, 0, 8, 0);
    try std.testing.expectError(
        error.InvalidJpeg,
        run.validateGroupedByteRun(&selection, &lookup, 4),
    );

    // A one-bit DC code, then an eleven-bit AC code with a six-bit amplitude. The AC code exceeds
    // the group span and uses the ordinary reader.
    dc_definition.counts[9] = 0;
    dc_definition.counts[0] = 1;
    try dc.compile(&dc_definition, .dc);
    ac_definition.counts[1] = 0;
    ac_definition.counts[0] = 1;
    ac_definition.counts[10] = 1;
    ac_definition.symbols[0] = 0;
    ac_definition.symbols[1] = 6;
    try ac.compile(&ac_definition, .ac);
    const capped = HuffmanTable.ValidationLookup.init(&ac);
    const long_amplitude = [_]u8{ 0x40, 0x08, 0x1f, 0xff, 0xd9 };
    var scan = init(header, &long_amplitude, 0, 8, 0);
    try scan.validateSequentialByteBlock(&selection, &capped);
    try std.testing.expectEqual(3, try scan.finish());

    const truncated_amplitude = [_]u8{ 0x40, 0x08, 0xff, 0xd9 };
    scan = init(header, &truncated_amplitude, 0, 8, 0);
    try std.testing.expectError(
        error.InvalidJpeg,
        scan.validateSequentialByteBlock(&selection, &capped),
    );
}

fn refineAcBand(
    self: *DctScanDecoder,
    table: *const HuffmanTable,
    coefficients: *dct.Block,
) Error!void {
    const increment = @as(i16, 1) << self.header.current_bit;
    var position: usize = self.header.spectral_start;
    const end: usize = self.header.spectral_end;
    while (position <= end and self.state.eob_blocks == 0) {
        const prefix = if (try self.reader.ensure(
            HuffmanTable.prefix_bits,
        )) table.prefix(self.reader.bits) else HuffmanTable.Prefix{};
        var zeroes: u8 = undefined;
        const inserted: i16 = if (prefix.combined_bits != 0) buffered: {
            const ac = prefix.acValue();
            if (@abs(ac.amplitude) != 1) return error.InvalidJpeg;
            self.reader.consume(prefix.combined_bits);
            zeroes = ac.zeroes;
            break :buffered if (ac.amplitude > 0) increment else -increment;
        } else checked: {
            const symbol = try table.symbolFromPrefix(prefix, &self.reader, .ac);
            zeroes = symbol >> 4;
            const size = symbol & 15;
            if (size == 0 and zeroes != 15) {
                self.state.eob_blocks = try readEobRun(&self.reader, @intCast(zeroes));
                break;
            }
            if (size > 1) return error.InvalidJpeg;
            break :checked if (size == 0) 0 else if (try self.reader.read(
                1,
            ) != 0) increment else -increment;
        };
        // Only previously zero coefficients count toward the run. Existing coefficients consume a
        // correction bit while the cursor searches for the run's final zero.
        while (position <= end) : (position += 1) {
            const coefficient = &coefficients[position];
            if (coefficient.* != 0) {
                try self.refine(coefficient, increment);
            } else if (zeroes != 0) {
                zeroes -= 1;
            } else {
                coefficient.* = inserted;
                break;
            }
        } else return error.InvalidJpeg;
        position += 1;
    }
    if (self.state.eob_blocks == 0) return;
    if (position <= end) {
        if (position + 15 <= end) {
            // An end-of-band run only updates existing coefficients.
            const all_positions: u64 = std.math.maxInt(u64);
            const first_mask = all_positions << @as(u6, @intCast(position));
            const last_mask = all_positions >> @as(u6, @intCast(63 - end));
            var occupied = dct.occupiedPositions(coefficients.*) & first_mask & last_mask;
            while (occupied != 0) : (occupied &= occupied - 1) {
                const coefficient = &coefficients[@ctz(occupied)];
                try self.refine(coefficient, increment);
            }
        } else while (position <= end) : (position += 1) {
            const coefficient = &coefficients[position];
            if (coefficient.* != 0) try self.refine(coefficient, increment);
        }
    }
    self.state.eob_blocks -= 1;
}

inline fn refine(self: *DctScanDecoder, coefficient: *i16, increment: i16) Error!void {
    if (try self.reader.read(
        1,
    ) == 0 or @abs(coefficient.*) & @as(u16, @intCast(increment)) != 0) return;
    const correction = if (coefficient.* < 0) -increment else increment;
    coefficient.* = std.math.add(i16, coefficient.*, correction) catch return error.InvalidJpeg;
}

pub const Arithmetic = struct {
    header: Header,
    reader: arithmetic_coder.Decoder,
    state: *Arithmetic.State,
    conditioning: ArithmeticConditioning,
    restart_interval: u16,

    pub const State = struct {
        interval: arithmetic_coder.RestartInterval,
        contexts: arithmetic_models.Dct = .{},
        dc_predictors: [4]i32 = @splat(0),
    };

    pub fn beginMcu(self: *Arithmetic) Error!void {
        if (try self.state.interval.beginMcu(&self.reader, self.restart_interval)) {
            self.state.contexts = .{};
            self.state.dc_predictors = @splat(0);
        }
    }

    pub fn finish(self: *Arithmetic) Error!usize {
        return self.reader.scanEnd();
    }

    pub fn readBlock(self: *Arithmetic, selection: Selection, coefficients: *dct.Block) Error!void {
        const header = self.header;
        switch (header.mode) {
            .sequential => {
                @memset(coefficients, 0);
                try self.readDcDifference(selection, coefficients);
                try self.readAc(selection, 1, false, coefficients);
            },
            .dc_first => try self.readDcDifference(selection, coefficients),
            .dc_refine => {
                var fixed = arithmetic_coder.fixed_context;
                const bit: i16 = @intFromBool(try self.reader.decision(&fixed));
                coefficients[0] |= bit << header.current_bit;
            },
            .ac_first => try self.readAc(selection, header.spectral_start, false, coefficients),
            .ac_refine => try self.readAc(selection, header.spectral_start, true, coefficients),
        }
    }

    fn readDcDifference(self: *Arithmetic, selection: Selection, block: *dct.Block) Error!void {
        const difference = try self.state.contexts.readDc(
            &self.reader,
            self.conditioning,
            selection.component,
            selection.dc_slot,
        );
        block[0] = try dcCoefficient(
            &self.header,
            &self.state.dc_predictors[selection.component],
            difference,
        );
    }

    fn readAc(
        self: *Arithmetic,
        selection: Selection,
        first: usize,
        comptime refinement: bool,
        block: *dct.Block,
    ) Error!void {
        try self.state.contexts.readAc(
            &self.reader,
            selection.ac_slot,
            self.conditioning.ac[selection.ac_slot],
            .{
                .first = first,
                .end = @as(usize, self.header.spectral_end) + 1,
                .point = self.header.current_bit,
            },
            refinement,
            block,
        );
    }
};
