//! A borrowed raster of complete BC blocks. Supply the logical dimensions and stored format.
//! Decoding reconstructs each block in its original 4×4 coordinates before copying the texels that
//! fall inside the image.
//!
//! Use [decodeInto](#wingman.bc.EncodedImage.decodeInto) for existing sample storage or
//! [decodeAlloc](#wingman.bc.EncodedImage.decodeAlloc) for an owned, tightly packed raster.

const std = @import("std");
const builtin = @import("builtin");
const bc = @import("../bc.zig");
const byte_ranges = @import("../common/byte_ranges.zig");
const parallel = @import("../common/parallel.zig");
const block = @import("block.zig");
const RasterLayout = @import("RasterLayout.zig");
const EncodedImage = @This();

/// Nonzero logical width in texels.
width: u32,
/// Nonzero logical height in texels.
height: u32,
/// Stored block format and channel interpretation.
format: bc.Format,
/// Borrowed complete block rows. Keep the used bytes alive and immutable through each decode.
data: []const u8,
/// Bytes between the starts of successive encoded block rows. Zero selects tight rows.
block_row_pitch: usize = 0,

/// Resource limits for decoding. Zero admits no use of that resource.
pub const Limits = struct {
    /// Largest logical width or height, in texels.
    maximum_extent: u32 = 4096,
    /// Maximum used encoded byte span, including padding between block rows.
    maximum_encoded_bytes: usize = 256 * 1024 * 1024,
    /// Maximum used destination byte span, including padding between output rows.
    maximum_output_bytes: usize = 512 * 1024 * 1024,
    /// Maximum complete blocks to reconstruct, including clipped edge blocks.
    maximum_blocks: usize = 1024 * 1024,
};

/// Resource admission and bounded execution. Serial decoding uses the limits alone.
pub const DecodeOptions = struct {
    /// Limits checked before allocating, submitting work or writing any output.
    limits: Limits = .{},
    /// Target minimum blocks per job. Jobs in a cancellable decode check after at most this many
    /// blocks. Must be positive when a provider is supplied.
    blocks_per_batch: usize = 64,
    /// Maximum submitted jobs per decode. Must be positive when a provider is supplied.
    maximum_jobs: usize = 8,
};

pub const LayoutError = RasterLayout.Error;
/// Layout, input, representation, resource, execution or cancellation failure.
pub const DecodeError = LayoutError || std.Io.Cancelable || error{
    /// The format requires a different destination sample type.
    UnsupportedFormat,
    /// The encoded data ends before the last complete block.
    TruncatedImage,
    /// The geometry or used storage exceeds a decode limit.
    LimitExceeded,
    /// A provider was supplied with a zero batch size or job limit.
    InvalidExecution,
    /// The used input and destination spans overlap.
    OverlappingStorage,
};
/// Decode failures for an existing destination, including too little space.
pub const DecodeIntoError = DecodeError || error{
    /// The destination ends before the last logical sample.
    DestinationTooSmall,
};
/// Decode or allocation failure before returning an independent raster.
pub const DecodeAllocError = DecodeError || std.mem.Allocator.Error;

fn requireSample(comptime Sample: type) void {
    if (Sample != u8 and Sample != f32) @compileError("BC rasters decode to u8 or f32 samples");
}

/// An owned result from `decodeAlloc`. Samples are interleaved `u8` values for byte formats or
/// `f32` RGB for BC6H. Copies share one allocation.
pub fn DecodedImage(comptime Sample: type) type {
    requireSample(Sample);
    return struct {
        const Self = @This();

        /// Logical width in texels.
        width: u32,
        /// Logical height in texels.
        height: u32,
        /// Native component layout and signedness.
        layout: bc.TexelLayout,
        /// Owned row-major texels, with all components interleaved and no row padding.
        samples: []Sample,

        /// Releases the samples and invalidates this value. Use the allocator passed to
        /// `decodeAlloc` and release the allocation once, after the last use of any sample view.
        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            allocator.free(self.samples);
            self.* = undefined;
        }
    };
}

