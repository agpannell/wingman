//! Unsigned EAC alpha8 and R11 blocks store a base, a multiplier, a modifier-table index and
//! sixteen three-bit selectors. Alpha8 reconstructs bytes; R11 reconstructs eleven-bit values. The
//! base, table and multiplier form a palette of eight possible values; each texel's selector
//! chooses one. Their field layout is shared, while base expansion and multiplier-zero rules
//! differ. Wire selectors advance down columns; caller sample arrays advance across rows.
//!
//! Fitting converts normalized-byte R11 input to nearest eleven-bit samples, scores all sixteen
//! texels in integer vector lanes and retains the first selector/candidate on equal error. Fast
//! considers four tables, balanced all sixteen, and refined also searches adjacent base/scale
//! pairs. Narrow R11 ranges additionally test multiplier zero. Alpha8 fitting always uses nonzero
//! multipliers; alpha8 decoding accepts stored zero. Constant mappings and wire facts live here.
const std = @import("std");
const memory = @import("../common/byte_ranges.zig");
const etc = @import("../etc.zig");

// One EAC header: both precisions share these fields but reconstruct different palettes.
const Encoding = struct {
    /// Raw eight-bit base code; R11 reconstructs base * 8 + 4 before modifiers.
    base: u8,
    /// One of sixteen signed-modifier tables.
    table: u4,
    /// Raw four-bit scale; zero has distinct alpha8 and R11 decoding rules.
    multiplier: u4,

    // Clamp in the selected precision. Alpha8 uses the raw base/scale; R11 expands the base, scales
    // nonzero multipliers by eight and treats zero as an unscaled modifier.
    fn palette(self: Encoding, comptime bits: u4) [8]u16 {
        std.debug.assert(bits == 8 or bits == 11);
        const base: i32 = if (bits == 8) self.base else @as(i32, self.base) * 8 + 4;
        const multiplier: i32 = blk: {
            if (bits == 8) break :blk self.multiplier;
            if (self.multiplier == 0) break :blk 1;
            break :blk @as(i32, self.multiplier) * 8;
        };
        var result: [8]u16 = undefined;
        for (&result, modifier_tables[self.table]) |*entry, modifier| {
            entry.* = @intCast(std.math.clamp(base + modifier * multiplier, 0, (1 << bits) - 1));
        }
        return result;
    }

    fn pack(self: Encoding, selectors: *const [16]u3, output: *[8]u8) void {
        const base_bits = @as(u16, self.base) << 8;
        const multiplier_bits = @as(u16, self.multiplier) << 4;
        const header = base_bits | multiplier_bits | self.table;
        var word = @as(u64, header) << 48;
        for (selectors, 0..) |selector, pixel| {
            const offset: u6 = @intCast(45 - ((pixel % 4) * 4 + pixel / 4) * 3);
            word |= @as(u64, selector) << offset;
        }
        std.mem.writeInt(u64, output, word, .big);
    }
};

/// Reads the first eight bytes as EAC alpha8 and writes sixteen opacity bytes in row order. In ETC2
/// RGBA this is the first block. A zero multiplier gives every texel the base value. The used
/// ranges must be separate. No allocation occurs. Spare capacity stays untouched and errors leave
/// the entire destination unchanged.
pub fn decodeAlphaBlock(encoded: []const u8, destination: []u8) etc.EacDecodeError!void {
    return decode(8, encoded, destination);
}

test decodeAlphaBlock {
    const encoded = [_]u8{ 103, 0x2d, 0x6d, 0xb6, 0xdb, 0x6d, 0xb6, 0xdb };
    var alpha: [16]u8 = undefined;
    try decodeAlphaBlock(&encoded, &alpha);
    try std.testing.expect(std.mem.allEqual(u8, &alpha, 83));
}

/// Reads the first eight bytes as unsigned EAC R11 and writes sixteen u16 samples in row order.
/// Each value is in 0..2047. Divide by 2047 in floating point for a fraction of full scale. For
/// unsigned RG11, decode red and green separately. The used ranges must be separate. No allocation
/// occurs. Spare capacity stays untouched and errors preserve all output.
pub fn decodeR11Block(encoded: []const u8, destination: []u16) etc.EacDecodeError!void {
    return decode(11, encoded, destination);
}

test decodeR11Block {
    const encoded = [_]u8{ 103, 0x2d, 0x6d, 0xb6, 0xdb, 0x6d, 0xb6, 0xdb };
    var red: [16]u16 = undefined;
    try decodeR11Block(&encoded, &red);
    try std.testing.expect(std.mem.allEqual(u16, &red, 668));
}

