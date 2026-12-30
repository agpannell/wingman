//! A borrowed raster of texels for BC encoding. Supply the logical dimensions, samples in the
//! chosen format's native layout, and their row pitch. For an edge block, the fitter measures
//! reconstruction error inside the image and fills the other selector positions with samples
//! replicated from the edge.
//!
//! Use [encodeInto](#wingman.bc.TexelImage.encodeInto) to write block rows into existing storage or
//! [encodeAlloc](#wingman.bc.TexelImage.encodeAlloc) to allocate a tight block payload.

const std = @import("std");
const builtin = @import("builtin");
const bc = @import("../bc.zig");
const byte_ranges = @import("../common/byte_ranges.zig");
const parallel = @import("../common/parallel.zig");
const block = @import("block.zig");
const ScalarFit = @import("ScalarFit.zig");
const ColorFit = @import("ColorFit.zig");
const Bc7Fit = @import("Bc7Fit.zig");
const Bc6hFit = @import("Bc6hFit.zig");
const texel_mask = @import("texel_mask.zig");
const RasterLayout = @import("RasterLayout.zig");
const TexelImage = @This();

/// Nonzero logical width in texels.
width: u32,
/// Nonzero logical height in texels.
height: u32,
/// Row-major components interleaved within each texel. Keep the used span immutable through
/// encoding. The tag must match the selected format's decoded texel layout.
samples: Samples,
/// Distance between row starts in component samples. Zero selects tightly packed rows.
row_pitch: usize = 0,

/// Borrowed native samples. Each slice element represents one component. Signed byte variants
/// accept the two's-complement code −128 as another representation of −127.
pub const Samples = union(bc.TexelLayout) {
    /// Four unsigned bytes in red, green, blue and alpha order.
    rgba8: []const u8,
    /// One unsigned normalized red byte per texel.
    r8_unorm: []const u8,
    /// One two's-complement normalized red byte per texel.
    r8_snorm: []const u8,
    /// Interleaved unsigned normalized red and green bytes.
    rg8_unorm: []const u8,
    /// Interleaved two's-complement normalized red and green bytes.
    rg8_snorm: []const u8,
    /// Interleaved finite RGB in 0…65504 for unsigned BC6H or −65504…65504 for signed BC6H.
    rgb_f32: []const f32,

    fn count(self: Samples) usize {
        return switch (self) {
            inline else => |values| values.len,
        };
    }

    fn byteSpan(self: Samples, len: usize) []const u8 {
        return switch (self) {
            inline else => |values| std.mem.sliceAsBytes(values[0..len]),
        };
    }
};

/// Resource limits for raster encoding. Zero admits no use of that resource.
pub const Limits = struct {
    /// Largest logical width or height, in texels.
    maximum_extent: u32 = 4096,
    /// Maximum used source span in bytes, including padding between texel rows.
    maximum_source_bytes: usize = 512 * 1024 * 1024,
    /// Maximum used destination span in bytes, including padding between block rows.
    maximum_encoded_bytes: usize = 256 * 1024 * 1024,
    /// Maximum complete output blocks, including clipped edge blocks.
    maximum_blocks: usize = 1024 * 1024,
};

/// Fitting, resource admission and bounded execution for a single raster.
pub const EncodeOptions = struct {
    /// Effort, BC1 RGBA alpha threshold and work budget for the raster. Use
    /// [encodeWorkUnits](#wingman.bc.TexelImage.encodeWorkUnits) to size the budget.
    fitting: bc.EncodeOptions = .{},
    /// Resource limits checked before any allocation or output write.
    limits: Limits = .{},
    /// Target minimum blocks per job. Jobs in a cancellable encode check after at most this many
    /// blocks. Must be positive when a provider is supplied.
    blocks_per_batch: usize = 16,
    /// Maximum number of submitted jobs. Must be positive when a provider is supplied.
    maximum_jobs: usize = 8,
};

pub const LayoutError = RasterLayout.Error;
/// Layout, source storage or samples, resource policy, overlap, execution or cancellation failure.
pub const EncodeError = LayoutError || Bc6hFit.SampleError || std.Io.Cancelable || error{
    /// The samples' layout tag differs from the format's native layout.
    IncompatibleLayout,
    /// The source slice ends before the last logical sample.
    SourceTooSmall,
    /// The geometry or used storage exceeds a raster limit.
    LimitExceeded,
    /// The work reservation for all stored blocks exceeds the fitting budget.
    WorkBudgetExceeded,
    /// The used source and destination spans overlap.
    OverlappingStorage,
    /// A provider was supplied with a zero batch size or job limit.
    InvalidExecution,
};
/// Encoding or insufficient caller destination capacity.
pub const EncodeIntoError = EncodeError || error{
    /// The destination ends before the last complete block.
    DestinationTooSmall,
};
/// Encoding or allocation failure before returning an independent payload.
pub const EncodeAllocError = EncodeError || std.mem.Allocator.Error;

/// Required bytes through the end of the last block row. Counts padding between rows. Reads
/// geometry alone, independent of input samples and limits.
pub fn encodedByteCount(
    self: TexelImage,
    format: bc.Format,
    block_row_pitch: usize,
) LayoutError!usize {
    return (try RasterLayout.BlockRows.init(self.width, self.height, format, block_row_pitch)).span;
}

/// Work reserved for the entire raster, including one full block for each clipped edge tile. Uses
/// only the dimensions, format and effort. Returns `SizeOverflow` if the tightly packed output
/// cannot fit in `usize` bytes or the reservation cannot fit in `u64` units.
pub fn encodeWorkUnits(self: TexelImage, format: bc.Format, effort: bc.Effort) LayoutError!u64 {
    const blocks = try RasterLayout.BlockRows.init(self.width, self.height, format, 0);
    return fittingWork(blocks.count, format, effort);
}

