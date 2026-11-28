//! Reconstructs the native component planes of one JPEG frame. Predictive samples reconstruct as
//! they arrive. Sequential DCT blocks can reconstruct as they arrive or wait in staging for caller
//! output. Progressive scans retain coefficients through the final scan. Hierarchical frames supply
//! word planes for reference reconstruction.

const std = @import("std");
const builtin = @import("builtin");
const arithmetic_models = @import("arithmetic_models.zig");
const CodingTables = @import("CodingTables.zig");
const dct = @import("dct.zig");
const DctScanDecoder = @import("DctScanDecoder.zig");
const EntropyReader = @import("EntropyReader.zig");
const FrameDeclaration = @import("FrameDeclaration.zig");
const FrameLayout = @import("FrameLayout.zig");
const HuffmanTable = @import("HuffmanTable.zig");
const MarkerReader = @import("MarkerReader.zig");
const PredictiveScanDecoder = @import("PredictiveScanDecoder.zig");
const RgbaBands = @import("RgbaBands.zig");
const SequentialBlocks = @import("SequentialBlocks.zig");
const Source = @import("Source.zig");
const FrameDecoder = @This();

layout: FrameLayout,
component_states: [4]ComponentState = @splat(.{}),
predictive_components: u4 = 0,
hierarchical: bool = false,

pub const Error = MarkerReader.Error || DctScanDecoder.Error || FrameLayout.SizeError || FrameLayout
    .ScanGrid.WorkError || error{
    ScratchBudgetExceeded,
};
pub const ReadError = Error || std.mem.Allocator.Error;

const ComponentState = struct {
    quantizer: ?CodingTables.Tables.Quantizer = null,
    quantizer_version: usize = 0,
    // Lowest bit decoded at each zigzag position. A negative value marks an unseen coefficient.
    bits: [64]i8 = @splat(-1),
};

// Owned native planes selected by the wire precision. Layout keeps their individual ranges.
pub const Storage = union(enum) {
    bytes: []u8,
    words: []u16,

    pub fn alloc(
        allocator: std.mem.Allocator,
        layout: FrameLayout,
    ) std.mem.Allocator.Error!Storage {
        return if (layout.precision <= 8) .{
            .bytes = try allocator.alloc(u8, layout.native_samples),
        } else .{ .words = try allocator.alloc(u16, layout.native_samples) };
    }

    pub fn deinit(self: Storage, allocator: std.mem.Allocator) void {
        switch (self) {
            inline else => |plane| allocator.free(plane),
        }
    }
};

/// Non-native destinations require one eight-bit sequential Huffman scan. The band route writes
/// pixels during the scan. Staging defers rendering until the entire frame has been accepted.
pub const ScanOutput = union(enum) { native, bands: *RgbaBands, staged_blocks: *StagedScan };

/// Holds a sequential scan's reconstruction data until the frame is accepted. Bands are scan rows
/// of minimum coded units (MCUs). An unstaged suffix can replay from a checkpoint.
pub const StagedScan = struct {
    blocks: SequentialBlocks,
    // Half-open scan-grid bounds for MCUs that contribute to the output.
    first_band: usize,
    band_limit: usize,
    first_column: usize,
    column_limit: usize,
    grid: FrameLayout.ScanGrid = undefined,
    // Exclusive end of the fully staged bands. Compact samples can also hold part of this band.
    staged_band_end: usize = 0,
    // Frame component indices in scan selector order.
    components: [4]u8 = undefined,
    replay: ?Replay = null,
    // Borrowed working storage and optional prefixes of reconstructed samples.
    sample_window: ?SampleWindow = null,
    retained_samples: ?RgbaBands.RetainedBands = null,
    compact_samples: ?RgbaBands.CompactBands = null,
    // The opening band and accepted replay can share these lookup tables.
    groups: BandAcGroups align(64) = .{ .dense = false },

    const SampleWindow = struct {
        plan: *const RgbaBands.Plan,
        bytes: []u8,
        // Byte allowance for retaining a sample prefix before storing any coefficients.
        sample_prefix_budget: usize,
        // The window still holds band zero when rendering begins.
        first_band_ready: bool = false,
    };

    const Replay = struct {
        scan: DctScanDecoder,
        // Length from the first entropy byte through the last coded block.
        entropy_bytes: usize = 0,
        // Validation found a matching tail or started partway through the first replay band.
        may_reuse_band_tails: bool = false,
        // A cropped band can start at its first contributing MCU if there is room to keep its
        // entropy position. An empty slice means replay traverses each full band.
        band_starts: []DctScanDecoder.Checkpoint = &.{},
    };

    fn canReuseBandTails(self: *const StagedScan, scan: *const DctScanDecoder) bool {
        return scan.restart_interval == 0 and self.grid.columns >= 2 and self.first_column == 0 and
            self.column_limit == self.grid.columns;
    }

    noinline fn shouldReplayAfterFirstBand(
        self: *const StagedScan,
        remaining_visits: usize,
        coded_band_bytes: usize,
        bytes_from_scan_start: usize,
    ) bool {
        const grid = self.grid;
        const all_rows = self.first_band == 0 and self.band_limit == grid.rows;
        const all_columns = self.first_column == 0 and self.column_limit == grid.columns;
        if (grid.rows < 2 or !all_rows or !all_columns) return false;

        const blocks_per_band = grid.columns * grid.unit_count;
        if (grid.rows - 1 > remaining_visits / blocks_per_band) return false;
        // Low-entropy scans can fit compact DC spans and benefit from retaining more bands.
        if (bytes_from_scan_start / grid.rows / blocks_per_band < 7) return false;
        const budget = self.blocks.recordBudget() orelse return false;
        const projection_limit = std.math.add(
            usize,
            budget.allocation_limit,
            budget.allocation_limit / 8,
        ) catch return false;
        // Require both estimates to exceed the budget by one eighth. The ratio of stored bytes to
        // coded bytes accounts for pictures with unusually busy opening rows. Widen before
        // multiplying to compare the ratios without division or overflow.
        const first_band_storage: u128 = budget.stored_bytes;
        const estimated_by_band = first_band_storage * grid.rows;
        const estimated_by_wire = first_band_storage * bytes_from_scan_start;
        const allowed_by_wire = @as(u128, projection_limit) * coded_band_bytes;
        return estimated_by_band > projection_limit and estimated_by_wire > allowed_by_wire;
    }

    pub fn deinit(self: *StagedScan, allocator: std.mem.Allocator) void {
        self.blocks.deinit(allocator);
        if (self.retained_samples) |samples| allocator.free(samples.bytes);
        if (self.compact_samples) |samples| allocator.free(samples.bytes);
        if (self.replay) |replay| allocator.free(replay.band_starts);
    }
};