/// Required encoded bytes through the end of the final row of blocks. Padding between rows counts
/// toward the span. Reads geometry alone, so `data` can be empty while sizing a buffer.
pub fn encodedByteCount(self: EncodedImage) LayoutError!usize {
    return (try self.blockRows()).span;
}

/// Required destination samples through the logical end of the final row. A sample is one byte for
/// the byte layouts and one `f32` for BC6H. A zero pitch selects tight rows. This query uses the
/// logical dimensions and destination pitch, independent of encoded storage or limits.
pub fn decodedSampleCount(self: EncodedImage, destination_row_pitch: usize) LayoutError!usize {
    return (try self.texelRows(destination_row_pitch)).span;
}

/// Reconstructs the raster into caller storage. `Sample` is `u8` for byte layouts and `f32` for
/// BC6H. The destination pitch is in samples, with zero selecting tight rows. The used input and
/// output spans must be disjoint. All errors preserve the destination. Success writes only logical
/// texels, preserving padding and spare capacity.
///
/// A null provider decodes synchronously. With a provider, cancellation is observed before
/// publication. Once committed, reconstruction runs to completion and all jobs retire before
/// return. Keep the used destination exclusive to the decoder until then. The provider owns
/// scheduling resources. The codec allocates no storage.
pub fn decodeInto(
    self: EncodedImage,
    comptime Sample: type,
    destination: []Sample,
    destination_row_pitch: usize,
    io: ?std.Io,
    options: DecodeOptions,
) DecodeIntoError!void {
    try self.decodeIntoStorage(
        Sample,
        destination,
        destination_row_pitch,
        io,
        options,
        .before_work,
    );
}

/// Like `decodeInto`, with cancellation checks between batches of complete blocks. On `Canceled`,
/// completed blocks may remain visible in any order. Every job retires before return. Padding and
/// spare capacity remain untouched, and other errors preserve all output.
pub fn decodeIntoPartial(
    self: EncodedImage,
    comptime Sample: type,
    destination: []Sample,
    destination_row_pitch: usize,
    io: std.Io,
    options: DecodeOptions,
) DecodeIntoError!void {
    try self.decodeIntoStorage(
        Sample,
        destination,
        destination_row_pitch,
        io,
        options,
        .between_batches,
    );
}

/// Allocates one tight raster after admitting geometry, data and limits. `Sample` is `u8` for byte
/// layouts and `f32` for BC6H. A supplied provider can cancel between block batches. All submitted
/// jobs retire before failed output is freed. On success, release the result with its original
/// allocator. The allocation must be disjoint from the used source bytes. The returned raster
/// retains no source or provider borrow.
pub fn decodeAlloc(
    self: EncodedImage,
    comptime Sample: type,
    allocator: std.mem.Allocator,
    io: ?std.Io,
    options: DecodeOptions,
) DecodeAllocError!DecodedImage(Sample) {
    const layout = try self.admit(Sample, 0, io, options);
    if (io) |provider| try provider.checkCancel();
    const output = try allocator.alloc(Sample, layout.texels.span);
    errdefer allocator.free(output);
    try self.checkOverlap(layout.blocks, std.mem.sliceAsBytes(output));
    try self.reconstruct(Sample, layout, output, io, options, .between_batches);
    return .{
        .width = self.width,
        .height = self.height,
        .layout = self.format.decodedTexelLayout(),
        .samples = output,
    };
}

fn decodeIntoStorage(
    self: EncodedImage,
    comptime Sample: type,
    destination: []Sample,
    destination_row_pitch: usize,
    io: ?std.Io,
    options: DecodeOptions,
    comptime cancellation: parallel.Cancellation,
) DecodeIntoError!void {
    const layout = try self.admit(Sample, destination_row_pitch, io, options);
    if (destination.len < layout.texels.span) return error.DestinationTooSmall;
    const output = destination[0..layout.texels.span];
    try self.checkOverlap(layout.blocks, std.mem.sliceAsBytes(output));
    try self.reconstruct(Sample, layout, output, io, options, cancellation);
}

fn checkOverlap(
    self: EncodedImage,
    blocks: RasterLayout.BlockRows,
    destination: []const u8,
) error{OverlappingStorage}!void {
    if (byte_ranges.overlaps(
        self.data[0..blocks.span],
        destination,
    )) return error.OverlappingStorage;
}

