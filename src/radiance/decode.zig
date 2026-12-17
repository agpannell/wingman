//! Decodes complete Radiance pictures and rectangular regions into top-left floating-point rasters.
//! The encoded source supplies the layout and resource policy. Caller-buffer operations validate
//! all packets and selected values before publishing pixels. RowReader visits logical rows from an
//! opened source. StreamDecoder delivers the same rows from disposable fragments.

const std = @import("std");
const byte_ranges = @import("../common/byte_ranges.zig");
const ImageRegion = @import("../common/ImageRegion.zig");
const ColorDescription = @import("ColorDescription.zig");
const DecodedImage = @import("DecodedImage.zig");
const RasterSelection = @import("RasterSelection.zig");
const SampleConverter = @import("SampleConverter.zig");
const Source = @import("Source.zig");
const testing = std.testing;

pub const RowReader = @import("RowReader.zig");
pub const StreamDecoder = @import("StreamDecoder.zig");

/// Choose how to interpret the stored samples. By default, decoding keeps the original components
/// and any brightness adjustments. When requested, the decoder first converts values to linear
/// light, then removes corrections in the source channels and finally converts to the target color
/// space. The result's `color` describes the returned pixels.
pub const Options = struct {
    /// Which three components to return for each pixel.
    target: Target = .stored,
    /// How to interpret a non-unit producer GAMMA declaration.
    gamma: Gamma = .preserve,
    /// Whether to undo the file's cumulative exposure and channel multipliers.
    corrections: Corrections = .stored,
    /// Select `.sharp` to map the source white to the target white during conversion. The default
    /// `.none` leaves the source white unchanged in XYZ. XYZ uses equal-energy white for
    /// adaptation.
    white_adaptation: enum { none, sharp } = .none,

    /// Component basis selection.
    pub const Target = union(enum) {
        /// Preserve the stored RGB or XYZ basis.
        stored,
        /// Convert to CIE 1931 XYZ.
        xyz,
        /// Convert to RGB in the specified primaries and white point.
        rgb: ColorDescription.Primaries,
    };

    /// How the producer related stored values to linear light. Use a power only when you know the
    /// producer's convention. A missing GAMMA or a value of one means linear light.
    pub const Gamma = enum {
        /// Keep the expanded values. With a non-unit GAMMA, changing the basis or removing
        /// corrections returns `NonlinearSamples` until you choose a linear interpretation.
        preserve,
        /// Treat the stored values as linear even with a non-unit declaration.
        assume_linear,
        /// Raise each stored midpoint to the declared GAMMA.
        header_power,
        /// Raise each stored midpoint to the reciprocal of the declared GAMMA.
        reciprocal_header_power,
    };

    /// The exposure and channel correction policy, applied after linearization.
    pub const Corrections = enum {
        /// Keep exposure and color correction already applied to the stored image.
        stored,
        /// Divide each linear component by the product of EXPOSURE and its COLORCORR factor. The
        /// result uses radiometric units for RGB or photometric units for XYZ.
        original,
    };
};

/// Color interpretation and destination layout for caller-buffer decoding.
pub const IntoOptions = struct {
    /// Distance between row starts in pixels. Zero packs the output rows tightly.
    stride: usize = 0,
    /// Interpretation applied to the selected samples.
    interpretation: Options = .{},
};

/// Minimum slice lengths for a complete picture or crop. The destination holds floating-point
/// pixels. Scratch holds one row or column in the file's four-byte format.
pub const Requirements = struct {
    /// Number of `[3]f32` elements through the last visible pixel. Count the gaps between rows but
    /// no padding after the last row.
    destination_pixels: usize,
    /// Number of `[4]u8` elements for a full stored scanline, even when decoding a crop.
    scanline_pixels: usize,
};

/// Invalid geometry, storage size overflow, or an output or scratch budget refusal.
pub const RequirementsError = RasterSelection.Error || error{
    InvalidStride,
    OutputBudgetExceeded,
    ScratchBudgetExceeded,
};

/// Layout, workspace, interpretation, or packet failure.
pub const Error = RequirementsError || Source.ScanlinesError || Source.Scanlines.Error ||
    SampleConverter.PrepareError || SampleConverter.TransformError;

/// A decode failure or an insufficient destination.
pub const IntoError = Error || error{DestinationTooSmall};

/// A decode failure or an allocation failure.
pub const AllocError = Error || std.mem.Allocator.Error;

/// Checks geometry and storage limits without reading packets or preparing color conversion. Pass
/// null for the whole picture. Use the same region and stride when decoding. A stride of zero packs
/// the rows tightly. Otherwise, allow at least the selected width in pixels.
pub fn requirements(
    source: Source,
    region: ?ImageRegion,
    stride: usize,
) RequirementsError!Requirements {
    return (try OutputLayout.init(source, region, stride)).sizes;
}