/// Reads a complete frame, including tables and markers after its last scan.
pub fn read(
    self: *FrameDecoder,
    comptime Sample: type,
    allocator: std.mem.Allocator,
    source: Source,
    tables: *CodingTables,
    native: []Sample,
    maximum_unit_visits: usize,
    maximum_scratch_bytes: usize,
    output: ScanOutput,
) ReadError!void {
    std.debug.assert(output != .staged_blocks or source.header.scan_count == 1);
    const coefficient_bytes = try self.layout.coefficientBytes();
    if (coefficient_bytes > maximum_scratch_bytes) return error.ScratchBudgetExceeded;
    const blocks = try allocator.alloc(dct.Block, self.layout.coefficient_blocks);
    defer allocator.free(blocks);
    @memset(blocks, @splat(0));
    var markers: MarkerReader = .{ .bytes = source.bytes };
    var restart_interval: u16 = 0;
    var remaining_visits = maximum_unit_visits;
    const arithmetic = FrameDeclaration.isArithmetic(self.layout.process);
    while (try markers.next()) |record| {
        switch (record.marker) {
            .quantization_tables => try tables.loadQuantizers(record.payload),
            .huffman_tables => try tables.loadHuffman(record.payload),
            .arithmetic_conditioning => try tables.loadArithmetic(record.payload),
            .restart_interval => {
                if (record.payload.len != 2) return error.InvalidJpeg;
                restart_interval = std.mem.readInt(u16, record.payload[0..2], .big);
            },
            .start_of_scan => {
                if (FrameDeclaration.isLossless(self.layout.process)) {
                    const header = try PredictiveScanDecoder.Header.parse(
                        .{
                            .width = source.header.width,
                            .height = source.header.height,
                            .precision = self.layout.precision,
                            .component_records = source.component_records,
                        },
                        self.layout.process,
                        tables,
                        record.payload,
                    );
                    try self.recordPredictiveComponents(header);
                    const grid = self.layout.scanGrid(header);
                    try grid.charge(&remaining_visits);
                    if (arithmetic) {
                        if (restart_interval % grid.columns != 0) return error.InvalidJpeg;
                        const rows = arithmetic_models.DifferenceRows.init(grid);
                        if (rows.size > maximum_scratch_bytes - coefficient_bytes)
                            return error.ScratchBudgetExceeded;
                        const classes = try allocator.alloc(
                            arithmetic_models.DifferenceClass,
                            rows.size,
                        );
                        defer allocator.free(classes);
                        var state: PredictiveScanDecoder.Arithmetic.State = .{
                            .interval = .{ .remaining = restart_interval },
                        };
                        var scan: PredictiveScanDecoder.Arithmetic = .{
                            .header = header,
                            .reader = .{
                                .bytes = source.bytes,
                                .offset = markers.offset,
                                .state = &state.interval.decoder,
                            },
                            .state = &state,
                            .conditioning = tables.arithmetic,
                            .rows = rows,
                            .classes = classes,
                            .restart_interval = restart_interval,
                        };
                        try self.readPredictiveScan(Sample, native, &scan, grid);
                        markers.offset = try scan.reader.scanEnd();
                        continue;
                    }
                    var scan = try PredictiveScanDecoder.init(
                        header,
                        source.bytes,
                        markers.offset,
                        grid.columns,
                        restart_interval,
                    );
                    if (header.count == 1) {
                        const plane = self.layout.components[header.selections[0].component];
                        const span = native[plane.sample_offset..][0 .. plane.width * plane.height];
                        try scan.readPlane(Sample, span, plane.width, plane.height);
                    } else try self.readPredictiveScan(Sample, native, &scan, grid);
                    markers.offset = try scan.reader.scanEnd();
                    continue;
                }
                const header = try DctScanDecoder.Header.parse(
                    self.layout.process,
                    source.component_records,
                    tables,
                    record.payload,
                );
                try self.checkProgression(header, tables);
                const grid = self.layout.scanGrid(header);
                try grid.charge(&remaining_visits);
                if (arithmetic) {
                    var state: DctScanDecoder.Arithmetic.State = .{
                        .interval = .{ .remaining = restart_interval },
                    };
                    var scan: DctScanDecoder.Arithmetic = .{
                        .header = header,
                        .reader = .{
                            .bytes = source.bytes,
                            .offset = markers.offset,
                            .state = &state.interval.decoder,
                        },
                        .state = &state,
                        .conditioning = tables.arithmetic,
                        .restart_interval = restart_interval,
                    };
                    try self.readScan(Sample, native, blocks, &scan, grid);
                    markers.offset = try scan.finish();
                } else {
                    const entropy_start = markers.offset;
                    var scan = DctScanDecoder.init(
                        header,
                        source.bytes,
                        markers.offset,
                        self.layout.precision,
                        restart_interval,
                    );
                    if (output != .native and header.count != self.layout.count)
                        return error.InvalidJpeg;
                    switch (output) {
                        .native => {
                            const layout = &self.layout;
                            const sequential = switch (layout.process) {
                                .baseline, .extended_sequential => true,
                                else => false,
                            };
                            const single_scan = source.header.scan_count == 1;
                            if (Sample == u8 and layout.precision == 8 and sequential and
                                single_scan and !self.hierarchical and header.count == layout.count)
                            {
                                try self.readSequentialBytePlanes(&scan, grid, native);
                            } else try self.readScan(Sample, native, blocks, &scan, grid);
                        },
                        .bands => |bands| try self.readBandedScan(
                            &scan,
                            grid,
                            0,
                            grid.rows,
                            bands,
                            null,
                        ),
                        .staged_blocks => |staged| try self.stageScan(
                            allocator,
                            &scan,
                            grid,
                            &remaining_visits,
                            staged,
                        ),
                    }
                    // The coded count must agree with the height resolved by Source, including when
                    // the first scan ends with DNL.
                    markers.offset = try scan.finish();
                    if (output == .staged_blocks) {
                        if (output.staged_blocks.replay) |*replay| {
                            replay.entropy_bytes = markers.offset - entropy_start;
                        }
                    }
                }
                self.recordProgression(header);
            },
            .end_of_image => return self.complete(Sample, native, blocks),
            else => {},
        }
    }
    return error.TruncatedJpeg;
}

pub fn recordPredictiveComponents(
    self: *FrameDecoder,
    header: PredictiveScanDecoder.Header,
) Error!void {
    for (header.selections[0..header.count]) |selection| {
        const component = @as(u4, 1) << @as(u2, @intCast(selection.component));
        if (self.predictive_components & component != 0) return error.InvalidJpeg;
        self.predictive_components |= component;
    }
}

pub fn checkProgression(
    self: *FrameDecoder,
    header: DctScanDecoder.Header,
    tables: *const CodingTables,
) Error!void {
    for (header.selections[0..header.count]) |selected| {
        const state = &self.component_states[selected.component];
        const component = self.layout.components[selected.component];
        const slot = component.declaration.quantization_table;
        const quantizer = tables.definitions.quantizers[slot] orelse return error.MissingJpegTable;
        if (self.layout.precision == 8 and quantizer.wide) return error.InvalidJpeg;
        const version = tables.quantizer_versions[slot];
        if (state.quantizer != null) {
            // T.81 B.2.2 keeps a component's quantizer destination stable across its scans.
            if (state.quantizer_version != version) return error.InvalidJpeg;
        } else {
            state.quantizer = quantizer;
            state.quantizer_version = version;
        }
        if (header.spectral_start != 0 and state.bits[0] < 0) return error.InvalidJpeg;

        const end = @as(usize, header.spectral_end) + 1;
        const expected: i8 = if (header.previous_bit == 0) -1 else header.previous_bit;
        for (state.bits[header.spectral_start..end]) |previous| {
            if (previous != expected) return error.InvalidJpeg;
        }
    }
}

pub fn recordProgression(self: *FrameDecoder, header: DctScanDecoder.Header) void {
    const end = @as(usize, header.spectral_end) + 1;
    for (header.selections[0..header.count]) |selected| {
        const state = &self.component_states[selected.component];
        @memset(state.bits[header.spectral_start..end], header.current_bit);
    }
}

fn readScan(
    self: *FrameDecoder,
    comptime Sample: type,
    native: []Sample,
    blocks: []dct.Block,
    scan: anytype,
    grid: FrameLayout.ScanGrid,
) Error!void {
    for (0..grid.rows) |y|
        try self.readScanRow(Sample, native, blocks, scan, grid, y, grid.columns);
}

// Reconstruct directly into bands of the private sample planes. The caller can convert the samples
// after the complete frame, including its trailing tables, has been accepted.
fn readSequentialBytePlanes(
    self: *const FrameDecoder,
    scan: *DctScanDecoder,
    grid: FrameLayout.ScanGrid,
    native: []u8,
) Error!void {
    var band_frame = self.*;
    const units = grid.units[0..grid.unit_count];
    const components = scanComponents(scan);
    const single_component = scan.header.count == 1;
    var groups: BandAcGroups align(64) = .{ .dense = false };
    groups.prepare(scan, units, grid.rows * grid.columns, false);
    const prepared = if (groups.ready_slots != 0) &groups else null;
    for (0..grid.rows) |band| {
        for (components[0..scan.header.count]) |index| {
            const plane = self.layout.components[index];
            const vertical_sampling = plane.declaration.vertical_sampling;
            const rows = 8 * @as(usize, if (single_component) 1 else vertical_sampling);
            const first = band * rows;
            const target = &band_frame.layout.components[index];
            target.sample_offset = plane.sample_offset + first * plane.width;
            target.height = @min(rows, plane.height - first);
        }
        try band_frame.renderBand(&components, units, grid.columns, native, scan, prepared);
    }
}

