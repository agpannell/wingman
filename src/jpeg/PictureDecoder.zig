//! Reconstructs one JPEG picture from input the caller can discard as it is consumed. The decoder
//! retains partial marker payloads and enough entropy bytes to resume a scan. It owns the current
//! frame's component planes and, for a hierarchy, the accumulated reference planes.

const std = @import("std");
const color_conversion = @import("color_conversion.zig");
const application_headers = @import("application_headers.zig");
const arithmetic_models = @import("arithmetic_models.zig");
const byte_ranges = @import("../common/byte_ranges.zig");
const CodingTables = @import("CodingTables.zig");
const RgbaRenderer = @import("RgbaRenderer.zig");
const dct = @import("dct.zig");
const DctScanDecoder = @import("DctScanDecoder.zig");
const decode = @import("decode.zig");
const FrameDeclaration = @import("FrameDeclaration.zig");
const FrameDecoder = @import("FrameDecoder.zig");
const FrameLayout = @import("FrameLayout.zig");
const HierarchyDecoder = @import("HierarchyDecoder.zig");
const MarkerReader = @import("MarkerReader.zig");
const PredictiveScanDecoder = @import("PredictiveScanDecoder.zig");
const Source = @import("Source.zig");
const PictureDecoder = @This();

options: Options = .{},
phase: Phase = .records,
tables: CodingTables = undefined,
frame: ?FrameDecoder = null,
native: ?FrameDecoder.Storage = null,
hierarchy: ?HierarchyDecoder = null,
blocks: []dct.Block = &.{},
difference_classes: []arithmetic_models.DifferenceClass = &.{},
pending_marker: PendingMarker = .{},
entropy: EntropyWindow = .{},
scan: ActiveScan = .{},
header: ?Source.Header = null,
encoded_bytes: usize = 0,
marker_count: usize = 0,
metadata_bytes: usize = 0,
scratch_bytes: usize = 0,
remaining_units: usize = 0,
frame_count: usize = 0,
frame_scans: usize = 0,
scan_count: usize = 0,
first_process: ?Source.Process = null,
restart_interval: u16 = 0,
declared_height: u16 = 0,
component_records: [12]u8 = undefined,
saw_soi: bool = false,
saw_jfif: bool = false,
invalid_jfif: bool = false,
adobe: ?Source.Adobe = null,
invalid_adobe: bool = false,

pub const Phase = enum { records, scanning, complete };

pub const Options = struct {
    source: Source.Limits = .{},
    limits: decode.Limits = .{},
    height_capacity: u16 = 0,
    inspect_color: bool = false,
    admitted_source: bool = false,
};

pub const Error = Source.OpenError || FrameLayout.Error || FrameDecoder.Error || error{
    HeightCapacityExceeded,
    PixelBudgetExceeded,
};
pub const ReadError = Error || std.mem.Allocator.Error;

pub const Raster = struct { layout: FrameLayout, samples: FrameDecoder.Storage };

/// Decodes an admitted complete source. The common single-frame cases read contiguous entropy
/// directly. Hierarchies share frame and reference lifetimes with fragmented decoding. The caller
/// admits the destination and the scratch reservation before reading the planes. Coding tables
/// start from the supplied definitions and remain private until the caller accepts the decoded
/// output.
pub fn readPlanes(
    comptime Sample: type,
    allocator: std.mem.Allocator,
    source: Source,
    layout: FrameLayout,
    destination: []Sample,
    options: decode.Options,
    reserved_scratch: usize,
    tables: *CodingTables,
) ReadError!void {
    try tables.init(if (options.tables) |retained| retained.* else .{});
    var limits = options.limits;
    limits.maximum_scratch_bytes -= reserved_scratch;
    if (!source.header.hierarchical) {
        var frame: FrameDecoder = .{ .layout = layout };
        return frame.read(
            Sample,
            allocator,
            source,
            tables,
            destination,
            limits.maximum_unit_visits,
            limits.maximum_scratch_bytes,
            .native,
        );
    }

    var reader: PictureDecoder = .{
        .options = .{
            .source = .{
                .maximum_encoded_bytes = source.bytes.len,
                .maximum_markers = source.marker_count,
                .maximum_metadata_bytes = source.metadata_bytes,
                .maximum_dimension = std.math.maxInt(u16),
            },
            .limits = limits,
            .height_capacity = source.header.height,
            .admitted_source = true,
        },
        .tables = tables.*,
        .remaining_units = limits.maximum_unit_visits,
    };
    defer reader.release(allocator);
    const consumed = try reader.consume(allocator, source.bytes);
    if (reader.phase != .complete) return error.TruncatedJpeg;
    if (consumed != source.bytes.len) return error.TrailingData;
    const result = reader.raster();
    for (
        layout.components[0..layout.count],
        result.layout.components[0..layout.count],
    ) |plane, reference| {
        const words = reference.samples(u16, result.samples.words);
        const target = destination[plane.sample_offset..][0..words.len];
        if (Sample == u16) {
            @memcpy(target, words);
        } else {
            for (target, words) |*value, word| value.* = @intCast(word);
        }
    }
    tables.definitions = reader.tables.definitions;
}

