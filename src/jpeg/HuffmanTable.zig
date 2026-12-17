//! Builds and reads a canonical JPEG Huffman code. Up to eleven bits select a fast prefix. Longer
//! codes use the first code and symbol index at each length. Short entries can carry the signed
//! amplitude together with the symbol, saving a second reservoir read.

const std = @import("std");
const builtin = @import("builtin");
const EntropyReader = @import("EntropyReader.zig");
const HuffmanTable = @This();

counts: [16]u8,
first_codes: [16]u32,
first_symbols: [16]u16,
symbols: [256]u8,
// Symbol zero encodes a zero DC difference or an AC end-of-block.
zero_code: ShortCode,
lookup: [1 << prefix_bits]Prefix,

/// A mapping from variable-length bit patterns to symbols. JPEG assigns the patterns in order from
/// shortest to longest, so the counts and ordered symbols describe the entire mapping.
pub const Definition = struct {
    /// Number of codes at each length. Index zero counts one-bit codes and index 15 counts
    /// sixteen-bit codes.
    counts: [16]u8,
    /// Symbols in code order. Add the counts to find how many entries are in use.
    symbols: [256]u8 = @splat(0),
};

pub const Error = EntropyReader.Error;
pub const DefinitionError = error{InvalidJpeg};

const ShortCode = struct {
    mask: u64 = 0,
    // An absent code has an empty mask and a pattern that cannot match it.
    bits: u64 = 1,
    length: u4 = 0,
};

pub const prefix_bits = 11;

const SymbolCode = packed struct(u12) { symbol: u8, length: u4 };
const AcValue = packed struct(u12) { amplitude: i8, zeroes: u4 };
pub const Class = enum { dc, ac };

/// A two-byte entry for an eleven-bit lookahead.
pub const Prefix = packed struct(u16) {
    // With a nonzero span, this holds a signed DC difference or an AC amplitude and zero run.
    // Otherwise it holds the symbol and code length. A zero code length is a lookup miss.
    payload: u12 = 0,
    /// Bit count of a complete code and amplitude, or zero for a symbol-only entry.
    combined_bits: u4 = 0,

    pub inline fn acValue(self: Prefix) AcValue {
        return @bitCast(self.payload);
    }

    pub inline fn dcDifference(self: Prefix) i12 {
        return @bitCast(self.payload);
    }

    /// Returns the length of the end-of-block code in an AC prefix.
    pub inline fn endOfBlockLength(self: Prefix) u4 {
        const short: SymbolCode = @bitCast(self.payload);
        // A complete AC amplitude is nonzero, so the low byte also excludes those entries.
        return if (short.symbol == 0) short.length else 0;
    }

    inline fn code(self: Prefix, comptime class: Class) SymbolCode {
        if (self.combined_bits == 0) return @bitCast(self.payload);
        // JPEG's amplitude category is the bit length of its absolute value.
        const amplitude: i16 = if (class == .ac) self.acValue().amplitude else self.dcDifference();
        const size: u4 = @intCast(@bitSizeOf(u16) - @clz(@abs(amplitude)));
        const run: u8 = if (class == .ac) @as(u8, self.acValue().zeroes) << 4 else 0;
        return .{ .symbol = run | size, .length = self.combined_bits - size };
    }
};

/// Groups one or two sequential AC coefficients for compact staging.
pub const AcPairLookup = AcGroupLookup(10, false);
/// Groups coefficients for the band reader, optionally including an end-of-block code.
pub const BandAcLookup = AcGroupLookup(prefix_bits, true);

const StagedAcPair = packed struct(u32) {
    bits: u4 = 0,
    first_run: u4 = 0,
    second_amplitude: i8 = 0,
    // The compact record writer takes the signed coefficient in a ten-bit field.
    first_amplitude: u10 = 0,
    last_offset: u5 = 0,
    end_of_block: bool = false,
};