fn blockRows(self: EncodedImage) LayoutError!RasterLayout.BlockRows {
    return .init(self.width, self.height, self.format, self.block_row_pitch);
}

fn texelRows(self: EncodedImage, row_pitch: usize) LayoutError!RasterLayout.TexelRows {
    return .init(self.width, self.height, self.format.decodedTexelLayout(), row_pitch);
}

fn admit(
    self: EncodedImage,
    comptime Sample: type,
    row_pitch: usize,
    io: ?std.Io,
    options: DecodeOptions,
) DecodeError!RasterLayout {
    requireSample(Sample);
    const layout = self.format.decodedTexelLayout();
    if ((layout == .rgb_f32) != (Sample == f32)) return error.UnsupportedFormat;
    if (io != null and (options.blocks_per_batch == 0 or options.maximum_jobs == 0)) {
        return error.InvalidExecution;
    }
    const limits = options.limits;
    if (self.width > limits.maximum_extent or self.height > limits.maximum_extent) {
        return error.LimitExceeded;
    }
    const blocks = try self.blockRows();
    if (self.data.len < blocks.span) return error.TruncatedImage;
    const texels = try self.texelRows(row_pitch);
    if (blocks.span > limits.maximum_encoded_bytes or blocks.count > limits.maximum_blocks or texels
        .bytes > limits.maximum_output_bytes)
    {
        return error.LimitExceeded;
    }
    return .{ .blocks = blocks, .texels = texels };
}

fn reconstruct(
    self: EncodedImage,
    comptime Sample: type,
    layout: RasterLayout,
    output: []Sample,
    io: ?std.Io,
    options: DecodeOptions,
    comptime cancellation: parallel.Cancellation,
) std.Io.Cancelable!void {
    const Work = Reconstruction(Sample);
    const work: Work = .{
        .width = self.width,
        .height = self.height,
        .format = self.format,
        .encoded = self.data[0..layout.blocks.span],
        .output = output,
        .layout = layout,
    };
    try parallel.run(
        cancellation,
        io,
        layout.blocks.count,
        options.blocks_per_batch,
        options.maximum_jobs,
        &work,
        Work.run,
    );
}

fn Reconstruction(comptime Sample: type) type {
    return struct {
        const Self = @This();

        width: usize,
        height: usize,
        format: bc.Format,
        encoded: []const u8,
        output: []Sample,
        layout: RasterLayout,

        fn run(self: *const Self, range: parallel.Range) void {
            switch (self.format) {
                inline else => |format| {
                    const floats = comptime format.decodedTexelLayout() == .rgb_f32;
                    if ((Sample == f32) == floats) {
                        self.reconstructBlocks(format, range);
                    } else unreachable;
                },
            }
        }

        fn reconstructBlocks(
            self: *const Self,
            comptime format: bc.Format,
            range: parallel.Range,
        ) void {
            const block_bytes = comptime format.encodedBlockByteCount();
            const components = comptime format.decodedTexelLayout().componentCount();
            const tile_row_samples = 4 * components;
            const source = self.layout.blocks;
            const pitch = self.layout.texels.pitch;
            var tile: [4][tile_row_samples]Sample = undefined;
            var block_row = range.begin / source.columns;
            var block_column = range.begin % source.columns;
            var remaining = range.end - range.begin;
            while (remaining != 0) : (block_row += 1) {
                const blocks_in_row = @min(remaining, source.columns - block_column);
                const y = block_row * 4;
                const visible_rows = @min(4, self.height - y);
                const source_row = block_row * source.pitch;
                for (block_column..block_column + blocks_in_row) |column| {
                    const offset = source_row + column * block_bytes;
                    const wire = self.encoded[offset..][0..block_bytes];
                    const x = column * 4;
                    const visible_columns = @min(4, self.width - x);
                    const start = y * pitch + x * components;
                    const full_tile = visible_rows == 4 and visible_columns == 4;
                    if (Sample == f32 and full_tile) {
                        block.reconstructF32(format, wire, self.output[start..].ptr, pitch);
                        continue;
                    }
                    if (Sample == u8) {
                        block.reconstructBytes(format, wire, std.mem.asBytes(&tile));
                    } else {
                        block.reconstructF32(format, wire, @ptrCast(&tile), tile_row_samples);
                    }
                    if (full_tile) {
                        inline for (0..4) |row| {
                            self.output[start + row * pitch ..][0..tile_row_samples].* = tile[row];
                        }
                    } else {
                        const samples = visible_columns * components;
                        for (0..visible_rows) |row|
                            @memcpy(
                                self.output[start + row * pitch ..][0..samples],
                                tile[row][0..samples],
                            );
                    }
                }
                block_column = 0;
                remaining -= blocks_in_row;
            }
        }
    };
}

