//! Selects AC Huffman definitions for an optimized progressive scan script. Each destination can
//! share one table, group first and refinement scans, or redefine its table for individual scans.

const std = @import("std");
const encode = @import("encode.zig");
const HuffmanCodebook = @import("HuffmanCodebook.zig");
const ScanEncoder = @import("ScanEncoder.zig");
const ScanPlan = @import("ScanPlan.zig");
const ProgressiveHuffmanTables = @This();

storage: []Update = &.{},
count: usize = 0,

pub const Update = struct {
    scan_index: usize,
    destination: u2,
    phase: Phase,
    table: HuffmanCodebook,
};

const Phase = enum(u1) { first, refinement };
const Policy = enum { shared, by_phase, by_scan };
const Frequencies = HuffmanCodebook.Frequencies;

pub fn deinit(self: ProgressiveHuffmanTables, allocator: std.mem.Allocator) void {
    allocator.free(self.storage);
}

pub fn updates(self: ProgressiveHuffmanTables) []const Update {
    return self.storage[0..self.count];
}

/// Counts each scan once and selects tables by Huffman code bits plus DHT bytes. Amplitude bits are
/// independent of the table. Byte fill and stuffing are handled during emission.
pub fn prepare(
    allocator: std.mem.Allocator,
    encoder: *const ScanEncoder,
    scans: ScanPlan,
    scratch_limit: usize,
    initial: *HuffmanCodebook.Tables,
) encode.AllocError!?ProgressiveHuffmanTables {
    const available = scratch_limit - std.mem.sliceAsBytes(encoder.blocks).len;
    var ac_scans: [4]usize = @splat(0);
    for (0..scans.count) |index| {
        const scan = try scans.get(index);
        if (scan.spectral_start != 0) ac_scans[acDestination(encoder, scan)] += 1;
    }
    if (@reduce(.Max, @as(@Vector(4, usize), ac_scans)) < 2) return null;
    const count = @reduce(.Add, @as(@Vector(4, usize), ac_scans));
    if (count > available / @sizeOf(Update)) return null;

    const storage = try allocator.alloc(Update, count);
    errdefer allocator.free(storage);
    var write_index: usize = 0;
    var histogram: ScanEncoder.HuffmanHistogram = .{};
    var grouped: [2][4]Frequencies = @splat(@splat(@splat(0)));
    var individual_bits: [4]u64 = @splat(0);
    var active: [4]?*const HuffmanCodebook = @splat(null);
    for (0..scans.count) |index| {
        const scan = try scans.get(index);
        if (scan.spectral_start == 0) {
            if (scan.previous_bit == 0) try encoder.write(scan, &histogram);
            continue;
        }
        const destination = acDestination(encoder, scan);
        const frequency = &histogram.frequencies[1][destination];
        @memset(frequency, 0);
        try encoder.write(scan, &histogram);
        const phase: Phase = if (scan.previous_bit == 0) .first else .refinement;
        const candidate = &storage[write_index];
        candidate.* = .{
            .scan_index = index,
            .destination = destination,
            .phase = phase,
            .table = try HuffmanCodebook.optimized(frequency),
        };
        write_index += 1;
        for (
            &grouped[@backingInt(phase)][destination],
            frequency,
        ) |*total, occurrences| total.* += occurrences;
        const table = &candidate.table;
        individual_bits[destination] += table.symbolBits(
            frequency,
        ) + definitionBits(&active[destination], table);
    }
    for (
        &initial[0],
        &histogram.frequencies[0],
    ) |*slot, *frequency| slot.* = try HuffmanCodebook.optimizedIfUsed(frequency);

    var group_tables: [2][4]?HuffmanCodebook = @splat(@splat(null));
    var grouped_bits: [4]u64 = @splat(0);
    for (&grouped, &group_tables) |*frequencies, *tables| {
        for (frequencies, tables, 0..) |*frequency, *table, destination| {
            table.* = try HuffmanCodebook.optimizedIfUsed(frequency);
            if (table.*) |*book| grouped_bits[destination] += book.symbolBits(frequency);
        }
    }
    active = @splat(null);
    for (storage) |*candidate| {
        const destination = candidate.destination;
        const table = &group_tables[@backingInt(candidate.phase)][destination].?;
        grouped_bits[destination] += definitionBits(&active[destination], table);
    }

    var policies: [4]Policy = @splat(.shared);
    for (&initial[1], 0..) |*slot, destination| {
        if (ac_scans[destination] == 0) continue;
        var frequency: Frequencies = undefined;
        for (
            &frequency,
            grouped[0][destination],
            grouped[1][destination],
        ) |*total, first, refine| total.* = first + refine;
        const table = try HuffmanCodebook.optimized(&frequency);
        const shared_bits = table.symbolBits(&frequency) + @as(u64, table.definitionSize()) * 8;
        if (shared_bits <= @min(grouped_bits[destination], individual_bits[destination])) {
            slot.* = table;
        } else {
            policies[destination] = if (grouped_bits[destination] <= individual_bits[destination])
                .by_phase
            else
                .by_scan;
        }
    }

    const update_count = selectUpdates(storage, initial, &group_tables, policies);
    if (update_count == 0) {
        allocator.free(storage);
        return .{};
    }
    const retained = allocator.remap(storage, update_count) orelse storage;
    return .{ .storage = retained, .count = update_count };
}

fn acDestination(encoder: *const ScanEncoder, scan: ScanPlan.Scan) u2 {
    return encoder.image.components[scan.selections[0].component].ac_table;
}

fn definitionBits(active: *?*const HuffmanCodebook, next: *const HuffmanCodebook) u64 {
    const marker_bytes: u64 = if (active.*) |previous| replacing: {
        if (std.meta.eql(previous.definition, next.definition)) return 0;
        break :replacing 4;
    } else 0; // The first definition joins the initial DHT segment.
    active.* = next;
    return 8 * (@as(u64, next.definitionSize()) + marker_bytes);
}

fn selectUpdates(
    storage: []Update,
    initial: *HuffmanCodebook.Tables,
    group_tables: *const [2][4]?HuffmanCodebook,
    policies: [4]Policy,
) usize {
    var count: usize = 0;
    var active: [4]?*const HuffmanCodebook = @splat(null);
    for (storage) |*candidate| {
        const destination = candidate.destination;
        const table = switch (policies[destination]) {
            .shared => continue,
            .by_phase => &group_tables[@backingInt(candidate.phase)][destination].?,
            .by_scan => &candidate.table,
        };
        const first = &initial[1][destination];
        if (first.* == null) {
            first.* = table.*;
            active[destination] = &first.*.?;
            continue;
        }
        if (std.meta.eql(active[destination].?.definition, table.definition)) continue;
        var update = candidate.*;
        update.table = table.*;
        storage[count] = update;
        active[destination] = &storage[count].table;
        count += 1;
    }
    return count;
}