const BandAcGroup = packed struct(u32) {
    // The low six bits hold the span. The wide replay loop also uses the high bit to stop.
    bits: u8 = 0,
    first_amplitude: i8 = 0,
    first_run: u4 = 0,
    // Offset from the current zigzag position to the group's last coefficient.
    last_offset: u5 = 0,
    // A terminal group has one coefficient followed by the end-of-block code.
    end_of_block: bool = false,
    // Six bits leave room for the byte span. Zero denotes a single coefficient.
    second_amplitude: i6 = 0,

    /// Dense replay can finish one amplitude with bits following the eleven-bit prefix.
    pub const maximum_span: u5 = 16;

    pub const signed_remainder = builtin.cpu.has(
        .x86,
        .avx512bw,
    ) and builtin.cpu.has(.x86, .avx512vnni);
    const end_in_span = 128;

    /// Returns the number of coded bits consumed by the group.
    pub inline fn length(self: BandAcGroup) u6 {
        return if (signed_remainder) @truncate(self.bits) else @intCast(self.bits);
    }

    /// Returns the remaining bit count with its sign set for an end-of-block group.
    pub inline fn remainingBits(self: BandAcGroup, buffered: u8) i8 {
        comptime std.debug.assert(signed_remainder);
        return @bitCast(buffered -% self.bits);
    }

    const ExtendedAmplitude = packed struct(u32) {
        // A zero grouped span leaves this entry's payload available for the longer amplitude.
        group_bits: u8 = 0,
        span: u5,
        missing_bits: u3,
        amplitude_base: i12,
        run: u4,

        inline fn init(prefix_value: Prefix, index: usize) ?ExtendedAmplitude {
            const code_value: SymbolCode = @bitCast(prefix_value.payload);
            const size: u4 = @truncate(code_value.symbol);
            const span = @as(u5, code_value.length) + size;
            if (code_value.length == 0 or code_value.length >= prefix_bits or size == 0 or size >
                10 or span > maximum_span) return null;
            const missing_bits: u3 = @intCast(span -| prefix_bits);
            const extra_index_bits = prefix_bits -| span;
            const count: u5 = size;
            const low = (@as(u32, @intCast(index)) >> extra_index_bits) << missing_bits;
            const magnitude = low & ((@as(u32, 1) << count) - 1);
            return .{
                .span = span,
                .missing_bits = missing_bits,
                .amplitude_base = @intCast(EntropyReader.signedMagnitude(magnitude, count)),
                .run = @truncate(code_value.symbol >> 4),
            };
        }

        pub inline fn amplitude(self: ExtendedAmplitude, reservoir: u64) i16 {
            const tail: u16 = @truncate(reservoir >> @as(u6, @intCast(64 - @as(u7, self.span))));
            const mask = (@as(u16, 1) << self.missing_bits) - 1;
            return @as(i16, self.amplitude_base) + @as(i16, @intCast(tail & mask));
        }
    };

    pub inline fn extendedAmplitude(self: BandAcGroup) ExtendedAmplitude {
        return @bitCast(self);
    }

    /// Returns the ordinary prefix carried by a replay entry with no group.
    pub inline fn ungroupedPrefix(self: BandAcGroup) Prefix {
        std.debug.assert(self.bits == 0);
        const value: u32 = @bitCast(self);
        return @bitCast(@as(u16, @truncate(value >> 16)));
    }
};