fn readBandedScan(
    self: *const FrameDecoder,
    scan: *DctScanDecoder,
    grid: FrameLayout.ScanGrid,
    first_band: usize,
    band_limit: usize,
    output: *RgbaBands,
    pairs: ?*const BandAcGroups,
) Error!void {
    var band_frame = self.*;
    const units = grid.units[0..grid.unit_count];
    const components = scanComponents(scan);
    const first = output.plan.first_column;
    const limit = output.plan.column_limit;
    var validation: DctScanDecoder.Validation = .{};
    for (first_band..band_limit) |band| {
        if (output.includesBand(band)) {
            output.prepareBand(&band_frame.layout, band);
            try validateMcus(scan, units, first, &validation);
            try band_frame.renderBand(
                &components,
                units,
                limit - first,
                output.samples,
                scan,
                pairs,
            );
            try validateMcus(scan, units, grid.columns - limit, &validation);
        } else try validateMcus(scan, units, grid.columns, &validation);
        output.writeReadyRows(band);
    }
    std.debug.assert(output.next_row == output.region.y + output.region.height);
}

fn scanComponents(scan: *const DctScanDecoder) [4]u8 {
    var components: [4]u8 = undefined;
    for (scan.header.selections[0..scan.header.count], 0..) |selection, i| {
        components[i] = selection.component;
    }
    return components;
}

fn stageScan(
    self: *const FrameDecoder,
    allocator: std.mem.Allocator,
    scan: *DctScanDecoder,
    grid: FrameLayout.ScanGrid,
    remaining_visits: *usize,
    staged: *StagedScan,
) ReadError!void {
    staged.grid = grid;
    staged.components = scanComponents(scan);
    const blocks = &staged.blocks;
    const units = grid.units[0..grid.unit_count];
    var validation: DctScanDecoder.Validation = .{};
    std.debug.assert(staged.first_band < staged.band_limit and staged.band_limit <= grid.rows);
    std.debug.assert(
        staged.first_column < staged.column_limit and staged.column_limit <= grid.columns,
    );
    if (try self.stageCompactSamples(allocator, scan, staged, remaining_visits, &validation)) {
        return;
    }
    if (try self.stageFirstBandInWindow(scan, staged, remaining_visits.*)) {
        return validateAfterStagedBands(allocator, scan, remaining_visits, staged, 1, &validation);
    }
    if (try self.stageSamplePrefix(allocator, scan, staged, remaining_visits.*)) |first_missing| {
        return validateAfterStagedBands(
            allocator,
            scan,
            remaining_visits,
            staged,
            first_missing,
            &validation,
        );
    }
    const selections = scan.header.selections[0..scan.header.count];
    const first_selection = selections[units[0].selection];
    const grouped_slot = first_selection.ac_slot;
    var matching_units: usize = 0;
    for (units) |unit| {
        matching_units += @intFromBool(selections[unit.selection].ac_slot == grouped_slot);
    }
    const selected_mcus = (staged.band_limit - staged.first_band) * (staged.column_limit - staged
        .first_column);
    var grouped: HuffmanTable.AcPairLookup = undefined;
    // Set up only the leading AC destination, which supplies every luma block in typical
    // interleaved scans. Amortize one lookup build over at least as many blocks as prefixes.
    const lookup = if (selected_mcus * matching_units >= grouped.entries.len and blocks
        .hasSegmentBudget() and grouped.prepare(
        first_selection.ac.?,
        false,
    )) &grouped else null;
    // Each MCU uses the same coding tables in block order.
    const BlockCoding = struct {
        selection: DctScanDecoder.Selection,
        pairs: ?*const HuffmanTable.AcPairLookup,
    };
    var prepared: [10]BlockCoding = undefined;
    const coding = prepared[0..units.len];
    for (units, coding) |unit, *block| {
        const selection = &selections[unit.selection];
        block.* = .{
            .selection = selection.*,
            .pairs = if (selection.ac_slot == grouped_slot) lookup else null,
        };
    }
    // The renderer fills complete 4:2:0 MCUs. A restart can change all predictors, so only
    // restart-free scans can extend a span from the preceding column.
    const allows_dc_spans = scan.restart_interval == 0 and units.len == 6 and units[0].horizontal ==
        2 and units[0].vertical == 2 and units[4].horizontal == 1 and units[4].vertical == 1 and
        units[5].horizontal == 1 and units[5].vertical == 1 and self.layout.width % 16 == 0 and self
        .layout.height % 16 == 0;
    const repeated_dc = scan.repeatedDcPrefix(units);
    try validateMcus(scan, units, staged.first_band * grid.columns, &validation);
    for (staged.first_band..staged.band_limit) |row| {
        const row_start = scan.checkpoint();
        try validateMcus(scan, units, staged.first_column, &validation);
        const first_selected = if (staged.first_column == 0) row_start else scan.checkpoint();
        var spans: SequentialBlocks.DcSpanWriter = .{};
        for (staged.first_column..staged.column_limit) |column| {
            try scan.beginMcu();
            if (repeated_dc) |prefix| {
                const has_room = blocks.canAppendDcBlocks(coding.len);
                if (has_room and scan.reader.consumePlainPrefix(prefix)) {
                    if (allows_dc_spans) {
                        // The prefix proves every block repeats its own component's predictor.
                        spans.append(
                            blocks,
                            column,
                            .{
                                @intCast(scan.state.dc_predictors[coding[0].selection.component]),
                                @intCast(scan.state.dc_predictors[coding[4].selection.component]),
                                @intCast(scan.state.dc_predictors[coding[5].selection.component]),
                            },
                        );
                        continue;
                    }
                    for (coding) |*block| {
                        const index = block.selection.component;
                        const dc: i16 = @intCast(scan.state.dc_predictors[index]);
                        blocks.appendDcBlock(dc);
                    }
                    continue;
                }
            }
            for (coding, 0..) |*block, i| {
                var writer = blocks.beginBlock(allocator) catch |err| {
                    @branchHint(.cold);
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    return validateScanSuffix(
                        allocator,
                        scan,
                        row_start,
                        first_selected,
                        remaining_visits,
                        staged,
                        row,
                        column,
                        i,
                        &validation,
                    );
                };
                const bound = try scan.recordBlock(block.selection, &writer, block.pairs);
                blocks.finishBlock(writer, bound);
            }
        }
        try validateMcus(scan, units, grid.columns - staged.column_limit, &validation);
        if (row == 0) {
            const scan_bytes = scan.reader.bytes.len - row_start.offset;
            if (!staged.shouldReplayAfterFirstBand(
                remaining_visits.*,
                scan.reader.offset - row_start.offset,
                scan_bytes,
            )) continue;
            // When records cannot cover the whole scan, use the rest of the budget for
            // reconstructed bands. They can be published once the frame has been accepted.
            const next_band = try self.stageSampleBands(
                allocator,
                scan,
                staged,
                row + 1,
                scan_bytes,
            );
            return validateAfterStagedBands(
                allocator,
                scan,
                remaining_visits,
                staged,
                next_band,
                &validation,
            );
        }
    }
    staged.staged_band_end = staged.band_limit;
    try validateMcus(scan, units, (grid.rows - staged.band_limit) * grid.columns, &validation);
}

// A quarter of the leading table's prefix space must name a run of at least three zeros followed by
// a coefficient. Sparse blocks with long runs often fit a stored row or column.
fn favorsCompactSamples(table: *const HuffmanTable) bool {
    var start: usize = 0;
    var weight: u32 = 0;
    for (table.counts, 1..) |count, length| {
        const prefixes = @as(u32, 1) << @as(u5, @intCast(16 - length));
        for (table.symbols[start..][0..count]) |symbol| {
            if (symbol >> 4 >= 3 and symbol & 15 != 0) weight += prefixes;
        }
        start += count;
    }
    return weight >= 1 << 14;
}

