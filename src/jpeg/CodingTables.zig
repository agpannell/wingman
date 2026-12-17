//! Owns the coding definitions used during one decode. A scan compiles Huffman lookups when it
//! first needs them, and a replacement definition invalidates its cached lookup.

const std = @import("std");
const ArithmeticConditioning = @import("ArithmeticConditioning.zig");
const dct = @import("dct.zig");
const HuffmanTable = @import("HuffmanTable.zig");
const MarkerReader = @import("MarkerReader.zig");
const CodingTables = @This();

definitions: Tables,
arithmetic: ArithmeticConditioning,
dc_tables: [4]HuffmanTable,
ac_tables: [4]HuffmanTable,
// One bit per slot whose current definition has a compiled lookup.
compiled_dc: u4,
compiled_ac: u4,
quantizer_versions: [4]usize,

/// Definitions shared by a sequence of JPEG pictures. An abbreviated picture names a table by
/// number but leaves its definition to an earlier picture or a separate tables-only stream.
///
/// Start with `.{}` to collect definitions from a complete picture or call `open` to read a
/// tables-only stream. Pass a pointer to this set in the decode options. A successful decode
/// replaces the slots the picture defines and preserves the others. Copy the set by value to let
/// independent decoders start with the same definitions.
pub const Tables = struct {
    /// Quantization steps for each of four numbered slots. A null slot has no definition.
    quantizers: [4]?Quantizer = @splat(null),
    /// Huffman codes for differences in block averages (DC) or predictive sample values.
    dc: [4]?Huffman = @splat(null),
    /// Huffman codes for variations within a block (AC).
    ac: [4]?Huffman = @splat(null),

    pub const Huffman = HuffmanTable.Definition;

    /// Step sizes for reconstructing the average and detail in an eight-by-eight block.
    pub const Quantizer = struct {
        /// Nonzero steps in row order, starting with the average at index zero. The decoder has
        /// already undone the zigzag ordering used in the file.
        values: [64]u16,
        /// True for sixteen-bit entries. Eight-bit pictures require one-byte entries.
        wide: bool,
    };

    /// Bounds a table specification stream, including its miscellaneous markers.
    pub const Limits = struct {
        /// Maximum encoded bytes from initial fill or SOI through EOI.
        maximum_encoded_bytes: usize = 1024 * 1024,
        /// Maximum markers from SOI through EOI.
        maximum_markers: usize = 1024,
    };

    /// Malformed or unsupported table specification, excess input, or a resource refusal.
    pub const OpenError = MarkerReader.Error || error{ EncodedBudgetExceeded, TrailingData };

    /// Copies definitions from one tables-only stream without allocating. The bytes can be released
    /// on return. Include the start and end markers and no trailing bytes or picture data. The last
    /// definition of each kind and slot wins. Comments and application data are ignored. Restart
    /// intervals and arithmetic coding settings start fresh for each picture.
    pub fn open(bytes: []const u8, limits: Limits) OpenError!Tables {
        if (bytes.len > limits.maximum_encoded_bytes) return error.EncodedBudgetExceeded;
        var reader: MarkerReader = .{ .bytes = bytes, .remaining_markers = limits.maximum_markers };
        const start = (try reader.next()) orelse return error.TruncatedJpeg;
        if (start.marker != .start_of_image) return error.InvalidJpeg;
        var tables: CodingTables = undefined;
        try tables.init(.{});
        while (try reader.next()) |record| {
            switch (record.marker) {
                .quantization_tables => try tables.loadQuantizers(record.payload),
                .huffman_tables => try tables.loadHuffman(record.payload),
                .arithmetic_conditioning => try tables.loadArithmetic(record.payload),
                .restart_interval => if (record.payload.len != 2) return error.InvalidJpeg,
                .end_of_image => {
                    if (reader.offset != bytes.len) return error.TrailingData;
                    return tables.definitions;
                },
                .comment => {},
                else => if (!record.marker.isApplication()) return error.UnsupportedJpeg,
            }
        }
        return error.TruncatedJpeg;
    }
};

