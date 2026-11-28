//! Validates the scan order and maps each scan to the components and units it will visit. A
//! progressive script must transmit every coefficient through bit zero.

const std = @import("std");
const byte_ranges = @import("../common/byte_ranges.zig");
const encode = @import("encode.zig");
const FrameDeclaration = @import("FrameDeclaration.zig");
const FrameLayout = @import("FrameLayout.zig");
const Source = @import("Source.zig");
const ScanPlan = @This();

coding: Coding,
process: Source.Process,
component_count: u8,
count: usize,
restart_interval: u16,

const Coding = union(enum) {
    dct: encode.Dct.Scans,
    // Last position of the low AC band for each component. Zero keeps a single AC scan.
    spectral_split: [4]u6,
    predictive: encode.Predictive,
};

const frame_indices = [4]u2{ 0, 1, 2, 3 };
const last_short_band = 8;
const unseen_coefficient = 255;

/// Counts visible blocks by their exclusive zigzag end, including DC-only blocks at index one.
pub const BandEnds = [4][65]usize;

pub const Scan = struct {
    selections: [4]Selection = undefined,
    count: u8,
    spectral_start: u8 = 0,
    spectral_end: u8 = 63,
    previous_bit: u4 = 0,
    current_bit: u4 = 0,
    predictor: u3 = 0,
    restart_interval: u16,

    const Selection = struct { component: u2 };
};

pub fn init(layout: *const FrameLayout, options: encode.Options) encode.Error!ScanPlan {
    const components = layout.count;
    const progressive = FrameDeclaration.isProgressive(layout.process);
    const scans: usize = switch (options.coding) {
        .dct => |dct| switch (dct.scans) {
            .automatic, .interleaved => if (progressive) 1 + @as(usize, components) else 1,
            .separate => if (progressive) 2 * @as(usize, components) else components,
            .successive_approximation => if (progressive) 2 * (1 + @as(
                usize,
                components,
            )) else return error.InvalidScanScript,
            .custom => |script| script.len,
        },
        .predictive => |predictive| switch (predictive.scans) {
            .interleaved => 1,
            .separate => components,
            .custom => |script| script.len,
        },
    };
    const coding: Coding = switch (options.coding) {
        .dct => |dct| .{ .dct = dct.scans },
        .predictive => |predictive| .{ .predictive = predictive },
    };
    const plan: ScanPlan = .{
        .coding = coding,
        .process = layout.process,
        .component_count = components,
        .count = scans,
        .restart_interval = options.restart_interval,
    };
    try plan.validate(layout, options.limits);
    return plan;
}

/// Proposes a split where enough blocks end at the same low coefficient to save coding bits.
pub fn sparseAcSplits(self: ScanPlan, endings: *const BandEnds) [4]u6 {
    var splits: [4]u6 = @splat(0);
    for (endings[0..self.component_count], splits[0..self.component_count]) |*ends, *split| {
        split.* = sparseBandEnd(ends, self.restart_interval);
    }
    return splits;
}

/// Admits at most one additional full-precision AC band per component.
pub fn withAcSplits(
    self: ScanPlan,
    splits: [4]u6,
    layout: *const FrameLayout,
    limits: encode.Limits,
) ScanPlan {
    var count = self.count;
    for (splits[0..self.component_count]) |split| count += @intFromBool(split != 0);
    if (count == self.count) return self;
    var plan = self;
    plan.coding = .{ .spectral_split = splits };
    plan.count = count;
    plan.validate(layout, limits) catch return self;
    return plan;
}

