//! Maps symbols to canonical JPEG Huffman codes for the writer. Optimized definitions reserve the
//! all-ones code for entropy padding and redistribute lengths above 16 using T.81 Annex K.

const std = @import("std");
const HuffmanTable = @import("HuffmanTable.zig");
const HuffmanCodebook = @This();

definition: HuffmanTable.Definition,
symbol_count: usize,
codes: [256]Code,

pub const Code = struct { bits: u16 = 0, length: u5 = 0 };
pub const Kind = enum { dc, ac };
pub const Tables = [2][4]?HuffmanCodebook;
pub const References = [2][4]?*const HuffmanCodebook;
pub const Frequencies = [256]u64;
pub const Error = error{ InvalidHuffmanTable, SizeOverflow };

pub fn references(tables: *const Tables) References {
    var result: References = @splat(@splat(null));
    for (tables, &result) |*slots, *refs| {
        for (slots, refs) |*slot, *ref| {
            if (slot.*) |*table| ref.* = table;
        }
    }
    return result;
}

/// Bytes occupied by the selector, length counts and symbols inside a DHT segment.
pub fn definitionSize(self: *const HuffmanCodebook) usize {
    return 17 + self.symbol_count;
}

pub fn symbolBits(self: *const HuffmanCodebook, frequencies: *const Frequencies) u64 {
    var bits: u64 = 0;
    for (self.codes, frequencies) |code, count| bits += @as(u64, code.length) * count;
    return bits;
}
pub fn init(definition: HuffmanTable.Definition) Error!HuffmanCodebook {
    var result: HuffmanCodebook = .{
        .definition = definition,
        .symbol_count = 0,
        .codes = @splat(.{}),
    };
    var code: u32 = 0;
    for (definition.counts, 1..) |count, length| {
        const end = result.symbol_count + count;
        const limit = @as(u32, 1) << @as(u5, @intCast(length));
        if (end > 256 or (count != 0 and code + count >= limit)) return error.InvalidHuffmanTable;
        for (definition.symbols[result.symbol_count..end]) |symbol| {
            if (result.codes[symbol].length != 0) return error.InvalidHuffmanTable;
            result.codes[symbol] = .{ .bits = @intCast(code), .length = @intCast(length) };
            code += 1;
        }
        result.symbol_count = end;
        code <<= 1;
    }
    if (result.symbol_count == 0) return error.InvalidHuffmanTable;
    return result;
}

const Leaf = struct {
    symbol: u16,
    weight: u64,

    fn lessThan(_: void, a: Leaf, b: Leaf) bool {
        return a.weight < b.weight or (a.weight == b.weight and a.symbol > b.symbol);
    }
};

pub fn optimizedIfUsed(frequencies: *const Frequencies) Error!?HuffmanCodebook {
    for (frequencies) |value| {
        if (value != 0) return try optimized(frequencies);
    }
    return null;
}

pub fn optimized(frequencies: *const Frequencies) Error!HuffmanCodebook {
    var leaves: [257]Leaf = undefined;
    var leaf_count: usize = 1;
    leaves[0] = .{ .symbol = 256, .weight = 1 };
    for (frequencies, 0..) |weight, symbol| {
        if (weight == 0) continue;
        leaves[leaf_count] = .{ .symbol = @intCast(symbol), .weight = weight };
        leaf_count += 1;
    }
    if (leaf_count == 1) return error.InvalidHuffmanTable;
    std.mem.sort(Leaf, leaves[0..leaf_count], {}, Leaf.lessThan);

    // Merge the fronts of two queues. Leaf weights are sorted and combined weights never decrease.
    const node_count = 2 * leaf_count - 1;
    var weights: [513]u64 = undefined;
    var parents: [513]u16 = undefined;
    for (weights[0..leaf_count], leaves[0..leaf_count]) |*weight, leaf| weight.* = leaf.weight;
    var leaf_front: usize = 0;
    var parent_front = leaf_count;
    for (leaf_count..node_count) |parent| {
        const left = pop(&weights, leaf_count, parent, &leaf_front, &parent_front);
        const right = pop(&weights, leaf_count, parent, &leaf_front, &parent_front);
        parents[left] = @intCast(parent);
        parents[right] = @intCast(parent);
        weights[parent] = std.math.add(
            u64,
            weights[left],
            weights[right],
        ) catch return error.SizeOverflow;
    }
    var lengths: [513]u16 = undefined;
    lengths[node_count - 1] = 0;
    var counts: [257]u16 = @splat(0);
    var node = node_count - 1;
    while (node != 0) {
        node -= 1;
        const depth = lengths[parents[node]] + 1;
        lengths[node] = depth;
        if (node < leaf_count) counts[depth] += 1;
    }

    // Replace a deepest sibling pair and split one shorter leaf to keep the same code space.
    var depth: usize = counts.len - 1;
    while (depth > 16) : (depth -= 1) {
        while (counts[depth] != 0) {
            var shorter = depth - 2;
            while (counts[shorter] == 0) : (shorter -= 1) {}
            counts[depth] -= 2;
            counts[depth - 1] += 1;
            counts[shorter] -= 1;
            counts[shorter + 1] += 2;
        }
    }
    while (counts[depth] == 0) : (depth -= 1) {}
    counts[depth] -= 1; // Remove the longest code reserved by the dummy leaf.
    var definition: HuffmanTable.Definition = .{ .counts = undefined };
    for (&definition.counts, counts[1..17]) |*result, count| {
        result.* = std.math.cast(u8, count) orelse return error.InvalidHuffmanTable;
    }
    var index: usize = 0;
    var remaining = leaf_count;
    while (remaining != 0) {
        remaining -= 1;
        const symbol = leaves[remaining].symbol;
        if (symbol == 256) continue;
        definition.symbols[index] = @intCast(symbol);
        index += 1;
    }
    return init(definition);
}

fn pop(
    weights: *const [513]u64,
    leaf_end: usize,
    parent_end: usize,
    leaf_front: *usize,
    parent_front: *usize,
) usize {
    if (leaf_front.* < leaf_end and (parent_front.* == parent_end or weights[leaf_front.*] <=
        weights[parent_front.*]))
    {
        defer leaf_front.* += 1;
        return leaf_front.*;
    }
    defer parent_front.* += 1;
    return parent_front.*;
}

test "optimized definitions reserve entropy fill and limit skewed code lengths" {
    const testing = std.testing;
    var frequencies: [256]u64 = @splat(1);
    const uniform = try optimized(&frequencies);
    try testing.expectEqual(256, uniform.symbol_count);
    var a: u64 = 1;
    var b: u64 = 1;
    for (frequencies[0..48]) |*frequency| {
        frequency.* = a;
        a, b = .{ b, a + b };
    }
    const skewed = try optimized(&frequencies);
    try testing.expectEqual(256, skewed.symbol_count);
    try testing.expectEqual(16, skewed.codes[0].length);
    try testing.expectEqualDeep(skewed, try optimized(&frequencies));
}