pub const DefinitionError = HuffmanTable.DefinitionError;
pub const Error = DefinitionError || error{MissingJpegTable};

pub fn init(self: *CodingTables, definitions: Tables) DefinitionError!void {
    try validateDefinitions(&definitions);
    self.initValidated(definitions);
}

/// Checks inherited definitions before a decoder adopts them.
pub fn validateDefinitions(definitions: *const Tables) DefinitionError!void {
    for (0..4) |index| {
        if (definitions.quantizers[index]) |quantizer| {
            for (quantizer.values) |value| {
                if (value == 0 or (!quantizer.wide and value > 255)) return error.InvalidJpeg;
            }
        }
        if (definitions.dc[index]) |*definition| try HuffmanTable.validateDefinition(definition);
        if (definitions.ac[index]) |*definition| try HuffmanTable.validateDefinition(definition);
    }
}

/// Installs definitions checked by validateDefinitions. Huffman lookups compile when bound.
pub fn initValidated(self: *CodingTables, definitions: Tables) void {
    self.definitions = definitions;
    self.arithmetic = .{};
    self.quantizer_versions = @splat(0);
    self.compiled_dc = 0;
    self.compiled_ac = 0;
}

pub fn loadQuantizers(self: *CodingTables, payload: []const u8) DefinitionError!void {
    if (payload.len == 0) return error.InvalidJpeg;
    var remaining = payload;
    while (remaining.len != 0) {
        const precision = remaining[0] >> 4;
        const destination = remaining[0] & 15;
        if (precision > 1 or destination >= 4) return error.InvalidJpeg;
        remaining = remaining[1..];
        const entry_bytes: usize = 1 + @as(usize, precision);
        if (remaining.len < 64 * entry_bytes) return error.InvalidJpeg;
        var values: dct.Quantization = undefined;
        // The file groups low frequencies first. Callers and the inverse transform both index the
        // matrix by row and column, so undo the zigzag order once as each table arrives.
        for (dct.zigzag, 0..) |position, index| {
            const value = if (entry_bytes == 1) remaining[index] else std.mem.readInt(
                u16,
                remaining[2 * index ..][0..2],
                .big,
            );
            if (value == 0) return error.InvalidJpeg;
            values[position] = value;
        }
        self.definitions.quantizers[destination] = .{ .values = values, .wide = precision == 1 };
        // Each advance consumes a complete 65-byte or 129-byte definition from this input.
        self.quantizer_versions[destination] += 1;
        remaining = remaining[64 * entry_bytes ..];
    }
}

/// Validates and stores the definitions in a DHT marker.
pub fn loadHuffman(self: *CodingTables, payload: []const u8) DefinitionError!void {
    if (payload.len == 0) return error.InvalidJpeg;
    var remaining = payload;
    while (remaining.len != 0) {
        if (remaining.len < 17) return error.InvalidJpeg;
        const class = remaining[0] >> 4;
        const destination = remaining[0] & 15;
        if (class > 1 or destination >= 4) return error.InvalidJpeg;
        var definition: Tables.Huffman = .{ .counts = remaining[1..17].* };
        remaining = remaining[17..];
        var count: usize = 0;
        for (definition.counts) |length_count| count += length_count;
        if (count > definition.symbols.len or count > remaining.len) return error.InvalidJpeg;
        @memcpy(definition.symbols[0..count], remaining[0..count]);
        try HuffmanTable.validateDefinition(&definition);
        const bit = @as(u4, 1) << @as(u2, @intCast(destination));
        if (class == 0) {
            self.definitions.dc[destination] = definition;
            self.compiled_dc &= ~bit;
        } else {
            self.definitions.ac[destination] = definition;
            self.compiled_ac &= ~bit;
        }
        remaining = remaining[count..];
    }
}