fn fittingWork(count: usize, format: bc.Format, effort: bc.Effort) error{SizeOverflow}!u64 {
    const per_block = bc.blockEncodeWorkUnits(format, effort);
    return std.math.mul(u64, count, per_block) catch return error.SizeOverflow;
}

/// Fits the raster into caller storage and returns the used prefix. The block row pitch is in
/// bytes. Zero selects tight rows. Success zeroes padding between block rows and preserves spare
/// capacity. All errors preserve the entire destination. The used input and output spans must be
/// disjoint. Keep the used destination exclusive to the encoder until the call returns.
///
/// A null provider runs synchronously. With a provider, cancellation is observed before output
/// publication. Once committed, fitting runs to completion. The provider owns scheduling resources,
/// and every job retires before return. The codec allocates no storage.
pub fn encodeInto(
    self: TexelImage,
    format: bc.Format,
    destination: []u8,
    block_row_pitch: usize,
    io: ?std.Io,
    options: EncodeOptions,
) EncodeIntoError![]u8 {
    return self.encodeIntoStorage(format, destination, block_row_pitch, io, options, .before_work);
}

/// Like `encodeInto`, with cancellation checks between batches. On `Canceled`, whole blocks may
/// remain visible in any order. Padding is written only on success, and other errors preserve all
/// output. Every job retires before return.
pub fn encodeIntoPartial(
    self: TexelImage,
    format: bc.Format,
    destination: []u8,
    block_row_pitch: usize,
    io: std.Io,
    options: EncodeOptions,
) EncodeIntoError![]u8 {
    return self.encodeIntoStorage(
        format,
        destination,
        block_row_pitch,
        io,
        options,
        .between_batches,
    );
}

/// Allocates exactly one tightly packed block payload. Free the returned slice through the original
/// allocator. The allocation must be disjoint from the used source span. With a provider,
/// cancellation can stop fitting between batches. All jobs retire before failed output is freed.
/// The result borrows neither input nor provider storage.
pub fn encodeAlloc(
    self: TexelImage,
    format: bc.Format,
    allocator: std.mem.Allocator,
    io: ?std.Io,
    options: EncodeOptions,
) EncodeAllocError![]u8 {
    const admitted = try self.admit(format, 0, io, options);
    try self.validateSamples(format, admitted.texels, io);
    if (io) |provider| try provider.checkCancel();
    const output = try allocator.alloc(u8, admitted.blocks.span);
    errdefer allocator.free(output);
    try self.checkOverlap(admitted, output);
    try self.fit(format, admitted, output, io, options, .between_batches);
    return output;
}

fn admit(
    self: TexelImage,
    format: bc.Format,
    block_row_pitch: usize,
    io: ?std.Io,
    options: EncodeOptions,
) EncodeError!RasterLayout {
    const layout = std.meta.activeTag(self.samples);
    if (layout != format.decodedTexelLayout()) return error.IncompatibleLayout;
    if (io != null and (options.blocks_per_batch == 0 or options.maximum_jobs == 0)) {
        return error.InvalidExecution;
    }
    const limits = options.limits;
    if (self.width > limits.maximum_extent or self.height > limits.maximum_extent) {
        return error.LimitExceeded;
    }
    const texels = try RasterLayout.TexelRows.init(self.width, self.height, layout, self.row_pitch);
    const blocks = try RasterLayout.BlockRows.init(
        self.width,
        self.height,
        format,
        block_row_pitch,
    );
    if (self.samples.count() < texels.span) return error.SourceTooSmall;
    if (texels.bytes > limits.maximum_source_bytes or blocks.span > limits.maximum_encoded_bytes or
        blocks.count > limits.maximum_blocks)
    {
        return error.LimitExceeded;
    }
    const work = fittingWork(
        blocks.count,
        format,
        options.fitting.effort,
    ) catch return error.WorkBudgetExceeded;
    if (work > options.fitting.maximum_work_units) return error.WorkBudgetExceeded;
    return .{ .texels = texels, .blocks = blocks };
}

fn checkOverlap(
    self: TexelImage,
    admitted: RasterLayout,
    output: []u8,
) error{OverlappingStorage}!void {
    if (byte_ranges.overlaps(self.samples.byteSpan(admitted.texels.span), output)) {
        return error.OverlappingStorage;
    }
}

fn validateSamples(
    self: TexelImage,
    format: bc.Format,
    rows: RasterLayout.TexelRows,
    io: ?std.Io,
) (Bc6hFit.SampleError || std.Io.Cancelable)!void {
    if (self.samples != .rgb_f32) return;
    const source = self.samples.rgb_f32;
    const signed = format == .bc6h_sfloat;
    const row_samples = @as(usize, self.width) * bc.TexelLayout.rgb_f32.componentCount();
    for (0..self.height) |row| {
        if (row % 64 == 0) {
            if (io) |provider| try provider.checkCancel();
        }
        try Bc6hFit.validateSamples(source[row * rows.pitch ..][0..row_samples], signed);
    }
}

fn encodeIntoStorage(
    self: TexelImage,
    format: bc.Format,
    destination: []u8,
    block_row_pitch: usize,
    io: ?std.Io,
    options: EncodeOptions,
    comptime cancellation: parallel.Cancellation,
) EncodeIntoError![]u8 {
    const admitted = try self.admit(format, block_row_pitch, io, options);
    const blocks = admitted.blocks;
    if (destination.len < blocks.span) return error.DestinationTooSmall;
    const output = destination[0..blocks.span];
    try self.checkOverlap(admitted, output);
    try self.validateSamples(format, admitted.texels, io);
    try self.fit(format, admitted, output, io, options, cancellation);
    blocks.clearPadding(output);
    return output;
}