/// Allocates a tightly packed image and temporary scanline storage. Scratch is released before
/// return. Release the result with the same allocator using DecodedImage.deinit.
pub fn alloc(
    allocator: std.mem.Allocator,
    source: Source,
    options: Options,
) AllocError!DecodedImage {
    return allocateImage(allocator, source, null, options);
}

/// Allocates only the returned image. Supply at least `source.header.layout.scanlineLength()`
/// scratch elements separate from the encoded bytes. You can reuse scratch immediately after the
/// call. Release the image with the same allocator using `DecodedImage.deinit`.
pub fn allocWithScratch(
    allocator: std.mem.Allocator,
    source: Source,
    scratch: [][4]u8,
    options: Options,
) AllocError!DecodedImage {
    return allocateImage(allocator, source, scratch, options);
}

/// Decodes the whole picture without allocating. The returned view borrows only `destination`. Keep
/// the full source, destination and scratch slices separate. Every error preserves the destination
/// but may change scratch. Success preserves row padding and spare capacity.
pub fn into(
    source: Source,
    destination: [][3]f32,
    scratch: [][4]u8,
    options: IntoOptions,
) IntoError!DecodedImage.View {
    return decodeInto(source, null, destination, scratch, options);
}

/// Decodes a rectangle measured from the top left, regardless of file order. The returned view
/// starts at the first selected pixel and borrows only `destination`. Keep all three slices
/// separate, including unused capacity. The decoder checks every packet but converts only the
/// selected pixels. Failure preserves the destination and can change scratch. Success leaves row
/// padding and spare capacity untouched.
pub fn regionInto(
    source: Source,
    region: ImageRegion,
    destination: [][3]f32,
    scratch: [][4]u8,
    options: IntoOptions,
) IntoError!DecodedImage.View {
    return decodeInto(source, region, destination, scratch, options);
}

fn allocateImage(
    allocator: std.mem.Allocator,
    source: Source,
    supplied_scratch: ?[][4]u8,
    options: Options,
) AllocError!DecodedImage {
    const output = try OutputLayout.init(source, null, 0);
    const converter = try SampleConverter.prepare(source.header, options);
    try admitWork(source, output.selection.pixel_count, false, converter.transform != null);
    const supplied_scanlines = if (supplied_scratch) |scratch| try source.scanlines(
        scratch,
    ) else null;

    // Allocate the result first so a stack-like allocator can reclaim scratch on success.
    const pixels = try allocator.alloc([3]f32, output.sizes.destination_pixels);
    errdefer allocator.free(pixels);
    const scratch = supplied_scratch orelse try allocator.alloc(
        [4]u8,
        output.sizes.scanline_pixels,
    );
    defer if (supplied_scratch == null) allocator.free(scratch);

    try checkDestination(source, pixels, scratch);
    var scanlines = supplied_scanlines orelse try source.scanlines(scratch);
    try rasterize(&scanlines, output, &converter, pixels);
    return .{
        .width = output.selection.region.width,
        .height = output.selection.region.height,
        .pixels = pixels,
        .color = converter.color,
    };
}

fn decodeInto(
    source: Source,
    region: ?ImageRegion,
    destination: [][3]f32,
    scratch: [][4]u8,
    options: IntoOptions,
) IntoError!DecodedImage.View {
    const output = try OutputLayout.init(source, region, options.stride);
    if (destination.len < output.sizes.destination_pixels) return error.DestinationTooSmall;
    const converter = try SampleConverter.prepare(source.header, options.interpretation);
    try admitWork(source, output.selection.pixel_count, true, converter.transform != null);
    try checkDestination(source, destination, scratch);

    var scanlines = try source.scanlines(scratch);
    // Check the whole picture before touching caller pixels. Starting both passes from the same
    // iterator state lets us reuse one scanline instead of staging a second image.
    var replay = scanlines;
    try rasterize(&scanlines, output, &converter, null);
    const pixels = destination[0..output.sizes.destination_pixels];
    rasterize(&replay, output, &converter, pixels) catch unreachable;
    return .{
        .width = output.selection.region.width,
        .height = output.selection.region.height,
        .stride = output.stride,
        .pixels = pixels,
        .color = converter.color,
    };
}

fn checkDestination(
    source: Source,
    output: [][3]f32,
    scratch: [][4]u8,
) error{OverlappingStorage}!void {
    const bytes = std.mem.sliceAsBytes(output);
    if (byte_ranges.overlaps(
        bytes,
        source.bytes,
    ) or byte_ranges.overlaps(bytes, std.mem.sliceAsBytes(scratch))) {
        return error.OverlappingStorage;
    }
}