/// Borrows the finished frame's samples or the final component planes of a hierarchy.
pub fn raster(self: *const PictureDecoder) Raster {
    if (self.hierarchy) |hierarchy| return .{
        .layout = hierarchy.layout,
        .samples = .{ .words = hierarchy.samples },
    };
    return .{ .layout = self.frame.?.layout, .samples = self.native.? };
}

pub fn inferredColor(self: *const PictureDecoder) RgbaRenderer.Error!color_conversion.Model {
    const layout = self.raster().layout;
    if (layout.count == 1) return .grayscale;
    if (self.invalid_jfif) return error.InvalidJfif;
    if (self.invalid_adobe) return error.InvalidAdobe;
    return RgbaRenderer.inferColor(layout, self.saw_jfif, self.adobe);
}

pub fn release(self: *PictureDecoder, allocator: std.mem.Allocator) void {
    allocator.free(self.pending_marker.payload);
    allocator.free(self.blocks);
    allocator.free(self.difference_classes);
    if (self.native) |native| native.deinit(allocator);
    if (self.hierarchy) |hierarchy| allocator.free(hierarchy.samples);
    self.native = null;
    self.hierarchy = null;
    self.blocks = &.{};
    self.difference_classes = &.{};
    self.pending_marker.payload = &.{};
    self.scratch_bytes = 0;
}

pub fn consume(
    self: *PictureDecoder,
    allocator: std.mem.Allocator,
    input: []const u8,
) ReadError!usize {
    var position: usize = 0;
    while (true) {
        switch (self.phase) {
            .records => if (!try self.readRecord(allocator, input, &position)) break,
            .scanning => if (!try self.readScan(allocator, input, &position)) break,
            .complete => break,
        }
    }
    return position;
}

pub fn overlaps(self: *const PictureDecoder, input: []const u8) bool {
    if (byte_ranges.overlaps(
        input,
        self.pending_marker.payload,
    ) or byte_ranges.overlaps(
        input,
        std.mem.sliceAsBytes(self.blocks),
    ) or byte_ranges.overlaps(input, std.mem.sliceAsBytes(self.difference_classes))) return true;
    if (self.native) |native| switch (native) {
        inline else => |plane| if (byte_ranges.overlaps(
            input,
            std.mem.sliceAsBytes(plane),
        )) return true,
    };
    if (self.hierarchy) |hierarchy| {
        if (byte_ranges.overlaps(input, std.mem.sliceAsBytes(hierarchy.samples))) return true;
    }
    return false;
}

/// Marker framing and any selected payload carried across fragments.
const PendingMarker = struct {
    stage: enum { prefix, code, length_high, length_low, payload } = .prefix,
    marker: MarkerReader.Marker = .start_of_image,
    from_scan: bool = false,
    high_length_byte: u8 = 0,
    payload_remaining: usize = 0,
    payload: []u8 = &.{},
};

fn take(self: *PictureDecoder, input: []const u8, position: *usize) ReadError!?u8 {
    if (position.* == input.len) return null;
    if (self.encoded_bytes == self.options.source.maximum_encoded_bytes)
        return error.EncodedBudgetExceeded;
    const value = input[position.*];
    self.encoded_bytes += 1;
    position.* += 1;
    return value;
}

