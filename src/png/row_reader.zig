//! Read a rectangle from a complete PNG in top-to-bottom order. The reader borrows the source bytes
//! for the entire traversal, including rows outside the selection.

const std = @import("std");
const deflate = @import("../deflate.zig");
const png_raster_vectors = @import("testdata/raster.zig");
const png_palette_vectors = @import("testdata/palette.zig");
const png_format = @import("format.zig");
const SourceImage = @import("Source.zig");
const ImageRegion = @import("../common/ImageRegion.zig");
const raster = @import("raster_decoder.zig");
const regions = @import("region_decode.zig");
const backing = @import("decode_workspace.zig");
const Options = regions.Options;
const Requirements = regions.Requirements;
const Storage = backing.Storage;

/// Starts rows over an admitted source; Source.rowReader owns the public operation.
pub fn fromSource(
    comptime Sample: type,
    image: SourceImage,
    rectangle: ImageRegion,
    storage: Storage(Sample),
    reconstruction: []Sample,
    options: Options,
) regions.Error!RowReader(Sample) {
    try regions.admitImage(image, options);
    const limits = options.limits;
    const RegionPlan = regions.Plan(Sample);
    const region_plan = try RegionPlan.init(
        image.header(),
        rectangle,
        image.image_data.source.len,
        limits,
    );
    try png_format.admitWork(limits, region_plan.requirements.minimum_row_work_units);
    if (reconstruction.len < region_plan.requirements.reconstruction_samples)
        return error.ReconstructionTooSmall;
    return .{
        .requirements = region_plan.requirements,
        .region_plan = region_plan,
        .raster_reader = try raster.PassRowReader(
            Sample,
        ).init(
            image,
            storage,
            limits.maximum_work_units - region_plan.requirements.row_fixed_work_units,
            options.palette_index_policy,
        ),
        .reconstruction = reconstruction[0..region_plan.requirements.reconstruction_samples],
    };
}

