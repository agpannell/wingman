//! Reads SOF and DHP declarations and checks the ordered sample selectors in an SOS header. The
//! three-byte component records borrow the header being inspected.

const std = @import("std");
const MarkerReader = @import("MarkerReader.zig");
const FrameDeclaration = @This();

width: u16,
height: u16,
precision: u8,
component_records: []const u8,

pub const Error = error{ InvalidJpeg, DimensionBudgetExceeded };
pub const ComponentIds = std.bit_set.StaticBitSet(256);

/// How a frame stores its samples. Sequential and progressive processes describe blocks of
/// frequencies. Lossless processes store differences from predicted samples. A differential frame
/// corrects an earlier image in a hierarchy. The numbers are start-of-frame marker codes.
pub const Process = enum(u8) {
    /// Baseline 8-bit sequential DCT with Huffman coding.
    baseline = 0xc0,
    /// Extended sequential DCT with Huffman coding.
    extended_sequential = 0xc1,
    /// Progressive DCT with Huffman coding.
    progressive = 0xc2,
    /// Predictive lossless coding with Huffman codes.
    lossless = 0xc3,
    /// Differential sequential DCT with Huffman coding.
    differential_sequential = 0xc5,
    /// Differential progressive DCT with Huffman coding.
    differential_progressive = 0xc6,
    /// Differential predictive lossless coding with Huffman codes.
    differential_lossless = 0xc7,
    /// Extended sequential DCT with arithmetic coding.
    arithmetic_sequential = 0xc9,
    /// Progressive DCT with arithmetic coding.
    arithmetic_progressive = 0xca,
    /// Predictive lossless coding with arithmetic coding.
    arithmetic_lossless = 0xcb,
    /// Differential sequential DCT with arithmetic coding.
    arithmetic_differential_sequential = 0xcd,
    /// Differential progressive DCT with arithmetic coding.
    arithmetic_differential_progressive = 0xce,
    /// Differential predictive lossless coding with arithmetic coding.
    arithmetic_differential_lossless = 0xcf,
};

/// One channel of a picture or frame. Compare its sampling factors with the largest factors on each
/// axis to see how much detail it stores. For example, a horizontal factor of 1 beside a maximum of
/// 2 gives half as many samples across, rounded up.
pub const Component = struct {
    /// Identifier used by scan headers. Look up the component by position, then read this value.
    id: u8,
    /// Horizontal sampling factor, 1–4.
    horizontal_sampling: u8,
    /// Vertical sampling factor, 1–4.
    vertical_sampling: u8,
    /// Index of the table that sets the rounding steps for frequency values, from 0 through 3.
    /// Predictive coding uses no such table and stores zero here.
    quantization_table: u8,
};

pub fn processForMarker(marker: MarkerReader.Marker) ?Process {
    return switch (@backingInt(marker)) {
        0xc0...0xc3, 0xc5...0xc7, 0xc9...0xcb, 0xcd...0xcf => |code| @fromBackingInt(code),
        else => null,
    };
}

pub fn isLossless(process: Process) bool {
    return switch (process) {
        .lossless,
        .differential_lossless,
        .arithmetic_lossless,
        .arithmetic_differential_lossless,
        => true,
        else => false,
    };
}

pub fn isDifferential(process: Process) bool {
    return switch (@backingInt(process)) {
        0xc5...0xc7, 0xcd...0xcf => true,
        else => false,
    };
}

pub fn isProgressive(process: Process) bool {
    return switch (process) {
        .progressive,
        .differential_progressive,
        .arithmetic_progressive,
        .arithmetic_differential_progressive,
        => true,
        else => false,
    };
}

pub fn isArithmetic(process: Process) bool {
    return @backingInt(process) >= @backingInt(Process.arithmetic_sequential);
}

