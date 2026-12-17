//! Reads left-to-right rows from an opened Radiance picture. A file stored by rows needs room for
//! one converted row. A file stored by columns needs room for the entire selection because each
//! column contributes to several rows. Call next until it returns null to verify the file.

const std = @import("std");
const ImageRegion = @import("../common/ImageRegion.zig");
const ColorDescription = @import("ColorDescription.zig");
const RasterSelection = @import("RasterSelection.zig");
const DecodeOptions = @import("decode.zig").Options;
const RowBuffer = @import("RowBuffer.zig");
const SampleConverter = @import("SampleConverter.zig");
const Source = @import("Source.zig");

const RowReader = @This();

/// Retained packet traversal. Advance only through next.
scanlines: Source.Scanlines,
/// Storage and interpretation state. Advance only through next.
output: RowBuffer,
/// First terminal failure, if any. Start a new reader to retry a traversal.
failure: ?Error = null,

/// Selection and color interpretation shared by complete-source and fragmented row readers.
pub const Options = struct {
    /// Top-left source rectangle to deliver. Null selects the whole picture.
    region: ?ImageRegion = null,
    /// Interpretation applied only to samples in the selection.
    interpretation: DecodeOptions = .{},
};

/// Minimum slice lengths for Storage. Each count is in elements of the corresponding slice.
pub const Requirements = struct {
    /// One encoded row or column of four-byte stored samples.
    scanline_pixels: usize,
    /// One selected row when the file stores rows, or the entire selection when it stores columns.
    row_storage_pixels: usize,
};

/// Keep both buffers alive and available to the reader throughout decoding. Their full lengths must
/// be disjoint from each other and the input, even when only a prefix is needed.
pub const Storage = struct {
    /// Raw samples for one encoded scanline.
    scanline: [][4]u8,
    /// Converted backing from which each logical row borrows.
    pixels: [][3]f32,
};

/// A left-to-right row shared by RowReader and StreamDecoder. Copy pixels you need to keep before
/// advancing either reader or cancelling or resetting a stream.
pub const Row = struct {
    /// Left edge of the selection in top-left source coordinates.
    x: u32,
    /// Distance from the top of the original picture. Subtract the region's y for a crop index.
    /// This coordinate decreases when the file stores rows from bottom to top.
    y: u32,
    /// Converted samples in the stated color interpretation.
    pixels: []const [3]f32,
    /// Basis, transfer and units of the pixels.
    color: ColorDescription,
    /// True for files stored by rows. Wait for successful completion before committing results.
    /// Files stored by columns have already passed validation when the first row arrives.
    provisional: bool,
};

/// Invalid selection or color interpretation, storage size overflow, or a resource refusal.
pub const PlanError = RasterSelection.Error || SampleConverter.PrepareError || error{
    OutputBudgetExceeded,
    ScratchBudgetExceeded,
    WorkBudgetExceeded,
};

/// A backing slice is too short, or the offered spans overlap.
pub const StorageError = error{ ScratchTooSmall, PixelStorageTooSmall, OverlappingStorage };

/// Selection, interpretation, resource or backing refusal during initialization.
pub const InitError = PlanError || StorageError;

/// Packet or value failure during traversal.
pub const Error = Source.Scanlines.Error || SampleConverter.TransformError;

/// Checks the region, color options and resource limits without reading packets. Use the same
/// options for init, which also checks whether the packet bytes fit the remaining work limit.
pub fn requirements(source: Source, options: Options) PlanError!Requirements {
    return (try RowBuffer.Plan.init(source.header, source.limits, options)).sizes;
}

/// Starts a single pass without allocating. Keep the source bytes unchanged and both storage slices
/// available until you finish reading. Initialize a new reader to start over.
pub fn init(source: Source, storage: Storage, options: Options) InitError!RowReader {
    const plan: RowBuffer.Plan = try .init(source.header, source.limits, options);
    if (source.bytes.len - source.header.pixel_data_offset > plan.packet_budget)
        return error.WorkBudgetExceeded;
    const output: RowBuffer = try .init(plan, storage);
    if (output.overlaps(source.bytes)) return error.OverlappingStorage;
    // The plan and the backing check have already admitted this prefix.
    const scanlines = source.scanlines(output.scanline()) catch unreachable;
    return .{ .scanlines = scanlines, .output = output };
}

/// Returns the next selected row or null after all rows and the exact end of input are verified.
/// Files stored by rows follow the file's vertical direction. Files stored by columns yield rows
/// from top to bottom. Each call invalidates the previous pixel slice, even if the call fails. A
/// failure can change either buffer. Subsequent calls repeat the same error.
pub fn next(self: *RowReader) Error!?Row {
    if (self.failure) |err| return err;
    return self.read() catch |err| {
        self.failure = err;
        return err;
    };
}

fn read(self: *RowReader) Error!?Row {
    while (try self.scanlines.next()) |scanline| {
        if (try self.output.accept(scanline.index)) |row| return row;
    }
    return self.output.drain();
}