fn AcGroupLookup(comptime width: usize, comptime for_bands: bool) type {
    return struct {
        entries: [1 << lookahead_bits]Entry,

        pub const lookahead_bits = width;
        pub const Entry = if (for_bands) BandAcGroup else StagedAcPair;
        const Self = @This();

        /// Builds the lookup and reports whether enough prefixes combine two codes. A group can
        /// carry two coefficients or a coefficient followed by the end-of-block code.
        pub fn prepare(self: *Self, table: *const HuffmanTable, group_end_of_block: bool) bool {
            const prefix_mask = (1 << prefix_bits) - 1;
            var groups: usize = 0;
            for (&self.entries, 0..) |*destination, index| {
                const prefix_index = index << (prefix_bits - lookahead_bits);
                const first = table.lookup[prefix_index];
                var entry: Entry = .{};
                if (first.combined_bits != 0 and first.combined_bits <= lookahead_bits) {
                    const value = first.acValue();
                    const record_amplitude: i10 = value.amplitude;
                    entry.first_amplitude = if (for_bands) value.amplitude else @bitCast(
                        record_amplitude,
                    );
                    entry.first_run = value.zeroes;
                    entry.bits = first.combined_bits;
                    entry.last_offset = entry.first_run;
                    const available = lookahead_bits - first.combined_bits;
                    const following = (prefix_index << first.combined_bits) & prefix_mask;
                    const second = table.lookup[following];
                    if (second.combined_bits != 0 and second.combined_bits <= available) {
                        const next = second.acValue();
                        // A replay pair that cannot represent the second coefficient leaves it for
                        // the next lookup.
                        if (std.math.cast(
                            @TypeOf(entry.second_amplitude),
                            next.amplitude,
                        )) |amplitude| {
                            entry.second_amplitude = amplitude;
                            entry.last_offset += @as(u5, next.zeroes) + 1;
                            entry.bits += second.combined_bits;
                            groups += 1;
                        }
                    } else if (for_bands and group_end_of_block) {
                        const end = second.endOfBlockLength();
                        if (end != 0 and end <= available) {
                            entry.bits += end;
                            entry.end_of_block = true;
                            if (BandAcGroup.signed_remainder) entry.bits |= BandAcGroup.end_in_span;
                            groups += 1;
                        }
                    }
                }
                if (for_bands and entry.bits == 0 and !group_end_of_block) {
                    if (BandAcGroup.ExtendedAmplitude.init(first, prefix_index)) |extension| {
                        destination.* = @bitCast(extension);
                        continue;
                    }
                }
                // Replay can fall back to the ordinary prefix without a second table load.
                destination.* = if (for_bands and entry.bits == 0) @bitCast(
                    @as(u32, @as(u16, @bitCast(first))) << 16,
                ) else entry;
            }
            // An end-of-block group also ends the coefficient loop, so it takes fewer grouped
            // prefixes to pay for the larger table.
            const minimum = if (for_bands and group_end_of_block) self.entries.len / 8 else self
                .entries.len / 4;
            return groups >= minimum;
        }

        pub inline fn prefix(self: *const Self, reservoir: u64) Entry {
            return self.entries[@as(usize, @intCast(reservoir >> (64 - lookahead_bits)))];
        }
    };
}