fn admitWork(
    source: Source,
    selected: usize,
    transactional: bool,
    transformed: bool,
) error{WorkBudgetExceeded}!void {
    const header_bytes = source.header.pixel_data_offset;
    // Each raw pass charges the entire packet span and every reconstructed word. Native validation
    // skips conversion because every stored midpoint fits finite binary32.
    const packet_work = @as(
        u128,
        source.bytes.len - header_bytes,
    ) + source.header.layout.pixelCount();
    const raster_passes: u128 = if (transactional) 2 else 1;
    const conversion_passes: u128 = if (transactional and transformed) 2 else 1;
    const work = header_bytes + raster_passes * packet_work + conversion_passes * selected;
    if (work > source.limits.maximum_work_units) return error.WorkBudgetExceeded;
}

const OutputLayout = struct {
    selection: RasterSelection,
    stride: usize,
    sizes: Requirements,

    fn init(
        source: Source,
        region: ?ImageRegion,
        requested_stride: usize,
    ) RequirementsError!OutputLayout {
        const selection: RasterSelection = try .init(source.header.layout, region, source.limits);
        const width = selection.region.width;
        const stride = if (requested_stride == 0) width else requested_stride;
        if (stride < width) return error.InvalidStride;

        const earlier_rows = try multiply(stride, selection.region.height - 1);
        const span = std.math.add(usize, earlier_rows, width) catch return error.SizeOverflow;
        if (try multiply(span, @sizeOf([3]f32)) > source.limits.maximum_decoded_bytes) {
            return error.OutputBudgetExceeded;
        }
        const scanline_pixels = selection.layout.scanlineLength();
        if (try multiply(scanline_pixels, @sizeOf([4]u8)) > source.limits.maximum_scratch_bytes) {
            return error.ScratchBudgetExceeded;
        }
        return .{
            .selection = selection,
            .stride = stride,
            .sizes = .{ .destination_pixels = span, .scanline_pixels = scanline_pixels },
        };
    }

    fn multiply(a: usize, b: usize) error{SizeOverflow}!usize {
        return std.math.mul(usize, a, b) catch error.SizeOverflow;
    }
};

fn rasterize(
    scanlines: *Source.Scanlines,
    output: OutputLayout,
    converter: *const SampleConverter,
    destination: ?[][3]f32,
) Error!void {
    const rows = output.selection.layout.order.scanlines == .rows;
    const step: usize = if (rows) 1 else output.stride;
    while (try scanlines.next()) |scanline| {
        const span = output.selection.select(scanline.index, scanline.pixels) orelse continue;
        if (destination) |pixels| {
            const offset = if (rows) span.index * output.stride else span.index;
            try converter.writeSpan(span.words, pixels[offset..], step, span.reversed);
        } else if (converter.transform) |*transform| {
            for (span.words) |word| _ = try transform.apply(word);
        }
    }
}

test {
    _ = RowReader;
    _ = StreamDecoder;
}

test alloc {
    const header = "FORMAT=32-bit_rle_xyze\nGAMMA=2\n\n-Y 1 +X 1\n";
    var bytes = (header ++ [_]u8{ 128, 64, 32, 129 }).*;
    const source = try Source.open(&bytes, .{});
    var image = try alloc(testing.allocator, source, .{});
    defer image.deinit(testing.allocator);

    @memset(&bytes, 0);
    const view = image.view();
    try testing.expectEqual(.xyz, view.color.basis);
    try testing.expectEqual(.stored, view.color.units);
    try testing.expectEqual(2, view.color.transfer.producer_gamma);
    const expected = [3]f32{ 128.5 / 128.0, 64.5 / 128.0, 32.5 / 128.0 };
    try testing.expectEqualSlices([3]f32, &.{expected}, view.row(0).?);
    try testing.expect(view.row(1) == null);
}