fn fit(
    self: TexelImage,
    format: bc.Format,
    admitted: RasterLayout,
    output: []u8,
    io: ?std.Io,
    options: EncodeOptions,
    comptime cancellation: parallel.Cancellation,
) std.Io.Cancelable!void {
    const work: Fitting = .{
        .width = self.width,
        .height = self.height,
        .format = format,
        .samples = self.samples,
        .sample_span = admitted.texels.span,
        .row_pitch = admitted.texels.pitch,
        .output = output,
        .blocks = admitted.blocks,
        .options = options.fitting,
    };
    try parallel.run(
        cancellation,
        io,
        work.blocks.count,
        options.blocks_per_batch,
        options.maximum_jobs,
        &work,
        Fitting.run,
    );
}

const Fitting = struct {
    width: usize,
    height: usize,
    format: bc.Format,
    samples: Samples,
    sample_span: usize,
    row_pitch: usize,
    output: []u8,
    blocks: RasterLayout.BlockRows,
    options: bc.EncodeOptions,

    fn run(self: *const Fitting, range: parallel.Range) void {
        switch (self.format) {
            inline else => |format| self.fitBlocks(format, range),
        }
    }

    fn fitBlocks(self: *const Fitting, comptime format: bc.Format, range: parallel.Range) void {
        const layout = comptime format.decodedTexelLayout();
        const samples = @field(self.samples, @tagName(layout))[0..self.sample_span];
        var block_row = range.begin / self.blocks.columns;
        var block_column = range.begin % self.blocks.columns;
        var remaining = range.end - range.begin;
        // Fast fits skip repeat detection and never read the lookup table.
        var bc7_rows: Bc7Rows = if (format == .bc7 and self.options.effort != .fast) .{
            .begin = range.begin,
        } else undefined;
        while (remaining != 0) : (block_row += 1) {
            const count = @min(remaining, self.blocks.columns - block_column);
            const end = block_column + count;
            const next_column = if (format == .bc7 and block_row < self.height / 4) bc7_rows.fitRow(
                self,
                block_row,
                block_column,
                end,
            ) else self.fitFastBlocks(format, samples, block_row, block_column, end);
            for (next_column..end) |column| self.fitTile(format, samples, block_row, column);
            block_column = 0;
            remaining -= count;
        }
    }

    fn fitTile(
        self: *const Fitting,
        comptime format: bc.Format,
        samples: []const block.sampleType(format),
        block_row: usize,
        column: usize,
    ) void {
        const Sample = block.sampleType(format);
        const components = comptime format.decodedTexelLayout().componentCount();
        const block_bytes = comptime format.encodedBlockByteCount();
        var tile: [16][components]Sample = undefined;
        // Let BC7 check for a solid color directly in the four rows loaded here.
        const strategy: std.builtin.CallModifier = if (format == .bc7) .always_inline else .auto;
        const logical = @call(
            strategy,
            gather,
            .{ self, Sample, components, samples, column * 4, block_row * 4, &tile },
        );
        const offset = block_row * self.blocks.pitch + column * block_bytes;
        block.fitBlock(format, &tile, logical, self.output[offset..][0..block_bytes], self.options);
    }

    // Reuse only complete BC7 blocks already written by this worker. Balanced and refined searches
    // cost enough to justify comparing the source bytes before fitting another tile.
    const Bc7Rows = struct {
        begin: usize,
        // Track distances shorter than one row separately. A local repeat can otherwise erase the
        // distance to a matching region farther back in the image.
        repeats: [2]struct { distance: usize = undefined, checks_left: usize = 0 } = @splat(.{}),
        // One-based block positions leave zero for an empty slot.
        positions: [384]usize = @splat(0),
        // Check a fingerprint before fetching a potentially distant source block.
        tags: [384]u16 = undefined,

        noinline fn fitRow(
            self: *Bc7Rows,
            work: *const Fitting,
            row: usize,
            first: usize,
            end: usize,
        ) usize {
            const stop = @min(end, work.width / 4);
            const samples = work.samples.rgba8;
            for (first..stop) |column| {
                const offset = row * work.blocks.pitch + column * 16;
                const output = work.output[offset..][0..16];
                // Keep the four row loads together for the solid-color check.
                const Row = @Vector(4, u32);
                var rows: [4]Row = undefined;
                inline for (&rows, 0..) |*pixels, r| {
                    const pos = (row * 4 + r) * work.row_pitch + column * 16;
                    const source: *align(1) const Row = @ptrCast(samples[pos..][0..16]);
                    pixels.* = source.*;
                }
                const tile: *const [16][4]u8 = @ptrCast(&rows);
                if (Bc7Fit.encodeSolid(output, tile, 0xffff)) continue;
                if (work.options.effort == .fast) {
                    Bc7Fit.encodeNonuniform(output, tile, 0xffff, .fast);
                } else {
                    self.fitOrReuse(work, tile, row, column, output);
                }
            }
            return stop;
        }

        noinline fn fitOrReuse(
            self: *Bc7Rows,
            work: *const Fitting,
            tile: *const [16][4]u8,
            row: usize,
            column: usize,
            output: *[16]u8,
        ) void {
            const columns = work.blocks.columns;
            const index = row * columns + column;
            // Sample two pixels from each row to locate a possible repeat. Compare all 64 bytes
            // before copying the encoded block.
            const words: *align(1) const [8]u64 = @ptrCast(tile);
            const sample = (words[0] ^ words[7]) +% words[3] +% words[4];
            const hash = sample *% 0x9e3779b97f4a7c15;
            // Reserve a smaller set of slots for a sparse sample. These entries survive longer, so
            // even distant copies can establish a repeat distance.
            const bucket: usize = @intCast(hash >> 56);
            const slot = if ((hash >> 32) & 255 == 0) 256 + bucket / 2 else bucket;
            const previous = self.positions[slot];
            const tag: u16 = @truncate(hash >> 40);
            const possible = previous != 0 and self.tags[slot] == tag;
            self.tags[slot] = tag;
            self.positions[slot] = index + 1;

            // A full row can displace most entries, so check the block directly above as well.
            const above_available = index - self.begin >= columns;
            if (above_available and copyMatch(work, tile, row - 1, column, output)) return;
            if (possible) {
                const candidate = previous - 1;
                if (copyMatch(work, tile, candidate / columns, candidate % columns, output)) {
                    // Adjacent copies already hit the table. Keep the longer distance.
                    const distance = index - candidate;
                    if (distance > 1) {
                        const group = @intFromBool(distance >= columns);
                        self.repeats[group] = .{ .distance = distance, .checks_left = columns };
                    }
                    return;
                }
            }
            // Stop probing each distance after a row's worth of misses.
            for (&self.repeats) |*repeat| {
                if (repeat.checks_left == 0) continue;
                const distance = repeat.distance;
                // A distance learned within this range always points to an earlier block in the
                // range, but that block could occupy a clipped right column.
                const candidate = index - distance;
                const x = candidate % columns;
                if (x < work.width / 4 and copyMatch(work, tile, candidate / columns, x, output)) {
                    repeat.checks_left = columns;
                    return;
                }
                repeat.checks_left -= 1;
            }
            Bc7Fit.encodeNonuniform(output, tile, 0xffff, work.options.effort);
        }

        inline fn copyMatch(
            work: *const Fitting,
            tile: *const [16][4]u8,
            row: usize,
            column: usize,
            output: *[16]u8,
        ) bool {
            const start = row * 4 * work.row_pitch + column * 16;
            const rows: *const [4][16]u8 = @ptrCast(tile);
            inline for (rows, 0..) |*pixels, r| {
                const at = start + r * work.row_pitch;
                if (!std.mem.eql(u8, pixels, work.samples.rgba8[at..][0..16])) return false;
            }
            const offset = row * work.blocks.pitch + column * 16;
            output.* = work.output[offset..][0..16].*;
            return true;
        }
    };

    fn fitFastBlocks(
        self: *const Fitting,
        comptime format: bc.Format,
        samples: []const block.sampleType(format),
        block_row: usize,
        first_column: usize,
        end_column: usize,
    ) usize {
        const width = switch (format) {
            .bc1_rgb,
            => if (ColorFit.has_fast_row_batch) ColorFit.fast_batch_blocks else return first_column,
            .bc3, .bc4_unorm, .bc4_snorm, .bc5_unorm, .bc5_snorm => ScalarFit.fast_batch_blocks,
            .bc6h_ufloat,
            .bc6h_sfloat,
            => if (Bc6hFit.has_fast_row_batch) Bc6hFit.fast_batch_blocks else return first_column,
            else => return first_column,
        };
        if (self.options.effort != .fast or block_row >= self.height / 4) return first_column;

        const block_bytes = comptime format.encodedBlockByteCount();
        const components = comptime format.decodedTexelLayout().componentCount();
        // Keep every batch inside a complete block row and inside the worker's range.
        const complete_end = @min(end_column, self.width / 4);
        var column = first_column;
        while (column + width <= complete_end) : (column += width) {
            const start = block_row * 4 * self.row_pitch + column * 4 * components;
            const out = block_row * self.blocks.pitch + column * block_bytes;
            const source = samples[start..];
            const destination = self.output[out..][0 .. width * block_bytes];
            switch (format) {
                .bc1_rgb => {
                    if (ColorFit.fitFastRow(.bc1_rgb, source, self.row_pitch)) |colors| {
                        for (colors, 0..) |color, index|
                            std.mem.writeInt(u64, destination[index * 8 ..][0..8], color, .little);
                    } else {
                        for (column..column + width) |index|
                            self.fitTile(format, samples, block_row, index);
                    }
                },
                .bc3 => self.fitFastBc3(source, destination),
                .bc4_unorm, .bc4_snorm, .bc5_unorm, .bc5_snorm => {
                    const Component = if (format == .bc4_snorm or format == .bc5_snorm) i8 else u8;
                    inline for (0..components) |channel| {
                        const wires = ScalarFit.fitFullRow(
                            Component,
                            components,
                            channel,
                            source,
                            self.row_pitch,
                        );
                        for (wires, 0..) |wire, index| {
                            const offset = index * block_bytes + channel * 8;
                            std.mem.writeInt(u64, destination[offset..][0..8], wire, .little);
                        }
                    }
                },
                .bc6h_ufloat, .bc6h_sfloat => {
                    const first_texel: u96 = @bitCast(source[0..3].*);
                    const second_texel: u96 = @bitCast(source[3..6].*);
                    // Uniform tiles usually resolve before the fitter prepares an RGB palette.
                    if (first_texel == second_texel or !Bc6hFit.fitFastRow(
                        @ptrCast(destination),
                        source,
                        self.row_pitch,
                        format == .bc6h_sfloat,
                    )) {
                        for (column..column + width) |index|
                            self.fitTile(format, samples, block_row, index);
                    }
                },
                else => unreachable,
            }
        }
        return column;
    }

    // Fit alpha across the whole group and fit color in groups sized for the RGB solver.
    fn fitFastBc3(
        self: *const Fitting,
        source: []const u8,
        destination: *[ScalarFit.fast_batch_blocks * 16]u8,
    ) void {
        const alphas = ScalarFit.fitFullRow(u8, 4, 3, source, self.row_pitch);
        const color_width = ColorFit.fast_batch_blocks;
        const groups = @divExact(ScalarFit.fast_batch_blocks, color_width);
        for (0..groups) |group| {
            const offset = group * color_width * 16;
            const fitted: ?[color_width]u64 = if (ColorFit.has_fast_row_batch) ColorFit.fitFastRow(
                .four_colors,
                source[offset..],
                self.row_pitch,
            ) else null;
            if (fitted) |colors| {
                for (
                    colors,
                    alphas[group * color_width ..][0..color_width],
                    0..,
                ) |color, alpha, index| {
                    const wire = destination[offset + index * 16 ..][0..16];
                    std.mem.writeInt(u64, wire[0..8], alpha, .little);
                    std.mem.writeInt(u64, wire[8..16], color, .little);
                }
            } else {
                for (alphas[group * color_width ..][0..color_width], 0..) |alpha, index| {
                    const start = offset + index * 16;
                    var tile: [16][4]u8 = undefined;
                    inline for (0..4) |row| {
                        const at = start + row * self.row_pitch;
                        tile[row * 4 ..][0..4].* = @bitCast(source[at..][0..16].*);
                    }
                    block.fitWithAlpha(
                        &tile,
                        0xffff,
                        alpha,
                        destination[start..][0..16],
                        self.options,
                    );
                }
            }
        }
    }

    fn gather(
        self: *const Fitting,
        comptime Sample: type,
        comptime components: usize,
        samples: []const Sample,
        x: usize,
        y: usize,
        tile: *[16][components]Sample,
    ) u16 {
        const columns = @min(4, self.width - x);
        const rows = @min(4, self.height - y);
        if (columns == 4 and rows == 4) {
            inline for (0..4) |row| {
                const start = (y + row) * self.row_pitch + x * components;
                tile[row * 4 ..][0..4].* = @bitCast(samples[start..][0 .. 4 * components].*);
            }
            return 0xffff;
        }

        for (0..4) |row| {
            const start = (y + @min(row, rows - 1)) * self.row_pitch + x * components;
            for (0..4) |column| {
                const offset = start + @min(column, columns - 1) * components;
                tile[row * 4 + column] = samples[offset..][0..components].*;
            }
        }
        return texel_mask.rectangle(columns, rows);
    }
};