test next {
    const header = "FORMAT=32-bit_rle_xyze\n\n+Y 3 -X 3\n";
    const body = [_]u8{
        33, 0, 0, 129, 32, 0, 0, 129, 31, 0, 0, 129, 23, 0, 0, 129, 22, 0, 0, 129, 21, 0, 0, 129,
        13, 0, 0, 129, 12, 0, 0, 129, 11, 0, 0, 129,
    };
    // The rows follow descending source coordinates. Only selected pixels are published.
    var raw: [4][4]u8 = @splat(.{ 9, 9, 9, 9 });
    var pixels: [3][3]f32 = @splat(.{ -1, -1, -1 });
    const storage: Storage = .{ .scanline = &raw, .pixels = &pixels };
    const options: Options = .{ .region = .{ .x = 1, .y = 1, .width = 2, .height = 2 } };
    const source = try Source.open(header ++ body, .{});
    try std.testing.expectEqual(
        Requirements{ .scanline_pixels = 3, .row_storage_pixels = 2 },
        try requirements(source, options),
    );
    var reader = try init(source, storage, options);
    for ([_]u32{ 2, 1 }, [_]f32{ 32, 22 }) |y, red| {
        const row = (try reader.next()).?;
        try std.testing.expectEqual(1, row.x);
        try std.testing.expectEqual(y, row.y);
        try std.testing.expect(row.provisional);
        try std.testing.expectEqual(.xyz, row.color.basis);
        try std.testing.expectEqualSlices(
            [3]f32,
            &.{
                .{ (red + 0.5) / 128, 0.5 / 128.0, 0.5 / 128.0 },
                .{ (red + 1.5) / 128, 0.5 / 128.0, 0.5 / 128.0 },
            },
            row.pixels,
        );
    }
    try std.testing.expect((try reader.next()) == null);
    try std.testing.expect((try reader.next()) == null);
    try std.testing.expectEqual([4]u8{ 9, 9, 9, 9 }, raw[3]);
    try std.testing.expectEqual([3]f32{ -1, -1, -1 }, pixels[2]);
}

test "row backing and budgets cover one encoded scanline and only the selected transpose" {
    const header = "FORMAT=32-bit_rle_rgbe\n\n-X 4 +Y 3\n";
    const body: [48]u8 = @splat(0);
    const wire = header ++ body;
    const options: Options = .{ .region = .{ .x = 1, .y = 1, .width = 2, .height = 2 } };
    var limits: Source.Options = .{
        .limits = .{
            .maximum_decoded_bytes = 48,
            .maximum_pixels = 4,
            .maximum_scratch_bytes = 60,
            .maximum_work_units = wire.len + 12 + 4,
        },
    };
    const source = try Source.open(wire, limits);
    var raw: [3][4]u8 = undefined;
    var pixels: [4][3]f32 = undefined;
    const storage: Storage = .{ .scanline = &raw, .pixels = &pixels };
    try std.testing.expectEqual(
        Requirements{ .scanline_pixels = 3, .row_storage_pixels = 4 },
        try requirements(source, options),
    );
    var reader = try init(source, storage, options);
    for (1..3) |y| {
        const row = (try reader.next()).?;
        try std.testing.expectEqual(y, row.y);
        try std.testing.expect(!row.provisional);
        try std.testing.expectEqualSlices([3]f32, &.{ @splat(0), @splat(0) }, row.pixels);
    }
    try std.testing.expect((try reader.next()) == null);
    try std.testing.expectError(
        error.PixelStorageTooSmall,
        init(source, .{ .scanline = &raw, .pixels = pixels[0..3] }, options),
    );
    try std.testing.expectError(
        error.OverlappingStorage,
        init(
            source,
            .{
                .scanline = std.mem.bytesAsSlice([4]u8, std.mem.sliceAsBytes(&pixels)),
                .pixels = &pixels,
            },
            options,
        ),
    );

    limits.limits.maximum_work_units -= 1;
    try std.testing.expectError(
        error.WorkBudgetExceeded,
        init(try Source.open(wire, limits), storage, options),
    );
    limits.limits.maximum_scratch_bytes -= 1;
    try std.testing.expectError(
        error.ScratchBudgetExceeded,
        requirements(try Source.open(wire, limits), options),
    );
    limits.limits.maximum_decoded_bytes -= 1;
    try std.testing.expectError(
        error.OutputBudgetExceeded,
        requirements(try Source.open(wire, limits), options),
    );
    limits.limits.maximum_pixels -= 1;
    try std.testing.expectError(
        error.PixelBudgetExceeded,
        requirements(try Source.open(wire, limits), options),
    );
}

test "row selection checks skipped packets but interprets only selected values" {
    const header = "FORMAT=32-bit_rle_rgbe\nGAMMA=2\n\n-Y 2 +X 1\n";
    const first = [_]u8{ 128, 32, 16, 129 };
    const huge = [_]u8{ 255, 0, 0, 255 };
    const bad = [_]u8{ 1, 1, 1, 1 };
    var raw: [1][4]u8 = undefined;
    var pixels: [1][3]f32 = undefined;
    const storage: Storage = .{ .scanline = &raw, .pixels = &pixels };
    var options: Options = .{
        .region = .{ .x = 0, .y = 0, .width = 1, .height = 1 },
        .interpretation = .{ .gamma = .header_power },
    };
    const source = try Source.open(header ++ first ++ huge, .{});
    var reader = try init(source, storage, options);
    try std.testing.expect((try reader.next()) != null);
    try std.testing.expect((try reader.next()) == null);

    reader = try init(try Source.open(header ++ first ++ bad, .{}), storage, options);
    const copied = (try reader.next()).?.pixels[0];
    try std.testing.expectEqual(@as(f32, (128.5 / 128.0) * (128.5 / 128.0)), copied[0]);
    try std.testing.expectError(error.InvalidPacket, reader.next());
    try std.testing.expectError(error.InvalidPacket, reader.next());

    options.region = null;
    reader = try init(source, storage, options);
    _ = try reader.next();
    try std.testing.expectError(error.SampleOutOfRange, reader.next());
}