// Retain a checked opening sample prefix, stopping only between complete MCUs.
noinline fn stageCompactSamples(
    self: *const FrameDecoder,
    allocator: std.mem.Allocator,
    scan: *DctScanDecoder,
    staged: *StagedScan,
    remaining_visits: *usize,
    validation: *DctScanDecoder.Validation,
) Error!bool {
    const window = staged.sample_window orelse return false;
    const grid = staged.grid;
    const units = grid.units[0..grid.unit_count];
    const blocks = grid.rows * grid.columns * units.len;
    if (remaining_visits.* < blocks) return false;
    const encoded_per_block = (scan.reader.bytes.len - scan.reader.offset) / blocks;
    if (encoded_per_block < 2 or encoded_per_block >= 7) return false;

    const header_bytes = RgbaBands.CompactBands.tagBytes(units.len);
    const maximum_mcu_bytes = header_bytes + dct.SampleShape.block.byteCount() * units.len;
    // Leave room for three quarters of a band if every block needs all its samples. Sparse blocks
    // can retain more bands in the same budget.
    const minimum_columns = grid.columns - grid.columns / 4;
    if (window.sample_prefix_budget / minimum_columns < maximum_mcu_bytes) return false;
    const leading = scan.header.selections[units[0].selection];
    if (!favorsCompactSamples(leading.ac.?)) return false;
    const bytes = allocator.alloc(u8, window.sample_prefix_budget) catch return false;
    staged.compact_samples = .{ .bytes = bytes };

    // Use natural coefficient order here. The ordinary band loop keeps its packed inverse.
    const Block = struct {
        dc: *const HuffmanTable,
        ac: *const HuffmanTable,
        predictor: *i32,
        quantizer: *const dct.Quantization,
        groups: ?*const HuffmanTable.BandAcLookup,
    };
    var targets: [10]Block = undefined;
    staged.groups.prepare(scan, units, grid.rows * grid.columns, true);
    for (units, targets[0..units.len]) |unit, *target| {
        const selection = scan.header.selections[unit.selection];
        const component = selection.component;
        const steps = &self.component_states[component].quantizer.?.values;
        target.* = .{
            .dc = selection.dc.?,
            .ac = selection.ac.?,
            .predictor = &scan.state.dc_predictors[component],
            .quantizer = dct.prepareByteQuantization(steps),
            .groups = staged.groups.lookup(selection.ac_slot),
        };
    }
    const coding = targets[0..units.len];

    const repeated = scan.repeatedDcPrefix(units);
    var cursor: usize = 0;
    for (0..grid.rows) |row| {
        for (0..grid.columns) |column| {
            // Reserve space for a complete MCU before consuming its first entropy bit.
            if (bytes.len - cursor < maximum_mcu_bytes) {
                staged.compact_samples.?.first_column_to_replay = column;
                const start = scan.checkpoint();
                try scan.beginMcu();
                validation.prepare(scan, (grid.rows - row) * grid.columns * units.len, true);
                try validateScanSuffix(
                    allocator,
                    scan,
                    start,
                    start,
                    remaining_visits,
                    staged,
                    row,
                    column,
                    0,
                    validation,
                );
                return true;
            }
            try scan.beginMcu();
            const header = bytes[cursor..][0..header_bytes];
            cursor += header_bytes;
            if (repeated) |prefix| {
                if (scan.reader.consumePlainPrefix(prefix)) {
                    @memset(header, 0);
                    for (coding) |target| {
                        bytes[cursor] = dct.dcByteLevel(
                            @intCast(target.predictor.*),
                            target.quantizer[0],
                        );
                        cursor += 1;
                    }
                    continue;
                }
            }
            var tags: u32 = 0;
            var dc = if (decode_dc_ahead) try scan.readSequentialByteDcWithPredictor(
                coding[0].dc,
                coding[0].predictor,
            ) else @as(i16, 0);
            for (coding, 0..) |target, index| {
                var block: dct.Block = undefined;
                var coordinates: u6 = 0;
                if (!decode_dc_ahead) dc = try scan.readSequentialByteDcWithPredictor(
                    target.dc,
                    target.predictor,
                );
                const end = try scan.readSequentialByteBlockAfterDc(
                    target.ac,
                    dc,
                    &block,
                    &coordinates,
                    target.groups,
                    .natural,
                );
                if (decode_dc_ahead and index + 1 < coding.len) {
                    const next = coding[index + 1];
                    dc = try scan.readSequentialByteDcWithPredictor(next.dc, next.predictor);
                }
                const shape = dct.inverseSequentialCompact(
                    &block,
                    target.quantizer,
                    bytes[cursor..][0..64],
                    end,
                    coordinates,
                );
                tags |= @as(u32, @backingInt(shape)) << @as(u5, @intCast(2 * index));
                cursor += shape.byteCount();
            }
            header[0] = @truncate(tags);
            if (header_bytes >= 2) header[1] = @truncate(tags >> 8);
            if (header_bytes == 3) header[2] = @truncate(tags >> 16);
        }
    }
    staged.staged_band_end = grid.rows;
    return true;
}

// Decode a dense opening band into the existing sample window before validating the rest.
noinline fn stageFirstBandInWindow(
    self: *const FrameDecoder,
    scan: *DctScanDecoder,
    staged: *StagedScan,
    remaining_visits: usize,
) Error!bool {
    const window = if (staged.sample_window) |*band| band else return false;
    const grid = &staged.grid;
    if (!window.plan.complete_420 or grid.rows < 2 or staged.blocks.hasSegmentBudget())
        return false;
    const blocks_per_band = grid.columns * grid.unit_count;
    if (grid.rows - 1 > remaining_visits / blocks_per_band) return false;
    const scan_bytes = scan.reader.bytes.len - scan.reader.offset;
    if (scan_bytes / grid.rows / blocks_per_band < BandAcGroups.dense_bytes_per_block) return false;

    const units = grid.units[0..grid.unit_count];
    var frame = self.*;
    window.plan.placeCompleteBand(&frame.layout);
    staged.groups.dense = true;
    staged.groups.prepare(scan, units, (grid.rows - 1) * grid.columns, false);
    const groups = if (staged.groups.ready_slots == 0) null else &staged.groups;
    try frame.renderBand(&staged.components, units, grid.columns, window.bytes, scan, groups);
    window.first_band_ready = true;
    return true;
}

noinline fn stageSamplePrefix(
    self: *const FrameDecoder,
    allocator: std.mem.Allocator,
    scan: *DctScanDecoder,
    staged: *StagedScan,
    remaining_visits: usize,
) Error!?usize {
    const window = staged.sample_window orelse return null;
    const plan = window.plan;
    const grid = &staged.grid;
    const available_bands = RgbaBands.RetainedBands.capacity(plan, window.sample_prefix_budget);
    if (available_bands == 0) return null;
    const block_count = grid.rows * grid.columns * grid.unit_count;
    // Preserve the coefficient-first route for callers relying on a tighter work limit.
    if (remaining_visits < block_count) return null;
    const scan_bytes = scan.reader.bytes.len - scan.reader.offset;
    const bytes_per_block = scan_bytes / block_count;
    if (bytes_per_block < 2) return null;
    const units = grid.units[0..grid.unit_count];
    // Long DC-only codes can make a sparse scan look dense enough to stage samples.
    if (bytes_per_block < 7 and staged.blocks.hasSegmentBudget()) {
        if (dcOnlyTailBits(scan, units)) |bits| {
            if (bits > DctScanDecoder.DcOnlyPairLookup.lookahead_bits) return null;
        }
    }

    const first_missing = try self.stageSampleBands(allocator, scan, staged, 0, scan_bytes);
    return if (first_missing == 0) null else first_missing;
}

fn validateAfterStagedBands(
    allocator: std.mem.Allocator,
    scan: *DctScanDecoder,
    remaining_visits: *usize,
    staged: *StagedScan,
    first_missing: usize,
    validation: *DctScanDecoder.Validation,
) Error!void {
    if (first_missing == staged.grid.rows) {
        staged.staged_band_end = first_missing;
        return;
    }
    const start = scan.checkpoint();
    try scan.beginMcu();
    return validateScanSuffix(
        allocator,
        scan,
        start,
        start,
        remaining_visits,
        staged,
        first_missing,
        0,
        0,
        validation,
    );
}