fn readRecord(
    self: *PictureDecoder,
    allocator: std.mem.Allocator,
    input: []const u8,
    position: *usize,
) ReadError!bool {
    if (self.pending_marker.stage == .payload) {
        const remaining = self.pending_marker.payload_remaining;
        const allowance = self.options.source.maximum_encoded_bytes - self.encoded_bytes;
        const count = @min(remaining, input.len - position.*, allowance);
        if (count == 0 and remaining != 0) {
            if (position.* != input.len) return error.EncodedBudgetExceeded;
            return false;
        }
        if (self.pending_marker.payload.len != 0) {
            const offset = self.pending_marker.payload.len - remaining;
            @memcpy(self.pending_marker.payload[offset..][0..count], input[position.*..][0..count]);
        }
        position.* += count;
        self.encoded_bytes += count;
        self.pending_marker.payload_remaining -= count;
        if (self.pending_marker.payload_remaining == 0) try self.finishRecord(
            allocator,
            input[position.*..],
        );
        return true;
    }
    const byte = (try self.take(input, position)) orelse return false;
    switch (self.pending_marker.stage) {
        .prefix => {
            if (byte != 0xff) return error.InvalidJpeg;
            self.pending_marker.stage = .code;
        },
        .code => {
            if (byte == 0xff) return true;
            if (byte == 0) return error.InvalidJpeg;
            try self.chargeMarker();
            try self.beginRecord(allocator, @fromBackingInt(byte), false);
        },
        .length_high => {
            self.pending_marker.high_length_byte = byte;
            self.pending_marker.stage = .length_low;
        },
        .length_low => {
            const length = (@as(usize, self.pending_marker.high_length_byte) << 8) | byte;
            if (length < 2) return error.InvalidJpeg;
            const size = length - 2;
            const marker = self.pending_marker.marker;
            if (marker.isApplication() or marker == .comment) {
                if (size > self.options.source.maximum_metadata_bytes - self.metadata_bytes)
                    return error.MetadataLimitExceeded;
                self.metadata_bytes += size;
            }
            if (self.retainPayload(marker)) {
                try self.checkScratch(size);
                self.pending_marker.payload = try allocator.alloc(u8, size);
                self.scratch_bytes += size;
            }
            self.pending_marker.payload_remaining = size;
            self.pending_marker.stage = .payload;
        },
        .payload => unreachable,
    }
    return true;
}

fn retainPayload(self: *PictureDecoder, marker: MarkerReader.Marker) bool {
    if (FrameDeclaration.processForMarker(marker) != null) return true;
    return switch (marker) {
        .quantization_tables,
        .huffman_tables,
        .arithmetic_conditioning,
        .restart_interval,
        .start_of_scan,
        .define_number_of_lines,
        .define_hierarchy,
        .expand_reference,
        => true,
        .app0, .app14 => self.options.inspect_color,
        else => false,
    };
}

fn chargeMarker(self: *PictureDecoder) ReadError!void {
    if (self.marker_count == self.options.source.maximum_markers) return error.MarkerLimitExceeded;
    self.marker_count += 1;
}

fn beginRecord(
    self: *PictureDecoder,
    allocator: std.mem.Allocator,
    marker: MarkerReader.Marker,
    from_scan: bool,
) ReadError!void {
    if (!self.saw_soi and marker != .start_of_image) return error.InvalidJpeg;
    if (marker.isRestart() or marker == .temporary) return error.InvalidJpeg;
    if (marker == .expand_reference) {
        if (self.hierarchy == null or self.frame == null) return error.InvalidJpeg;
        try self.finishFrame(allocator);
    } else if (FrameDeclaration.processForMarker(marker) != null and self.frame != null) {
        if (self.hierarchy == null) return error.InvalidJpeg;
        // Retire the old frame before allocating the next frame's marker payload.
        try self.finishFrame(allocator);
    }
    self.pending_marker = .{ .marker = marker, .from_scan = from_scan };
    if (try marker.hasLength()) {
        self.pending_marker.stage = .length_high;
    } else try self.finishRecord(allocator, &.{});
}

fn finishRecord(
    self: *PictureDecoder,
    allocator: std.mem.Allocator,
    tail: []const u8,
) ReadError!void {
    const record = self.pending_marker;
    self.pending_marker = .{};
    // This payload can remain live across allocations made by the marker handler.
    defer {
        allocator.free(record.payload);
        self.scratch_bytes -= record.payload.len;
    }
    const payload = record.payload;
    if (FrameDeclaration.processForMarker(record.marker)) |process| {
        try self.beginFrame(allocator, payload, process, tail);
        return;
    }
    switch (record.marker) {
        .start_of_image => {
            if (self.saw_soi) return error.InvalidJpeg;
            self.saw_soi = true;
        },
        .end_of_image => try self.finishPicture(allocator),
        .quantization_tables => try self.tables.loadQuantizers(payload),
        .huffman_tables => try self.tables.loadHuffman(payload),
        .arithmetic_conditioning => try self.tables.loadArithmetic(payload),
        .restart_interval => {
            if (payload.len != 2) return error.InvalidJpeg;
            self.restart_interval = std.mem.readInt(u16, payload[0..2], .big);
        },
        .start_of_scan => try self.beginScan(allocator, payload),
        .define_number_of_lines => {
            if (!record.from_scan or self.frame_scans != 1 or payload.len != 2)
                return error.InvalidJpeg;
            const height = std.mem.readInt(u16, payload[0..2], .big);
            if (height == 0) return error.InvalidJpeg;
            if (height > self.options.source.maximum_dimension)
                return error.DimensionBudgetExceeded;
            try self.acceptHeight(height);
        },
        .define_hierarchy => try self.beginHierarchy(allocator, payload),
        .expand_reference => {
            if (payload.len != 1 or payload[0] & 0xee != 0) return error.InvalidJpeg;
            self.hierarchy.?.expansion = .{
                .horizontal = payload[0] & 0x10 != 0,
                .vertical = payload[0] & 1 != 0,
            };
        },
        .app0 => {
            const declaration = application_headers.jfif(payload, self.marker_count == 2) catch {
                self.invalid_jfif = true;
                return;
            };
            self.saw_jfif = self.saw_jfif or declaration != null;
        },
        .app14 => self.adobe = application_headers.adobe(payload, self.adobe) catch {
            self.invalid_adobe = true;
            return;
        },
        else => {},
    }
}