fn decode(
    comptime bits: u4,
    encoded: []const u8,
    destination: [](if (bits == 8) u8 else u16),
) etc.EacDecodeError!void {
    if (encoded.len < 8) return error.TruncatedBlock;
    if (destination.len < 16) return error.DestinationTooSmall;
    const source = encoded[0..8];
    const output = destination[0..16];
    if (memory.overlaps(source, std.mem.sliceAsBytes(output))) return error.OverlappingStorage;
    const encoding: Encoding = .{
        .base = source[0],
        .table = @truncate(source[1]),
        .multiplier = @truncate(source[1] >> 4),
    };
    const palette = encoding.palette(bits);
    const word = std.mem.readInt(u64, source, .big);
    for (output, 0..) |*value, pixel| {
        // Selector bits run down each column, starting at the most significant of 48 bits.
        const offset: u6 = @intCast(45 - ((pixel % 4) * 4 + pixel / 4) * 3);
        const selector: u3 = @truncate(word >> offset);
        value.* = @intCast(palette[selector]);
    }
}

/// Returns the work limit needed for one encodeAlphaBlock or encodeR11Block call at this effort,
/// even for a solid tile. The bound includes 256 setup units and 128 per possible candidate. Each
/// component of an RG11 pair needs its own call.
pub fn scalarWorkUnits(effort: etc.Effort) u64 {
    const candidates: u64 = switch (effort) {
        .fast => 8,
        .balanced => 32,
        .refined => 160,
    };
    return 256 + 128 * candidates;
}

/// Fits an admitted alpha8 or normalized-byte R11 tile with exact integer component scores.
pub fn fitBlock(
    samples: *const [16]u8,
    comptime bits: u4,
    effort: etc.Effort,
    output: *[8]u8,
) void {
    const minimum = std.mem.min(u8, samples);
    const maximum = std.mem.max(u8, samples);
    if (minimum == maximum) {
        if (bits == 11) {
            const entry = r11_constant_encodings[minimum];
            entry.encoding.pack(&@splat(entry.selector), output);
        } else {
            packAlphaConstant(minimum, output);
        }
        return;
    }
    var values: [16]u16 = undefined;
    for (samples, &values) |sample, *value| {
        value.* = if (bits == 11) toUnorm11(sample) else sample;
    }
    const low: u32 = if (bits == 11) toUnorm11(minimum) else minimum;
    const high: u32 = if (bits == 11) toUnorm11(maximum) else maximum;
    const range = high - low;
    var best: FittedBlock = .{ .error_squared = std.math.maxInt(u32) };
    // Fast scores the first four tables in this order; wider searches include the same candidates
    // before adding tables or neighbors. Only strict improvement replaces the complete block.
    const tables = [_]u4{ 2, 8, 11, 13, 0, 1, 3, 4, 5, 6, 7, 9, 10, 12, 14, 15 };
    const table_count: usize = if (effort == .fast) 4 else tables.len;
    var centers: [16]Encoding = undefined;
    for (tables[0..table_count]) |table| {
        const encoding = estimateEncoding(low, range, table, bits);
        centers[table] = encoding;
        const candidate = scoreBlock(encoding, &values, bits);
        if (candidate.error_squared < best.error_squared) best = candidate;
        if (bits == 11 and range <= 64) {
            var narrow = encoding;
            narrow.multiplier = 0;
            const candidate_zero = scoreBlock(narrow, &values, bits);
            if (candidate_zero.error_squared < best.error_squared) best = candidate_zero;
        }
    }
    if (effort == .refined) {
        for (tables) |table| {
            const center = centers[table];
            for ([_]i16{ -1, 0, 1 }) |base_delta| {
                const base = @as(i16, center.base) + base_delta;
                for ([_]i16{ -1, 0, 1 }) |multiplier_delta| {
                    if (base_delta == 0 and multiplier_delta == 0) continue;
                    const multiplier = std.math.clamp(
                        @as(i16, center.multiplier) + multiplier_delta,
                        0,
                        15,
                    );
                    if (bits == 8 and multiplier == 0) continue;
                    const adjacent: Encoding = .{
                        .base = @intCast(std.math.clamp(base, 0, 255)),
                        .table = table,
                        .multiplier = @intCast(multiplier),
                    };
                    const candidate = scoreBlock(adjacent, &values, bits);
                    if (candidate.error_squared < best.error_squared) best = candidate;
                }
            }
        }
    }
    best.encoding.pack(&best.selectors, output);
}