test decodeInto {
    // Start at an unaligned address and separate the block rows with three padding bytes.
    const wire = [_]u8{0xa5} ++
        [_]u8{ 11, 0, 0, 0, 0, 0, 0, 0 } ++
        [_]u8{ 22, 0, 0, 0, 0, 0, 0, 0 } ++
        [_]u8{ 0xa5, 0xa5, 0xa5 } ++
        [_]u8{ 33, 0, 0, 0, 0, 0, 0, 0 } ++
        [_]u8{ 44, 0, 0, 0, 0, 0, 0, 0 };
    var source: EncodedImage = .{
        .width = 7,
        .height = 5,
        .format = .bc4_unorm,
        .data = &.{},
        .block_row_pitch = 19,
    };
    try std.testing.expectEqual(35, try source.encodedByteCount());
    try std.testing.expectEqual(35, try source.decodedSampleCount(0));
    try std.testing.expectEqual(43, try source.decodedSampleCount(9));
    source.data = wire[1..];
    var destination: [5][9]u8 = @splat(@splat(0xa5));
    try source.decodeInto(u8, std.mem.asBytes(&destination), 9, null, .{});
    const top = [9]u8{ 11, 11, 11, 11, 22, 22, 22, 0xa5, 0xa5 };
    const bottom = [9]u8{ 33, 33, 33, 33, 44, 44, 44, 0xa5, 0xa5 };
    try std.testing.expectEqual([5][9]u8{ top, top, top, top, bottom }, destination);

    var provider: parallel.TestIo = .{};
    const allocator = std.testing.allocator;
    var owned = try source.decodeAlloc(
        u8,
        allocator,
        provider.io(),
        .{ .blocks_per_batch = 1, .maximum_jobs = 3 },
    );
    defer owned.deinit(allocator);
    try std.testing.expectEqual(.r8_unorm, owned.layout);
    for (
        0..5,
    ) |row| try std.testing.expectEqualSlices(
        u8,
        destination[row][0..7],
        owned.samples[row * 7 ..][0..7],
    );
}