/// Groups sequential AC codes in one prefix. The last amplitude can extend past the prefix. Checks
/// a group of AC codes and advances through the block without storing coefficients. Replay can
/// reconstruct the accepted blocks later from the same entropy and tables.
pub const ValidationLookup = struct {
    // Separate byte loads let validation shift the reservoir independently of the advance.
    /// Coded bits consumed by each prefix, including any end-of-block code.
    spans: [entry_count]u8,
    /// Spectral positions advanced by each prefix, with bit seven set for end-of-block.
    advances: [entry_count]u8,

    pub const lookahead_bits = 12;
    const entry_count = 1 << lookahead_bits;
    /// A complete group always fits this many buffered bits.
    pub const maximum_span: u5 = 16;

    const Entry = packed struct(u16) {
        /// Coded bits in the group, including any trailing end-of-block code.
        bits: u8 = 0,
        /// Spectral positions advanced by the group. A miss cannot fit in a block.
        advance: u7 = 0,
        /// The span includes an end-of-block code after the last coefficient.
        end_of_block: bool = false,

        /// Returns the coefficient advance with bit seven set for end-of-block. Validation
        /// subtracts it to detect both exits with the same bound check.
        inline fn advanceWithEnd(self: Entry) u8 {
            return @truncate(@as(u16, @bitCast(self)) >> 8);
        }
    };

    pub fn init(table: *const HuffmanTable) ValidationLookup {
        var lookup: ValidationLookup = undefined;
        // A nonterminal code and its amplitude consume at least two bits. Build only the suffix
        // widths that can follow the shortest usable span.
        const largest_suffix = lookahead_bits - 2;
        var shorter: [(1 << (largest_suffix + 1)) - 2]Entry = undefined;
        var shortest_span: usize = lookahead_bits;
        for (table.counts[0 .. lookahead_bits - 1], 1..) |count, length| {
            if (length + 1 >= shortest_span) break;
            const first = table.first_symbols[length - 1];
            for (table.symbols[first..][0..count]) |value| {
                const size = value & 15;
                if (size != 0 and size <= 10) shortest_span = @min(shortest_span, length + size);
            }
        }
        const maximum_width = lookahead_bits - shortest_span;
        for (1..maximum_width + 1) |width| {
            const count = @as(usize, 1) << @intCast(width);
            const offset = count - 2;
            fillWidth(table, width, shorter[0..offset], shorter[offset..][0..count]);
        }
        var entries: [entry_count]Entry = undefined;
        fillWidth(table, lookahead_bits, &shorter, &entries);
        for (entries, &lookup.spans, &lookup.advances) |entry, *span, *advance| {
            span.* = entry.bits;
            advance.* = entry.advanceWithEnd();
        }
        return lookup;
    }

    fn fillWidth(
        table: *const HuffmanTable,
        width: usize,
        shorter: []const Entry,
        entries: []Entry,
    ) void {
        // An intermediate miss adds nothing to its prefix. A final miss fails the same bound as a
        // run beyond the last coefficient.
        const unmatched: Entry = if (width == lookahead_bits) .{
            .advance = std.math.maxInt(u7),
        } else .{};
        @memset(entries, unmatched);
        for (0..width) |index| {
            const length = index + 1;
            const first_code = table.first_codes[index];
            const first_symbol = table.first_symbols[index];
            const remaining = width - length;
            // A suffix can extend past its prefix by the same amount as the full group.
            const maximum_size = @min(10, remaining + (maximum_span - lookahead_bits));
            const prefix_count = @as(usize, 1) << @intCast(remaining);
            for (0..table.counts[index]) |code| {
                const value = table.symbols[first_symbol + code];
                const size: u4 = @truncate(value);
                const first = (first_code + code) << @intCast(remaining);
                const prefixes = entries[first..][0..prefix_count];
                if (value == 0) {
                    @memset(prefixes, .{ .bits = @intCast(length), .end_of_block = true });
                    continue;
                }
                if (size == 0 or size > maximum_size) continue;

                const span = length + size;
                const head: Entry = .{
                    .advance = @as(u7, @intCast(value >> 4)) + 1,
                    .bits = @intCast(span),
                };
                if (span >= width) {
                    // The amplitude can extend past the prefix when its code fits.
                    @memset(prefixes, head);
                    continue;
                }
                const suffix_count = @as(usize, 1) << @intCast(width - span);
                const suffixes = shorter[suffix_count - 2 ..][0..suffix_count];
                const packed_head: u16 = @bitCast(head);
                for (0..prefix_count / suffix_count) |amplitude| {
                    const copies = prefixes[amplitude * suffix_count ..][0..suffix_count];
                    for (copies, suffixes) |*entry, suffix| {
                        // The fields fit independently. The leading code contributes no terminal
                        // bits, and an incomplete suffix contributes zero.
                        entry.* = @bitCast(packed_head + @as(u16, @bitCast(suffix)));
                    }
                }
            }
        }
    }

    comptime {
        const maximum_codes = (lookahead_bits + 1) / 2;
        std.debug.assert(maximum_codes * 16 <= std.math.maxInt(u7));
    }

    pub inline fn prefixIndex(reservoir: u64) usize {
        return @intCast(reservoir >> (64 - lookahead_bits));
    }

    fn entryAt(self: *const ValidationLookup, index: usize) Entry {
        const advance = self.advances[index];
        return .{
            .bits = self.spans[index],
            .advance = @truncate(advance),
            .end_of_block = advance >= 128,
        };
    }
};

/// Checks the canonical lengths and reserves the all-one code for entropy padding.
pub fn validateDefinition(definition: *const Definition) DefinitionError!void {
    var code: u32 = 0;
    var symbols: usize = 0;
    for (definition.counts, 1..) |count, length| {
        const limit = @as(u32, 1) << @as(u5, @intCast(length));
        const last = code + count;
        symbols += count;
        if (last > limit or (count != 0 and last == limit) or symbols > definition.symbols.len)
            return error.InvalidJpeg;
        code = last << 1;
    }
}