test "owned and padded region output agree across all eight file orders" {
    const Case = struct { resolution: []const u8, file_order: [6]u8 };
    const cases = [_]Case{
        .{ .resolution = "-Y 2 +X 3\n", .file_order = .{ 0, 1, 2, 3, 4, 5 } },
        .{ .resolution = "-Y 2 -X 3\n", .file_order = .{ 2, 1, 0, 5, 4, 3 } },
        .{ .resolution = "+Y 2 +X 3\n", .file_order = .{ 3, 4, 5, 0, 1, 2 } },
        .{ .resolution = "+Y 2 -X 3\n", .file_order = .{ 5, 4, 3, 2, 1, 0 } },
        .{ .resolution = "+X 3 -Y 2\n", .file_order = .{ 0, 3, 1, 4, 2, 5 } },
        .{ .resolution = "-X 3 -Y 2\n", .file_order = .{ 2, 5, 1, 4, 0, 3 } },
        .{ .resolution = "+X 3 +Y 2\n", .file_order = .{ 3, 0, 4, 1, 5, 2 } },
        .{ .resolution = "-X 3 +Y 2\n", .file_order = .{ 5, 2, 4, 1, 3, 0 } },
    };
    const guard: [3]f32 = .{ -4, -5, -6 };
    const region: ImageRegion = .{ .x = 1, .y = 0, .width = 2, .height = 2 };
    var expected: [6][3]f32 = undefined;
    for (&expected, 0..) |*pixel, index| {
        pixel.* = .{ (128.5 + @as(f32, @floatFromInt(index))) / 128, 32.5 / 128.0, 16.5 / 128.0 };
    }
    for (cases) |case| {
        var bytes: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&bytes);
        try writer.writeAll("FORMAT=32-bit_rle_rgbe\n\n");
        try writer.writeAll(case.resolution);
        for (case.file_order) |label|
            try writer.writeAll(&.{ 128 + label, 32, 16, 129 });
        const source = try Source.open(writer.buffered(), .{});
        var scratch: [3][4]u8 = undefined;
        var image = try allocWithScratch(testing.allocator, source, &scratch, .{});
        defer image.deinit(testing.allocator);
        try testing.expectEqualSlices([3]f32, &expected, image.pixels);
        try testing.expectEqual([2]f64{ 0.64, 0.33 }, image.color.basis.rgb.red);

        const sizes = try requirements(source, region, 3);
        try testing.expectEqual(5, sizes.destination_pixels);
        try testing.expectEqual(source.header.layout.scanlineLength(), sizes.scanline_pixels);
        var destination: [7][3]f32 = @splat(guard);
        const view = try regionInto(source, region, &destination, &scratch, .{ .stride = 3 });
        try testing.expectEqual(5, view.pixels.len);
        try testing.expectEqualSlices([3]f32, expected[1..3], view.row(0).?);
        try testing.expectEqualSlices([3]f32, expected[4..6], view.row(1).?);
        try testing.expectEqual(guard, destination[2]);
        try testing.expectEqual(guard, destination[5]);
        try testing.expectEqual(guard, destination[6]);
    }
}

test "transaction checks every packet and only selected values before publishing" {
    const header = "FORMAT=32-bit_rle_rgbe\nEXPOSURE=0.25\n\n-Y 1 +X 2\n";
    const first = [_]u8{ 128, 64, 32, 129 };
    const large = [_]u8{ 255, 0, 0, 255 };
    const bytes = header ++ first ++ large;
    const source = try Source.open(bytes, .{});
    const guard: [3]f32 = .{ -1, -2, -3 };
    const guards: [3][3]f32 = @splat(guard);
    var output = guards;
    var scratch: [2][4]u8 = undefined;
    const options: IntoOptions = .{ .interpretation = .{ .corrections = .original } };
    try testing.expectError(error.SampleOutOfRange, into(source, &output, &scratch, options));
    try testing.expectEqual(guards, output);
    try testing.expectError(
        error.SampleOutOfRange,
        alloc(testing.allocator, source, options.interpretation),
    );

    const region: ImageRegion = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
    const selection = try regionInto(source, region, &output, &scratch, options);
    try testing.expectEqual([3]f32{ 128.5 / 32.0, 64.5 / 32.0, 32.5 / 32.0 }, selection.pixels[0]);
    try testing.expectEqual(.radiometric, selection.color.units);
    try testing.expectEqual(guard, output[1]);
    try testing.expectEqual(guard, output[2]);

    output = guards;
    const bad = try Source.open(header ++ first ++ [_]u8{ 1, 1, 1, 2 }, .{});
    try testing.expectError(
        error.InvalidPacket,
        regionInto(bad, region, &output, &scratch, options),
    );
    const truncated = try Source.open(header ++ first, .{});
    try testing.expectError(
        error.TruncatedPixels,
        regionInto(truncated, region, &output, &scratch, .{}),
    );
    const trailing = try Source.open(bytes ++ [_]u8{0}, .{});
    try testing.expectError(error.TrailingData, into(trailing, &output, &scratch, .{}));
    try testing.expectEqual(guards, output);
}