pub fn checkScratch(self: *const PictureDecoder, additional: usize) Error!void {
    const limit = self.options.limits.maximum_scratch_bytes;
    if (additional > limit - self.scratch_bytes) return error.ScratchBudgetExceeded;
}

fn checkPixels(self: *const PictureDecoder, layout: FrameLayout) Error!void {
    if (layout.width > self.options.limits.maximum_source_pixels / layout.height)
        return error.PixelBudgetExceeded;
}

fn beginHierarchy(
    self: *PictureDecoder,
    allocator: std.mem.Allocator,
    payload: []const u8,
) ReadError!void {
    if (self.hierarchy != null or self.first_process != null) return error.InvalidJpeg;
    const maximum = self.options.source.maximum_dimension;
    var declaration = try FrameDeclaration.parse(payload, null, maximum);
    const declared_height = declaration.height;
    declaration.height = @max(declared_height, self.options.height_capacity);
    if (declaration.height == 0) return error.HeightCapacityExceeded;
    if (declaration.height > maximum) return error.DimensionBudgetExceeded;
    // DHP declares a final sample grid without coefficients or a coding process.
    const layout = try FrameLayout.init(declaration, .lossless);
    try self.checkPixels(layout);
    const bytes = try wordBytes(layout);
    try self.checkScratch(bytes);
    self.hierarchy = .{
        .layout = layout,
        .declared_height = declared_height,
        .samples = try allocator.alloc(u16, layout.native_samples),
    };
    self.scratch_bytes += bytes;
}

fn wordBytes(layout: FrameLayout) Error!usize {
    return std.math.mul(usize, layout.native_samples, @sizeOf(u16)) catch error.SizeOverflow;
}

fn beginFrame(
    self: *PictureDecoder,
    allocator: std.mem.Allocator,
    payload: []const u8,
    process: Source.Process,
    tail: []const u8,
) ReadError!void {
    if (self.hierarchy == null and FrameDeclaration.isDifferential(
        process,
    )) return error.InvalidJpeg;
    const maximum = self.options.source.maximum_dimension;
    var frame = try FrameDeclaration.parse(payload, process, maximum);
    self.declared_height = frame.height;
    var reserve = self.options.height_capacity;
    if (self.hierarchy) |hierarchy| {
        if (frame.precision != hierarchy.layout.precision or frame.width > hierarchy.layout.width or
            frame.height > hierarchy.layout.height or (hierarchy.declared_height != 0 and frame
            .height > hierarchy.declared_height)) return error.InvalidJpeg;
        if (frame.height == 0) reserve = @intCast(hierarchy.layout.height);
    }
    frame.height = if (self.options.admitted_source) try resolvedFrameHeight(
        tail,
        frame.height,
    ) else @max(frame.height, reserve);
    if (frame.height == 0) return error.HeightCapacityExceeded;
    if (frame.height > maximum) return error.DimensionBudgetExceeded;
    const layout = try FrameLayout.init(frame, process);
    try self.checkPixels(layout);
    const hierarchical = self.hierarchy != null;
    const native_bytes = if (hierarchical) try wordBytes(layout) else try layout.nativeBytes();
    const coefficient_bytes = try layout.coefficientBytes();
    try self.checkScratch(
        std.math.add(usize, native_bytes, coefficient_bytes) catch return error.SizeOverflow,
    );
    self.native = if (hierarchical) .{
        .words = try allocator.alloc(u16, layout.native_samples),
    } else try FrameDecoder.Storage.alloc(allocator, layout);
    self.scratch_bytes += native_bytes;
    self.blocks = try allocator.alloc(dct.Block, layout.coefficient_blocks);
    self.scratch_bytes += coefficient_bytes;
    @memset(self.blocks, @splat(0));
    @memcpy(self.component_records[0..frame.component_records.len], frame.component_records);
    self.frame = .{ .layout = layout, .hierarchical = hierarchical };
    if (self.first_process == null) self.first_process = process;
    self.frame_count += 1;
    self.frame_scans = 0;
}