pub fn compile(
    self: *HuffmanTable,
    definition: *const Definition,
    class: Class,
) DefinitionError!void {
    try validateDefinition(definition);
    self.counts = definition.counts;
    self.symbols = definition.symbols;
    @memset(&self.lookup, .{});
    self.zero_code = .{};
    var code: u32 = 0;
    var symbol_index: u16 = 0;
    for (definition.counts, 1..) |count, length| {
        self.first_codes[length - 1] = code;
        self.first_symbols[length - 1] = symbol_index;
        if (length <= prefix_bits) {
            const suffix: u5 = @intCast(prefix_bits - length);
            const prefix_count = @as(usize, 1) << suffix;
            for (0..count) |index| {
                const decoded = definition.symbols[symbol_index + index];
                if (decoded == 0 and self.zero_code.length == 0) {
                    const shift: u6 = @intCast(64 - length);
                    self.zero_code = .{
                        .mask = @as(u64, std.math.maxInt(u64)) << shift,
                        .bits = @as(u64, code + index) << shift,
                        .length = @intCast(length),
                    };
                }
                const short: SymbolCode = .{ .symbol = decoded, .length = @intCast(length) };
                const entry: Prefix = .{ .payload = @bitCast(short) };
                const first = (code + index) << suffix;
                const entries = self.lookup[first..][0..prefix_count];
                const magnitude_bits = if (class == .ac) decoded & 15 else decoded;
                // The packed AC value needs a signed byte as well as the zero run.
                const packs_amplitude = class == .dc or (magnitude_bits != 0 and magnitude_bits <=
                    7);
                if (magnitude_bits <= suffix and packs_amplitude) {
                    const size: u5 = @intCast(magnitude_bits);
                    const duplicate_count = @as(usize, 1) << (suffix - size);
                    const value_count = @as(usize, 1) << size;
                    for (0..value_count) |magnitude| {
                        const amplitude = if (size != 0) EntropyReader.signedMagnitude(
                            @intCast(magnitude),
                            size,
                        ) else 0;
                        const payload: u12 = if (class == .ac) @bitCast(AcValue{
                            .amplitude = @intCast(amplitude),
                            .zeroes = @intCast(decoded >> 4),
                        }) else @bitCast(@as(i12, @intCast(amplitude)));
                        const value: Prefix = .{
                            .payload = payload,
                            .combined_bits = @intCast(length + size),
                        };
                        @memset(entries[magnitude * duplicate_count ..][0..duplicate_count], value);
                    }
                } else @memset(entries, entry);
            }
        }
        code = (code + count) << 1;
        symbol_index += count;
    }
}

/// Looks up the high `prefix_bits` of a left-aligned reservoir. A caller using a zero-padded prefix
/// must check that the whole code or combined span fits the bits it has.
pub inline fn prefix(self: *const HuffmanTable, reservoir: u64) Prefix {
    const index: usize = @intCast(reservoir >> (64 - prefix_bits));
    return self.lookup[index];
}

/// Consumes the cached end-of-block code when its bits are already buffered.
pub inline fn consumeEndOfBlock(self: *const HuffmanTable, reader: *EntropyReader) bool {
    const code = self.zero_code;
    if (reader.bits & code.mask != code.bits or code.length > reader.bit_count) return false;
    reader.consume(code.length);
    return true;
}

pub inline fn symbol(
    self: *const HuffmanTable,
    reader: *EntropyReader,
    comptime class: Class,
) Error!u8 {
    const entry = if (try reader.ensure(prefix_bits)) self.prefix(reader.bits) else Prefix{};
    return self.symbolFromPrefix(entry, reader, class);
}

pub inline fn symbolFromPrefix(
    self: *const HuffmanTable,
    entry: Prefix,
    reader: *EntropyReader,
    comptime class: Class,
) Error!u8 {
    const short = entry.code(class);
    if (short.length == 0) {
        const decoded = try self.readLongSymbol(reader.*);
        reader.bits = decoded.bits;
        reader.offset = decoded.offset;
        reader.bit_count = decoded.bit_count;
        return decoded.symbol;
    }
    reader.consume(short.length);
    return short.symbol;
}