test {
    _ = RasterLayout;
    _ = texel_mask;
}

test "BC raster work depends on geometry, format and effort alone" {
    var image: TexelImage = .{
        .width = 5,
        .height = 9,
        .samples = .{ .rgba8 = &.{} },
        .row_pitch = 1,
    };
    for (std.enums.values(bc.Format)) |format| {
        for (std.enums.values(bc.Effort)) |effort|
            try std.testing.expectEqual(
                6 * bc.blockEncodeWorkUnits(format, effort),
                try image.encodeWorkUnits(format, effort),
            );
    }

    image.width = 0;
    try std.testing.expectError(error.InvalidExtent, image.encodeWorkUnits(.bc7, .fast));

    // Refined BC6H reserves 2^24 units per block. A 2^20 by 2^20 block grid needs 2^64 units.
    image.width = 1 << 22;
    image.height = 1 << 22;
    try std.testing.expectError(error.SizeOverflow, image.encodeWorkUnits(.bc6h_sfloat, .refined));
}

test "BC7 repeat distance skips a clipped block even when its padding matches" {
    // The first and third blocks teach a distance of two. The second block on the next row then
    // points back to the clipped fourth block. Its padding is a real pixel in the new block, so
    // copying the clipped encoding would lose the red stripe.
    const width = 15;
    const pitch = 16 * 4;
    var samples: [8][16][4]u8 = @splat(@splat(.{ 0, 0, 0, 255 }));
    for (0..4) |y| {
        samples[y][0][1] = 255;
        samples[y][8][1] = 255;
        samples[y][15][0] = 255;
        samples[y + 4][7][0] = 255;
    }
    const image: TexelImage = .{
        .width = width,
        .height = samples.len,
        .samples = .{ .rgba8 = std.mem.asBytes(&samples) },
        .row_pitch = pitch,
    };
    var output: [8 * 16]u8 = undefined;
    _ = try image.encodeInto(.bc7, &output, 4 * 16, null, .{});
    var stripe = image;
    stripe.width = 4;
    stripe.height = 4;
    stripe.samples = .{ .rgba8 = std.mem.asBytes(&samples)[4 * pitch + 16 ..] };
    var isolated: [16]u8 = undefined;
    _ = try stripe.encodeInto(.bc7, &isolated, 16, null, .{});
    try std.testing.expectEqual(isolated, output[5 * 16 ..][0..16].*);
    try std.testing.expect(!std.mem.eql(u8, &isolated, output[3 * 16 ..][0..16]));
}