fn packAlphaConstant(value: u8, output: *[8]u8) void {
    // Table 13's selector 4 has modifier zero, preserving any constant with a nonzero multiplier.
    Encoding.pack(.{ .base = value, .table = 13, .multiplier = 1 }, &@splat(4), output);
}

fn estimateEncoding(low: u32, range: u32, table: u4, comptime bits: u4) Encoding {
    const modifiers = modifier_tables[table];
    const span: u32 = @intCast(modifiers[7] - modifiers[3]);
    const negative: u32 = @intCast(-modifiers[3]);
    const center = low * span + range * negative;
    // R11 floors its base estimate in eight-value steps; alpha8 rounds an unexpanded base. Both
    // round the range-based multiplier, with R11's zero candidates scored separately.
    const scale: u32 = if (bits == 11) 8 else 1;
    const rounding: u32 = if (bits == 11) 0 else span / 2;
    return .{
        .base = @intCast(@min(255, (center + rounding) / (span * scale))),
        .table = table,
        .multiplier = @intCast(std.math.clamp((range + span * scale / 2) / (span * scale), 1, 15)),
    };
}

// Round an unsigned normalized byte to its nearest eleven-bit UNORM sample.
fn toUnorm11(value: u8) u16 {
    return @intCast((@as(u32, value) * 2047 + 127) / 255);
}

const FittedBlock = struct {
    encoding: Encoding = undefined,
    selectors: [16]u3 = undefined,
    error_squared: u32,
};

fn scoreBlock(encoding: Encoding, values: *const [16]u16, comptime bits: u4) FittedBlock {
    const palette = encoding.palette(bits);
    const samples: @Vector(16, i32) = @intCast(@as(@Vector(16, u16), values.*));
    var least: @Vector(16, u32) = @splat(std.math.maxInt(u32));
    var selectors: @Vector(16, u32) = @splat(0);
    inline for (palette, 0..) |entry, index| {
        const difference = @as(@Vector(16, i32), @splat(entry)) - samples;
        const squared: @Vector(16, u32) = @intCast(difference * difference);
        // Palette order determines ties, even when clamping makes several entries identical.
        const improved = squared < least;
        selectors = @select(u32, improved, @as(@Vector(16, u32), @splat(index)), selectors);
        least = @min(least, squared);
    }
    const indices: @Vector(16, u3) = @intCast(selectors);
    return .{ .encoding = encoding, .selectors = indices, .error_squared = @reduce(.Add, least) };
}

const ConstantR11Encoding = struct { encoding: Encoding, selector: u3 };

// Derive exact constant mappings from EAC's zero-multiplier rule. No encoder lookup data is
// imported. For each table/selector, the nearest legal base is sufficient; ties keep the first.
const r11_constant_encodings = blk: {
    @setEvalBranchQuota(4_000_000);
    var result: [256]ConstantR11Encoding = undefined;
    for (&result, 0..) |*entry, value| {
        const target: i32 = toUnorm11(@intCast(value));
        var best: u32 = std.math.maxInt(u32);
        for (modifier_tables, 0..) |modifiers, table| {
            for (modifiers, 0..) |modifier, selector| {
                const base = std.math.clamp(@divFloor(target - modifier, 8), 0, 255);
                const reconstructed = std.math.clamp(base * 8 + 4 + modifier, 0, 2047);
                const difference = target - reconstructed;
                const squared: u32 = @intCast(difference * difference);
                if (squared < best) {
                    best = squared;
                    entry.* = .{
                        .encoding = .{
                            .base = @intCast(base),
                            .table = @intCast(table),
                            .multiplier = 0,
                        },
                        .selector = @intCast(selector),
                    };
                }
            }
        }
        std.debug.assert(best == 0);
    }
    break :blk result;
};