noinline fn stageSampleBands(
    self: *const FrameDecoder,
    allocator: std.mem.Allocator,
    scan: *DctScanDecoder,
    staged: *StagedScan,
    first_band: usize,
    scan_bytes: usize,
) Error!usize {
    const window = if (staged.sample_window) |*band| band else return first_band;
    const plan = window.plan;
    // The general converter publishes a retained prefix beginning at the first image row.
    if (first_band != 0 and !plan.complete_420) return first_band;
    const grid = &staged.grid;
    const available_bytes = if (first_band == 0) window.sample_prefix_budget else staged.blocks
        .remainingBytes();
    const capacity = RgbaBands.RetainedBands.capacity(plan, available_bytes);
    const count = @min(grid.rows - first_band, capacity);
    // An opening prefix can also retain the first band in the working window. After coefficient
    // staging, keep replay when only one more band fits.
    if (count == 0 or (count == 1 and first_band != 0)) return first_band;
    const bytes = allocator.alloc(
        u8,
        RgbaBands.RetainedBands.byteCount(plan, count),
    ) catch return first_band;
    // The working window can retain the opening band until publication starts.
    const use_opening_window = plan.complete_420 and first_band == 0 and count < grid.rows;
    const retained: RgbaBands.RetainedBands = .{
        .first_band = first_band + @intFromBool(use_opening_window),
        .count = count,
        .bytes = bytes,
    };
    staged.retained_samples = retained;

    const units = grid.units[0..grid.unit_count];
    const bytes_per_block = scan_bytes / grid.rows / grid.columns / units.len;
    staged.groups.dense = bytes_per_block >= BandAcGroups.dense_bytes_per_block;
    // Replay can share these lookups when the checked scan has the same density class.
    staged.groups.prepare(scan, units, (grid.rows - first_band) * grid.columns, true);
    const pairs = if (staged.groups.ready_slots == 0) null else &staged.groups;
    var band_frame = self.*;
    if (use_opening_window) {
        plan.placeCompleteBand(&band_frame.layout);
        try band_frame.renderBand(
            &staged.components,
            units,
            grid.columns,
            window.bytes,
            scan,
            pairs,
        );
        window.first_band_ready = true;
    }
    for (0..count) |index| {
        retained.place(plan, &band_frame.layout, index);
        try band_frame.renderBand(&staged.components, units, grid.columns, bytes, scan, pairs);
    }
    return retained.first_band + count;
}

noinline fn validateScanSuffix(
    allocator: std.mem.Allocator,
    scan: *DctScanDecoder,
    row_start: DctScanDecoder.Checkpoint,
    first_selected: DctScanDecoder.Checkpoint,
    remaining_visits: *usize,
    staged: *StagedScan,
    row: usize,
    column: usize,
    unit: usize,
    validation: *DctScanDecoder.Validation,
) Error!void {
    const grid = staged.grid;
    var replay_grid = grid;
    replay_grid.rows = staged.band_limit - row;
    staged.staged_band_end = row;
    staged.replay = .{ .scan = scan.* };
    const replay = &staged.replay.?;
    replay.scan.restore(row_start);
    const columns = staged.column_limit - staged.first_column;
    if (columns < grid.columns and replay_grid.rows <= staged.blocks.remainingBytes() / @sizeOf(
        DctScanDecoder.Checkpoint,
    )) {
        replay.band_starts = allocator.alloc(
            DctScanDecoder.Checkpoint,
            replay_grid.rows,
        ) catch &.{};
    }
    if (replay.band_starts.len != 0) {
        replay_grid.columns = columns;
        replay.band_starts[0] = first_selected;
    }
    try replay_grid.charge(remaining_visits);

    // Validate through the end of the scan, saving the contributing MCU ranges when they fit.
    const units = grid.units[0..grid.unit_count];
    if (staged.retained_samples != null) {
        validation.prepare(scan, replay_grid.rows * grid.columns * units.len, true);
    }
    for (units[unit..]) |pending| {
        const selection = &scan.header.selections[pending.selection];
        try scan.validateSequentialByteBlock(selection, validation.lookup(selection.ac_slot));
    }
    if (replay.band_starts.len == 0) {
        const remaining_mcus = (grid.rows - row) * grid.columns - column - 1;
        if (staged.canReuseBandTails(scan)) {
            replay.may_reuse_band_tails = try validateBandTails(
                scan,
                grid,
                row,
                column,
                remaining_mcus,
                validation,
                staged.compact_samples == null,
            );
            return;
        }
        return validateMcus(scan, units, remaining_mcus, validation);
    }
    try validateMcus(scan, units, grid.columns - column - 1, validation);
    for (replay.band_starts[1..]) |*start| {
        try validateMcus(scan, units, staged.first_column, validation);
        start.* = scan.checkpoint();
        try validateMcus(scan, units, grid.columns - staged.first_column, validation);
    }
    try validateMcus(scan, units, (grid.rows - staged.band_limit) * grid.columns, validation);
}

// Counts the bits needed by the last two unchanged DC-only blocks of an MCU.
fn dcOnlyTailBits(scan: *const DctScanDecoder, units: []const FrameLayout.ScanGrid.Unit) ?u6 {
    if (units.len != 6 or units[4].selection == units[5].selection) return null;
    const prefix = scan.repeatedDcPrefix(units[4..6]) orelse return null;
    return prefix.length;
}

const McuValidation = struct {
    blocks: [10]Block = undefined,
    block_count: usize,
    repeated_dc: ?EntropyReader.Prefix,
    dc_pairs: ?*const DctScanDecoder.DcOnlyPairLookup = null,
    buffered_blocks: bool = false,
    buffered_component_run: bool = false,
    repeated_component_pairs: bool = false,

    const Mode = enum { ordinary, paired_chroma_dc, buffered, component_run };

    const Block = struct {
        selection: *const DctScanDecoder.Selection,
        lookup: ?*const HuffmanTable.ValidationLookup,
    };

    fn init(
        scan: *const DctScanDecoder,
        units: []const FrameLayout.ScanGrid.Unit,
        validation: *const DctScanDecoder.Validation,
    ) McuValidation {
        var run: McuValidation = .{
            .block_count = units.len,
            .repeated_dc = scan.repeatedDcPrefix(units),
            .buffered_blocks = validation.buffered_blocks,
        };
        for (units, run.blocks[0..units.len]) |unit, *block| {
            const selection = &scan.header.selections[unit.selection];
            block.* = .{ .selection = selection, .lookup = validation.lookup(selection.ac_slot) };
        }
        // Four leading blocks with the same selection can share a cursor and DC predictor.
        if (units.len == 6 and run.buffered_blocks and run.blocks[0].lookup != null) {
            const selection = units[0].selection;
            run.buffered_component_run = units[1].selection == selection and units[2].selection ==
                selection and units[3].selection == selection;
            // Long AC runs make matching block pairs cheap to compare after validating the first.
            run.repeated_component_pairs = run.buffered_component_run and favorsCompactSamples(
                run.blocks[0].selection.ac.?,
            );
        }
        return run;
    }

    fn read(self: *const McuValidation, scan: *DctScanDecoder, count: usize) Error!void {
        if (self.buffered_component_run) return self.readMcus(
            scan,
            count,
            .component_run,
            self.dc_pairs,
        );
        if (self.dc_pairs) |pairs| return self.readMcus(scan, count, .paired_chroma_dc, pairs);
        if (self.buffered_blocks) return self.readMcus(scan, count, .buffered, null);
        return self.readMcus(scan, count, .ordinary, null);
    }

    fn readMcus(
        self: *const McuValidation,
        scan: *DctScanDecoder,
        count: usize,
        comptime mode: Mode,
        pairs: ?*const DctScanDecoder.DcOnlyPairLookup,
    ) Error!void {
        const two_block_tail = mode == .paired_chroma_dc or mode == .component_run;
        const leading_blocks = if (two_block_tail) 4 else self.block_count;
        for (0..count) |_| {
            try scan.beginMcu();
            if (self.repeated_dc) |prefix| {
                if (scan.reader.consumePlainPrefix(prefix)) continue;
            }
            if (mode == .component_run) {
                const first = self.blocks[0];
                if (self.repeated_component_pairs) {
                    try scan.validateRepeatedBlockPairs(first.selection, first.lookup.?);
                } else try scan.validateGroupedByteRun(
                    first.selection,
                    first.lookup.?,
                    leading_blocks,
                );
            } else for (self.blocks[0..leading_blocks]) |*block| {
                if (mode == .buffered) {
                    try scan.validateGroupedByteBlock(block.selection, block.lookup);
                } else try scan.validateSequentialByteBlock(block.selection, block.lookup);
            }
            if (two_block_tail) {
                const tail = self.blocks[4..6];
                if (pairs) |lookup| {
                    if (try lookup.consume(
                        scan,
                        tail[0].selection.component,
                        tail[1].selection.component,
                    )) continue;
                }
                for (tail) |*block| {
                    if (mode == .component_run) {
                        try scan.validateGroupedByteBlock(block.selection, block.lookup);
                    } else try scan.validateSequentialByteBlock(block.selection, block.lookup);
                }
            }
        }
    }
};