/// Tracks which frame processes can share one hierarchy under T.81 Annex J.
pub const HierarchyProcesses = struct {
    initial_lossless: ?bool = null,
    arithmetic: ?bool = null,

    pub const ProcessError = error{InvalidJpeg};

    pub fn admit(self: *HierarchyProcesses, process: Process) ProcessError!void {
        const lossless = isLossless(process);
        const differential = isDifferential(process);
        if (self.initial_lossless) |initial| {
            if ((!differential and lossless != initial) or (differential and initial and !lossless))
                return error.InvalidJpeg;
        } else {
            if (differential) return error.InvalidJpeg;
            self.initial_lossless = lossless;
        }

        // A baseline reference is allowed in an otherwise arithmetic hierarchy.
        if (process == .baseline) return;
        const arithmetic = isArithmetic(process);
        if (self.arithmetic) |prior| {
            if (prior != arithmetic) return error.InvalidJpeg;
        } else self.arithmetic = arithmetic;
    }
};

pub fn read(payload: []const u8) FrameDeclaration {
    return .{
        .width = std.mem.readInt(u16, payload[3..5], .big),
        .height = std.mem.readInt(u16, payload[1..3], .big),
        .precision = payload[0],
        .component_records = payload[6..],
    };
}

// The frame header and the DHP layout share the same fields. DHP has no coding process.
pub fn parse(
    payload: []const u8,
    process: ?Process,
    maximum_dimension: u16,
) Error!FrameDeclaration {
    if (payload.len < 6) return error.InvalidJpeg;
    const count: usize = payload[5];
    if (count == 0 or payload.len != 6 + 3 * count) return error.InvalidJpeg;

    const layout = read(payload);
    if (layout.width == 0 or layout.precision < 2 or layout.precision > 16)
        return error.InvalidJpeg;
    if (layout.width > maximum_dimension or layout.height > maximum_dimension)
        return error.DimensionBudgetExceeded;
    const uses_quantization = if (process) |coding| !isLossless(coding) else false;
    if (uses_quantization and layout.precision != 8 and layout.precision != 12)
        return error.InvalidJpeg;
    if (process == .baseline and layout.precision != 8) return error.InvalidJpeg;

    var ids: ComponentIds = .empty;
    for (0..count) |index| {
        const record = componentAt(layout.component_records, index).?;
        if (ids.isSet(record.id)) return error.InvalidJpeg;
        const horizontal = record.horizontal_sampling;
        const vertical = record.vertical_sampling;
        if (horizontal == 0 or horizontal > 4 or vertical == 0 or vertical > 4)
            return error.InvalidJpeg;
        const quantizer = record.quantization_table;
        if (quantizer > 3 or (!uses_quantization and quantizer != 0)) return error.InvalidJpeg;
        ids.set(record.id);
    }
    return layout;
}

pub fn componentCount(self: FrameDeclaration) u8 {
    return @intCast(self.component_records.len / 3);
}

pub fn componentIds(self: FrameDeclaration) ComponentIds {
    var ids: ComponentIds = .empty;
    var index: usize = 0;
    while (index < self.component_records.len) : (index += 3) {
        ids.set(self.component_records[index]);
    }
    return ids;
}

pub fn checkScanComponents(self: FrameDeclaration, payload: []const u8) Error!void {
    if (payload.len < 6) return error.InvalidJpeg;
    const count: usize = payload[0];
    if (count == 0 or count > 4 or count > self.componentCount()) return error.InvalidJpeg;
    if (payload.len != 4 + 2 * count) return error.InvalidJpeg;

    // A forward-only search checks membership, uniqueness and order together.
    var remaining = self.component_records;
    var units: usize = 0;
    for (0..count) |index| {
        const selector = payload[1 + 2 * index];
        while (remaining.len != 0 and remaining[0] != selector) remaining = remaining[3..];
        const selected = componentAt(remaining, 0) orelse return error.InvalidJpeg;
        remaining = remaining[3..];
        units += @as(usize, selected.horizontal_sampling) * selected.vertical_sampling;
        const tables = payload[2 + 2 * index];
        if (tables >> 4 > 3 or tables & 15 > 3) return error.InvalidJpeg;
    }
    if (count > 1 and units > 10) return error.InvalidJpeg;
}

pub fn componentAt(records: []const u8, index: usize) ?Component {
    if (index >= records.len / 3) return null;
    const record = records[index * 3 ..][0..3];
    return .{
        .id = record[0],
        .horizontal_sampling = record[1] >> 4,
        .vertical_sampling = record[1] & 15,
        .quantization_table = record[2],
    };
}