test "BC7 repeated tiles match isolated fits across pitches, clipped edges and worker ranges" {
    const width = 27;
    const height = 11;
    const pitch = width * 4 + 3;
    const wire_pitch = 7 * 16 + 5;
    var samples: [height][pitch]u8 = @splat(@splat(0xed));
    // Repeat nonuniform tiles horizontally and vertically. Two tiles agree in all but one byte of
    // the last row, so a partial comparison could incorrectly reuse the first fit.
    for (&samples, 0..) |*row, y| {
        for (0..width) |x| {
            const value: u8 = @intCast((x % 4) * 47 + (y % 4) * 17);
            row[x * 4 ..][0..4].* = .{ value, 255 - value, if (x / 4 == 1) 13 else 78, 255 };
        }
    }
    samples[3][12 * 4 + 3] = 0;
    const image: TexelImage = .{
        .width = width,
        .height = height,
        .samples = .{ .rgba8 = std.mem.asBytes(&samples) },
        .row_pitch = pitch,
    };
    for ([_]bc.Effort{ .balanced, .refined }) |effort| {
        var provider: parallel.TestIo = .{};
        var options: EncodeOptions = .{
            .fitting = .{ .effort = effort },
            .blocks_per_batch = 1,
            .maximum_jobs = 3,
        };
        var expected: [2 * wire_pitch + 7 * 16]u8 = undefined;
        _ = try image.encodeIntoPartial(.bc7, &expected, wire_pitch, provider.io(), options);
        try std.testing.expect(!std.mem.eql(u8, expected[0..16], expected[48..64]));
        var output: [expected.len]u8 = undefined;
        _ = try image.encodeInto(.bc7, &output, wire_pitch, null, options);
        try std.testing.expectEqual(expected, output);
        for ([_]usize{ 3, 9 }) |batch| {
            options.blocks_per_batch = batch;
            @memset(&output, 0xa5);
            _ = try image.encodeIntoPartial(.bc7, &output, wire_pitch, provider.io(), options);
            try std.testing.expectEqual(expected, output);
        }
        try std.testing.expectEqual(provider.submitted, provider.retired);
    }
}