const LongSymbol = struct { bits: u64, offset: usize, bit_count: u6, symbol: u8 };

// Let the uncommon path work on its own cursor. Publish its position only after a complete code.
noinline fn readLongSymbol(self: *const HuffmanTable, input: EntropyReader) Error!LongSymbol {
    var reader = input;
    const value = try self.longCode(&reader);
    return .{
        .bits = reader.bits,
        .offset = reader.offset,
        .bit_count = reader.bit_count,
        .symbol = value,
    };
}

fn longCode(self: *const HuffmanTable, reader: *EntropyReader) Error!u8 {
    // A buffered miss excludes every code at or below the lookup length.
    if (reader.bit_count >= 16) {
        const lookahead: u32 = @intCast(reader.bits >> 48);
        var length: u5 = prefix_bits + 1;
        while (length <= 16) : (length += 1) {
            const code = lookahead >> (16 - length);
            const index = length - 1;
            const start = self.first_codes[index];
            if (code -% start < self.counts[index]) {
                reader.consume(length);
                return self.symbols[self.first_symbols[index] + code - start];
            }
        }
        return error.InvalidJpeg;
    }
    // At a marker, the reservoir may hold a complete code with less than the lookahead available.
    const known_prefix = reader.bit_count >= prefix_bits;
    const first: usize = if (known_prefix) prefix_bits else 0;
    var code: u32 = if (known_prefix) try reader.read(prefix_bits) else 0;
    for (
        self.first_codes[first..],
        self.counts[first..],
        self.first_symbols[first..],
    ) |start, count, index| {
        code = (code << 1) | try reader.read(1);
        if (code >= start and code - start < count) return self.symbols[index + code - start];
    }
    return error.InvalidJpeg;
}

test "canonical codes reject all-one padding and admit sixteen-bit symbols" {
    var table: HuffmanTable = undefined;
    var definition: Definition = .{ .counts = @splat(0) };
    definition.counts[0] = 2;
    try std.testing.expectError(error.InvalidJpeg, table.compile(&definition, .dc));
    definition.counts[0] = 1;
    definition.counts[15] = 1;
    definition.symbols[0] = 0;
    definition.symbols[1] = 27;
    try table.compile(&definition, .dc);
    const bytes = [_]u8{ 0x80, 0, 0xff, 0xd9 };
    var reader: EntropyReader = .{ .bytes = &bytes, .offset = 0 };
    try std.testing.expectEqual(27, try table.symbol(&reader, .dc));
    try std.testing.expectEqual(0xd9, (try reader.boundary()).marker);

    reader = .{ .bytes = &.{ 0x80, 0xff, 0xd9 }, .offset = 0 };
    try std.testing.expect(!try reader.ensure(prefix_bits));
    const before = reader;
    try std.testing.expectError(error.InvalidJpeg, table.symbolFromPrefix(.{}, &reader, .dc));
    try std.testing.expectEqualDeep(before, reader);
}

test "combined AC prefixes leave magnitude bits for a symbol-only read" {
    var table: HuffmanTable = undefined;
    var definition: Definition = .{ .counts = @splat(0) };
    definition.counts[0] = 1;
    definition.symbols[0] = 0x21;
    try table.compile(&definition, .ac);

    const bytes = [_]u8{ 0x40, 0, 0xff, 0xd9 };
    var reader: EntropyReader = .{ .bytes = &bytes, .offset = 0 };
    try std.testing.expect(try reader.ensure(prefix_bits));
    const entry = table.prefix(reader.bits);
    try std.testing.expectEqual(2, entry.combined_bits);
    try std.testing.expectEqual(1, entry.acValue().amplitude);
    try std.testing.expectEqual(0x21, try table.symbolFromPrefix(entry, &reader, .ac));
    try std.testing.expectEqual(1, try reader.magnitude(1));
}