fn sparseBandEnd(endings: *const [65]usize, interval: u16) u6 {
    var blocks: u64 = 0;
    for (endings[1..]) |count| blocks += count;
    const restarts = if (interval == 0) 0 else (blocks - 1) / interval;
    var trailing = blocks - endings[1];
    // A block ending at the split drops its low-band EOB. Leave room for a new SOS, a small DHT,
    // and the empty high-band runs at restart boundaries.
    const minimum_saving = 8 * 32 + 24 * restarts;
    var best_saving: u64 = 0;
    var best_end: u6 = 0;
    for (1..last_short_band + 1) |end| {
        // Only blocks ending here or later can save bits at this or a later split.
        if (trailing < minimum_saving) break;
        const ending = endings[end + 1];
        trailing -= ending;
        // Charge two bits per block with coefficients in the high band as a conservative estimate.
        const saving = @as(u64, ending) -| (2 * trailing);
        if (saving >= minimum_saving and saving > best_saving) {
            best_saving = saving;
            best_end = @intCast(end);
        }
    }
    return best_end;
}

fn validate(self: ScanPlan, layout: *const FrameLayout, limits: encode.Limits) encode.Error!void {
    if (self.count == 0) return error.InvalidScanScript;
    if (self.count > limits.maximum_scans) return error.WorkBudgetExceeded;
    const progressive = FrameDeclaration.isProgressive(layout.process);
    const lossless = FrameDeclaration.isLossless(layout.process);
    var remaining = limits.maximum_unit_visits;
    // The lowest bit sent at each zigzag position, by frame component.
    var lowest_bits: [4][64]u8 = @splat(@splat(unseen_coefficient));
    for (0..self.count) |index| {
        const scan = try self.get(index);
        if (scan.count > 1) {
            var units: usize = 0;
            for (scan.selections[0..scan.count]) |selected| {
                const component = layout.components[selected.component].declaration;
                units += @as(usize, component.horizontal_sampling) * component.vertical_sampling;
            }
            if (units > 10) return error.InvalidScanScript;
        }
        const grid = layout.scanGrid(scan);
        try grid.charge(&remaining);

        if (lossless) {
            if (scan.predictor == 0 or scan.current_bit >= layout.precision or scan
                .restart_interval % grid.columns != 0) return error.InvalidScanScript;
        } else if (progressive) {
            if (scan.spectral_start > scan.spectral_end or scan.spectral_end > 63)
                return error.InvalidScanScript;
            const dc_only = scan.spectral_start == 0;
            if ((dc_only and scan.spectral_end != 0) or (!dc_only and scan.count != 1))
                return error.InvalidScanScript;
            if (scan.current_bit > 13 or scan.previous_bit > 13 or (scan.previous_bit != 0 and scan
                .previous_bit != scan.current_bit + 1)) return error.InvalidScanScript;
        } else if (scan.spectral_start != 0 or scan.spectral_end != 63 or scan.previous_bit != 0 or
            scan.current_bit != 0) return error.InvalidScanScript;

        for (scan.selections[0..scan.count]) |selected| {
            const component = &lowest_bits[selected.component];
            if (scan.spectral_start != 0 and component[0] == unseen_coefficient)
                return error.InvalidScanScript;
            const start = scan.spectral_start;
            const end = @as(usize, scan.spectral_end) + 1;
            const prior: u8 = if (scan.previous_bit == 0) unseen_coefficient else scan.previous_bit;
            for (component[start..end]) |*bit| {
                if (bit.* != prior) return error.InvalidScanScript;
                bit.* = if (lossless) 0 else scan.current_bit;
            }
        }
    }
    for (lowest_bits[0..self.component_count]) |component| {
        for (component) |bit| if (bit != 0) return error.InvalidScanScript;
    }
}

pub fn get(self: ScanPlan, index: usize) encode.Error!Scan {
    return switch (self.coding) {
        .dct => |script| switch (script) {
            .custom => |scans| self.fromDct(scans[index]),
            .automatic, .interleaved, .separate, .successive_approximation => self.generatedDct(
                script,
                index,
            ),
        },
        .spectral_split => |splits| self.splitScan(splits, index),
        .predictive => |options| self.fromPredictive(switch (options.scans) {
            .custom => |script| script[index],
            .interleaved, .separate => .{
                .components = if (options.scans == .separate)
                    frame_indices[index..][0..1]
                else
                    frame_indices[0..self.component_count],
                .predictor = options.predictor,
                .point_transform = options.point_transform,
            },
        }),
    };
}