test encodeInto {
    const first = [9]u8{ 11, 11, 11, 11, 23, 23, 23, 0xff, 0xfe };
    const last = [9]u8{ 37, 37, 37, 37, 71, 71, 71, 0xfd, 0xfc };
    const samples = [5][9]u8{ first, first, first, first, last };
    const image: TexelImage = .{
        .width = 7,
        .height = 5,
        .samples = .{ .r8_unorm = std.mem.asBytes(&samples) },
        .row_pitch = 9,
    };
    try std.testing.expectEqual(32, try image.encodedByteCount(.bc4_unorm, 0));
    try std.testing.expectEqual(36, try image.encodedByteCount(.bc4_unorm, 20));
    var output: [40]u8 = @splat(0xa5);
    const wire = try image.encodeInto(.bc4_unorm, &output, 20, null, .{});
    try std.testing.expectEqual(36, wire.len);
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, wire[16..20].*);
    try std.testing.expectEqual(@as([4]u8, @splat(0xa5)), output[36..].*);
    const encoded: bc.EncodedImage = .{
        .width = image.width,
        .height = image.height,
        .format = .bc4_unorm,
        .data = wire,
        .block_row_pitch = 20,
    };
    var decoded: [5][7]u8 = undefined;
    try encoded.decodeInto(u8, std.mem.asBytes(&decoded), 0, null, .{});
    for (samples, decoded) |before, after| try std.testing.expectEqual(before[0..7].*, after);

    // Mutating the source row gaps has no effect on the encoded blocks.
    var other = samples;
    for (&other) |*row| row[7..].* = .{ 0, 255 };
    var changed = image;
    changed.samples = .{ .r8_unorm = std.mem.asBytes(&other) };
    const allocator = std.testing.allocator;
    const tight = try changed.encodeAlloc(.bc4_unorm, allocator, null, .{});
    defer allocator.free(tight);
    // The payload remains valid after the caller reuses the source storage.
    @memset(std.mem.asBytes(&other), 0);
    try std.testing.expectEqualSlices(u8, wire[0..16], tight[0..16]);
    try std.testing.expectEqualSlices(u8, wire[20..36], tight[16..32]);
}

test "BC fast raster fitting agrees across full groups, worker boundaries and clipped tails" {
    const width = 8 * ScalarFit.fast_batch_blocks + 5;
    const height = 9;
    const columns = (width + 3) / 4;
    const rows = (height + 3) / 4;

    inline for ([_]bc.Format{
        .bc1_rgb, .bc3, .bc4_unorm, .bc4_snorm, .bc5_unorm, .bc5_snorm,
    }) |format| {
        const layout = comptime format.decodedTexelLayout();
        const components = comptime layout.componentCount();
        const source_pitch = width * components + 5;
        var samples: [height][source_pitch]u8 = @splat(@splat(0xeb));
        for (&samples, 0..) |*row, y| {
            for (0..width) |x| {
                for (0..components) |channel| {
                    const code = if (y < 4 and x < 4) 128 else if (y < 4 and x < 8) 180 + (x + y +
                        channel) % 4 else (29 * x + 47 * y + 59 * channel) % 256;
                    row[x * components + channel] = @intCast(code);
                }
            }
        }
        const image: TexelImage = .{
            .width = width,
            .height = height,
            .samples = @unionInit(Samples, @tagName(layout), std.mem.asBytes(&samples)),
            .row_pitch = source_pitch,
        };
        const row_bytes = columns * comptime format.encodedBlockByteCount();
        const wire_pitch = row_bytes + 5;
        const size = (rows - 1) * wire_pitch + row_bytes;
        var serial: [size]u8 = undefined;
        const fitting: bc.EncodeOptions = .{ .effort = .fast };
        _ = try image.encodeInto(format, &serial, wire_pitch, null, .{ .fitting = fitting });

        for ([_]usize{ 1, ScalarFit.fast_batch_blocks + 1 }) |batch| {
            var provider: parallel.TestIo = .{};
            var scheduled: [size]u8 = undefined;
            _ = try image.encodeIntoPartial(
                format,
                &scheduled,
                wire_pitch,
                provider.io(),
                .{ .fitting = fitting, .blocks_per_batch = batch, .maximum_jobs = 3 },
            );
            try std.testing.expectEqualSlices(u8, &serial, &scheduled);
            try std.testing.expectEqual(provider.submitted, provider.retired);
        }
    }
}