fn validateMcus(
    scan: *DctScanDecoder,
    units: []const FrameLayout.ScanGrid.Unit,
    count: usize,
    validation: *DctScanDecoder.Validation,
) Error!void {
    if (count == 0) return;
    validation.prepare(scan, count * units.len, false);
    const run = McuValidation.init(scan, units, validation);
    try run.read(scan, count);
}

fn validateBandTails(
    scan: *DctScanDecoder,
    grid: FrameLayout.ScanGrid,
    row: usize,
    column: usize,
    remaining_mcus: usize,
    validation: *DctScanDecoder.Validation,
    replays_opening_band: bool,
) Error!bool {
    const units = grid.units[0..grid.unit_count];
    validation.prepare(scan, remaining_mcus * units.len, false);
    var run = McuValidation.init(scan, units, validation);
    var pairs: DctScanDecoder.DcOnlyPairLookup = undefined;
    if (remaining_mcus >= pairs.entries.len) {
        if (dcOnlyTailBits(scan, units)) |bits| {
            if (bits <= DctScanDecoder.DcOnlyPairLookup.lookahead_bits) {
                pairs.prepare(run.blocks[4].selection.*, run.blocks[5].selection.*);
                run.dc_pairs = &pairs;
            }
        }
    }
    const partial_start = scan.checkpoint();
    try run.read(scan, grid.columns - column - 1);
    var previous: ?DctScanDecoder.AcceptedSpan = if (column == 0) .{
        .start = partial_start,
        .end = scan.checkpoint(),
    } else null;
    // Compact samples finish a partial band before replay checks for repeated tails.
    var may_reuse = column != 0 and replays_opening_band;
    for (row + 1..grid.rows) |band| {
        try run.read(scan, 1);
        const start = scan.checkpoint();
        if (previous != null and previous.?.consumeIfMatching(scan)) {
            // Replay rebuilds the final band, whose visible extent can be shorter.
            may_reuse = may_reuse or band + 1 < grid.rows;
        } else {
            try run.read(scan, grid.columns - 1);
        }
        previous = .{ .start = start, .end = scan.checkpoint() };
    }
    return may_reuse;
}

/// Writes the accepted bands to caller storage. Replay resumes with the validated scan's bound
/// Huffman tables, entropy cursor and predictors. It can write directly because the scan and
/// trailing markers have already been checked.
pub fn renderStagedScan(self: *const FrameDecoder, staged: *StagedScan, output: *RgbaBands) void {
    var band_frame = self.*;
    const grid = staged.grid;
    const units = grid.units[0..grid.unit_count];
    const columns = staged.column_limit - staged.first_column;
    var reader = staged.blocks.reader();
    const first_band_ready = if (staged.sample_window) |*window| window.first_band_ready else false;
    const record_limit = if (first_band_ready or staged.compact_samples != null) 0 else if (staged
        .retained_samples) |samples| samples.first_band else staged.staged_band_end;
    if (first_band_ready) {
        output.prepare420Band(&band_frame.layout, 0);
        output.write420ReadyRows(0);
    }
    for (staged.first_band..record_limit) |band| {
        output.prepareBand(&band_frame.layout, band);
        if (staged.blocks.has_dc_spans) {
            band_frame.renderBandColumns(
                &staged.components,
                units,
                columns,
                output.samples,
                &reader,
                null,
                0,
                true,
            ) catch unreachable;
        } else {
            band_frame.renderBand(
                &staged.components,
                units,
                columns,
                output.samples,
                &reader,
                null,
            ) catch unreachable;
        }
        output.writeReadyRows(band);
    }
    if (staged.retained_samples) |samples| output.writeRetainedBands(samples);
    var compact_cursor: usize = 0;
    if (staged.compact_samples) |samples| {
        for (0..staged.staged_band_end) |band| {
            output.prepareBand(&band_frame.layout, band);
            samples.expandBand(
                &band_frame.layout,
                units,
                &staged.components,
                grid.columns,
                output.samples,
                &compact_cursor,
            );
            output.writeReadyRows(band);
        }
    }
    if (staged.replay) |*replay| {
        // Staged output has one scan, so its compiled tables remain bound through replay.
        var scan = replay.scan;
        // Dense blocks rarely use the one-axis inverse. Group coefficients without tracking the
        // axes or including end-of-block codes in the lookup. Measure the checked scan bytes so
        // metadata does not affect the estimate.
        const block_count = grid.rows * grid.columns * units.len;
        const bytes_per_block = replay.entropy_bytes / block_count;
        const dense_replay = bytes_per_block >= BandAcGroups.dense_bytes_per_block;
        const mode_changed = staged.groups.dense != dense_replay;
        if (!first_band_ready or staged.retained_samples != null or mode_changed) {
            const replay_mcus = (staged.band_limit - staged.staged_band_end) * columns;
            // The checked scan length can change whether groups include end-of-block codes.
            if (mode_changed) {
                staged.groups.dense = dense_replay;
                staged.groups.built_slots = 0;
                staged.groups.ready_slots = 0;
            }
            staged.groups.prepare(&scan, units, replay_mcus, staged.retained_samples != null);
        }
        const pairs: ?*const BandAcGroups = if (staged.groups.ready_slots != 0) &staged
            .groups else null;
        if (staged.compact_samples) |samples| {
            if (samples.first_column_to_replay != 0) {
                const band = staged.staged_band_end;
                output.prepareBand(&band_frame.layout, band);
                samples.expandBand(
                    &band_frame.layout,
                    units,
                    &staged.components,
                    samples.first_column_to_replay,
                    output.samples,
                    &compact_cursor,
                );
                band_frame.renderBandColumns(
                    &staged.components,
                    units,
                    grid.columns,
                    output.samples,
                    &scan,
                    pairs,
                    samples.first_column_to_replay,
                    false,
                ) catch unreachable;
                output.writeReadyRows(band);
                staged.staged_band_end += 1;
            }
        }
        const whole_bands = replay.band_starts.len == 0;
        if (whole_bands and !replay.may_reuse_band_tails and output.canShareChromaRows()) {
            self.renderComplete420Bands(&scan, staged, output, pairs) catch unreachable;
        } else if (whole_bands and replay.may_reuse_band_tails) {
            self.renderRepeatedBands(
                &scan,
                &staged.components,
                units,
                grid,
                staged.staged_band_end,
                staged.band_limit,
                output,
                pairs,
            ) catch unreachable;
        } else if (whole_bands) {
            self.readBandedScan(
                &scan,
                grid,
                staged.staged_band_end,
                staged.band_limit,
                output,
                pairs,
            ) catch unreachable;
        } else {
            for (replay.band_starts, staged.staged_band_end..) |start, band| {
                scan.restore(start);
                output.prepareBand(&band_frame.layout, band);
                band_frame.renderBand(
                    &staged.components,
                    units,
                    columns,
                    output.samples,
                    &scan,
                    pairs,
                ) catch unreachable;
                output.writeReadyRows(band);
            }
        }
    }
    std.debug.assert(output.next_row == output.region.y + output.region.height);
}

/// Reconstructs already checked full-width 4:2:0 bands and publishes their ready rows.
noinline fn renderComplete420Bands(
    self: *const FrameDecoder,
    scan: *DctScanDecoder,
    staged: *const StagedScan,
    output: *RgbaBands,
    pairs: ?*const BandAcGroups,
) Error!void {
    var frame = self.*;
    const grid = &staged.grid;
    const units = grid.units[0..grid.unit_count];
    for (staged.staged_band_end..staged.band_limit) |band| {
        output.prepare420Band(&frame.layout, band);
        try frame.renderBand(&staged.components, units, grid.columns, output.samples, scan, pairs);
        output.write420ReadyRows(band);
    }
}