pub fn loadArithmetic(self: *CodingTables, payload: []const u8) DefinitionError!void {
    // Some producers write an empty DAC before refinement scans with no conditioning changes.
    if (payload.len % 2 != 0) return error.InvalidJpeg;
    var index: usize = 0;
    while (index < payload.len) : (index += 2) {
        const selector = payload[index];
        const destination = selector & 15;
        const value = payload[index + 1];
        if (destination >= 4) return error.InvalidJpeg;
        switch (selector >> 4) {
            0 => {
                const lower: u4 = @truncate(value);
                const upper: u4 = @truncate(value >> 4);
                if (lower > upper) return error.InvalidJpeg;
                self.arithmetic.dc[destination] = .{ .lower = lower, .upper = upper };
            },
            1 => {
                if (value == 0 or value > 63) return error.InvalidJpeg;
                self.arithmetic.ac[destination] = @intCast(value);
            },
            else => return error.InvalidJpeg,
        }
    }
}

/// Binds the current DC definition to a scan.
pub fn dc(self: *CodingTables, index: u8) Error!*const HuffmanTable {
    return self.bindHuffman(index, .dc);
}

/// Binds the current AC definition to a scan.
pub fn ac(self: *CodingTables, index: u8) Error!*const HuffmanTable {
    return self.bindHuffman(index, .ac);
}

fn bindHuffman(
    self: *CodingTables,
    index: u8,
    comptime class: HuffmanTable.Class,
) Error!*const HuffmanTable {
    const definitions = if (class == .dc) &self.definitions.dc else &self.definitions.ac;
    const definition = if (definitions[index]) |*present|
        present
    else
        return error.MissingJpegTable;
    const table = if (class == .dc) &self.dc_tables[index] else &self.ac_tables[index];
    const compiled = if (class == .dc) &self.compiled_dc else &self.compiled_ac;
    const bit = @as(u4, 1) << @as(u2, @intCast(index));
    if (compiled.* & bit == 0) {
        table.compile(definition, class) catch unreachable;
        compiled.* |= bit;
    }
    return table;
}

test "conditioning records replace a destination and reset for each picture" {
    const testing = std.testing;
    var tables: CodingTables = undefined;
    try tables.init(.{});
    try tables.loadArithmetic(&.{ 2, 0x42, 0x13, 63, 2, 0x54 });
    try tables.loadArithmetic(&.{});
    try testing.expectEqual(4, tables.arithmetic.dc[2].lower);
    try testing.expectEqual(5, tables.arithmetic.dc[2].upper);
    try testing.expectEqual(5, tables.arithmetic.ac[0]);
    try testing.expectEqual(63, tables.arithmetic.ac[3]);
    try testing.expectError(error.InvalidJpeg, tables.loadArithmetic(&.{ 0, 0x25 }));
    try testing.expectError(error.InvalidJpeg, tables.loadArithmetic(&.{ 0x11, 0 }));
    try testing.expectError(error.InvalidJpeg, tables.loadArithmetic(&.{ 0x14, 5 }));
    try testing.expectError(error.InvalidJpeg, tables.loadArithmetic(&.{ 0x20, 5 }));
    try testing.expectError(error.InvalidJpeg, tables.loadArithmetic(&.{0x13}));
    try tables.init(tables.definitions);
    try testing.expectEqual(ArithmeticConditioning{}, tables.arithmetic);
}

test "table streams copy quantization and bound their marker framing" {
    const header = [_]u8{ 0xff, 0xd8, 0xff, 0xdb, 0, 67, 0 };
    var bytes = header ++ @as([64]u8, @splat(3)) ++ [_]u8{ 0xff, 0xd9 };
    const tables = try Tables.open(&bytes, .{ .maximum_markers = 3 });
    try std.testing.expectEqual(3, tables.quantizers[0].?.values[0]);
    try std.testing.expectError(
        error.MarkerLimitExceeded,
        Tables.open(&bytes, .{ .maximum_markers = 2 }),
    );
    bytes[header.len] = 0;
    try std.testing.expectEqual(3, tables.quantizers[0].?.values[0]);
    try std.testing.expectError(error.InvalidJpeg, Tables.open(&bytes, .{}));
}