test decodeAlloc {
    // Signed mode 15, with the smallest positive and negative binary16 values.
    var wire = [16]u8{ 0x4f, 0, 0xff, 1, 0, 0, 0x7e, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const source: EncodedImage = .{
        .width = 3,
        .height = 2,
        .format = .bc6h_sfloat,
        .data = &wire,
    };
    try std.testing.expectEqual(18, try source.decodedSampleCount(0));
    try std.testing.expectError(
        error.LimitExceeded,
        source.decodeAlloc(
            f32,
            std.testing.failing_allocator,
            null,
            .{ .limits = .{ .maximum_output_bytes = 71 } },
        ),
    );
    try std.testing.expectError(
        error.OutOfMemory,
        source.decodeAlloc(f32, std.testing.failing_allocator, null, .{}),
    );

    const allocator = std.testing.allocator;
    var image = try source.decodeAlloc(f32, allocator, null, .{});
    defer image.deinit(allocator);
    @memset(&wire, 0xa5);
    try std.testing.expectEqual(3, image.width);
    try std.testing.expectEqual(2, image.height);
    try std.testing.expectEqual(.rgb_f32, image.layout);
    const texel = [3]f32{ 0x1p-24, -0x1p-24, 0 };
    const expected: [6][3]f32 = @splat(texel);
    try std.testing.expectEqualSlices(f32, &@as([18]f32, @bitCast(expected)), image.samples);
}

test "BC6H places full and clipped tiles in pitched RGB rows" {
    // Mode 15 produces signed subnormals. A reserved block produces three zeros.
    const subnormal = [16]u8{ 0x4f, 0, 0xff, 1, 0, 0, 0x7e, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const reserved: [16]u8 = @splat(0x1f);
    const wire = subnormal ++ reserved ++ [1]u8{0xa5} ++ reserved ++ subnormal;
    const source: EncodedImage = .{
        .width = 5,
        .height = 5,
        .format = .bc6h_sfloat,
        .data = &wire,
        .block_row_pitch = 33,
    };

    var samples: [5][16]f32 = @splat(@splat(42.0));
    const output: *[5 * 16]f32 = @ptrCast(&samples);
    try source.decodeInto(f32, output, 16, null, .{});
    const tiny = [3]f32{ 0x1p-24, -0x1p-24, 0 };
    const black = [3]f32{ 0, 0, 0 };
    for (samples, 0..) |row, y| {
        for (0..5) |x| {
            const expected = if ((x < 4) == (y < 4)) tiny else black;
            try std.testing.expectEqual(expected, row[x * 3 ..][0..3].*);
        }
        try std.testing.expectEqual(@as(f32, 42.0), row[15]);
    }

    if (!builtin.single_threaded) {
        var parallel_samples: [5][16]f32 = @splat(@splat(42.0));
        const destination: *[5 * 16]f32 = @ptrCast(&parallel_samples);
        var provider = std.Io.Threaded.init(std.testing.allocator, .{ .async_limit = .limited(3) });
        defer provider.deinit();
        const options: DecodeOptions = .{ .blocks_per_batch = 1, .maximum_jobs = 3 };
        try source.decodeIntoPartial(f32, destination, 16, provider.io(), options);
        try std.testing.expectEqual(samples, parallel_samples);
    }
}

test "BC7 edge tiles retain anchor coordinates and transparent color" {
    // The bottom-right 3x3 texels come from a two-subset mode 7 block.
    const reserved: [16]u8 = @splat(0);
    const mode_seven = [_]u8{
        0x80, 0x11, 0xf8, 0x1f, 0x20, 0, 0x7e, 1, 0xea, 0x83, 0xff, 1, 0xcb, 0xe4, 0xe4, 0xe4,
    };
    const wire = reserved ++ reserved ++ reserved ++ mode_seven;
    const source: EncodedImage = .{ .width = 7, .height = 7, .format = .bc7, .data = &wire };
    var pixels: [7][8][4]u8 = @splat(@splat(@splat(0xa5)));
    try source.decodeInto(u8, std.mem.asBytes(&pixels), 32, null, .{});
    const left = [4]u8{ 0, 65, 40, 0 };
    const expected = [3][3][4]u8{
        .{ left, .{ 173, 86, 141, 173 }, .{ 255, 4, 85, 255 } },
        .{ left, .{ 82, 44, 27, 82 }, .{ 169, 21, 13, 169 } },
        .{ left, .{ 82, 44, 27, 82 }, .{ 169, 21, 13, 169 } },
    };
    for (pixels[4..], expected) |row, edge| {
        try std.testing.expectEqual(edge, row[4..7].*);
        try std.testing.expectEqual(@as([4]u8, @splat(0xa5)), row[7]);
    }
}

test "BC raster admission preserves the entire destination on refusal" {
    const wire: [35]u8 = @splat(0);
    const source: EncodedImage = .{
        .width = 7,
        .height = 5,
        .format = .bc4_unorm,
        .data = &wire,
        .block_row_pitch = 19,
    };
    var destination: [48]u8 = @splat(0xa5);
    var invalid = source;
    invalid.width = 0;
    try std.testing.expectError(error.InvalidExtent, invalid.encodedByteCount());
    try std.testing.expectError(
        error.InvalidExtent,
        invalid.decodeInto(u8, &destination, 0, null, .{}),
    );
    invalid = source;
    invalid.block_row_pitch = 15;
    try std.testing.expectError(error.InvalidRowPitch, invalid.encodedByteCount());
    try std.testing.expectError(
        error.InvalidRowPitch,
        invalid.decodeInto(u8, &destination, 0, null, .{}),
    );
    invalid.block_row_pitch = std.math.maxInt(usize);
    try std.testing.expectError(error.SizeOverflow, invalid.encodedByteCount());
    try std.testing.expectError(
        error.SizeOverflow,
        source.decodedSampleCount(std.math.maxInt(usize)),
    );
    invalid = source;
    invalid.data = wire[0..34];
    try std.testing.expectError(
        error.TruncatedImage,
        invalid.decodeInto(u8, &destination, 0, null, .{}),
    );
    try std.testing.expectError(
        error.InvalidRowPitch,
        source.decodeInto(u8, &destination, 6, null, .{}),
    );
    try std.testing.expectError(
        error.DestinationTooSmall,
        source.decodeInto(u8, destination[0..42], 9, null, .{}),
    );
    for ([_]Limits{
        .{ .maximum_extent = 6 },
        .{ .maximum_encoded_bytes = 34 },
        .{ .maximum_output_bytes = 42 },
        .{ .maximum_blocks = 3 },
    }) |limits|
        try std.testing.expectError(
            error.LimitExceeded,
            source.decodeInto(u8, &destination, 9, null, .{ .limits = limits }),
        );
    try std.testing.expectError(
        error.UnsupportedFormat,
        source.decodeInto(f32, &.{}, 0, null, .{}),
    );
    var provider: parallel.TestIo = .{};
    try std.testing.expectError(
        error.InvalidExecution,
        source.decodeInto(u8, &destination, 9, provider.io(), .{ .maximum_jobs = 0 }),
    );
    try std.testing.expectEqual(0, provider.submitted);
    try std.testing.expectEqual(@as([48]u8, @splat(0xa5)), destination);
}

test "BC rasters reject overlapping used spans and permit adjacent spans" {
    var storage: [64]u8 = @splat(0xa5);
    const source: EncodedImage = .{
        .width = 2,
        .height = 2,
        .format = .bc4_unorm,
        .data = &storage,
    };
    try std.testing.expectError(
        error.OverlappingStorage,
        source.decodeInto(u8, storage[7..], 0, null, .{}),
    );
    try std.testing.expectEqual(@as([64]u8, @splat(0xa5)), storage);
    var fixed: std.heap.FixedBufferAllocator = .init(&storage);
    try std.testing.expectError(
        error.OverlappingStorage,
        source.decodeAlloc(u8, fixed.allocator(), null, .{}),
    );
    try std.testing.expectEqual(0, fixed.end_index);
    // A debug allocator may poison bytes in the rejected allocation.
    try std.testing.expectEqual(@as([60]u8, @splat(0xa5)), storage[4..].*);

    storage[0..8].* = .{ 71, 0, 0, 0, 0, 0, 0, 0 };
    try source.decodeInto(u8, storage[8..], 0, null, .{});
    try std.testing.expectEqual([4]u8{ 71, 71, 71, 71 }, storage[8..12].*);
    try std.testing.expectEqual(@as([52]u8, @splat(0xa5)), storage[12..].*);
}

test "BC raster publication leaves late cancellation pending and retires queued work" {
    const wire = [_]u8{ 11, 0, 0, 0, 0, 0, 0, 0 } ++
        [_]u8{ 23, 0, 0, 0, 0, 0, 0, 0 } ++
        [_]u8{ 37, 0, 0, 0, 0, 0, 0, 0 };
    const source: EncodedImage = .{ .width = 12, .height = 1, .format = .bc4_unorm, .data = &wire };
    const options: DecodeOptions = .{ .blocks_per_batch = 1, .maximum_jobs = 3 };
    var destination: [13]u8 = @splat(0xa5);
    var early: parallel.TestIo = .{ .requested = true };
    try std.testing.expectError(
        error.Canceled,
        source.decodeInto(u8, &destination, 0, early.io(), options),
    );
    try std.testing.expectEqual(0, early.submitted);
    try std.testing.expectEqual(@as([13]u8, @splat(0xa5)), destination);
    early.requested = true;
    try std.testing.expectError(
        error.Canceled,
        source.decodeAlloc(u8, std.testing.failing_allocator, early.io(), options),
    );

    var late: parallel.TestIo = .{ .request_at_submission = 2 };
    try source.decodeInto(u8, &destination, 0, late.io(), options);
    try std.testing.expectEqual(
        [13]u8{ 11, 11, 11, 11, 23, 23, 23, 23, 37, 37, 37, 37, 0xa5 },
        destination,
    );
    try std.testing.expectEqual(3, late.submitted);
    try std.testing.expectEqual(late.submitted, late.retired);
    try std.testing.expectEqual(.unblocked, late.protection);
    try std.testing.expectError(error.Canceled, late.io().checkCancel());
}

test decodeIntoPartial {
    // Each block selects its first endpoint. Two padding bytes separate the block rows.
    var wire: [52]u8 = @splat(0);
    wire[0] = 11;
    wire[8] = 23;
    wire[18] = 37;
    wire[26] = 41;
    wire[36] = 53;
    wire[44] = 61;
    const source: EncodedImage = .{
        .width = 5,
        .height = 9,
        .format = .bc4_unorm,
        .block_row_pitch = 18,
        .data = &wire,
    };
    const options: DecodeOptions = .{ .blocks_per_batch = 1, .maximum_jobs = 6 };
    var destination: [9][6]u8 = @splat(@splat(0xa5));
    var inline_jobs: parallel.TestIo = .{ .order = .inline_execution, .request_at_submission = 4 };
    try std.testing.expectError(
        error.Canceled,
        source.decodeIntoPartial(u8, std.mem.asBytes(&destination), 6, inline_jobs.io(), options),
    );
    // Cancellation in job four stops submission of the final row of blocks.
    var expected: [9][6]u8 = @splat(.{ 11, 11, 11, 11, 23, 0xa5 });
    for (expected[4..8]) |*row| row.* = .{ 37, 37, 37, 37, 0xa5, 0xa5 };
    expected[8] = @splat(0xa5);
    try std.testing.expectEqual(expected, destination);
    try std.testing.expectEqual(4, inline_jobs.submitted);
    try std.testing.expectEqual(inline_jobs.submitted, inline_jobs.retired);
    try source.decodeIntoPartial(u8, std.mem.asBytes(&destination), 6, inline_jobs.io(), options);
    for (expected[4..8]) |*row| row[4] = 41;
    expected[8] = .{ 53, 53, 53, 53, 61, 0xa5 };
    try std.testing.expectEqual(expected, destination);

    var queued: parallel.TestIo = .{ .request_at_submission = 2 };
    var allocations: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    try std.testing.expectError(
        error.Canceled,
        source.decodeAlloc(u8, allocations.allocator(), queued.io(), options),
    );
    try std.testing.expectEqual(45, allocations.allocated_bytes);
    try std.testing.expectEqual(allocations.allocated_bytes, allocations.freed_bytes);
    try std.testing.expectEqual(queued.submitted, queued.retired);
}

test "BC raster uses the same clipped placement with the threaded provider" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const wire: [9][8]u8 = @splat(.{ 11, 42, 0, 17, 25, 63, 75, 91 });
    const source: EncodedImage = .{
        .width = 11,
        .height = 9,
        .format = .bc4_unorm,
        .data = std.mem.asBytes(&wire),
    };
    var expected: [9][12]u8 = @splat(@splat(0xa5));
    try source.decodeInto(u8, std.mem.asBytes(&expected), 12, null, .{});
    var actual: [9][12]u8 = @splat(@splat(0xa5));
    var provider = std.Io.Threaded.init(std.testing.allocator, .{ .async_limit = .limited(3) });
    defer provider.deinit();
    const options: DecodeOptions = .{ .blocks_per_batch = 2, .maximum_jobs = 3 };
    try source.decodeInto(u8, std.mem.asBytes(&actual), 12, provider.io(), options);
    try std.testing.expectEqual(expected, actual);
    @memset(&actual, @splat(0xa5));
    try source.decodeIntoPartial(u8, std.mem.asBytes(&actual), 12, provider.io(), options);
    try std.testing.expectEqual(expected, actual);
}