// A matching tail reuses the preceding band's samples. The carry rows belong to the previous band
// and prepareBand preserves them before reconstructing the first MCU of the new band.
noinline fn renderRepeatedBands(
    self: *const FrameDecoder,
    scan: *DctScanDecoder,
    components: *const [4]u8,
    units: []const FrameLayout.ScanGrid.Unit,
    grid: FrameLayout.ScanGrid,
    first_band: usize,
    band_limit: usize,
    output: *RgbaBands,
    pairs: ?*const BandAcGroups,
) Error!void {
    var frame = self.*;
    var previous: ?DctScanDecoder.AcceptedSpan = null;
    for (first_band..band_limit) |band| {
        output.prepareBand(&frame.layout, band);
        try frame.renderBandColumns(components, units, 1, output.samples, scan, pairs, 0, false);
        const start = scan.checkpoint();
        const copied = if (previous) |tail| band + 1 < grid.rows and tail.consumeIfMatching(
            scan,
        ) else false;
        if (!copied) {
            try frame.renderBandColumns(
                components,
                units,
                grid.columns,
                output.samples,
                scan,
                pairs,
                1,
                false,
            );
        }
        previous = .{ .start = start, .end = scan.checkpoint() };
        output.writeReadyRows(band);
    }
}

const BandAcGroups = struct {
    const dense_bytes_per_block = 24;

    tables: [4]HuffmanTable.BandAcLookup = undefined,
    built_slots: u4 = 0,
    ready_slots: u4 = 0,
    dense: bool,

    fn prepare(
        self: *BandAcGroups,
        scan: *const DctScanDecoder,
        units: []const FrameLayout.ScanGrid.Unit,
        mcus: usize,
        split_scan: bool,
    ) void {
        var units_per_slot: [4]usize = @splat(0);
        for (units) |unit| units_per_slot[scan.header.selections[unit.selection].ac_slot] += 1;

        // Reuse builds for this scan, including tables with too few pairs to use. Shorter runs can
        // still benefit when staging and replay split the scan.
        var seen_slots = self.built_slots;
        for (scan.header.selections[0..scan.header.count]) |selection| {
            const slot = selection.ac_slot;
            const bit = @as(u4, 1) << slot;
            if (seen_slots & bit != 0) continue;
            seen_slots |= bit;
            const table = &self.tables[slot];
            const minimum_blocks = if (split_scan) table.entries.len / 2 else table.entries.len;
            if (mcus * units_per_slot[slot] < minimum_blocks) continue;
            self.built_slots |= bit;
            if (table.prepare(selection.ac.?, !self.dense)) self.ready_slots |= bit;
        }
    }

    fn lookup(self: *const BandAcGroups, slot: u2) ?*const HuffmanTable.BandAcLookup {
        return if (self.ready_slots & (@as(u4, 1) << slot) != 0) &self.tables[slot] else null;
    }
};

const BlockTarget = struct {
    offset: usize,
    column_step: usize,
    row_stride: usize,
    quantizer: *const dct.Quantization,
    pairs: ?*const HuffmanTable.BandAcLookup,
    // Bound once for the entropy reader. Coefficient records already contain DC and AC values.
    dc_table: *const HuffmanTable,
    ac_table: *const HuffmanTable,
    predictor: *i32,
};

// Read the next DC between coefficient stores and inverse loads on the paired SSE2, AVX2 and VNNI
// paths.
const decode_dc_ahead = dct.sequential_band_order == .horizontal_pairs or (builtin.cpu.has(
    .x86,
    .avx2,
) and (!builtin.cpu.has(.x86, .avx512bw) or builtin.cpu.has(.x86, .avx512vnni)));

// Complete blocks share their destination geometry for every MCU column in the band.
fn renderBand(
    self: *const FrameDecoder,
    components: *const [4]u8,
    units: []const FrameLayout.ScanGrid.Unit,
    columns: usize,
    samples: []u8,
    reader: anytype,
    pairs: ?*const BandAcGroups,
) Error!void {
    return self.renderBandColumns(components, units, columns, samples, reader, pairs, 0, false);
}

// Align the hot band reader for instruction fetch.
fn renderBandColumns(
    self: *const FrameDecoder,
    components: *const [4]u8,
    units: []const FrameLayout.ScanGrid.Unit,
    columns: usize,
    samples: []u8,
    reader: anytype,
    pairs: ?*const BandAcGroups,
    first_column: usize,
    comptime reads_dc_spans: bool,
) align(64) Error!void {
    const reads_entropy = @TypeOf(reader.*) == DctScanDecoder;
    const order = if (reads_entropy) dct.sequential_band_order else .natural;
    const dense = reads_entropy and pairs != null and pairs.?.dense;
    const read_dc_ahead = reads_entropy and decode_dc_ahead;
    var first_clipped = columns;
    var targets: [10]BlockTarget = undefined;
    const visible = targets[0..units.len];
    // A component can supply several blocks per MCU. Prepare its ordered quantizer once per band.
    var paired_steps: [4]dct.Quantization = undefined;
    var quantizers: [4]?*const dct.Quantization = @splat(null);
    for (units, visible) |unit, *target| {
        const index = components[unit.selection];
        const plane = self.layout.components[index];
        if ((@as(usize, unit.y) + 1) * 8 > plane.height) {
            first_clipped = 0;
            break;
        }
        const step = @as(usize, unit.horizontal) * 8;
        first_clipped = @min(first_clipped, plane.width / step);
        const quantization = &self.component_states[index].quantizer.?.values;
        if (order == .horizontal_pairs and quantizers[index] == null) {
            paired_steps[index] = dct.pairCoefficientRows(u16, quantization.*);
            quantizers[index] = dct.prepareByteQuantization(&paired_steps[index]);
        }
        const steps = if (order == .horizontal_pairs) quantizers[index].? else dct
            .prepareByteQuantization(
            quantization,
        );
        const selection = if (reads_entropy) reader.header.selections[
            unit
                .selection
        ] else undefined;
        target.* = .{
            .dc_table = if (reads_entropy) selection.dc.? else undefined,
            .ac_table = if (reads_entropy) selection.ac.? else undefined,
            .predictor = if (reads_entropy) &reader.state.dc_predictors[
                selection
                    .component
            ] else undefined,
            .offset = plane.sample_offset + @as(
                usize,
                unit.y,
            ) * 8 * plane.width + @as(usize, unit.x) * 8,
            .column_step = step,
            .row_stride = plane.width,
            .quantizer = steps,
            .pairs = if (reads_entropy and pairs != null) pairs.?.lookup(
                selection.ac_slot,
            ) else null,
        };
    }
    const repeated_dc = if (reads_entropy) reader.repeatedDcPrefix(units) else null;
    first_clipped = @max(first_column, first_clipped);
    // A span advances the record cursor once for all of its columns.
    var filled_until = first_column;
    for (first_column..first_clipped) |column| {
        if (reads_dc_spans) {
            if (column < filled_until) continue;
            if (reader.takeDcSpan()) |span| {
                filled_until = column + span.columns;
                std.debug.assert(filled_until <= first_clipped);
                fillDcSpan(visible, samples, column, span);
                continue;
            }
        }
        if (reads_entropy) {
            try reader.beginMcu();
            if (repeated_dc) |prefix| {
                if (reader.reader.consumePlainPrefix(prefix)) {
                    for (visible) |target| {
                        const dc: i16 = @intCast(target.predictor.*);
                        const offset = target.offset + column * target.column_step;
                        dct.inverseDcByte(
                            dc,
                            target.quantizer[0],
                            samples[offset..],
                            target.row_stride,
                        );
                    }
                    continue;
                }
            }
        }
        var next_dc = if (read_dc_ahead) try reader.readSequentialByteDcWithPredictor(
            visible[0].dc_table,
            visible[0].predictor,
        ) else {};
        for (visible, 0..) |target, index| {
            var block: dct.Block = undefined;
            var ac_axis_bits: u6 = dct.both_frequency_axes;
            const end = if (read_dc_ahead) decoded: {
                const end = try reader.readSequentialByteBlockAfterDc(
                    target.ac_table,
                    next_dc,
                    &block,
                    if (!dense) &ac_axis_bits else null,
                    target.pairs,
                    order,
                );
                if (index + 1 < visible.len) {
                    const next = visible[index + 1];
                    next_dc = try reader.readSequentialByteDcWithPredictor(
                        next.dc_table,
                        next.predictor,
                    );
                }
                break :decoded end;
            } else if (reads_entropy) try reader.readSequentialByteBlockAfterDc(
                target.ac_table,
                try reader.readSequentialByteDcWithPredictor(target.dc_table, target.predictor),
                &block,
                if (!dense) &ac_axis_bits else null,
                target.pairs,
                order,
            ) else reader.readBlock(&block);
            const offset = target.offset + column * target.column_step;
            if (end == 1) {
                dct.inverseDcByte(
                    block[0],
                    target.quantizer[0],
                    samples[offset..],
                    target.row_stride,
                );
            } else if (reads_entropy) dct.inverseSequentialByte(
                &block,
                target.quantizer,
                samples[offset..],
                target.row_stride,
                end,
                ac_axis_bits,
                order,
            ) else dct.inverse(
                u8,
                &block,
                target.quantizer,
                8,
                samples[offset..],
                target.row_stride,
                end,
            );
        }
    }
    for (first_clipped..columns) |column| {
        if (reads_entropy) try reader.beginMcu();
        for (units) |unit| {
            const index = components[unit.selection];
            const component = self.layout.components[index];
            const quantizer = &self.component_states[index].quantizer.?.values;
            var block: dct.Block = undefined;
            const end = try readBandBlock(
                reader,
                unit.selection,
                &block,
                null,
                null,
                false,
                .natural,
            );
            self.writeBlock(
                u8,
                samples,
                component,
                &block,
                quantizer,
                column * unit.horizontal + unit.x,
                unit.y,
                end,
            );
        }
    }
}