test "BC raster fitting refuses invalid geometry limits and overlap before publication" {
    const samples: [43]u8 = @splat(41);
    const image: TexelImage = .{
        .width = 7,
        .height = 5,
        .samples = .{ .r8_unorm = &samples },
        .row_pitch = 9,
    };
    var output: [40]u8 = @splat(0xa5);
    try std.testing.expectError(
        error.IncompatibleLayout,
        image.encodeInto(.bc5_unorm, &output, 0, null, .{}),
    );
    try std.testing.expectError(
        error.InvalidRowPitch,
        image.encodeInto(.bc4_unorm, &output, 15, null, .{}),
    );
    try std.testing.expectError(
        error.DestinationTooSmall,
        image.encodeInto(.bc4_unorm, output[0..35], 20, null, .{}),
    );
    try std.testing.expectError(
        error.SizeOverflow,
        image.encodedByteCount(.bc4_unorm, std.math.maxInt(usize)),
    );
    var invalid = image;
    invalid.samples = .{ .r8_unorm = samples[0..42] };
    try std.testing.expectError(
        error.SourceTooSmall,
        invalid.encodeInto(.bc4_unorm, &output, 0, null, .{}),
    );
    for ([_]Limits{
        .{ .maximum_extent = 6 },
        .{ .maximum_source_bytes = 42 },
        .{ .maximum_encoded_bytes = 35 },
        .{ .maximum_blocks = 3 },
    }) |limits|
        try std.testing.expectError(
            error.LimitExceeded,
            image.encodeInto(.bc4_unorm, &output, 20, null, .{ .limits = limits }),
        );
    var provider: parallel.TestIo = .{};
    const work = try image.encodeWorkUnits(.bc4_unorm, .balanced);
    try std.testing.expectEqual(4 * bc.blockEncodeWorkUnits(.bc4_unorm, .balanced), work);
    try std.testing.expectError(
        error.WorkBudgetExceeded,
        image.encodeInto(
            .bc4_unorm,
            &output,
            20,
            provider.io(),
            .{ .fitting = .{ .maximum_work_units = work - 1 } },
        ),
    );
    try std.testing.expectEqual(0, provider.submitted);
    try std.testing.expectError(
        error.InvalidExecution,
        image.encodeInto(.bc4_unorm, &output, 20, provider.io(), .{ .blocks_per_batch = 0 }),
    );
    try std.testing.expectError(
        error.OutOfMemory,
        image.encodeAlloc(
            .bc4_unorm,
            std.testing.failing_allocator,
            null,
            .{ .fitting = .{ .maximum_work_units = work } },
        ),
    );
    try std.testing.expectEqual(@as([40]u8, @splat(0xa5)), output);

    var arena: [80]u8 = @splat(0xa5);
    var shared = image;
    shared.samples = .{ .r8_unorm = &arena };
    try std.testing.expectError(
        error.OverlappingStorage,
        shared.encodeInto(.bc4_unorm, arena[42..], 20, null, .{}),
    );
    try std.testing.expectEqual(@as([80]u8, @splat(0xa5)), arena);
    _ = try shared.encodeInto(.bc4_unorm, arena[43..], 20, null, .{});
    try std.testing.expectEqual(@as([43]u8, @splat(0xa5)), arena[0..43].*);
    try std.testing.expectEqual(@as(u8, 0xa5), arena[79]);
}

test "BC raster encoding observes cancellation and retires every writer" {
    const samples: [35]u8 = @splat(117);
    const source: TexelImage = .{ .width = 7, .height = 5, .samples = .{ .r8_unorm = &samples } };
    const options: EncodeOptions = .{ .blocks_per_batch = 1, .maximum_jobs = 4 };
    var expected: [36]u8 = undefined;
    _ = try source.encodeInto(.bc4_unorm, &expected, 20, null, options);
    var output: [37]u8 = @splat(0xa5);
    var early: parallel.TestIo = .{ .requested = true };
    try std.testing.expectError(
        error.Canceled,
        source.encodeInto(.bc4_unorm, &output, 20, early.io(), options),
    );
    try std.testing.expectEqual(0, early.submitted);
    try std.testing.expectEqual(@as([37]u8, @splat(0xa5)), output);

    var late: parallel.TestIo = .{ .request_at_submission = 2 };
    _ = try source.encodeInto(.bc4_unorm, &output, 20, late.io(), options);
    try std.testing.expectEqual(expected, output[0..36].*);
    try std.testing.expectEqual(late.submitted, late.retired);
    try std.testing.expectError(error.Canceled, late.io().checkCancel());

    @memset(&output, 0xa5);
    // Stop after crossing the row gap and writing the first clipped block in the second row.
    var inline_jobs: parallel.TestIo = .{ .order = .inline_execution, .request_at_submission = 4 };
    try std.testing.expectError(
        error.Canceled,
        source.encodeIntoPartial(.bc4_unorm, &output, 20, inline_jobs.io(), options),
    );
    try std.testing.expectEqual(expected[0..16].*, output[0..16].*);
    try std.testing.expectEqual(@as([4]u8, @splat(0xa5)), output[16..20].*);
    try std.testing.expectEqual(expected[20..28].*, output[20..28].*);
    try std.testing.expectEqual(@as([9]u8, @splat(0xa5)), output[28..].*);
    try std.testing.expectEqual(inline_jobs.submitted, inline_jobs.retired);
    _ = try source.encodeIntoPartial(.bc4_unorm, &output, 20, inline_jobs.io(), options);
    try std.testing.expectEqual(expected, output[0..36].*);
    try std.testing.expectEqual(0xa5, output[36]);

    var queued: parallel.TestIo = .{ .request_at_submission = 2 };
    var allocations: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    try std.testing.expectError(
        error.Canceled,
        source.encodeAlloc(.bc4_unorm, allocations.allocator(), queued.io(), options),
    );
    try std.testing.expectEqual(32, allocations.allocated_bytes);
    try std.testing.expectEqual(allocations.allocated_bytes, allocations.freed_bytes);
    try std.testing.expectEqual(queued.submitted, queued.retired);
}

test "BC raster encoding is deterministic with the threaded provider" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var pixels: [7 * 5][4]u8 = undefined;
    for (&pixels, 0..) |*texel, index| {
        const value: u8 = @intCast(index * 7);
        texel.* = .{ value, 255 - value, value / 2, value };
    }
    const source: TexelImage = .{
        .width = 7,
        .height = 5,
        .samples = .{ .rgba8 = std.mem.asBytes(&pixels) },
    };
    const allocator = std.testing.allocator;
    var provider = std.Io.Threaded.init(allocator, .{ .async_limit = .limited(3) });
    defer provider.deinit();
    var output: [64]u8 = undefined;
    for ([_]bc.Effort{ .fast, .balanced, .refined }) |effort| {
        const options: EncodeOptions = .{
            .fitting = .{ .effort = effort },
            .blocks_per_batch = 1,
            .maximum_jobs = 3,
        };
        const serial = try source.encodeAlloc(.bc3, allocator, null, options);
        defer allocator.free(serial);
        const jobs = try source.encodeInto(.bc3, &output, 0, provider.io(), options);
        try std.testing.expectEqualSlices(u8, serial, jobs);
        const partial = try source.encodeIntoPartial(.bc3, &output, 0, provider.io(), options);
        try std.testing.expectEqualSlices(u8, serial, partial);
    }
}