test "eleven buffered bits combine a code with either sign of a nonzero AC value" {
    var table: HuffmanTable = undefined;
    var definition: Definition = .{ .counts = @splat(0) };
    definition.counts[3] = 1;
    definition.symbols[0] = 0x27;
    try table.compile(&definition, .ac);

    const positive = table.prefix(@as(u64, 73) << (64 - 11));
    const negative = table.prefix(@as(u64, 127 - 73) << (64 - 11));
    try std.testing.expectEqual(11, positive.combined_bits);
    try std.testing.expectEqual(11, negative.combined_bits);
    try std.testing.expectEqual(0, positive.endOfBlockLength());
    try std.testing.expectEqual(0, negative.endOfBlockLength());
    try std.testing.expectEqualDeep(AcValue{ .amplitude = 73, .zeroes = 2 }, positive.acValue());
    try std.testing.expectEqualDeep(AcValue{ .amplitude = -73, .zeroes = 2 }, negative.acValue());
    try std.testing.expectEqualDeep(SymbolCode{ .symbol = 0x27, .length = 4 }, negative.code(.ac));
}

test "a cached end-of-block code needs a complete match in the reservoir" {
    var definition: Definition = .{ .counts = @splat(0) };
    definition.counts[1] = 2;
    definition.symbols[1] = 1;
    var table: HuffmanTable = undefined;
    try table.compile(&definition, .ac);

    var reader: EntropyReader = .{ .bytes = &.{}, .offset = 0, .bit_count = 1 };
    try std.testing.expect(!table.consumeEndOfBlock(&reader));
    try std.testing.expectEqual(1, reader.bit_count);
    reader.bit_count = 2;
    reader.bits = 1 << 62;
    try std.testing.expect(!table.consumeEndOfBlock(&reader));
    try std.testing.expectEqual(2, reader.bit_count);
    reader.bits = 0;
    try std.testing.expect(table.consumeEndOfBlock(&reader));
    try std.testing.expectEqual(0, reader.bit_count);

    definition.symbols[0..2].* = .{ 1, 2 };
    try table.compile(&definition, .ac);
    reader.bit_count = std.math.maxInt(u6);
    try std.testing.expect(!table.consumeEndOfBlock(&reader));
    try std.testing.expectEqual(std.math.maxInt(u6), reader.bit_count);
    try std.testing.expectEqual(0, reader.bits);
}

test "band AC groups leave a large second amplitude for the next lookup" {
    var definition: Definition = .{ .counts = @splat(0) };
    definition.counts[0] = 1;
    definition.counts[1] = 1;
    definition.symbols[0..2].* = .{ 0x01, 0x06 };
    var table: HuffmanTable = undefined;
    try table.compile(&definition, .ac);

    var lookup: BandAcLookup = undefined;
    try std.testing.expect(lookup.prepare(&table, true));
    const Entry = BandAcLookup.Entry;
    // Code 0 takes one amplitude bit and code 10 takes six. The trailing 11 has no code.
    const positive: u64 = @as(u64, 0b01_10_110000_11) << 52;
    const first = lookup.prefix(positive);
    try std.testing.expectEqual(Entry{ .bits = 2, .first_amplitude = 1 }, first);
    try std.testing.expectEqual(
        Entry{ .bits = 8, .first_amplitude = 48 },
        lookup.prefix(positive << @as(u6, @intCast(first.bits))),
    );

    const negative: u64 = @as(u64, 0b01_10_011111_0) << (64 - BandAcLookup.lookahead_bits);
    try std.testing.expectEqual(
        Entry{ .bits = 10, .first_amplitude = 1, .second_amplitude = -32, .last_offset = 1 },
        lookup.prefix(negative),
    );
}