noinline fn fillDcSpan(
    targets: []const BlockTarget,
    samples: []u8,
    column: usize,
    span: SequentialBlocks.DcSpan,
) void {
    inline for (.{ 0, 4, 5 }, span.values) |index, coefficient| {
        const target = targets[index];
        const rows = if (index == 0) 16 else 8;
        const width = @as(usize, span.columns) * target.column_step;
        const offset = target.offset + column * target.column_step;
        const level = dct.dcByteLevel(coefficient, target.quantizer[0]);
        for (0..rows) |row|
            @memset(samples[offset + row * target.row_stride ..][0..width], level);
    }
}

inline fn readBandBlock(
    reader: anytype,
    selection: u8,
    block: *dct.Block,
    ac_axis_bits: ?*u6,
    pairs: ?*const HuffmanTable.BandAcLookup,
    comptime group_without_coordinates: bool,
    comptime order: dct.CoefficientOrder,
) Error!u7 {
    if (@TypeOf(reader.*) == DctScanDecoder) {
        return reader.readSequentialByteBlock(
            reader.header.selections[selection],
            block,
            ac_axis_bits,
            pairs,
            group_without_coordinates,
            order,
        );
    }
    return reader.readBlock(block);
}

inline fn readScanRow(
    self: *const FrameDecoder,
    comptime Sample: type,
    native: []Sample,
    blocks: []dct.Block,
    scan: anytype,
    grid: FrameLayout.ScanGrid,
    y: usize,
    columns: usize,
) Error!void {
    const units = grid.units[0..grid.unit_count];
    for (0..columns) |x| {
        try scan.beginMcu();
        for (units) |unit|
            try self.readUnit(Sample, native, blocks, scan, unit, x, y);
    }
}

pub inline fn readUnit(
    self: *const FrameDecoder,
    comptime Sample: type,
    native: []Sample,
    blocks: []dct.Block,
    scan: anytype,
    unit: FrameLayout.ScanGrid.Unit,
    mcu_x: usize,
    mcu_y: usize,
) Error!void {
    const selected = scan.header.selections[unit.selection];
    const component = self.layout.components[selected.component];
    const x = mcu_x * unit.horizontal + unit.x;
    const y = mcu_y * unit.vertical + unit.y;
    if (blocks.len != 0) {
        const index = component.block_offset + y * component.padded_block_columns + x;
        _ = try scan.readBlock(selected, &blocks[index]);
    } else {
        var block: dct.Block = undefined;
        const zigzag_end = try scan.readBlock(selected, &block);
        const quantizer = &self.component_states[selected.component].quantizer.?.values;
        self.writeBlock(
            Sample,
            native,
            component,
            &block,
            quantizer,
            x,
            y,
            if (@TypeOf(scan.*) == DctScanDecoder) zigzag_end else null,
        );
    }
}

fn readPredictiveScan(
    self: *const FrameDecoder,
    comptime Sample: type,
    native: []Sample,
    scan: anytype,
    grid: FrameLayout.ScanGrid,
) Error!void {
    for (0..grid.rows) |y| {
        for (0..grid.columns) |x| {
            try scan.beginMcu(y);
            for (grid.units[0..grid.unit_count]) |unit|
                try self.readSample(Sample, native, scan, unit, x, y);
        }
    }
}

pub inline fn readSample(
    self: *const FrameDecoder,
    comptime Sample: type,
    native: []Sample,
    scan: anytype,
    unit: FrameLayout.ScanGrid.Unit,
    mcu_x: usize,
    mcu_y: usize,
) Error!void {
    const selected = scan.header.selections[unit.selection];
    const plane = self.layout.components[selected.component];
    const x = mcu_x * unit.horizontal + unit.x;
    const y = mcu_y * unit.vertical + unit.y;
    const first_row = scan.state.first_mcu_row * unit.vertical;
    const difference = if (@TypeOf(
        scan,
    ) == *PredictiveScanDecoder.Arithmetic) try scan.readDifference(
        unit.selection,
        x,
        y,
        first_row,
    ) else try scan.readDifference(unit.selection);
    // Right and bottom padding can never predict a visible sample, but it has entropy codes.
    if (x >= plane.width or y >= plane.height) return;
    try PredictiveScanDecoder.reconstruct(
        Sample,
        &scan.header,
        native[plane.sample_offset..],
        plane.width,
        x,
        y,
        first_row,
        difference,
    );
}

pub fn complete(
    self: *const FrameDecoder,
    comptime Sample: type,
    native: []Sample,
    blocks: []const dct.Block,
) Error!void {
    if (FrameDeclaration.isLossless(self.layout.process)) {
        const expected = (@as(u5, 1) << @as(u3, @intCast(self.layout.count))) - 1;
        if (self.predictive_components != expected) return error.InvalidJpeg;
        return;
    }
    for (self.component_states[0..self.layout.count]) |state| {
        if (state.bits[0] < 0) return error.InvalidJpeg;
    }
    if (blocks.len != 0) self.reconstruct(Sample, native, blocks);
}

fn reconstruct(
    self: *const FrameDecoder,
    comptime Sample: type,
    native: []Sample,
    blocks: []const dct.Block,
) void {
    // Only progressive scans retain blocks. Huffman scans traverse the stored zigzag order.
    const spectral = !FrameDeclaration.isArithmetic(self.layout.process);
    for (self.layout.components[0..self.layout.count], 0..) |component, index| {
        const quantizer = &self.component_states[index].quantizer.?.values;
        for (0..component.blockRows()) |y| {
            for (0..component.blockColumns()) |x| {
                const offset = component.block_offset + y * component.padded_block_columns + x;
                const stored = &blocks[offset];
                if (spectral) {
                    const natural = dct.inNaturalOrder(stored.*);
                    const end = 64 - @as(u7, @clz(dct.occupiedPositions(stored.*) | 1));
                    self.writeBlock(Sample, native, component, &natural, quantizer, x, y, end);
                } else self.writeBlock(Sample, native, component, stored, quantizer, x, y, null);
            }
        }
    }
}

fn writeBlock(
    self: *const FrameDecoder,
    comptime Sample: type,
    native: []Sample,
    component: FrameLayout.Plane,
    block: *const dct.Block,
    quantizer: *const dct.Quantization,
    x: usize,
    y: usize,
    zigzag_end: ?u7,
) void {
    const left = x * 8;
    const top = y * 8;
    if (left >= component.width or top >= component.height) return;
    const columns = @min(8, component.width - left);
    const rows = @min(8, component.height - top);
    var destination = component.sample_offset + top * component.width + left;
    const complete_block = columns == 8 and rows == 8;
    var edge: [64]Sample = undefined;
    const samples = if (complete_block) native[destination..] else &edge;
    const stride = if (complete_block) component.width else 8;
    if (Sample == u16 and self.hierarchical) {
        dct.inverseReference(
            block,
            quantizer,
            self.layout.precision,
            FrameDeclaration.isDifferential(self.layout.process),
            samples,
            stride,
            zigzag_end,
        );
    } else dct.inverse(
        Sample,
        block,
        quantizer,
        self.layout.precision,
        samples,
        stride,
        zigzag_end,
    );
    if (complete_block) return;
    for (0..rows) |row| {
        @memcpy(native[destination..][0..columns], edge[row * 8 ..][0..columns]);
        destination += component.width;
    }
}