/// Reads one selected RGBA row per call from a complete file. Choose `u8` or `u16` per channel. Use
/// `init` with file bytes or [Source.rowReader](#wingman.png.Source.rowReader) with an open source.
/// Keep the input unchanged and the workspace and reconstruction buffers separate and stable
/// throughout use.
///
/// Pass at least `requirements.row_samples` elements to `read`. Each row reports the source
/// coordinates of its first pixel and an `image` borrowing that call's destination. Keep reading
/// until null. A sequential image can still fail after the last selected row. Adam7 reconstructs
/// the selection before returning the first row.
///
/// Retry `DestinationTooSmall` with a larger slice. Other read errors persist until `reset`. Use
/// `cancel` to stop early and `reset` to restart with the same source, buffers and options.
pub fn RowReader(comptime Sample: type) type {
    return struct {
        const Self = @This();

        /// File, selection, buffer and resource errors, plus `RowReaderCanceled` after
        /// cancellation.
        pub const Error = regions.Error;

        /// One selected row, delivered from top to bottom. For an APNG frame, measure from the
        /// frame origin. Add the frame control offsets to place the row on the canvas.
        pub const Row = struct {
            /// First column in the source, counted from zero at the left edge.
            x: u32,
            /// Row in the source, counted from zero at the top. Subtract the crop's y to index it.
            y: u32,
            /// Borrows only the read call's destination; copy before reusing its backing.
            image: regions.View(Sample),
        };

        /// Storage needs and work estimates for this selection. Leave them unchanged.
        requirements: Requirements,
        /// Number of selected rows delivered since initialization or reset. Read only.
        produced_rows: u32 = 0,
        /// Internal selected geometry; do not modify while reading.
        region_plan: regions.Plan(Sample),
        /// Internal source traversal and raster decoder.
        raster_reader: raster.PassRowReader(Sample),
        /// Internal borrow of the selected Adam7 reconstruction backing.
        reconstruction: []Sample,
        /// Whether interlaced reconstruction has completed.
        reconstructed: bool = false,
        /// Internal reader state; change it only through reader methods.
        phase: enum { active, done, failed, canceled } = .active,
        /// Persistent failure cause, or null until the reader fails.
        failure: ?Error = null,

        /// Checks the complete PNG structure, selection and buffers before reading rows. Use
        /// `decode.RegionOptions` for limits and palette policy. Sequential input needs no
        /// reconstruction buffer. Adam7 needs `reconstruction_samples` from the region
        /// requirements.
        pub fn init(
            source: []const u8,
            rectangle: ImageRegion,
            storage: Storage(Sample),
            reconstruction: []Sample,
            options: Options,
        ) Error!Self {
            const image = try regions.admit(source, options);
            return fromSource(Sample, image, rectangle, storage, reconstruction, options);
        }

        /// Copies up to one complete row. The destination must be separate from the input and
        /// working buffers. A short destination returns `DestinationTooSmall` without advancing. An
        /// error leaves this call's destination unchanged.
        ///
        /// Keep supplying a full row of space until null. This checks trailing rows, the expanded
        /// length and checksum. With `.reject`, even a missing palette entry outside the selection
        /// can cause a later call to fail.
        pub fn read(self: *Self, destination: []Sample) Error!?Row {
            switch (self.phase) {
                .done => return null,
                .failed => return self.failure.?,
                .canceled => return error.RowReaderCanceled,
                .active => {},
            }
            if (destination.len < self.requirements.row_samples) return error.DestinationTooSmall;
            const rectangle = self.region_plan.rectangle;
            if (self.region_plan.header.interlace_method != 0) {
                if (!self.reconstructed) {
                    while (self.raster_reader.next() catch |err| return self.fail(
                        err,
                    )) |row| self.region_plan.scatter(row, self.reconstruction);
                    self.reconstructed = true;
                }
                if (self.produced_rows == rectangle.height) {
                    self.phase = .done;
                    return null;
                }
                const begin = @as(usize, self.produced_rows) * self.requirements.row_samples;
                return self.copyRow(
                    destination,
                    self.reconstruction[begin..],
                    rectangle.y + self.produced_rows,
                );
            }
            while (self.raster_reader.next() catch |err| return self.fail(err)) |row| {
                if (row.y < rectangle.y or row.y - rectangle.y >= rectangle.height) continue;
                const begin = @as(usize, rectangle.x) * 4;
                return self.copyRow(destination, row.texels[begin..], row.y);
            }
            self.phase = .done;
            return null;
        }

        fn copyRow(self: *Self, destination: []Sample, source: []const Sample, y: u32) Row {
            const rectangle = self.region_plan.rectangle;
            const output = destination[0..self.requirements.row_samples];
            @memcpy(output, source[0..output.len]);
            self.produced_rows += 1;
            return .{
                .x = rectangle.x,
                .y = y,
                .image = regions.view(Sample, self.region_plan.header, rectangle.width, 1, output),
            };
        }

        /// Returns the fixed cost of the selection plus decompression work so far. After `read`
        /// returns null this is the total for the traversal.
        pub fn workUnits(self: Self) usize {
            return self.requirements.row_fixed_work_units + self.raster_reader.decoder
                .inflationWork();
        }

        /// Stops until reset without changing backing or already copied rows.
        pub fn cancel(self: *Self) void {
            self.phase = .canceled;
        }

        /// Returns to the start of the same file and selection. Clears the failure and row count
        /// but leaves the contents of caller buffers unchanged.
        pub fn reset(self: *Self) void {
            self.raster_reader.reset();
            self.produced_rows = 0;
            self.reconstructed = false;
            self.phase = .active;
            self.failure = null;
        }

        fn fail(self: *Self, failure: Error) Error {
            self.phase = .failed;
            self.failure = failure;
            return failure;
        }
    };
}

const raster_fixtures = png_raster_vectors;
const palette_fixtures = png_palette_vectors;