// Complete sources can determine the exact allocation height from the first scan's end marker.
// Fragmented input instead reserves enough space to accept a later DNL.
fn resolvedFrameHeight(tail: []const u8, declared: u16) Error!u16 {
    var markers: MarkerReader = .{ .bytes = tail };
    while (try markers.next()) |record| {
        if (!record.ends_scan) continue;
        return if (record.marker == .define_number_of_lines) std.mem.readInt(
            u16,
            record.payload[0..2],
            .big,
        ) else declared;
    }
    return error.TruncatedJpeg;
}

fn frameRecords(self: *const PictureDecoder) []const u8 {
    return self.component_records[0 .. 3 * @as(usize, self.frame.?.layout.count)];
}

const ActiveScan = struct {
    // Rebind scan readers on resume so moving a live decoder leaves no pointers into its old
    // address. The arithmetic probability bins carry across input fragments.
    payload: [12]u8 = undefined,
    payload_len: usize = 0,
    grid: FrameLayout.ScanGrid = undefined,
    state: union(enum) {
        dct: DctScanDecoder.State,
        predictive: PredictiveScanDecoder.State,
        arithmetic_dct: DctScanDecoder.Arithmetic.State,
        arithmetic_predictive: PredictiveScanDecoder.Arithmetic.State,
    } = undefined,
    bits: u64 = 0,
    bit_count: u6 = 0,
    row: usize = 0,
    column: usize = 0,
    unit: u8 = 0,
    mcu_started: bool = false,
};

const ScanHeader = union(enum) {
    dct: DctScanDecoder.Header,
    predictive: PredictiveScanDecoder.Header,

    fn grid(self: ScanHeader, layout: *const FrameLayout) FrameLayout.ScanGrid {
        return switch (self) {
            inline else => |header| layout.scanGrid(header),
        };
    }
};

fn frameDeclaration(self: *const PictureDecoder) FrameDeclaration {
    const layout = self.frame.?.layout;
    return .{
        .width = @intCast(layout.width),
        .height = @intCast(layout.height),
        .precision = layout.precision,
        .component_records = self.frameRecords(),
    };
}

fn scanHeader(self: *PictureDecoder, payload: []const u8) Error!ScanHeader {
    const process = self.frame.?.layout.process;
    const frame = self.frameDeclaration();
    if (FrameDeclaration.isLossless(
        process,
    )) return .{
        .predictive = try PredictiveScanDecoder.Header.parse(frame, process, &self.tables, payload),
    };
    return .{
        .dct = try DctScanDecoder.Header.parse(
            process,
            frame.component_records,
            &self.tables,
            payload,
        ),
    };
}

fn beginScan(
    self: *PictureDecoder,
    allocator: std.mem.Allocator,
    payload: []const u8,
) ReadError!void {
    const frame = if (self.frame) |*active| active else return error.InvalidJpeg;
    try self.frameDeclaration().checkScanComponents(payload);
    const header = try self.scanHeader(payload);
    const grid = header.grid(&frame.layout);
    self.scan = .{ .payload_len = payload.len, .grid = grid };
    const arithmetic = FrameDeclaration.isArithmetic(frame.layout.process);
    switch (header) {
        .dct => |dct_header| {
            try frame.checkProgression(dct_header, &self.tables);
            self.scan.state = if (arithmetic) .{
                .arithmetic_dct = .{ .interval = .{ .remaining = self.restart_interval } },
            } else .{ .dct = .{ .mcus_until_restart = self.restart_interval } };
        },
        .predictive => |predictive_header| {
            if (self.restart_interval % grid.columns != 0) return error.InvalidJpeg;
            try frame.recordPredictiveComponents(predictive_header);
            if (arithmetic) {
                const rows = arithmetic_models.DifferenceRows.init(grid);
                try self.checkScratch(rows.size);
                self.difference_classes = try allocator.alloc(
                    arithmetic_models.DifferenceClass,
                    rows.size,
                );
                self.scratch_bytes += rows.size;
                self.scan.state = .{
                    .arithmetic_predictive = .{
                        .interval = .{ .remaining = self.restart_interval },
                    },
                };
            } else self.scan.state = .{
                .predictive = .{ .mcus_until_restart = self.restart_interval },
            };
        },
    }
    @memcpy(self.scan.payload[0..payload.len], payload);
    self.entropy = .{};
    self.phase = .scanning;
}