test "requirements and work limits cover padding, scratch and both passes" {
    const header = "FORMAT=32-bit_rle_rgbe\nEXPOSURE=2\n\n-Y 2 +X 1\n";
    const wire = header ++ [_]u8{ 128, 16, 32, 129, 144, 128, 64, 130 };
    const crop: ImageRegion = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
    const pixel_budget = try Source.open(wire, .{ .limits = .{ .maximum_pixels = 1 } });
    try testing.expectError(error.PixelBudgetExceeded, requirements(pixel_budget, null, 0));
    try testing.expectEqual(1, (try requirements(pixel_budget, crop, 0)).destination_pixels);
    const byte_budget = try Source.open(wire, .{ .limits = .{ .maximum_decoded_bytes = 35 } });
    try testing.expectError(error.OutputBudgetExceeded, requirements(byte_budget, null, 2));
    try testing.expectEqual(2, (try requirements(byte_budget, null, 1)).destination_pixels);
    try testing.expectError(
        error.SizeOverflow,
        requirements(byte_budget, null, std.math.maxInt(usize)),
    );
    const scratch_budget = try Source.open(wire, .{ .limits = .{ .maximum_scratch_bytes = 3 } });
    try testing.expectError(error.ScratchBudgetExceeded, requirements(scratch_budget, null, 0));
    try testing.expectError(
        error.InvalidRegion,
        requirements(byte_budget, .{ .x = 1, .y = 0, .width = 1, .height = 2 }, 0),
    );

    var scratch: [1][4]u8 = undefined;
    var destination: [2][3]f32 = @splat(.{ -1, -2, -3 });
    const native_work = header.len + 2 * (8 + 2) + 2;
    const exact = try Source.open(wire, .{ .limits = .{ .maximum_work_units = native_work } });
    const short = try Source.open(wire, .{ .limits = .{ .maximum_work_units = native_work - 1 } });
    const original = destination;
    try testing.expectError(error.WorkBudgetExceeded, into(short, &destination, &scratch, .{}));
    const correction: IntoOptions = .{ .interpretation = .{ .corrections = .original } };
    try testing.expectError(
        error.WorkBudgetExceeded,
        into(exact, &destination, &scratch, correction),
    );
    try testing.expectEqual(original, destination);
    _ = try into(exact, &destination, &scratch, .{});
    const sufficient = try Source.open(
        wire,
        .{ .limits = .{ .maximum_work_units = native_work + 2 } },
    );
    _ = try into(sufficient, &destination, &scratch, correction);
}

test "workspace and destination overlap include offered spare capacity" {
    const wire = "FORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 2\n" ++ [_]u8{
        128, 16, 32, 129, 144, 128, 64, 130,
    };
    const source = try Source.open(wire, .{});
    var pixels: [4][3]f32 = @splat(.{ 11, 12, 13 });
    const original = pixels;
    const spare = std.mem.bytesAsSlice([4]u8, std.mem.sliceAsBytes(pixels[3..4]));
    try testing.expectError(error.OverlappingStorage, into(source, &pixels, spare, .{}));
    try testing.expectEqual(original, pixels);
    var scratch: [2][4]u8 = undefined;
    try testing.expectError(error.ScratchTooSmall, into(source, &pixels, scratch[0..1], .{}));
    try testing.expectError(error.DestinationTooSmall, into(source, pixels[0..1], &scratch, .{}));
    try testing.expectEqual(original, pixels);
    try testing.expectError(error.InvalidStride, requirements(source, null, 1));

    var shared: [120]u8 align(@alignOf(f32)) = @splat(0);
    @memcpy(shared[60..][0..wire.len], wire);
    const borrowed = try Source.open(shared[60..][0..wire.len], .{});
    const overlapping = std.mem.bytesAsSlice([3]f32, shared[0..84]);
    try testing.expectError(error.OverlappingStorage, into(borrowed, overlapping, &scratch, .{}));
    try testing.expectEqualSlices(u8, wire, borrowed.bytes);
}

test "owned failure releases both allocations and success retires scratch" {
    const wire = "FORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 2\n" ++ [_]u8{
        128, 16, 32, 129, 144, 128, 64, 130,
    };
    const source = try Source.open(wire, .{});
    try testing.checkAllAllocationFailures(testing.allocator, allocateForTest, .{source});
    var storage: [64]u8 align(@alignOf(f32)) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var image = try alloc(fixed.allocator(), source, .{});
    try testing.expectEqual(2 * @sizeOf([3]f32), fixed.end_index);
    image.deinit(fixed.allocator());
    try testing.expectEqual(0, fixed.end_index);
}

fn allocateForTest(allocator: std.mem.Allocator, source: Source) !void {
    var image = try alloc(allocator, source, .{});
    image.deinit(allocator);
}