test "EAC scalar examples retain precision, selector columns and zero multipliers" {
    const encoded = [_]u8{ 103, 0x2d, 0x05, 0x39, 0x77, 0x05, 0x39, 0x77 };
    const expected_alpha = [_]u8{
        101, 103, 101, 103, 99, 105, 99, 105, 97, 107, 97, 107, 83, 121, 83, 121,
    };
    const expected_red = [_]u16{
        812, 828, 812, 828, 796, 844, 796, 844, 780, 860, 780, 860, 668, 972, 668, 972,
    };
    var alpha: [16]u8 = undefined;
    var red: [16]u16 = undefined;
    try decodeAlphaBlock(&encoded, &alpha);
    try decodeR11Block(&encoded, &red);
    try std.testing.expectEqualSlices(u8, &expected_alpha, &alpha);
    try std.testing.expectEqualSlices(u16, &expected_red, &red);

    const zero = [_]u8{ 103, 0x0d, 0x6d, 0xb6, 0xdb, 0x6d, 0xb6, 0xdb };
    try decodeAlphaBlock(&zero, &alpha);
    try decodeR11Block(&zero, &red);
    try std.testing.expect(std.mem.allEqual(u8, &alpha, 103));
    try std.testing.expect(std.mem.allEqual(u16, &red, 818));
}

test "EAC scalar admission preserves output and spare samples" {
    var output: [40]u16 = @splat(0xa5a5);
    const before = output;
    const encoded = [_]u8{ 103, 0x2d, 0x6d, 0xb6, 0xdb, 0x6d, 0xb6, 0xdb };
    try std.testing.expectError(error.TruncatedBlock, decodeR11Block(encoded[0..7], &output));
    try std.testing.expectError(error.DestinationTooSmall, decodeR11Block(&encoded, output[0..15]));
    const bytes = std.mem.sliceAsBytes(&output);
    try std.testing.expectError(error.OverlappingStorage, decodeR11Block(bytes[0..8], &output));
    try std.testing.expectError(error.TruncatedBlock, decodeAlphaBlock(encoded[0..7], bytes));
    try std.testing.expectError(
        error.DestinationTooSmall,
        decodeAlphaBlock(&encoded, bytes[0..15]),
    );
    try std.testing.expectError(error.OverlappingStorage, decodeAlphaBlock(bytes[0..8], bytes));
    try std.testing.expectEqualSlices(u16, &before, &output);
    try decodeR11Block(&encoded, &output);
    try std.testing.expectEqualSlices(u16, before[16..], output[16..]);
    output = before;
    try decodeAlphaBlock(&encoded, bytes);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&before)[16..], bytes[16..]);
}

test "EAC palette ties retain the first wire selector after clamping" {
    const half = [_]u16{ 0, 2, 4, 64, 124, 184, 244, 664 };
    const values = half ++ half;
    // Base zero, table 13 and multiplier 15 reconstruct 0/0/0/0/4/124/244/1084. Midpoints and
    // repeated entries select the first matching wire index.
    const fitted = scoreBlock(.{ .base = 0, .table = 13, .multiplier = 15 }, &values, 11);
    const selectors = [_]u3{ 0, 0, 4, 4, 5, 5, 6, 6 };
    const expected = selectors ++ selectors;
    try std.testing.expectEqualSlices(u3, &expected, &fitted.selectors);
    try std.testing.expectEqual(367208, fitted.error_squared);
}

// OpenGL ES 3.0.6 appendix C, table C.10. Alpha8/R11 share these signed modifiers, while
// Encoding.palette applies their distinct base and multiplier rules.
// https://registry.khronos.org/OpenGL/specs/es/3.0/es_spec_3.0.pdf
const modifier_tables = [16][8]i16{
    .{ -3, -6, -9, -15, 2, 5, 8, 14 },
    .{ -3, -7, -10, -13, 2, 6, 9, 12 },
    .{ -2, -5, -8, -13, 1, 4, 7, 12 },
    .{ -2, -4, -6, -13, 1, 3, 5, 12 },
    .{ -3, -6, -8, -12, 2, 5, 7, 11 },
    .{ -3, -7, -9, -11, 2, 6, 8, 10 },
    .{ -4, -7, -8, -11, 3, 6, 7, 10 },
    .{ -3, -5, -8, -11, 2, 4, 7, 10 },
    .{ -2, -6, -8, -10, 1, 5, 7, 9 },
    .{ -2, -5, -8, -10, 1, 4, 7, 9 },
    .{ -2, -4, -8, -10, 1, 3, 7, 9 },
    .{ -2, -5, -7, -10, 1, 4, 6, 9 },
    .{ -3, -4, -7, -10, 2, 3, 6, 9 },
    .{ -1, -2, -3, -10, 0, 1, 2, 9 },
    .{ -4, -6, -8, -9, 3, 5, 7, 8 },
    .{ -3, -5, -7, -9, 2, 4, 6, 8 },
};