const EntropyWindow = struct {
    // A differential DCT block can use a 16-bit code and a 15-bit magnitude at every frequency. 512
    // bytes admit that case even with byte stuffing and a prefix lookup.
    const huffman_allowance = 512;
    const huffman_capacity = 2048;
    // An arithmetic block takes at most 2112 decisions at up to fifteen shifts each. Allow for byte
    // stuffing and the coder's lookahead so no block needs a mid-decision suspension.
    const arithmetic_allowance = 8192;
    const capacity = arithmetic_allowance + 2;

    storage: [capacity + 2]u8 = undefined,
    start: usize = 0,
    end: usize = 0,
    prefix: enum { none, single, fill } = .none,
    marker: ?MarkerReader.Marker = null,
    dnl: [4]u8 = undefined,
    dnl_bytes: usize = 0,

    fn readable(self: *const EntropyWindow, offset: usize, arithmetic: bool) bool {
        const allowance: usize = if (arithmetic) arithmetic_allowance else huffman_allowance;
        return self.marker != null or self.end - offset >= allowance;
    }

    fn bytes(self: *const EntropyWindow) []const u8 {
        return self.storage[0 .. self.end + (if (self.marker == null) @as(usize, 0) else 2)];
    }
};

fn fillEntropy(
    self: *PictureDecoder,
    input: []const u8,
    position: *usize,
    arithmetic: bool,
) ReadError!void {
    const window = &self.entropy;
    if (window.readable(window.start, arithmetic)) return;
    if (window.start != 0) {
        const length = window.end - window.start;
        std.mem.copyForwards(
            u8,
            window.storage[0..length],
            window.storage[window.start..window.end],
        );
        window.start = 0;
        window.end = length;
    }
    const capacity: usize = if (arithmetic) EntropyWindow.capacity else EntropyWindow
        .huffman_capacity;
    while (window.end + 2 <= capacity) {
        const byte = (try self.take(input, position)) orelse return;
        if (byte == 0xff) {
            window.prefix = if (window.prefix == .none) .single else .fill;
            continue;
        }
        if (window.prefix != .none) {
            if (byte != 0) {
                try self.chargeMarker();
                window.marker = @fromBackingInt(byte);
                window.storage[window.end..][0..2].* = .{ 0xff, byte };
                return;
            }
            if (window.prefix != .single) return error.InvalidJpeg;
            window.storage[window.end] = 0xff;
            window.end += 1;
            window.prefix = .none;
        }
        window.storage[window.end] = byte;
        window.end += 1;
    }
}

fn readScan(
    self: *PictureDecoder,
    allocator: std.mem.Allocator,
    input: []const u8,
    position: *usize,
) ReadError!bool {
    const arithmetic = FrameDeclaration.isArithmetic(self.frame.?.layout.process);
    try self.fillEntropy(input, position, arithmetic);
    const window = &self.entropy;
    if (!window.readable(window.start, arithmetic)) return false;
    const header = try self.scanHeader(self.scan.payload[0..self.scan.payload_len]);
    if (arithmetic) {
        const rows = (try self.arithmeticScanRows(header, input, position)) orelse return false;
        return switch (header) {
            .dct => |dct_header| self.resumeScan(
                allocator,
                DctScanDecoder.Arithmetic{
                    .header = dct_header,
                    .reader = .{
                        .bytes = window.bytes(),
                        .offset = window.start,
                        .state = &self.scan.state.arithmetic_dct.interval.decoder,
                    },
                    .state = &self.scan.state.arithmetic_dct,
                    .conditioning = self.tables.arithmetic,
                    .restart_interval = self.restart_interval,
                },
                rows,
            ),
            .predictive => |predictive_header| self.resumeScan(
                allocator,
                PredictiveScanDecoder.Arithmetic{
                    .header = predictive_header,
                    .reader = .{
                        .bytes = window.bytes(),
                        .offset = window.start,
                        .state = &self.scan.state.arithmetic_predictive.interval.decoder,
                    },
                    .state = &self.scan.state.arithmetic_predictive,
                    .conditioning = self.tables.arithmetic,
                    .rows = arithmetic_models.DifferenceRows.init(self.scan.grid),
                    .classes = self.difference_classes,
                    .restart_interval = self.restart_interval,
                },
                rows,
            ),
        };
    }
    return switch (header) {
        .dct => |dct_header| self.resumeScan(
            allocator,
            DctScanDecoder.init(
                dct_header,
                window.bytes(),
                window.start,
                self.frame.?.layout.precision,
                self.restart_interval,
            ),
            self.scan.grid.rows,
        ),
        .predictive => |predictive_header| self.resumeScan(
            allocator,
            try PredictiveScanDecoder.init(
                predictive_header,
                window.bytes(),
                window.start,
                self.scan.grid.columns,
                self.restart_interval,
            ),
            self.scan.grid.rows,
        ),
    };
}