test "PNG row reader matches independent all-filter and Adam7 byte word crops" {
    const fixtures = raster_fixtures;
    const allocator = std.testing.allocator;
    const workspace = try deflate.decode.Workspace.create(allocator);
    defer workspace.destroy(allocator);
    const history = try allocator.alloc(u8, raster.history_bytes + 3);
    defer allocator.free(history);
    inline for (.{ u8, u16 }) |Sample| {
        const guard: Sample = if (Sample == u8) 0xa5 else 0xa5a5;
        const pictures = [_]struct {
            source: []const u8,
            height: u32,
            expected: []const Sample,
        }{
            .{
                .source = fixtures.sequential_png,
                .height = 5,
                .expected = if (Sample == u8) &fixtures.sequential_rgba8 else &fixtures
                    .sequential_rgba16,
            },
            .{
                .source = fixtures.adam7_png,
                .height = 3,
                .expected = if (Sample == u8) &fixtures.adam7_rgba8 else &fixtures.adam7_rgba16,
            },
        };
        for (pictures) |picture| {
            for (0..picture.height) |y| for (0..3) |x| {
                for (1..picture.height - y + 1) |height| for (1..3 - x + 1) |width| {
                    const rectangle: ImageRegion = .{
                        .x = @intCast(x),
                        .y = @intCast(y),
                        .width = @intCast(width),
                        .height = @intCast(height),
                    };
                    const plan = try regions.requirements(Sample, picture.source, rectangle, .{});
                    try std.testing.expectEqual(3 * picture.height, plan.raster.source_pixels);
                    try std.testing.expectEqual(width * height, plan.pixels);
                    try std.testing.expectEqual(8, plan.raster.packed_rows_bytes);
                    try std.testing.expectEqual(12, plan.raster.conversion_row_samples);
                    var packed_rows: [11]u8 = @splat(0xa5);
                    var conversion: [15]Sample = @splat(guard);
                    var reconstruction: [63]Sample = @splat(guard);
                    var band: [15]Sample = @splat(guard);
                    @memset(history, 0xa5);
                    const storage: Storage(
                        Sample,
                    ) = .{
                        .workspace = workspace,
                        .history = history,
                        .packed_rows = &packed_rows,
                        .conversion_row = &conversion,
                    };
                    var rows = try RowReader(
                        Sample,
                    ).init(picture.source, rectangle, storage, &reconstruction, .{});
                    try std.testing.expectError(
                        error.DestinationTooSmall,
                        rows.read(band[0 .. plan.row_samples - 1]),
                    );
                    try std.testing.expectEqual(0, rows.produced_rows);
                    var next_row: usize = 0;
                    while (try rows.read(&band)) |row| {
                        try std.testing.expectEqual(x, row.x);
                        try std.testing.expectEqual(y + next_row, row.y);
                        try std.testing.expectEqualSlices(
                            Sample,
                            picture.expected[((y + next_row) * 3 + x) * 4 ..][0..plan.row_samples],
                            row.image.texels,
                        );
                        for (
                            band[plan.row_samples..],
                        ) |value| try std.testing.expectEqual(guard, value);
                        next_row += 1;
                    }
                    try std.testing.expectEqual(height, next_row);
                    for (
                        reconstruction[plan.reconstruction_samples..],
                    ) |value| try std.testing.expectEqual(guard, value);
                    const actual_work = rows.workUnits();
                    var limited: Options = .{};
                    limited.limits.maximum_scratch_bytes = 0;
                    limited.limits.maximum_pixels = plan.pixels;
                    limited.limits.maximum_output_bytes = plan.output_bytes;
                    limited.limits.maximum_work_units = actual_work;
                    var exact = try RowReader(
                        Sample,
                    ).init(picture.source, rectangle, storage, &reconstruction, limited);
                    while (try exact.read(&band)) |_| {}
                    try std.testing.expectEqual(actual_work, exact.workUnits());
                    rows.cancel();
                    try std.testing.expectError(error.RowReaderCanceled, rows.read(&band));
                    rows.reset();
                    try std.testing.expectEqual(0, rows.produced_rows);
                    const restarted = (try rows.read(&band)).?;
                    try std.testing.expectEqual(x, restarted.x);
                    try std.testing.expectEqual(y, restarted.y);
                };
            };
        }
    }
}