test "band AC lookup counts groups ending the block" {
    var definition: Definition = .{ .counts = @splat(0) };
    definition.counts[0..2].* = .{ 1, 1 };
    definition.symbols[0..2].* = .{ 0x06, 0x00 };
    var table: HuffmanTable = undefined;
    try table.compile(&definition, .ac);

    var lookup: BandAcLookup = undefined;
    // Two seven-bit coefficients cannot share an eleven-bit prefix. A coefficient and the two-bit
    // end code fit in one eighth of the prefixes.
    try std.testing.expect(!lookup.prepare(&table, false));
    try std.testing.expect(lookup.prepare(&table, true));
    const bits = @as(u64, 0b0_100001_10) << (64 - 9);
    const group = lookup.prefix(bits);
    try std.testing.expectEqual(@as(u6, 9), group.length());
    try std.testing.expectEqual(@as(i8, 33), group.first_amplitude);
    try std.testing.expect(group.end_of_block);
    if (BandAcGroup.signed_remainder) {
        try std.testing.expectEqual(@as(i8, -128), group.remainingBits(9));
        try std.testing.expectEqual(@as(i8, -74), group.remainingBits(63));
    }
}

test "validation prefixes preserve amplitudes past the lookup and trailing end codes" {
    const definition: Definition = .{
        .counts = .{ 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0 },
        .symbols = [_]u8{ 0x01, 0x02, 0x00, 0xf0, 0xfa, 0xfb, 0x11 } ++ @as([249]u8, @splat(0)),
    };
    var table: HuffmanTable = undefined;
    try table.compile(&definition, .ac);
    const lookup = ValidationLookup.init(&table);
    const cases = [_]struct {
        prefix: u12,
        entry: ValidationLookup.Entry,
    }{
        .{
            .prefix = 0b01_1001_110_000,
            .entry = .{ .advance = 2, .bits = 9, .end_of_block = true },
        },
        .{ .prefix = 0b01_01_11110_110, .entry = .{ .advance = 2, .bits = 4 } },
        .{ .prefix = 0b01_1110_000000, .entry = .{ .advance = 1, .bits = 2 } },
        .{ .prefix = 0b01_01_01_01_01_11, .entry = .{ .advance = 5, .bits = 10 } },
        .{ .prefix = 0b1110_00000000, .entry = .{ .advance = 127 } },
        .{ .prefix = 0b111110_000000, .entry = .{ .advance = 127 } },
        .{ .prefix = 0b111111_000000, .entry = .{ .advance = 2, .bits = 13 } },
    };
    for (cases) |case|
        try std.testing.expectEqual(case.entry, lookup.entryAt(case.prefix));
}

test "validation caps spans when no shorter AC groups are available" {
    var definition: Definition = .{ .counts = @splat(0) };
    definition.counts[0] = 1;
    definition.counts[10] = 1;
    definition.symbols[1] = 0x25;
    var table: HuffmanTable = undefined;
    try table.compile(&definition, .ac);

    const lookup = ValidationLookup.init(&table);
    const Entry = ValidationLookup.Entry;
    try std.testing.expectEqual(Entry{ .bits = 1, .end_of_block = true }, lookup.entryAt(0));
    try std.testing.expectEqual(
        Entry{ .advance = 3, .bits = 16 },
        lookup.entryAt(0b1000_0000_0000),
    );
    try std.testing.expectEqual(
        Entry{ .advance = 3, .bits = 16 },
        lookup.entryAt(0b1000_0000_0001),
    );
    try std.testing.expectEqual(Entry{ .advance = 127 }, lookup.entryAt(0b1000_0000_0010));

    definition.symbols[1] = 0x26;
    try table.compile(&definition, .ac);
    const longer = ValidationLookup.init(&table);
    try std.testing.expectEqual(Entry{ .advance = 127 }, longer.entryAt(0b1000_0000_0000));
}

test "an eleven-bit code can end with less than sixteen bits buffered" {
    var table: HuffmanTable = undefined;
    var definition: Definition = .{ .counts = @splat(0) };
    definition.counts[0] = 1;
    definition.counts[10] = 1;
    definition.symbols[1] = 19;
    try table.compile(&definition, .dc);
    var reader: EntropyReader = .{
        .bytes = &.{ 0xff, 0xd9 },
        .offset = 0,
        .bits = 1 << 63,
        .bit_count = 11,
    };
    try std.testing.expectEqual(19, try table.symbol(&reader, .dc));
    try std.testing.expectEqual(0, try reader.scanEnd());
}