// Arithmetic decoding can still use the marker's implicit zero tail to complete a known scan. If
// the first scan ends with DNL, get its declared height before choosing that last unit.
fn arithmeticScanRows(
    self: *PictureDecoder,
    header: ScanHeader,
    input: []const u8,
    position: *usize,
) ReadError!?usize {
    const window = &self.entropy;
    const marker = window.marker orelse return self.scan.grid.rows;
    if (marker.isRestart()) return self.scan.grid.rows;
    if (self.frame_scans != 0) {
        if (marker == .define_number_of_lines) return error.InvalidJpeg;
        return self.scan.grid.rows;
    }

    var height = self.declared_height;
    if (marker == .define_number_of_lines) {
        while (window.dnl_bytes < window.dnl.len) {
            window.dnl[window.dnl_bytes] = (try self.take(input, position)) orelse return null;
            window.dnl_bytes += 1;
        }
        if (std.mem.readInt(u16, window.dnl[0..2], .big) != 4) return error.InvalidJpeg;
        height = std.mem.readInt(u16, window.dnl[2..4], .big);
    }
    if (height == 0) return error.InvalidJpeg;
    if (height > self.options.source.maximum_dimension) return error.DimensionBudgetExceeded;
    var layout = self.frame.?.layout;
    if (height > layout.height) return error.HeightCapacityExceeded;
    layout.setHeight(height);
    return header.grid(&layout).rows;
}

fn resumeScan(
    self: *PictureDecoder,
    allocator: std.mem.Allocator,
    initial: anytype,
    rows: usize,
) ReadError!bool {
    const Scan = @TypeOf(initial);
    const predictive = Scan == PredictiveScanDecoder or Scan == PredictiveScanDecoder.Arithmetic;
    const arithmetic = Scan == DctScanDecoder.Arithmetic or Scan == PredictiveScanDecoder
        .Arithmetic;
    var scan = initial;
    if (!arithmetic) {
        scan.state = if (predictive) self.scan.state.predictive else self.scan.state.dct;
        scan.reader.bits = self.scan.bits;
        scan.reader.bit_count = self.scan.bit_count;
    }
    defer if (self.phase == .scanning) {
        self.entropy.start = scan.reader.offset;
        if (!arithmetic) {
            self.scan.state = if (predictive) .{
                .predictive = scan.state,
            } else .{ .dct = scan.state };
            self.scan.bits = scan.reader.bits;
            self.scan.bit_count = scan.reader.bit_count;
        }
    };

    const frame = &self.frame.?;
    const grid = &self.scan.grid;
    while (self.entropy.readable(scan.reader.offset, arithmetic)) {
        if (!self.scan.mcu_started) {
            if (arithmetic) {
                if (self.scan.row >= rows) {
                    if (self.scan.row != rows or self.scan.column != 0) return error.InvalidJpeg;
                    scan.reader.skipFinalZeros();
                    if (self.entropy.marker) |marker| {
                        _ = try scan.reader.scanEnd();
                        if (!predictive) frame.recordProgression(scan.header);
                        try self.finishScan(allocator, marker);
                        return true;
                    }
                    if (scan.reader.offset != self.entropy.end) return error.InvalidJpeg;
                    return true;
                }
                if (scan.state.interval.needsMarker(self.restart_interval)) {
                    scan.reader.skipFinalZeros();
                    if (scan.reader.offset == self.entropy.end and self.entropy.marker == null)
                        return true;
                }
            } else {
                const pending = if (predictive) false else scan.state.eob_blocks != 0;
                if (scan.reader.offset == self.entropy.end and scan.reader.paddingValid() and
                    !pending)
                {
                    if (self.entropy.marker) |marker| {
                        // Only the first Huffman scan can end early against reserved height.
                        if (!marker.isRestart() and (self.frame_scans == 0 or self.scan.row ==
                            rows))
                        {
                            _ = if (predictive) try scan.reader.scanEnd() else try scan.finish();
                            if (!predictive) frame.recordProgression(scan.header);
                            try self.finishScan(allocator, marker);
                            return true;
                        }
                    }
                }
            }
        }
        if (self.scan.row >= rows) {
            return if (self.frame_scans == 0 and self.options.height_capacity != 0)
                error.HeightCapacityExceeded
            else
                error.InvalidJpeg;
        }
        if (!self.scan.mcu_started) {
            if (predictive) try scan.beginMcu(self.scan.row) else try scan.beginMcu();
            self.scan.mcu_started = true;
            if (scan.reader.offset > self.entropy.end) {
                // The next unit needs bytes from the new restart interval.
                self.entropy = .{};
                scan.reader.offset = 0;
                return true;
            }
        }
        if (self.remaining_units == 0) return error.WorkBudgetExceeded;
        self.remaining_units -= 1;
        const unit = grid.units[self.scan.unit];
        const x = self.scan.column;
        const y = self.scan.row;
        switch (self.native.?) {
            inline else => |samples| {
                const Sample = @TypeOf(samples[0]);
                if (predictive) {
                    try frame.readSample(Sample, samples, &scan, unit, x, y);
                } else try frame.readUnit(Sample, samples, self.blocks, &scan, unit, x, y);
            },
        }
        self.scan.unit += 1;
        if (self.scan.unit == grid.unit_count) {
            self.scan.unit = 0;
            self.scan.mcu_started = false;
            self.scan.column += 1;
            if (self.scan.column == grid.columns) {
                self.scan.column = 0;
                self.scan.row += 1;
            }
        }
    }
    return true;
}