test "BC6H raster admission skips row padding and checks the final logical texel" {
    // Five RGB texels followed by one invalid padding sample in each row.
    var rows: [5][16]f32 = @splat(@splat(0));
    for (&rows) |*row| row[15] = std.math.nan(f32);
    const samples: *const [80]f32 = @ptrCast(&rows);
    const source: TexelImage = .{
        .width = 5,
        .height = 5,
        .row_pitch = 16,
        .samples = .{ .rgb_f32 = samples },
    };
    const format: bc.Format = .bc6h_ufloat;
    var output: [68]u8 = @splat(0xa5);
    const payload = try source.encodeInto(format, &output, 35, null, .{});
    try std.testing.expectEqual(67, payload.len);
    try std.testing.expectEqual(@as([3]u8, @splat(0)), output[32..35].*);
    try std.testing.expectEqual(0xa5, output[67]);
    const encoded: bc.EncodedImage = .{
        .width = 5,
        .height = 5,
        .format = format,
        .block_row_pitch = 35,
        .data = payload,
    };
    var decoded: [75]f32 = undefined;
    _ = try encoded.decodeInto(f32, &decoded, 0, null, .{});
    try std.testing.expectEqual(@as([75]f32, @splat(0)), decoded);

    // The last logical blue sample is also admitted before any block can be published.
    rows[4][14] = std.math.inf(f32);
    @memset(&output, 0xa5);
    var provider: parallel.TestIo = .{};
    try std.testing.expectError(
        error.InvalidSample,
        source.encodeIntoPartial(format, &output, 35, provider.io(), .{}),
    );
    try std.testing.expectEqual(0, provider.submitted);
    try std.testing.expectEqual(@as([68]u8, @splat(0xa5)), output);
    try std.testing.expectError(
        error.InvalidSample,
        source.encodeAlloc(format, std.testing.failing_allocator, null, .{}),
    );
}

test "BC6H raster refined work limit includes clipped edge blocks" {
    const samples: [33 * 32 * 3]f32 = @splat(0);
    const format: bc.Format = .bc6h_ufloat;
    var source: TexelImage = .{ .width = 32, .height = 32, .samples = .{ .rgb_f32 = &samples } };
    var options: EncodeOptions = .{ .fitting = .{ .effort = .refined } };
    var output: [72 * 16]u8 = undefined;
    try std.testing.expectEqual(
        64 * 16,
        (try source.encodeInto(format, &output, 0, null, options)).len,
    );
    source.width = 33;
    @memset(&output, 0xa5);
    try std.testing.expectError(
        error.WorkBudgetExceeded,
        source.encodeInto(format, &output, 0, null, options),
    );
    try std.testing.expect(std.mem.allEqual(u8, &output, 0xa5));
    options.fitting.maximum_work_units = try source.encodeWorkUnits(format, .refined);
    try std.testing.expectEqual(
        72 * bc.blockEncodeWorkUnits(format, .refined),
        options.fitting.maximum_work_units,
    );
    try std.testing.expectEqual(
        output.len,
        (try source.encodeInto(format, &output, 0, null, options)).len,
    );
}

test "BC6H fast row groups agree with individually scheduled blocks in a padded raster" {
    const batch_width = @max(4, Bc6hFit.fast_batch_blocks);
    const width = 12 * batch_width + 5;
    const height = 9;
    const source_pitch = width * 3 + 5;
    const row_bytes = ((width + 3) / 4) * 16;
    const wire_pitch = row_bytes + 7;
    const wire_size = ((height + 3) / 4 - 1) * wire_pitch + row_bytes;
    for ([_]bc.Format{ .bc6h_ufloat, .bc6h_sfloat }) |format| {
        var samples: [height][source_pitch]f32 = @splat(@splat(std.math.nan(f32)));
        for (&samples, 0..) |*row, y| {
            for (0..width) |x| {
                for (0..3) |channel| {
                    const step: f32 = @floatFromInt((x * 41 + y * 67 + channel * 29) % 251);
                    const sign: f32 = if (format == .bc6h_sfloat and (x + channel) % 3 == 0)
                        -1
                    else
                        1;
                    // Normal blocks share the first row with a uniform block.
                    row[x * 3 + channel] = if (y < 4 and x >= 4 and x < 8) 0.5 else sign * step *
                        0.125;
                }
            }
        }
        // A subnormal in the next group exercises the individual fitting path.
        samples[0][batch_width * 12 + 2] = @bitCast(@as(u32, 1));
        const image: TexelImage = .{
            .width = width,
            .height = height,
            .row_pitch = source_pitch,
            .samples = .{ .rgb_f32 = @as(*const [height * source_pitch]f32, @ptrCast(&samples)) },
        };
        const fitting: bc.EncodeOptions = .{ .effort = .fast };
        var serial: [wire_size]u8 = @splat(0xa5);
        _ = try image.encodeInto(format, &serial, wire_pitch, null, .{ .fitting = fitting });

        for ([_]usize{ 1, batch_width + 3 }) |batch| {
            var provider: parallel.TestIo = .{};
            var scheduled: [wire_size]u8 = @splat(0xa5);
            _ = try image.encodeIntoPartial(
                format,
                &scheduled,
                wire_pitch,
                provider.io(),
                .{ .fitting = fitting, .blocks_per_batch = batch, .maximum_jobs = 3 },
            );
            try std.testing.expectEqualSlices(u8, &serial, &scheduled);
            try std.testing.expectEqual(provider.submitted, provider.retired);
        }
        for (0..2) |row|
            try std.testing.expectEqual(
                @as([7]u8, @splat(0)),
                serial[row * wire_pitch + row_bytes ..][0..7].*,
            );
    }
}