fn splitScan(self: ScanPlan, splits: [4]u6, index: usize) encode.Error!Scan {
    if (index == 0) return self.fromDct(.{
        .components = frame_indices[0..self.component_count],
        .spectral_end = 0,
    });
    var first_scan: usize = 1;
    for (splits[0..self.component_count], 0..) |end, component| {
        const components = frame_indices[component..][0..1];
        if (index == first_scan) return self.fromDct(.{
            .components = components,
            .spectral_start = 1,
            .spectral_end = if (end == 0) 63 else end,
        });
        first_scan += 1;
        if (end != 0) {
            if (index == first_scan) return self.fromDct(.{
                .components = components,
                .spectral_start = @as(u8, end) + 1,
            });
            first_scan += 1;
        }
    }
    unreachable;
}

fn generatedDct(self: ScanPlan, scans: encode.Dct.Scans, index: usize) encode.Error!Scan {
    const count = self.component_count;
    const separate = scans == .separate;
    const dc_scans: usize = if (separate) count else 1;
    if (!FrameDeclaration.isProgressive(
        self.process,
    )) return self.fromDct(.{
        .components = if (separate) frame_indices[index..][0..1] else frame_indices[0..count],
    });
    const stage = dc_scans + count;
    const band = index % stage;
    const dc = band < dc_scans;
    const components = if (dc and !separate) frame_indices[0..count] else frame_indices[if (dc)
        band
    else
        band - dc_scans..][0..1];
    const refine = index >= stage;
    return self.fromDct(.{
        .components = components,
        .spectral_start = if (dc) 0 else 1,
        .spectral_end = if (dc) 0 else 63,
        .previous_bit = if (refine) 1 else 0,
        .current_bit = @intFromBool(scans == .successive_approximation and !refine),
    });
}

fn fromDct(self: ScanPlan, scan: encode.Dct.Scan) encode.Error!Scan {
    var result = try self.select(scan.components, scan.restart_interval);
    result.spectral_start = scan.spectral_start;
    result.spectral_end = scan.spectral_end;
    result.previous_bit = scan.previous_bit;
    result.current_bit = scan.current_bit;
    return result;
}

fn fromPredictive(self: ScanPlan, scan: encode.Predictive.Scan) encode.Error!Scan {
    var result = try self.select(scan.components, scan.restart_interval);
    result.predictor = scan.predictor;
    result.current_bit = scan.point_transform;
    return result;
}

fn select(self: ScanPlan, components: []const u2, interval: ?u16) encode.Error!Scan {
    if (components.len == 0 or components.len > self.component_count)
        return error.InvalidScanScript;
    var scan: Scan = .{
        .count = @intCast(components.len),
        .restart_interval = interval orelse self.restart_interval,
    };
    for (components, scan.selections[0..scan.count], 0..) |component, *selection, index| {
        if (component >= self.component_count) return error.InvalidScanScript;
        if (index != 0 and component <= components[index - 1]) return error.InvalidScanScript;
        selection.* = .{ .component = component };
    }
    return scan;
}

pub fn overlaps(self: ScanPlan, destination: []const u8) bool {
    return switch (self.coding) {
        .spectral_split => false,
        .dct => |script| switch (script) {
            .custom => |scans| scanOverlaps(scans, destination),
            else => false,
        },
        .predictive => |options| switch (options.scans) {
            .custom => |scans| scanOverlaps(scans, destination),
            else => false,
        },
    };
}

fn scanOverlaps(scans: anytype, destination: []const u8) bool {
    if (byte_ranges.overlaps(std.mem.sliceAsBytes(scans), destination)) return true;
    for (scans) |scan| {
        if (byte_ranges.overlaps(std.mem.sliceAsBytes(scan.components), destination)) return true;
    }
    return false;
}