fn finishScan(
    self: *PictureDecoder,
    allocator: std.mem.Allocator,
    marker: MarkerReader.Marker,
) ReadError!void {
    if (self.scan.column != 0 or self.scan.row == 0) return error.InvalidJpeg;
    if (self.frame_scans == 0 and marker != .define_number_of_lines) {
        if (self.declared_height == 0) return error.InvalidJpeg;
        try self.acceptHeight(self.declared_height);
    }
    self.frame_scans += 1;
    self.scan_count += 1;
    const resolved_dnl = if (self.entropy.dnl_bytes == 4) std.mem.readInt(
        u16,
        self.entropy.dnl[2..4],
        .big,
    ) else null;
    self.scratch_bytes -= self.difference_classes.len;
    allocator.free(self.difference_classes);
    self.difference_classes = &.{};
    self.entropy = .{};
    self.phase = .records;
    if (resolved_dnl) |height| return self.acceptHeight(height);
    try self.beginRecord(allocator, marker, true);
}

fn acceptHeight(self: *PictureDecoder, height: u16) Error!void {
    const frame = &self.frame.?;
    if (height > frame.layout.height) return error.HeightCapacityExceeded;
    frame.layout.setHeight(height);
    const header = try self.scanHeader(self.scan.payload[0..self.scan.payload_len]);
    if (header.grid(&frame.layout).rows != self.scan.row) return error.InvalidJpeg;
}

fn finishFrame(self: *PictureDecoder, allocator: std.mem.Allocator) ReadError!void {
    if (self.frame_scans == 0) return error.InvalidJpeg;
    const frame = &self.frame.?;
    const native = self.native.?;
    switch (native) {
        inline else => |samples| try frame.complete(@TypeOf(samples[0]), samples, self.blocks),
    }
    self.scratch_bytes -= self.blocks.len * @sizeOf(dct.Block);
    allocator.free(self.blocks);
    self.blocks = &.{};
    if (self.hierarchy) |*hierarchy| {
        try hierarchy.accept(frame.layout, native.words, &self.remaining_units);
        self.scratch_bytes -= native.words.len * @sizeOf(u16);
        native.deinit(allocator);
        self.native = null;
        self.frame = null;
    }
}

fn finishPicture(self: *PictureDecoder, allocator: std.mem.Allocator) ReadError!void {
    if (self.frame == null) return error.InvalidJpeg;
    try self.finishFrame(allocator);
    if (self.hierarchy) |*hierarchy| try hierarchy.finish();
    const layout = self.raster().layout;
    self.header = .{
        .width = @intCast(layout.width),
        .height = @intCast(layout.height),
        .precision = layout.precision,
        .first_process = self.first_process.?,
        .component_count = layout.count,
        .frame_count = self.frame_count,
        .scan_count = self.scan_count,
        .hierarchical = self.hierarchy != null,
    };
    self.phase = .complete;
}