test "PNG row reader preserves destination on unselected palette failure" {
    const fixtures = raster_fixtures;
    const allocator = std.testing.allocator;
    const workspace = try deflate.decode.Workspace.create(allocator);
    defer workspace.destroy(allocator);
    const history = try allocator.alloc(u8, raster.history_bytes);
    defer allocator.free(history);
    inline for (.{ u8, u16 }) |Sample| {
        const guard: Sample = if (Sample == u8) 0xa5 else 0xa5a5;
        var packed_rows: [8]u8 = undefined;
        var conversion: [12]Sample = undefined;
        var destination: [7]Sample = @splat(guard);
        const storage: Storage(
            Sample,
        ) = .{
            .workspace = workspace,
            .history = history,
            .packed_rows = &packed_rows,
            .conversion_row = &conversion,
        };
        const rectangle: ImageRegion = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
        var rows = try RowReader(
            Sample,
        ).init(
            fixtures.invalid_palette_png,
            rectangle,
            storage,
            &.{},
            .{ .palette_index_policy = .reject },
        );
        const first = (try rows.read(&destination)).?;
        const expected: [4]Sample = if (Sample == u8) .{
            1, 2, 3, 17,
        } else .{ 257, 514, 771, 4369 };
        try std.testing.expectEqualSlices(Sample, &expected, first.image.texels);
        @memset(&destination, guard);
        try std.testing.expectError(error.InvalidPng, rows.read(&destination));
        try std.testing.expectError(error.InvalidPng, rows.read(&destination));
        for (destination) |value| try std.testing.expectEqual(guard, value);
        rows.reset();
        try std.testing.expectEqual(0, (try rows.read(&destination)).?.y);
    }
}

test "PNG row palette recovery survives byte word row reset" {
    const fixtures = palette_fixtures;
    const allocator = std.testing.allocator;
    const workspace = try deflate.decode.Workspace.create(allocator);
    defer workspace.destroy(allocator);
    const history = try allocator.alloc(u8, raster.history_bytes);
    defer allocator.free(history);
    const rectangle: ImageRegion = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
    inline for (.{ u8, u16 }) |Sample| {
        const guard: Sample = if (Sample == u8) 0xa5 else 0xa5a5;
        const expected: []const Sample = if (Sample == u8) &.{
            13, 29, 47, 17,
        } else &.{ 3341, 7453, 12079, 4369 };
        var packed_rows: [39]u8 = @splat(0xa5);
        var conversion: [71]Sample = @splat(guard);
        var reconstruction: [7]Sample = @splat(guard);
        const storage: Storage(
            Sample,
        ) = .{
            .workspace = workspace,
            .history = history,
            .packed_rows = &packed_rows,
            .conversion_row = &conversion,
        };
        for (fixtures.sources) |wire| {
            var output: [7]Sample = @splat(guard);
            var rows = try RowReader(
                Sample,
            ).init(
                wire,
                rectangle,
                storage,
                &reconstruction,
                .{ .palette_index_policy = .opaque_black },
            );
            for (0..2) |_| {
                @memset(&output, guard);
                const row = (try rows.read(output[1..])).?;
                try std.testing.expectEqualSlices(Sample, expected, row.image.texels);
                try std.testing.expectEqual(null, try rows.read(output[1..]));
                try std.testing.expectEqual(guard, output[0]);
                for (output[5..]) |value| try std.testing.expectEqual(guard, value);
                rows.reset();
            }
            for (packed_rows[36..]) |value|
                try std.testing.expectEqual(0xa5, value);
            for (conversion[68..]) |value|
                try std.testing.expectEqual(guard, value);
            for (reconstruction[4..]) |value|
                try std.testing.expectEqual(guard, value);
        }
    }
}
