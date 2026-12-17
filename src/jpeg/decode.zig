//! Recovers pixels from JPEG pictures with up to four components. Sequential and progressive DCT
//! use 8- or 12-bit samples. Predictive coding uses 2–16 bits. Both support Huffman and arithmetic
//! coding. Hierarchical JPEG builds component planes over several frames.
//!
//! Native planes preserve the transmitted precision, sampling and polarity. RGBA uses the stored
//! picture grid, a selected color interpretation and opaque alpha.
//!
//! Open a `jpeg.Source` and keep its encoded bytes alive through the decode. The decoded samples
//! can outlive the source. Caller-buffer decodes write pixels and update reusable tables only after
//! verification. Apply orientation and color profile conversion separately.

const std = @import("std");
const color_conversion = @import("color_conversion.zig");
const byte_ranges = @import("../common/byte_ranges.zig");
const ImageRegion = @import("../common/ImageRegion.zig");
const CodingTables = @import("CodingTables.zig");
const DctScanDecoder = @import("DctScanDecoder.zig");
const encode = @import("encode.zig");
const FrameLayout = @import("FrameLayout.zig");
const ImageInput = @import("ImageInput.zig");
const PictureDecoder = @import("PictureDecoder.zig");
const RgbaBands = @import("RgbaBands.zig");
const RgbaDecoder = @import("RgbaDecoder.zig");
const RgbaRenderer = @import("RgbaRenderer.zig");
const Source = @import("Source.zig");
const testing = std.testing;

pub const Tables = CodingTables.Tables;
pub const Color = color_conversion.Model;
pub const Upsampling = RgbaRenderer.Upsampling;
pub const RowReader = @import("RowReader.zig");
pub const StreamDecoder = @import("StreamDecoder.zig");

/// Resource ceilings for decoding one picture. Source inspection has its own limits.
pub const Limits = struct {
    /// Maximum number of pixels on the complete stored image grid, including when decoding a crop.
    maximum_source_pixels: usize = 64 * 1024 * 1024,
    /// Maximum bytes addressed by a native image or RGBA raster, including padding between rows.
    maximum_output_bytes: usize = 512 * 1024 * 1024,
    /// Maximum bytes in one borrowed RGBA row from RowReader or StreamDecoder. The default fits a
    /// maximum-width RGBA16 row.
    maximum_row_bytes: usize = 512 * 1024,
    /// Maximum total bytes in live temporary allocations. Fixed-size stack state is separate.
    maximum_scratch_bytes: usize = 192 * 1024 * 1024,
    /// Maximum visits across scans and reference reconstruction. Each coded block or predictive
    /// sample counts on each pass through a scan, including padding and refinements. Each stored
    /// sample also counts once when a hierarchical frame initializes or corrects its reference.
    maximum_unit_visits: usize = 16 * 1024 * 1024,
};

/// Options shared by native-plane and RGBA decoding.
pub const Options = struct {
    /// Bounds on the source grid, decoded storage, temporary allocations and coded work.
    limits: Limits = .{},
    /// Supplies definitions omitted from an abbreviated JPEG and collects new ones. Leave null for
    /// a standalone picture. A successful whole-picture decode or `RowReader.initAlloc` updates the
    /// set on return. `StreamDecoder` waits for `.complete`. Keep the set exclusive and separate
    /// from input and output during decoding.
    tables: ?*Tables = null,
};

/// Decode bounds and interpretation for an RGBA result.
pub const RgbaOptions = struct {
    /// Limits and optional reusable coding tables.
    decode: Options = .{},
    /// Component interpretation. An explicit choice uses component order as declared.
    color: Color = .automatic,
    /// Sample positioning and interpolation on the stored picture grid. The default centers samples
    /// using each plane's logical extent.
    upsampling: Upsampling = .linear_extent,
    /// Rectangle in stored pixels before Exif orientation. Null selects the complete image. A crop
    /// reduces output storage, but the source pixel limit still covers the whole image.
    region: ?ImageRegion = null,
};

/// Failures while interpreting the picture or checking storage and resource limits.
/// `MissingJpegTable` means a referenced table was absent from both the picture and the supplied
/// definitions. For native output, `SamplePrecisionTooWide` means the sample type cannot hold the
/// stored precision. Use `u16` to keep every bit.
pub const Error = PictureDecoder.Error || RgbaRenderer.Error || ImageRegion.Error || error{
    SamplePrecisionTooWide,
    OutputBudgetExceeded,
    OverlappingStorage,
    InvalidStride,
};

/// A decode error or an allocation failure.
pub const AllocError = Error || std.mem.Allocator.Error;

/// A decode or allocation error, or a destination smaller than the requested layout.
pub const IntoError = AllocError || error{DestinationTooSmall};

/// Owned rows of red, green, blue and alpha channels, starting at the top left. White is 255 for
/// `u8` and 65535 for `u16`, regardless of the source precision. Rows and views borrow the same
/// pixels and reflect edits to them until `deinit`.
pub fn RgbaImage(comptime Channel: type) type {
    requireSample(Channel);
    return struct {
        const Self = @This();

        /// Width of the selected output in pixels.
        width: u16,
        /// Height of the selected output in pixels.
        height: u16,
        /// Tightly packed pixels in row order. Each alpha channel is fully opaque.
        pixels: [][4]Channel,

        /// Borrows a row by index within the selected output, or returns null outside it.
        pub fn row(self: Self, index: usize) ?[][4]Channel {
            if (index >= self.height) return null;
            return self.pixels[index * self.width ..][0..self.width];
        }

        /// Lends a read-only, tightly packed view. Keep the pixels alive while using it.
        pub fn view(self: Self) View {
            return .{
                .width = self.width,
                .height = self.height,
                .stride = self.width,
                .pixels = self.pixels,
            };
        }

        /// Releases the owned pixels with the original allocator after the last use of any view.
        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            allocator.free(self.pixels);
            self.* = .{ .width = 0, .height = 0, .pixels = &.{} };
        }

        /// A top-left RGBA raster or crop borrowing a live image or caller destination.
        pub const View = struct {
            /// Width of the selected output in pixels.
            width: u16,
            /// Height of the selected output in pixels.
            height: u16,
            /// Distance between row starts, in pixels.
            stride: usize,
            /// Borrowed span through the last visible pixel, including padding between rows.
            pixels: []const [4]Channel,

            /// Borrows one visible row. Returns null when index is outside the view.
            pub fn row(self: View, index: usize) ?[]const [4]Channel {
                if (index >= self.height) return null;
                return self.pixels[index * self.stride ..][0..self.width];
            }
        };
    };
}

/// One array of samples per component, all owned by this image. Values keep their original scale
/// and polarity. For example, twelve-bit grayscale white remains 4095 in a `u16`. Use each plane's
/// own dimensions when the JPEG stores fewer color samples than pixels.
pub fn NativeImage(comptime Sample: type) type {
    requireSample(Sample);
    return struct {
        const Self = @This();

        /// Stored picture width, before sample scaling or orientation.
        width: u16,
        /// Stored picture height, before sample scaling or orientation.
        height: u16,
        /// Bits of precision in each native code, from 2 through 16.
        precision: u8,
        /// Complete owning allocation. Use `plane` to obtain individual component views.
        storage: []Sample,
        /// Component views in frame order, with unused slots set to null.
        planes: [4]?Plane,

        /// One tightly packed component plane borrowing the image's owned sample storage.
        pub const Plane = struct {
            /// Component identifier, sampling factors and quantizer selector copied from the JPEG.
            component: Source.Component,
            /// Logical width in native samples.
            width: u16,
            /// Logical height in native rows.
            height: u16,
            /// Top-left samples in row order. Row stride equals width.
            samples: []const Sample,

            /// Borrows one native row, or returns null when `index` is outside the plane.
            pub fn row(self: Plane, index: usize) ?[]const Sample {
                if (index >= self.height) return null;
                return self.samples[index * self.width ..][0..self.width];
            }
        };

        /// Borrows a plane by its zero-based position in the frame, or returns null if absent. The
        /// first component can have identifier 1 and still be at index 0.
        pub fn plane(self: Self, index: usize) ?Plane {
            if (index >= self.planes.len) return null;
            return self.planes[index];
        }

        /// Frees all samples with the original allocator. Finish using planes and rows first.
        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            allocator.free(self.storage);
            self.* = .{
                .width = 0,
                .height = 0,
                .precision = 0,
                .storage = &.{},
                .planes = @splat(null),
            };
        }
    };
}

/// Decodes native planes without interpolation, channel scaling or color interpretation. Select
/// `u8` for input at up to eight bits or `u16` for any admitted precision. Point-transformed data
/// carries zeroes in the low bits discarded by the encoder. Free the returned image with the same
/// allocator via `NativeImage.deinit`.
pub fn nativeAlloc(
    comptime Sample: type,
    allocator: std.mem.Allocator,
    source: Source,
    options: Options,
) AllocError!NativeImage(Sample) {
    const layout = try FrameLayout.fromSource(source);
    if (@bitSizeOf(Sample) < layout.precision) return error.SamplePrecisionTooWide;
    try FrameLayout.checkPixelBudget(
        layout.width,
        layout.height,
        options.limits.maximum_source_pixels,
    );
    try checkTableOverlap(source.bytes, options.tables, &.{});
    const output_bytes = std.math.mul(
        usize,
        layout.native_samples,
        @sizeOf(Sample),
    ) catch return error.SizeOverflow;
    if (output_bytes > options.limits.maximum_output_bytes) return error.OutputBudgetExceeded;
    if (try layout.coefficientBytes() > options.limits.maximum_scratch_bytes)
        return error.ScratchBudgetExceeded;

    const storage = try allocator.alloc(Sample, layout.native_samples);
    errdefer allocator.free(storage);
    var tables: CodingTables = undefined;
    try PictureDecoder.readPlanes(Sample, allocator, source, layout, storage, options, 0, &tables);
    var image: NativeImage(
        Sample,
    ) = .{
        .width = source.header.width,
        .height = source.header.height,
        .precision = layout.precision,
        .storage = storage,
        .planes = @splat(null),
    };
    for (layout.components[0..layout.count], image.planes[0..layout.count]) |component, *plane| {
        plane.* = .{
            .component = component.declaration,
            .width = @intCast(component.width),
            .height = @intCast(component.height),
            .samples = component.samples(Sample, storage),
        };
    }
    if (options.tables) |retained| retained.* = tables.definitions;
    return image;
}

/// Allocates the selected tightly packed RGBA image and temporary decode storage. Use `u8` or `u16`
/// for a fully normalized channel range. Temporary storage is released before return. Free the
/// result with the same allocator via `RgbaImage.deinit`.
pub fn rgbaAlloc(
    comptime Channel: type,
    allocator: std.mem.Allocator,
    source: Source,
    options: RgbaOptions,
) AllocError!RgbaImage(Channel) {
    const plan = try RgbaDecoder.prepare(Channel, source, 0, options, .owned);
    try checkTableOverlap(source.bytes, options.decode.tables, &.{});
    const pixels = try allocator.alloc([4]Channel, plan.target.pixel_span);
    errdefer allocator.free(pixels);
    try plan.read(Channel, allocator, source, pixels, options.decode);
    return .{
        .width = @intCast(plan.target.region.width),
        .height = @intCast(plan.target.region.height),
        .pixels = pixels,
    };
}

/// Decodes into caller storage with `stride` pixels between row starts. Zero chooses the width.
/// Allow at least `(height - 1) * effective_stride + width` pixels for the selected region. Only
/// visible pixels are written. Padding and any unused suffix retain their content. The used span
/// must be disjoint from the encoded source and reusable tables. Failure preserves the destination
/// and tables. The scratch allocator supplies disjoint temporary storage. The returned view borrows
/// only the destination through its last visible pixel. Its `row` method skips the padding.
pub fn rgbaInto(
    comptime Channel: type,
    scratch_allocator: std.mem.Allocator,
    source: Source,
    destination: [][4]Channel,
    stride: usize,
    options: RgbaOptions,
) IntoError!RgbaImage(Channel).View {
    const plan = try RgbaDecoder.prepare(Channel, source, stride, options, .caller);
    if (destination.len < plan.target.pixel_span) return error.DestinationTooSmall;
    const output = destination[0..plan.target.pixel_span];
    const output_bytes = std.mem.sliceAsBytes(output);
    if (byte_ranges.overlaps(output_bytes, source.bytes)) return error.OverlappingStorage;
    try checkTableOverlap(source.bytes, options.decode.tables, output_bytes);
    try plan.read(Channel, scratch_allocator, source, output, options.decode);
    return plan.target.view(Channel, output);
}

/// Decodes one [preview](#wingman.jpeg.Source.Thumbnail) into an owned RGBA image. Choose `u8` or
/// `u16` channels. Any crop uses the preview's own coordinates. For uncompressed previews, leave
/// `color` at `.automatic` or select `.rgb`. Embedded JPEGs use the ordinary decoder. The result
/// can outlive the parent JPEG. Release it with `image.deinit(allocator)`.
pub fn thumbnailAlloc(
    comptime Channel: type,
    allocator: std.mem.Allocator,
    thumbnail: Source.Thumbnail,
    options: RgbaOptions,
) AllocError!RgbaImage(Channel) {
    if (thumbnail.storage == .jpeg) {
        try checkTableOverlap(thumbnail.parent_bytes, options.decode.tables, &.{});
        return rgbaAlloc(Channel, allocator, thumbnail.storage.jpeg, options);
    }
    try checkRawColor(options);
    const extent = thumbnail.size();
    const target = try RgbaDecoder.Target.prepare(Channel, extent.width, extent.height, 0, options);
    const output = try allocator.alloc([4]Channel, target.pixel_span);
    writeThumbnail(Channel, thumbnail, target, output);
    return .{
        .width = @intCast(target.region.width),
        .height = @intCast(target.region.height),
        .pixels = output,
    };
}

/// Writes a preview or a crop into caller storage. Measure `stride` in pixels, or pass zero for
/// tightly packed rows. Keep the output separate from the parent JPEG and reusable tables. Embedded
/// JPEGs can use temporary allocations. Uncompressed previews use the stored pixels.
///
/// The returned view borrows the destination through the last visible pixel. Success leaves row
/// padding and spare capacity unchanged. Failure leaves the whole destination unchanged.
pub fn thumbnailInto(
    comptime Channel: type,
    scratch_allocator: std.mem.Allocator,
    thumbnail: Source.Thumbnail,
    destination: [][4]Channel,
    stride: usize,
    options: RgbaOptions,
) IntoError!RgbaImage(Channel).View {
    const extent = thumbnail.size();
    const target = try RgbaDecoder.Target.prepare(
        Channel,
        extent.width,
        extent.height,
        stride,
        options,
    );
    if (destination.len < target.pixel_span) return error.DestinationTooSmall;
    const output = destination[0..target.pixel_span];
    const bytes = std.mem.sliceAsBytes(output);
    if (byte_ranges.overlaps(bytes, thumbnail.parent_bytes)) return error.OverlappingStorage;
    try checkTableOverlap(thumbnail.parent_bytes, options.decode.tables, bytes);
    if (thumbnail.storage == .jpeg) {
        return rgbaInto(
            Channel,
            scratch_allocator,
            thumbnail.storage.jpeg,
            output,
            stride,
            options,
        );
    }
    try checkRawColor(options);
    writeThumbnail(Channel, thumbnail, target, output);
    return target.view(Channel, output);
}

fn checkRawColor(options: RgbaOptions) Error!void {
    if (options.color != .automatic and options.color != .rgb) return error.UnsupportedColor;
}

fn writeThumbnail(
    comptime Channel: type,
    thumbnail: Source.Thumbnail,
    target: RgbaDecoder.Target,
    output: [][4]Channel,
) void {
    for (0..target.region.height) |row| {
        const destination = output[row * target.stride ..][0..target.region.width];
        for (destination, 0..) |*pixel, column| {
            const rgb = thumbnail.rgbAt(target.region.x + column, target.region.y + row).?;
            const factor = if (Channel == u8) 1 else 257;
            pixel.* = .{
                @as(Channel, rgb[0]) * factor,
                @as(Channel, rgb[1]) * factor,
                @as(Channel, rgb[2]) * factor,
                std.math.maxInt(Channel),
            };
        }
    }
}

fn requireSample(comptime Sample: type) void {
    if (Sample != u8 and Sample != u16) @compileError("JPEG sample storage must be u8 or u16");
}

fn checkTableOverlap(source_bytes: []const u8, retained: ?*Tables, output: []const u8) Error!void {
    if (retained) |tables| {
        const table_bytes = std.mem.asBytes(tables);
        if (byte_ranges.overlaps(
            table_bytes,
            source_bytes,
        ) or byte_ranges.overlaps(table_bytes, output)) return error.OverlappingStorage;
    }
}

// Authored one-block controls. A DC difference of +8 and zero AC reconstruct to midpoint +1.
const TestPicture = struct {
    const start = [_]u8{ 0xff, 0xd8 };
    const end = [_]u8{ 0xff, 0xd9 };
    const sequential_scan = scan(0, 63, 0);
    const dc = code(0, 4);
    const eob = code(0x10, 0);
    const huffman = segment(0xc4, &(dc ++ eob));
    // Canonical five-bit codes name their categories directly, including special category 16.
    const difference_codes = [_]u8{ 0, 0, 0, 0, 0, 17 } ++
        @as([11]u8, @splat(0)) ++
        [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    const predictive_tables = segment(0xc4, &difference_codes);
    const hierarchy_tables = quantizer(1) ++ segment(0xc4, &(difference_codes ++ eob));
    const tables = quantizer(1) ++ huffman;
    const abbreviated = start ++ frame(0xc0, 8, 1, 1) ++ sequential_scan ++ [_]u8{0x43} ++ end;
    const baseline = start ++ tables ++ abbreviated[2..].*;
    const four_blocks = start ++
        tables ++
        frame(0xc0, 8, 9, 9) ++
        sequential_scan ++
        [_]u8{ 0x41, 0x04, 0x10 } ++
        end;
    const deferred = start ++
        tables ++
        frame(0xc0, 8, 0, 9) ++
        segment(0xdd, &.{ 0, 1 }) ++
        sequential_scan ++
        [_]u8{ 0x43, 0xff, 0xff, 0xd0, 0x43 } ++
        segment(0xdc, &.{ 0, 1 }) ++
        end;

    fn segment(comptime marker: u8, comptime payload: []const u8) [payload.len + 4]u8 {
        var bytes: [payload.len + 4]u8 = undefined;
        bytes[0..2].* = .{ 0xff, marker };
        std.mem.writeInt(u16, bytes[2..4], payload.len + 2, .big);
        @memcpy(bytes[4..], payload);
        return bytes;
    }

    fn quantizer(comptime value: u8) [69]u8 {
        return segment(0xdb, &([_]u8{0} ++ @as([64]u8, @splat(value))));
    }

    fn code(comptime table: u8, comptime symbol: u8) [18]u8 {
        return [_]u8{ table, 1 } ++ @as([15]u8, @splat(0)) ++ [_]u8{symbol};
    }

    fn frame(
        comptime marker: u8,
        comptime precision: u8,
        comptime height: u16,
        comptime width: u16,
    ) [13]u8 {
        return segment(
            marker,
            &.{
                precision,
                @truncate(height >> 8),
                @truncate(height),
                @truncate(width >> 8),
                @truncate(width),
                1,
                1,
                0x11,
                0,
            },
        );
    }

    fn scan(comptime first: u8, comptime last: u8, comptime approximation: u8) [10]u8 {
        return segment(0xda, &.{ 1, 1, 0, first, last, approximation });
    }

    fn progressive(comptime refine_symbol: u8) [193]u8 {
        // The first DC and AC scans set coefficients to 16 and 32. Refinement puts one in each low
        // bit, giving the DC offset and horizontal cosine of the expected row.
        const headers = start ++ quantizer(1) ++ segment(0xc4, &(dc ++ code(0x10, 5)));
        const initial = frame(0xc2, 8, 1, 8) ++ scan(0, 0, 1) ++ [_]u8{0x47};
        const ac_first = scan(1, 1, 1) ++ [_]u8{0x43};
        const dc_refine = scan(0, 0, 0x10) ++ [_]u8{ 0xff, 0 };
        const ac_refine = segment(0xc4, &code(0x10, refine_symbol)) ++
            scan(1, 1, 0x10) ++
            [_]u8{0x7f};
        return headers ++ initial ++ ac_first ++ dc_refine ++ ac_refine ++ end;
    }
};

test {
    _ = RgbaBands;
}

test "all seven predictors round in the point-transformed sample domain" {
    const entropy = [_][]const u8{
        &.{ 0x20, 0x88, 0x1a, 0x11 },
        &.{ 0x20, 0x88, 0x1a, 0x1a },
        &.{ 0x20, 0x88, 0x1a, 0x23, 0xff, 0 },
        &.{ 0x20, 0x88, 0x1a, 0x07 },
        &.{ 0x20, 0x88, 0x1a, 0x0b },
        &.{ 0x20, 0x88, 0x1a, 0x13 },
        &.{ 0x20, 0x88, 0x1a, 0x1b },
    };
    const header = TestPicture.start ++
        TestPicture.predictive_tables ++
        TestPicture.frame(0xc3, 8, 2, 2);
    const expected = [_]u8{ 100, 94, 90, 84 };
    inline for (entropy, 1..) |data, selector| {
        // Reduced samples are 50, 47, 45, 42. The last three selectors must floor odd halves.
        const bytes = header ++
            TestPicture.scan(selector, 0, 1) ++
            data[0..data.len].* ++
            TestPicture.end;
        var result = try nativeAlloc(u8, testing.allocator, try Source.open(&bytes, .{}), .{});
        defer result.deinit(testing.allocator);
        try testing.expectEqualSlices(u8, &expected, result.plane(0).?.samples);
    }
}

test "predictive row restarts resume the midpoint and category sixteen wraps" {
    const allocator = testing.allocator;
    const interval = TestPicture.segment(0xdd, &.{ 0, 2 });
    const head = TestPicture.start ++
        TestPicture.predictive_tables ++
        TestPicture.frame(0xc3, 16, 2, 2) ++
        interval ++
        TestPicture.scan(4, 0, 0);
    const entropy = [_]u8{ 0x80, 0x3f, 0xff, 0xd0, 0, 0x7f };
    var wire = head ++ entropy ++ TestPicture.end;
    const source = try Source.open(&wire, .{});
    try testing.expectError(error.SamplePrecisionTooWide, nativeAlloc(u8, allocator, source, .{}));
    var image = try nativeAlloc(u16, allocator, source, .{});
    defer image.deinit(allocator);
    try testing.expectEqualSlices(u16, &.{ 0, 0, 32768, 32769 }, image.plane(0).?.samples);
    try expectFragmentRows(source, .{}, 0);

    wire[head.len + 3] = 0xd1;
    try testing.expectError(
        error.InvalidJpeg,
        nativeAlloc(u16, allocator, try Source.open(&wire, .{}), .{}),
    );
}

test "predictive RGBA expands the declared two-bit sample range" {
    const bytes = TestPicture.start ++
        TestPicture.predictive_tables ++
        TestPicture.frame(0xc3, 2, 1, 8) ++
        TestPicture.scan(1, 0, 0) ++
        [_]u8{ 0, 0, 0, 0, 0 } ++
        TestPicture.end;
    var image = try rgbaAlloc(u8, testing.allocator, try Source.open(&bytes, .{}), .{});
    defer image.deinit(testing.allocator);
    for (image.pixels) |pixel|
        try testing.expectEqual([4]u8{ 170, 170, 170, 255 }, pixel);
}

test "hierarchical predictive samples expand both axes before adding transformed differences" {
    const allocator = testing.allocator;
    const layout = TestPicture.frame(0xde, 8, 2, 4);
    const initial = TestPicture.frame(0xc3, 8, 1, 2) ++
        TestPicture.scan(1, 0, 0) ++
        [_]u8{ 0x38, 0x92, 0xd3 };
    const head = TestPicture.start ++ layout ++ TestPicture.predictive_tables ++ initial;
    const expansion = TestPicture.segment(0xdf, &.{0x11});
    const correction = TestPicture.frame(0xc7, 8, 2, 4) ++
        TestPicture.scan(0, 0, 1) ++
        [_]u8{ 0, 0xa1, 0x20, 0x0c, 0x21, 0x42, 0x7f };
    var wire = head ++ expansion ++ correction ++ TestPicture.end;
    const source = try Source.open(&wire, .{});
    const limits: Limits = .{ .maximum_unit_visits = 20 };
    var image = try nativeAlloc(u8, allocator, source, .{ .limits = limits });
    defer image.deinit(allocator);
    try testing.expectEqualSlices(
        u8,
        &.{ 10, 24, 26, 30, 12, 18, 34, 26 },
        image.plane(0).?.samples,
    );
    try expectFragmentRows(source, .{ .decode = .{ .limits = limits } }, 0);
    try testing.checkAllAllocationFailures(allocator, verifyHierarchyAllocation, .{source});

    // Resolve the same frame heights at their first scan boundaries instead of in the headers.
    const deferred = TestPicture.start ++
        TestPicture.frame(0xde, 8, 0, 4) ++
        TestPicture.predictive_tables ++
        initial[0..5].* ++
        [_]u8{ 0, 0 } ++
        initial[7..].* ++
        TestPicture.segment(0xdc, &.{ 0, 1 }) ++
        expansion ++
        correction[0..5].* ++
        [_]u8{ 0, 0 } ++
        correction[7..].* ++
        TestPicture.segment(0xdc, &.{ 0, 2 }) ++
        TestPicture.end;
    const deferred_source = try Source.open(&deferred, .{});
    var deferred_image = try nativeAlloc(u8, allocator, deferred_source, .{});
    defer deferred_image.deinit(allocator);
    try testing.expectEqualSlices(u8, image.storage, deferred_image.storage);
    try expectFragmentRows(deferred_source, .{}, 2);

    var output: [8][4]u8 = @splat(.{ 1, 2, 3, 4 });
    var tables: Tables = .{};
    const shortage: RgbaOptions = .{
        .decode = .{ .limits = .{ .maximum_unit_visits = 19 }, .tables = &tables },
    };
    try testing.expectError(
        error.WorkBudgetExceeded,
        rgbaInto(u8, allocator, source, &output, 0, shortage),
    );
    try testing.expectEqual(@as([8][4]u8, @splat(.{ 1, 2, 3, 4 })), output);
    try testing.expectEqualDeep(Tables{}, tables);

    wire[head.len + expansion.len - 1] = 0;
    try testing.expectError(
        error.InvalidJpeg,
        nativeAlloc(u8, allocator, try Source.open(&wire, .{}), .{}),
    );
}

fn verifyHierarchyAllocation(allocator: std.mem.Allocator, source: Source) !void {
    const guard = [4]u8{ 1, 2, 3, 4 };
    var output: [8][4]u8 = @splat(guard);
    var tables: Tables = .{};
    _ = rgbaInto(
        u8,
        allocator,
        source,
        &output,
        0,
        .{ .decode = .{ .tables = &tables } },
    ) catch |err| {
        try testing.expectEqual(@as([8][4]u8, @splat(guard)), output);
        try testing.expectEqualDeep(Tables{}, tables);
        return err;
    };
    try testing.expectEqual([4]u8{ 10, 10, 10, 255 }, output[0]);
    try testing.expect(tables.dc[0] != null);
}

test "hierarchical DCT defers clipping and decodes differential DC directly" {
    const layout = TestPicture.frame(0xde, 8, 1, 16);
    // Both initial blocks reconstruct -12. The corrections are independently +20 and +40.
    const initial = TestPicture.frame(0xc0, 8, 1, 16) ++
        TestPicture.sequential_scan ++
        [_]u8{ 0x5b, 0x9f, 1 };
    const head = TestPicture.start ++ layout ++ TestPicture.hierarchy_tables ++ initial;
    const sequential = TestPicture.frame(0xc5, 8, 1, 16) ++
        TestPicture.sequential_scan ++
        [_]u8{ 0x45, 1, 0x34, 7 };
    const progressive = TestPicture.frame(0xc6, 8, 1, 16) ++
        TestPicture.scan(0, 0, 0) ++
        [_]u8{ 0x45, 2, 0x68, 0x1f };
    inline for (.{ sequential, progressive }) |correction| {
        const wire = head ++ correction ++ TestPicture.end;
        const source = try Source.open(&wire, .{});
        var image = try nativeAlloc(u8, testing.allocator, source, .{});
        defer image.deinit(testing.allocator);
        try testing.expectEqualSlices(
            u8,
            &(@as([8]u8, @splat(8)) ++ @as([8]u8, @splat(28))),
            image.plane(0).?.samples,
        );
        try expectFragmentRows(source, .{}, 0);
    }
}

fn expectFragmentRows(source: Source, options: RgbaOptions, height_capacity: u16) !void {
    const allocator = testing.allocator;
    var image = try rgbaAlloc(u16, allocator, source, options);
    defer image.deinit(allocator);
    var stream: StreamDecoder = .{};
    defer stream.deinit(allocator);
    try stream.reset(
        allocator,
        .{ .format = .rgba16, .rgba = options, .height_capacity = height_capacity },
    );
    var row: usize = 0;
    for (source.bytes) |byte| {
        var fragment = [1]u8{byte};
        const progress = try stream.step(allocator, .{ .bytes = &fragment });
        fragment[0] = 0xa5;
        try testing.expectEqual(1, progress.consumed);
        if (progress.event == .row) {
            try testing.expectEqualSlices(
                [4]u16,
                image.row(row).?,
                progress.event.row.pixels.rgba16,
            );
            row += 1;
        } else try testing.expectEqual(.need_input, std.meta.activeTag(progress.event));
    }
    while (true) {
        const progress = try stream.step(allocator, .{ .final = true });
        if (progress.event == .complete) break;
        try testing.expectEqualSlices([4]u16, image.row(row).?, progress.event.row.pixels.rgba16);
        row += 1;
    }
    try testing.expectEqual(image.height, row);
    try testing.expectEqual(source.header, stream.header().?);
}

test "arithmetic predictive intervals can end with only a restart or DNL marker" {
    const initial = TestPicture.segment(0xdd, &.{ 0, 1 }) ++
        TestPicture.frame(0xcb, 16, 0, 1) ++
        TestPicture.scan(1, 0, 0) ++
        [_]u8{ 0xff, 0xd0 } ++
        TestPicture.segment(0xdc, &.{ 0, 2 });
    const wire = TestPicture.start ++ initial ++ TestPicture.end;
    const source = try Source.open(&wire, .{});
    const allocator = testing.allocator;
    var native = try nativeAlloc(u16, allocator, source, .{});
    defer native.deinit(allocator);
    try testing.expectEqualSlices(u16, &.{ 32768, 32768 }, native.storage);
    try expectFragmentRows(source, .{}, 9);
    try testing.expectError(
        error.ScratchBudgetExceeded,
        nativeAlloc(u16, allocator, source, .{ .limits = .{ .maximum_scratch_bytes = 1 } }),
    );

    var wrong_restart = wire;
    const marker = std.mem.indexOf(u8, &wire, &.{ 0xff, 0xd0 }).?;
    wrong_restart[marker + 1] = 0xd1;
    try testing.expectError(
        error.InvalidJpeg,
        nativeAlloc(u16, allocator, try Source.open(&wrong_restart, .{}), .{}),
    );

    // The final frame adds zero without another midpoint prediction.
    const correction = TestPicture.frame(0xcf, 16, 2, 1) ++
        TestPicture.scan(0, 0, 0) ++
        [_]u8{ 0xff, 0xd0 };
    const hierarchy = TestPicture.start ++
        TestPicture.frame(0xde, 16, 2, 1) ++
        initial ++
        correction ++
        TestPicture.end;
    const hierarchical = try Source.open(&hierarchy, .{});
    var result = try nativeAlloc(u16, allocator, hierarchical, .{});
    defer result.deinit(allocator);
    try testing.expectEqualSlices(u16, native.storage, result.storage);
    try expectFragmentRows(hierarchical, .{}, 9);
}

test "hierarchies share the frame entropy rule across complete and fragmented input" {
    const prefix = TestPicture.start ++ TestPicture.frame(0xde, 8, 1, 1) ++ TestPicture.tables;
    const extended = TestPicture.frame(0xc1, 8, 1, 1) ++ TestPicture.sequential_scan ++ [_]u8{0x43};
    const correction = TestPicture.frame(0xcf, 8, 1, 1) ++ TestPicture.scan(0, 0, 0);
    var picture = prefix ++ extended ++ correction ++ TestPicture.end;
    try testing.expectError(error.InvalidJpeg, Source.open(&picture, .{}));

    const allocator = testing.allocator;
    var stream: StreamDecoder = .{};
    defer stream.deinit(allocator);
    try stream.reset(allocator, .{});
    try testing.expectError(
        error.InvalidJpeg,
        stream.step(allocator, .{ .bytes = &picture, .final = true }),
    );

    // Annex J allows an initial baseline frame with an arithmetic differential frame.
    picture[prefix.len + 1] = 0xc0;
    const source = try Source.open(&picture, .{});
    try expectFragmentRows(source, .{}, 0);
    var image = try nativeAlloc(u8, allocator, source, .{});
    defer image.deinit(allocator);
    try testing.expectEqualSlices(u8, &.{129}, image.storage);
}

test rgbaAlloc {
    const source = try Source.open(&TestPicture.baseline, .{});
    var image = try rgbaAlloc(u8, testing.allocator, source, .{});
    defer image.deinit(testing.allocator);
    try testing.expectEqual(1, image.width);
    try testing.expectEqual(1, image.height);
    try testing.expectEqual([4]u8{ 129, 129, 129, 255 }, image.row(0).?[0]);
    try testing.expectEqual(null, image.row(1));
}

test nativeAlloc {
    const quantizers: [64][2]u8 = @splat(.{ 0, 1 });
    const wide = [_]u8{0x10} ++ @as([128]u8, @bitCast(quantizers));
    const tables = TestPicture.segment(0xdb, &wide) ++ TestPicture.huffman;
    const header = TestPicture.frame(0xc1, 12, 1, 1);
    const wire = TestPicture.start ++
        tables ++
        header ++
        TestPicture.sequential_scan ++
        [_]u8{0x43} ++
        TestPicture.end;
    const source = try Source.open(&wire, .{});
    try testing.expectError(
        error.SamplePrecisionTooWide,
        nativeAlloc(u8, testing.allocator, source, .{}),
    );
    var image = try nativeAlloc(u16, testing.allocator, source, .{});
    defer image.deinit(testing.allocator);
    try testing.expectEqual(12, image.precision);
    try testing.expectEqualSlices(u16, &.{2049}, image.plane(0).?.row(0).?);
    try testing.expectEqual(null, image.plane(1));
    var rgba = try rgbaAlloc(u16, testing.allocator, source, .{});
    defer rgba.deinit(testing.allocator);
    const channel = (2049 * 65535 + 2047) / 4095;
    try testing.expectEqual([4]u16{ channel, channel, channel, 65535 }, rgba.pixels[0]);
}

test "progressive DC and AC refinements combine with the first scans" {
    const bytes = TestPicture.progressive(0);
    const source = try Source.open(&bytes, .{});
    const limits: Limits = .{ .maximum_unit_visits = 4, .maximum_scratch_bytes = 128 };
    var image = try nativeAlloc(u8, testing.allocator, source, .{ .limits = limits });
    defer image.deinit(testing.allocator);
    try testing.expectEqualSlices(
        u8,
        &.{ 136, 135, 133, 131, 129, 127, 125, 124 },
        image.plane(0).?.samples,
    );
    try testing.expectError(
        error.WorkBudgetExceeded,
        nativeAlloc(u8, testing.allocator, source, .{ .limits = .{ .maximum_unit_visits = 3 } }),
    );
    try testing.expectError(
        error.ScratchBudgetExceeded,
        nativeAlloc(
            u8,
            testing.allocator,
            source,
            .{ .limits = .{ .maximum_scratch_bytes = 127 } },
        ),
    );
    const short_zrl = try Source.open(&TestPicture.progressive(0xf0), .{});
    try testing.expectError(error.InvalidJpeg, nativeAlloc(u8, testing.allocator, short_zrl, .{}));
}

test "restart prediction and deferred height control the coded block count" {
    const header = TestPicture.frame(0xc0, 8, 0, 9);
    const restart_interval = TestPicture.segment(0xdd, &.{ 0, 1 });
    const scan_record = TestPicture.sequential_scan ++ [_]u8{ 0x43, 0xff, 0xd0, 0x43 };
    const head = TestPicture.start ++ TestPicture.tables ++ header ++ restart_interval;
    const dnl = TestPicture.segment(0xdc, &.{ 0, 1 });
    var wire = head ++ scan_record ++ dnl ++ TestPicture.end;
    const source = try Source.open(&wire, .{});
    var image = try nativeAlloc(u8, testing.allocator, source, .{});
    defer image.deinit(testing.allocator);
    try testing.expectEqual(9, image.plane(0).?.width);
    try testing.expectEqualSlices(u8, &@as([9]u8, @splat(129)), image.plane(0).?.samples);

    wire[head.len + TestPicture.sequential_scan.len + 2] = 0xd1;
    const wrong_restart = try Source.open(&wire, .{});
    try testing.expectError(
        error.InvalidJpeg,
        nativeAlloc(u8, testing.allocator, wrong_restart, .{}),
    );
    wire[head.len + TestPicture.sequential_scan.len + 2] = 0xd0;
    wire[head.len + scan_record.len + dnl.len - 1] = 9;
    const wrong_height = try Source.open(&wire, .{});
    try testing.expectError(
        error.InvalidJpeg,
        nativeAlloc(u8, testing.allocator, wrong_height, .{}),
    );
}

test rgbaInto {
    const allocator = testing.allocator;
    const abbreviated = try Source.open(&TestPicture.abbreviated, .{});
    const complete = try Source.open(&TestPicture.baseline, .{});
    var retained: Tables = .{};
    const options: RgbaOptions = .{ .decode = .{ .tables = &retained } };
    const guard = [4]u8{ 1, 2, 3, 4 };
    var output: [2][4]u8 = @splat(guard);
    try testing.expectError(
        error.MissingJpegTable,
        rgbaInto(u8, allocator, abbreviated, &output, 0, options),
    );
    try testing.expectEqual(@as([2][4]u8, @splat(guard)), output);
    _ = try rgbaInto(u8, allocator, complete, &output, 0, options);
    _ = try rgbaInto(u8, allocator, abbreviated, &output, 0, options);
    try testing.expectEqual([4]u8{ 129, 129, 129, 255 }, output[0]);
    try testing.expectEqual(guard, output[1]);

    const prior = retained;
    const head = TestPicture.start ++ TestPicture.quantizer(2) ++ TestPicture.frame(0xc0, 8, 1, 1);
    const corrupt = head ++ TestPicture.sequential_scan ++ [_]u8{0x42} ++ TestPicture.end;
    const invalid = try Source.open(&corrupt, .{});
    try testing.expectError(
        error.InvalidJpeg,
        rgbaInto(u8, allocator, invalid, &output, 0, options),
    );
    try testing.expectEqualDeep(prior, retained);
    try testing.expectEqual([4]u8{ 129, 129, 129, 255 }, output[0]);
}

test "progressive scratch refusal protects caller output" {
    const bytes = TestPicture.progressive(0);
    const source = try Source.open(&bytes, .{});
    const guard = [4]u8{ 1, 2, 3, 4 };
    var output: [9][4]u8 = @splat(guard);
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    try testing.expectError(
        error.OutOfMemory,
        rgbaInto(u8, failing.allocator(), source, &output, 0, .{}),
    );
    try testing.expectEqual(@as([9][4]u8, @splat(guard)), output);
}

test "a progressive component keeps its original quantization destination across scans" {
    const wire = TestPicture.progressive(0);
    const after_first_scan = TestPicture.start.len + TestPicture.tables.len + TestPicture.frame(
        0xc2,
        8,
        1,
        8,
    ).len + TestPicture.scan(0, 0, 1).len + 1;
    const rewritten = wire[0..after_first_scan].* ++
        TestPicture.quantizer(1) ++
        wire[after_first_scan..].*;
    const source = try Source.open(&rewritten, .{});
    try testing.expectError(error.InvalidJpeg, nativeAlloc(u8, testing.allocator, source, .{}));
}

test "crop and borrowed rows use the original coordinates and preserve caller padding" {
    const allocator = testing.allocator;
    const source = try Source.open(&TestPicture.four_blocks, .{});
    const options: RgbaOptions = .{ .region = .{ .x = 7, .y = 7, .width = 2, .height = 2 } };
    var image = try rgbaAlloc(u8, allocator, source, options);
    defer image.deinit(allocator);
    const expected = [_][4]u8{
        .{ 129, 129, 129, 255 },
        .{ 130, 130, 130, 255 },
        .{ 131, 131, 131, 255 },
        .{ 132, 132, 132, 255 },
    };
    try testing.expectEqual(2, image.width);
    try testing.expectEqual(2, image.height);
    try testing.expectEqualSlices([4]u8, &expected, image.pixels);
    const guard = [4]u8{ 1, 2, 3, 4 };
    var output: [6][4]u8 = @splat(guard);
    const view = try rgbaInto(u8, allocator, source, &output, 3, options);
    try testing.expectEqual(image.width, view.width);
    try testing.expectEqual(image.height, view.height);
    try testing.expectEqual(3, view.stride);
    try testing.expectEqual(5, view.pixels.len);
    try testing.expect(view.pixels.ptr == output[0..].ptr);
    try testing.expectEqualSlices([4]u8, expected[0..2], view.row(0).?);
    try testing.expectEqualSlices([4]u8, expected[2..4], view.row(1).?);
    try testing.expectEqual(null, view.row(2));
    try testing.expectEqualSlices([4]u8, view.row(1).?, image.view().row(1).?);
    try testing.expectEqual(
        [6][4]u8{ expected[0], expected[1], guard, expected[2], expected[3], guard },
        output,
    );

    var rows = try RowReader.initAlloc(allocator, source, .rgba8, options);
    defer rows.deinit(allocator);
    for (0..2) |y| {
        const row = rows.next().?;
        try testing.expectEqual(7, row.x);
        try testing.expectEqual(y + 7, row.y);
        try testing.expectEqualSlices([4]u8, expected[y * 2 ..][0..2], row.pixels.rgba8);
    }
    try testing.expectEqual(null, rows.next());
}

test "source, raster and row ceilings count their own geometry" {
    const allocator = testing.allocator;
    const source = try Source.open(&TestPicture.four_blocks, .{});
    const source_pixels = @as(usize, source.header.width) * source.header.height;
    var options: RgbaOptions = .{
        .region = .{ .x = 7, .y = 7, .width = 2, .height = 2 },
        .decode = .{
            .limits = .{
                .maximum_source_pixels = source_pixels - 1,
                .maximum_output_bytes = 16,
                .maximum_row_bytes = 0,
            },
        },
    };
    try testing.expectError(error.PixelBudgetExceeded, rgbaAlloc(u8, allocator, source, options));
    try testing.expectError(
        error.PixelBudgetExceeded,
        RowReader.initAlloc(allocator, source, .rgba8, options),
    );

    options.decode.limits.maximum_source_pixels = source_pixels;
    var image = try rgbaAlloc(u8, allocator, source, options);
    defer image.deinit(allocator);
    try testing.expectEqual(4, image.pixels.len);
    try testing.expectError(
        error.OutputBudgetExceeded,
        RowReader.initAlloc(allocator, source, .rgba8, options),
    );

    options.decode.limits.maximum_output_bytes = 0;
    options.decode.limits.maximum_row_bytes = 8;
    try testing.expectError(error.OutputBudgetExceeded, rgbaAlloc(u8, allocator, source, options));
    var rows = try RowReader.initAlloc(allocator, source, .rgba8, options);
    defer rows.deinit(allocator);
    for (0..2) |index|
        try testing.expectEqualSlices([4]u8, image.row(index).?, rows.next().?.pixels.rgba8);
    try testing.expectEqual(null, rows.next());
}

test "sequential row bands preserve crop phase, padding and publication on failure" {
    const allocator = testing.allocator;
    const width = 97;
    const height = 99;
    const chroma_width = (width + 1) / 2;
    const chroma_height = (height + 1) / 2;
    var luma: [width * height]u8 = undefined;
    var blue: [chroma_width * chroma_height]u8 = undefined;
    var red: [chroma_width * chroma_height]u8 = undefined;
    for (&luma, 0..) |*sample, i| sample.* = @truncate(13 * i + 17 * (i / width));
    for (&blue, &red, 0..) |*cb, *cr, i| {
        cb.* = @truncate(41 * i + 29 * (i / chroma_width));
        cr.* = @truncate(97 * i + 23 * (i / chroma_width));
    }
    const input: ImageInput = .{
        .width = width,
        .height = height,
        .color = .ycbcr,
        .components = &.{
            .{
                .id = 1,
                .horizontal_sampling = 2,
                .vertical_sampling = 2,
                .samples = .{ .bytes = &luma },
            },
            .{ .id = 2, .samples = .{ .bytes = &blue } },
            .{ .id = 3, .samples = .{ .bytes = &red } },
        },
    };
    const bytes = try encode.alloc(allocator, input, .{ .restart_interval = 2 });
    defer allocator.free(bytes);
    const source = try Source.open(bytes, .{});

    const region: ImageRegion = .{ .x = 37, .y = 45, .width = 19, .height = 9 };
    const stride = region.width + 3;
    const layout = try FrameLayout.fromSource(source);
    const pixel_bytes = @sizeOf([4]u8) * region.width * region.height;
    const guard = [4]u8{ 9, 8, 7, 6 };
    var full: [width * height][4]u8 = undefined;
    var pixels: [stride * region.height][4]u8 = @splat(guard);
    for ([_]Upsampling{ .linear_extent, .linear_sampling, .nearest }) |sampling| {
        const converter = try RgbaRenderer.prepare(source, layout, .automatic, sampling);
        const window = RgbaBands.Plan.init(&converter, region);
        try testing.expect(window.first_column > 0);
        try testing.expect(window.sample_count < width * 16 + 2 * chroma_width * 8);
        const window_bytes = window.sample_count + converter.tapCount(
            region.width,
        ) * @sizeOf(RgbaRenderer.Tap);
        _ = try rgbaInto(u8, allocator, source, &full, 0, .{ .upsampling = sampling });
        var options: RgbaOptions = .{
            .upsampling = sampling,
            .region = region,
            .decode = .{ .limits = .{ .maximum_scratch_bytes = window_bytes } },
        };
        var owned = try rgbaAlloc(u8, allocator, source, options);
        defer owned.deinit(allocator);
        for ([_]usize{ window_bytes + pixel_bytes, window_bytes }) |scratch| {
            options.decode.limits.maximum_scratch_bytes = scratch;
            _ = try rgbaInto(u8, allocator, source, &pixels, stride, options);
            for (0..region.height) |y| {
                const expected = full[(region.y + y) * width + region.x ..][0..region.width];
                try testing.expectEqualSlices([4]u8, expected, owned.row(y).?);
                try testing.expectEqualSlices(
                    [4]u8,
                    expected,
                    pixels[y * stride ..][0..region.width],
                );
                try testing.expectEqual(
                    @as([3][4]u8, @splat(guard)),
                    pixels[y * stride + region.width ..][0..3].*,
                );
            }
        }
    }

    const converter = try RgbaRenderer.prepare(source, layout, .automatic, .linear_extent);
    const window_bytes = RgbaBands.Plan.init(
        &converter,
        region,
    ).sample_count + converter.tapCount(region.width) * @sizeOf(RgbaRenderer.Tap);
    // The last restart is beyond the crop. Both caller paths must validate it before publishing.
    var last_restart: ?usize = null;
    for (bytes[0 .. bytes.len - 1], 0..) |byte, i| {
        if (byte == 0xff and bytes[i + 1] >= 0xd0 and bytes[i + 1] <= 0xd7) last_restart = i + 1;
    }
    bytes[last_restart.?] ^= 1;
    const invalid = try Source.open(bytes, .{});
    const prior = pixels;
    var tables: Tables = .{};
    for ([_]usize{ window_bytes + pixel_bytes, window_bytes }) |scratch| {
        try testing.expectError(
            error.InvalidJpeg,
            rgbaInto(
                u8,
                allocator,
                invalid,
                &pixels,
                stride,
                .{
                    .region = region,
                    .decode = .{
                        .limits = .{ .maximum_scratch_bytes = scratch },
                        .tables = &tables,
                    },
                },
            ),
        );
        try testing.expectEqual(prior, pixels);
        try testing.expectEqualDeep(Tables{}, tables);
    }
}

test "a tight scratch budget validates the entire scan before replaying into caller rows" {
    const allocator = testing.allocator;
    const width = 8;
    const height = 32;
    const stride = width + 2;
    const scratch = width * 8;
    const header = TestPicture.start ++
        TestPicture.frame(0xc0, 8, height, width) ++
        TestPicture.segment(0xdd, &.{ 0, 1 }) ++
        TestPicture.sequential_scan;
    const entropy = [_]u8{ 0x43, 0xff, 0xd0, 0x43, 0xff, 0xd1, 0x43, 0xff, 0xd2, 0x43 };
    const bytes = header ++ entropy ++ TestPicture.quantizer(2) ++ TestPicture.end;
    const source = try Source.open(&bytes, .{});
    var tables: Tables = .{};
    const table_source = try Source.open(&TestPicture.baseline, .{});
    var seed_image = try nativeAlloc(u8, allocator, table_source, .{ .tables = &tables });
    seed_image.deinit(allocator);
    const initial_tables = tables;

    const guard = [4]u8{ 9, 8, 7, 6 };
    const untouched: [height * stride][4]u8 = @splat(guard);
    var output = untouched;
    var options: RgbaOptions = .{
        .decode = .{
            .tables = &tables,
            .limits = .{ .maximum_scratch_bytes = scratch - 1, .maximum_unit_visits = 8 },
        },
    };
    try testing.expectError(
        error.ScratchBudgetExceeded,
        rgbaInto(u8, allocator, source, &output, stride, options),
    );
    options.decode.limits.maximum_scratch_bytes = scratch;
    options.decode.limits.maximum_unit_visits = 7;
    try testing.expectError(
        error.WorkBudgetExceeded,
        rgbaInto(u8, allocator, source, &output, stride, options),
    );
    options.decode.limits.maximum_unit_visits = 8;
    var failing = testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    try testing.expectError(
        error.OutOfMemory,
        rgbaInto(u8, failing.allocator(), source, &output, stride, options),
    );

    // A table after the scan is part of the same transaction as the pixels.
    var invalid = bytes;
    invalid[header.len + entropy.len + 5] = 0;
    const invalid_source = try Source.open(&invalid, .{});
    try testing.expectError(
        error.InvalidJpeg,
        rgbaInto(u8, allocator, invalid_source, &output, stride, options),
    );
    try testing.expectEqual(untouched, output);
    try testing.expectEqualDeep(initial_tables, tables);

    // Only the row window needs an allocation. Replay begins with the original table seed, so the
    // trailing quantizer is published but does not change the reconstructed pixels.
    var one_allocation = testing.FailingAllocator.init(allocator, .{ .fail_index = 1 });
    _ = try rgbaInto(u8, one_allocation.allocator(), source, &output, stride, options);
    for (0..height) |y| {
        const row = output[y * stride ..][0..stride];
        for (row[0..width]) |pixel|
            try testing.expectEqual([4]u8{ 129, 129, 129, 255 }, pixel);
        for (row[width..]) |pixel|
            try testing.expectEqual(guard, pixel);
    }
    try testing.expectEqual(2, tables.quantizers[0].?.values[0]);
}

test "bounded crops validate all blocks and replay only the bands they need" {
    const allocator = testing.allocator;
    const width = 17;
    const height = 37;
    const region: ImageRegion = .{ .x = 9, .y = 11, .width = 6, .height = 13 };
    const stride = region.width + 2;
    const block_columns = (width + 7) / 8;
    const block_rows = (height + 7) / 8;
    const block_count = block_columns * block_rows;
    const visits = block_count + 2 * block_columns;
    const header = TestPicture.start ++
        TestPicture.tables ++
        TestPicture.frame(0xc0, 8, height, width) ++
        TestPicture.segment(0xdd, &.{ 0, 2 }) ++
        TestPicture.sequential_scan;
    const pairs = block_count / 2;
    var entropy: [4 * pairs + 1]u8 = undefined;
    for (0..pairs) |pair| {
        const restart: u8 = 0xd0 + @as(u8, @as(u3, @truncate(pair)));
        entropy[4 * pair ..][0..4].* = .{ 0x41, 0x0f, 0xff, restart };
    }
    entropy[entropy.len - 1] = 0x43;
    var wire = header ++ entropy ++ TestPicture.quantizer(2) ++ TestPicture.end;

    const guard = [4]u8{ 9, 8, 7, 6 };
    const unmodified: [region.height * stride][4]u8 = @splat(guard);
    var output = unmodified;
    var tables: Tables = .{};
    var options: RgbaOptions = .{
        .region = region,
        .decode = .{
            .tables = &tables,
            .limits = .{ .maximum_scratch_bytes = 8 * 8, .maximum_unit_visits = visits - 1 },
        },
    };
    const source = try Source.open(&wire, .{});
    try testing.expectError(
        error.WorkBudgetExceeded,
        rgbaInto(u8, allocator, source, &output, stride, options),
    );
    const damage = [_]struct { offset: usize, mask: u8 }{
        .{ .offset = header.len + 3, .mask = 1 },
        // The last column of the first selected band lies outside the crop.
        .{ .offset = header.len + 9, .mask = 0x10 },
        .{ .offset = header.len + entropy.len - 2, .mask = 1 },
    };
    for ([_]Limits{
        .{ .maximum_scratch_bytes = 8 * 8, .maximum_unit_visits = visits },
        .{
            .maximum_scratch_bytes = 8 * 8 + 2 * @sizeOf(DctScanDecoder.Checkpoint),
            .maximum_unit_visits = block_count + 2,
        },
    }) |limits| {
        options.decode.limits = limits;
        output = unmodified;
        tables = .{};
        for (damage) |byte| {
            wire[byte.offset] ^= byte.mask;
            const damaged = try Source.open(&wire, .{});
            try testing.expectError(
                error.InvalidJpeg,
                rgbaInto(u8, allocator, damaged, &output, stride, options),
            );
            wire[byte.offset] ^= byte.mask;
        }
        try testing.expectEqual(unmodified, output);
        try testing.expectEqualDeep(Tables{}, tables);

        // Replay either traverses full bands or resumes at the first selected block. The second
        // band starts one block into its restart interval.
        _ = try rgbaInto(u8, allocator, try Source.open(&wire, .{}), &output, stride, options);
        for (0..region.height) |y| {
            const row = output[y * stride ..][0..stride];
            for (row[0..region.width], 0..) |pixel, x| {
                const block = (region.y + y) / 8 * block_columns + (region.x + x) / 8;
                const level: u8 = 129 + @as(u8, @as(u1, @truncate(block)));
                try testing.expectEqual([4]u8{ level, level, level, 255 }, pixel);
            }
            try testing.expectEqual(@as([2][4]u8, @splat(guard)), row[region.width..][0..2].*);
        }
        try testing.expectEqual(2, tables.quantizers[0].?.values[0]);
    }
}

test "staged blocks publish pixels and trailing tables only after a complete frame" {
    const allocator = testing.allocator;
    const width = 257;
    const height = 193;
    const stride = width + 2;
    const block_count = ((width + 7) / 8) * ((height + 7) / 8);
    const header = TestPicture.start ++
        TestPicture.tables ++
        TestPicture.frame(0xc0, 8, height, width) ++
        TestPicture.segment(0xdd, &.{ 0, 1 }) ++
        TestPicture.sequential_scan;
    var entropy: [3 * block_count - 2]u8 = undefined;
    for (0..block_count - 1) |block| {
        entropy[3 * block ..][0..3].* = .{ 0x43, 0xff, 0xd0 + @as(u8, @as(u3, @truncate(block))) };
    }
    entropy[entropy.len - 1] = 0x43;
    var wire = header ++ entropy ++ TestPicture.quantizer(2) ++ TestPicture.end;

    const source = try Source.open(&wire, .{});
    const guard = [4]u8{ 9, 8, 7, 6 };
    const pixels = try allocator.alloc([4]u8, height * stride);
    defer allocator.free(pixels);
    @memset(pixels, guard);
    var tables: Tables = .{};
    const options: RgbaOptions = .{
        .decode = .{
            .limits = .{
                .maximum_scratch_bytes = width * height - 1,
                .maximum_unit_visits = block_count,
            },
            .tables = &tables,
        },
    };
    const plan = try RgbaDecoder.prepare(u8, source, stride, options, .caller);
    try testing.expect(plan.bands.?.output == .staged_blocks);
    try testing.expect(!plan.bands.?.prefer_native_planes);

    var native_options = options;
    native_options.decode.limits.maximum_scratch_bytes = width * height;
    const native_plan = try RgbaDecoder.prepare(u8, source, stride, native_options, .caller);
    try testing.expect(native_plan.bands.?.prefer_native_planes);

    // Broken post-scan table and a failed segment allocation both leave the caller's pixels and
    // table seed untouched. The source view is reopened after each change to the wire.
    const trailing_entry = header.len + entropy.len + 5;
    wire[trailing_entry] = 0;
    const invalid = try Source.open(&wire, .{});
    for ([_]RgbaOptions{ options, native_options }) |route| {
        try testing.expectError(
            error.InvalidJpeg,
            rgbaInto(u8, allocator, invalid, pixels, stride, route),
        );
        try testing.expectEqualDeep(Tables{}, tables);
        for (pixels) |pixel|
            try testing.expectEqual(guard, pixel);
    }
    wire[trailing_entry] = 2;
    const repaired = try Source.open(&wire, .{});
    var failing = testing.FailingAllocator.init(allocator, .{ .fail_index = 1 });
    try testing.expectError(
        error.OutOfMemory,
        rgbaInto(u8, failing.allocator(), repaired, pixels, stride, options),
    );
    for (pixels) |pixel|
        try testing.expectEqual(guard, pixel);
    try testing.expectEqualDeep(Tables{}, tables);

    // The preferred plane allocation cannot succeed inside this smaller backing buffer.
    const buffer = try allocator.alloc(u8, width * height - 1);
    defer allocator.free(buffer);
    var fixed = std.heap.FixedBufferAllocator.init(buffer);
    for ([_]std.mem.Allocator{ allocator, fixed.allocator() }) |backing| {
        @memset(pixels, guard);
        tables = .{};
        _ = try rgbaInto(u8, backing, repaired, pixels, stride, native_options);
        for (0..height) |y| {
            const row = pixels[y * stride ..][0..stride];
            for (row[0..width]) |pixel|
                try testing.expectEqual([4]u8{ 129, 129, 129, 255 }, pixel);
            try testing.expectEqual(@as([2][4]u8, @splat(guard)), row[width..][0..2].*);
        }
        try testing.expectEqual(2, tables.quantizers[0].?.values[0]);
    }
}

test "bounded block staging replays only the remaining rows with the scan's original tables" {
    const allocator = testing.allocator;
    const width = 513;
    const height = 2153;
    const stride = width + 2;
    const block_columns = (width + 7) / 8;
    const blocks = block_columns * ((height + 7) / 8);
    const header = TestPicture.start ++
        TestPicture.tables ++
        TestPicture.frame(0xc0, 8, height, width) ++
        TestPicture.segment(0xdd, &.{ 0, 2 }) ++
        TestPicture.sequential_scan;
    const trailing_dc = [_]u8{ 0, 0, 2 } ++ @as([14]u8, @splat(0)) ++ [_]u8{ 0, 1 };
    const tail = TestPicture.quantizer(2) ++
        TestPicture.segment(0xc4, &trailing_dc) ++
        TestPicture.end;
    const entropy = 2 * blocks - 2;
    const wire = try allocator.alloc(u8, header.len + entropy + tail.len);
    defer allocator.free(wire);
    @memcpy(wire[0..header.len], &header);
    @memcpy(wire[header.len + entropy ..], &tail);
    for (0..blocks / 2 - 1) |pair| {
        // Two +8 DC differences and end-of-block codes fit in twelve bits, then restart.
        const restart: u8 = 0xd0 + @as(u8, @as(u3, @truncate(pair)));
        wire[header.len + 4 * pair ..][0..4].* = .{ 0x41, 0x0f, 0xff, restart };
    }
    wire[header.len + entropy - 2 ..][0..2].* = .{ 0x41, 0x0f };

    const pixels = try allocator.alloc([4]u8, height * stride);
    defer allocator.free(pixels);
    const guard = [4]u8{ 9, 8, 7, 6 };
    @memset(pixels, guard);
    var tables: Tables = .{};
    var options: RgbaOptions = .{
        .decode = .{
            .tables = &tables,
            .limits = .{ .maximum_scratch_bytes = 48 * 1024, .maximum_unit_visits = blocks },
        },
    };
    const source = try Source.open(wire, .{});
    // The window and one storage segment fit. The one-word DC records fill that segment before the
    // last band, so the suffix needs more visits than a single pass.
    try testing.expectError(
        error.WorkBudgetExceeded,
        rgbaInto(u8, allocator, source, pixels, stride, options),
    );
    options.decode.limits.maximum_unit_visits = blocks + blocks / 4;
    const last_restart = header.len + entropy - 3;
    wire[last_restart] ^= 1;
    const damaged = try Source.open(wire, .{});
    try testing.expectError(
        error.InvalidJpeg,
        rgbaInto(u8, allocator, damaged, pixels, stride, options),
    );
    for (pixels) |pixel|
        try testing.expectEqual(guard, pixel);
    try testing.expectEqualDeep(Tables{}, tables);

    wire[last_restart] ^= 1;
    // Two one-bit codes assign the all-one padding code even though the DHT length is valid.
    const trailing_counts = header.len + entropy + TestPicture.quantizer(2).len + 5;
    wire[trailing_counts..][0..2].* = .{ 2, 0 };
    const invalid_table = try Source.open(wire, .{});
    try testing.expectError(
        error.InvalidJpeg,
        rgbaInto(u8, allocator, invalid_table, pixels, stride, options),
    );
    for (pixels) |pixel|
        try testing.expectEqual(guard, pixel);
    try testing.expectEqualDeep(Tables{}, tables);

    wire[trailing_counts..][0..2].* = .{ 0, 2 };
    const repaired = try Source.open(wire, .{});
    // The visit limit also rules out replaying the entire scan. Replay must preserve the DC
    // predictor in rows that start midway through a restart interval.
    _ = try rgbaInto(u8, allocator, repaired, pixels, stride, options);
    for (0..height) |y| {
        const row = pixels[y * stride ..][0..stride];
        for (row[0..width], 0..) |pixel, x| {
            const block = y / 8 * block_columns + x / 8;
            const level: u8 = 129 + @as(u8, @as(u1, @truncate(block)));
            try testing.expectEqual([4]u8{ level, level, level, 255 }, pixel);
        }
        try testing.expectEqual(@as([2][4]u8, @splat(guard)), row[width..][0..2].*);
    }
    try testing.expectEqual(2, tables.quantizers[0].?.values[0]);
    try testing.expectEqual(2, tables.dc[0].?.counts[1]);
    try testing.expectEqual(0, tables.dc[0].?.symbols[0]);
}

test "long DC-only codes use compact records within the sample prefix budget" {
    const allocator = testing.allocator;
    const width = 512;
    const height = 512;
    const scratch = width * height * 3 / 8;
    const blocks = (width / 16) * (height / 16) * 6;

    // One eight-bit code for the zero DC difference and one for the end of block. The raw scan uses
    // two bytes per block although every coefficient is zero.
    const long_code = @as([7]u8, @splat(0)) ++ [_]u8{1} ++ @as([9]u8, @splat(0));
    const header = TestPicture.start ++
        TestPicture.quantizer(1) ++
        TestPicture.segment(0xc4, &([_]u8{0} ++
            long_code ++
            [_]u8{0x10} ++
            long_code)) ++
        TestPicture.segment(0xc0, &.{ 8, 2, 0, 2, 0, 3, 1, 0x22, 0, 2, 0x11, 0, 3, 0x11, 0 }) ++
        TestPicture.segment(0xda, &.{ 3, 1, 0, 2, 0, 3, 0, 0, 63, 0 });
    const wire = header ++ @as([2 * blocks]u8, @splat(0)) ++ TestPicture.end;
    const source = try Source.open(&wire, .{});
    const pixels = try allocator.alloc([4]u8, width * height);
    defer allocator.free(pixels);

    var tracked = testing.FailingAllocator.init(allocator, .{});
    _ = try rgbaInto(
        u8,
        tracked.allocator(),
        source,
        pixels,
        width,
        .{ .decode = .{ .limits = .{ .maximum_scratch_bytes = scratch } } },
    );
    try testing.expect(tracked.allocated_bytes < scratch / 2);
    try testing.expectEqual(tracked.allocated_bytes, tracked.freed_bytes);
    for (pixels) |pixel|
        try testing.expectEqual([4]u8{ 128, 128, 128, 255 }, pixel);
}

test "compact sample staging resumes at a restart within a band" {
    const allocator = testing.allocator;
    const width = 129;
    const height = 145;
    const stride = width + 2;
    // The window and prefix retain six whole bands and part of the seventh.
    const scratch = 3500;
    const blocks = ((width + 7) / 8) * ((height + 7) / 8);
    const dc = [_]u8{0} ++ @as([8]u8, @splat(0)) ++ [_]u8{1} ++ @as([7]u8, @splat(0)) ++ [_]u8{0};
    const ac = [_]u8{ 0x10, 0, 3 } ++ @as([14]u8, @splat(0)) ++ [_]u8{ 0, 0x43, 0x83 };
    const huffman = TestPicture.segment(0xc4, &(dc ++ ac));
    const header = TestPicture.start ++
        TestPicture.quantizer(16) ++
        huffman ++
        TestPicture.frame(0xc0, 8, height, width) ++
        TestPicture.segment(0xdd, &.{ 0, 1 }) ++
        TestPicture.sequential_scan;
    const tail = TestPicture.quantizer(2) ++ TestPicture.end;
    var wire: [header.len + 5 * blocks + tail.len]u8 = undefined;
    wire[0..header.len].* = header;
    var cursor: usize = header.len;
    for (0..blocks) |block| {
        // Nine zero DC bits, then EOB (00), horizontal AC (01), vertical AC (10), or two AC
        // coefficients (01 twice) on separate axes. Pad to a restart marker.
        const amplitude: u8 = @intCast(4 + block / 4 % 4);
        switch (block % 4) {
            0 => wire[cursor..][0..2].* = .{ 0, 0x1f },
            1 => wire[cursor..][0..2].* = .{ 0, 0x20 | amplitude << 2 },
            2 => wire[cursor..][0..2].* = .{ 0, 0x40 | amplitude << 2 },
            3 => {
                wire[cursor..][0..3].* = .{ 0, 0x21 | amplitude << 2, 0xa7 };
                cursor += 1;
            },
            else => unreachable,
        }
        cursor += 2;
        if (block + 1 < blocks) {
            wire[cursor..][0..2].* = .{ 0xff, 0xd0 + @as(u8, @intCast(block % 8)) };
            cursor += 2;
        }
    }
    wire[cursor..][0..tail.len].* = tail;
    const jpeg_bytes = wire[0 .. cursor + tail.len];
    const source = try Source.open(jpeg_bytes, .{});
    const expected = try allocator.alloc([4]u8, stride * height);
    defer allocator.free(expected);
    const pixels = try allocator.alloc([4]u8, stride * height);
    defer allocator.free(pixels);
    const guard: [4]u8 = .{ 9, 8, 7, 6 };
    @memset(expected, guard);
    @memset(pixels, guard);
    _ = try rgbaInto(u8, allocator, source, expected, stride, .{});

    const bounded: RgbaOptions = .{
        .decode = .{ .limits = .{ .maximum_scratch_bytes = scratch } },
    };
    var tracked = testing.FailingAllocator.init(allocator, .{});
    _ = try rgbaInto(u8, tracked.allocator(), source, pixels, stride, bounded);
    try testing.expectEqual(scratch, tracked.allocated_bytes);
    try testing.expectEqual(scratch, tracked.freed_bytes);
    try testing.expectEqualSlices([4]u8, expected, pixels);

    @memset(pixels, guard);
    wire[cursor + 5] = 0;
    const damaged = try Source.open(jpeg_bytes, .{});
    try testing.expectError(
        error.InvalidJpeg,
        rgbaInto(u8, allocator, damaged, pixels, stride, bounded),
    );
    for (pixels) |pixel|
        try testing.expectEqual(guard, pixel);
}

test "retained sample bands publish only after the scan and trailing tables succeed" {
    const allocator = testing.allocator;
    const width = 512;
    const height = 256;
    const stride = width + 3;
    const scratch = 100_000;
    const blocks_per_band = width / 16 * 6;
    const blocks = height / 16 * blocks_per_band;
    const native = try allocator.alloc(u8, width * height * 3 / 2);
    defer allocator.free(native);
    var random = std.Random.DefaultPrng.init(601);
    random.random().bytes(native);
    const luma = native[0 .. width * height];
    const blue = native[luma.len..][0 .. luma.len / 4];
    const red = native[luma.len + blue.len ..];
    const input: ImageInput = .{
        .width = width,
        .height = height,
        .color = .ycbcr,
        .components = &.{
            .{
                .id = 1,
                .horizontal_sampling = 2,
                .vertical_sampling = 2,
                .samples = .{ .bytes = luma },
            },
            .{ .id = 2, .samples = .{ .bytes = blue } },
            .{ .id = 3, .samples = .{ .bytes = red } },
        },
    };
    const encoded = try encode.alloc(
        allocator,
        input,
        .{ .coding = .{ .dct = .{ .quantization_tables = &.{@splat(1)} } }, .restart_interval = 7 },
    );
    defer allocator.free(encoded);
    const expected = try allocator.alloc([4]u8, stride * height);
    defer allocator.free(expected);
    const pixels = try allocator.alloc([4]u8, stride * height);
    defer allocator.free(pixels);
    const guard = [4]u8{ 9, 8, 7, 6 };
    @memset(expected, guard);
    _ = try rgbaInto(u8, allocator, try Source.open(encoded, .{}), expected, stride, .{});

    const trailing = TestPicture.quantizer(2) ++ TestPicture.end;
    const tail_start = encoded.len - TestPicture.end.len;
    const wire = try allocator.alloc(u8, tail_start + trailing.len);
    defer allocator.free(wire);
    @memcpy(wire[0..tail_start], encoded[0..tail_start]);
    @memcpy(wire[tail_start..], &trailing);
    // Cover a coefficient prefix, a sample prefix, and the first band in the working window.
    for ([_]struct {
        scratch_bytes: usize,
        visits: usize,
        allocations: usize,
    }{
        .{ .scratch_bytes = scratch, .visits = 2 * blocks - blocks_per_band, .allocations = 3 },
        .{ .scratch_bytes = scratch, .visits = 2 * blocks, .allocations = 2 },
        .{ .scratch_bytes = 26 * width, .visits = 2 * blocks - blocks_per_band, .allocations = 1 },
    }) |route| {
        var tables: Tables = .{};
        const options: RgbaOptions = .{
            .decode = .{
                .tables = &tables,
                .limits = .{
                    .maximum_scratch_bytes = route.scratch_bytes,
                    .maximum_unit_visits = route.visits,
                },
            },
        };
        @memset(pixels, guard);
        wire[tail_start + 5] = 0;
        var allocations = testing.FailingAllocator.init(allocator, .{});
        try testing.expectError(
            error.InvalidJpeg,
            rgbaInto(
                u8,
                allocations.allocator(),
                try Source.open(wire, .{}),
                pixels,
                stride,
                options,
            ),
        );
        try testing.expectEqual(route.allocations, allocations.allocations);
        try testing.expect(allocations.allocated_bytes <= route.scratch_bytes);
        try testing.expectEqual(allocations.allocated_bytes, allocations.freed_bytes);
        for (pixels) |pixel|
            try testing.expectEqual(guard, pixel);
        try testing.expectEqualDeep(Tables{}, tables);

        wire[tail_start + 5] = 2;
        const source = try Source.open(wire, .{});
        _ = try rgbaInto(u8, allocator, source, pixels, stride, options);
        try testing.expectEqualSlices([4]u8, expected, pixels);
        try testing.expectEqual(2, tables.quantizers[0].?.values[0]);

        if (route.allocations != 1) {
            // An unavailable private-band allocation keeps the checked coefficient replay
            // available.
            var replay = testing.FailingAllocator.init(
                allocator,
                .{ .fail_index = route.allocations - 1 },
            );
            @memset(pixels, guard);
            _ = try rgbaInto(u8, replay.allocator(), source, pixels, stride, options);
            try testing.expect(replay.has_induced_failure);
            try testing.expectEqualSlices([4]u8, expected, pixels);
        } else {
            // The opening band reduces replay by exactly one band of block visits.
            var rejected = options;
            rejected.decode.limits.maximum_unit_visits -= 1;
            @memset(pixels, guard);
            tables = .{};
            try testing.expectError(
                error.WorkBudgetExceeded,
                rgbaInto(u8, allocator, source, pixels, stride, rejected),
            );
            for (pixels) |pixel|
                try testing.expectEqual(guard, pixel);
            try testing.expectEqualDeep(Tables{}, tables);
        }
    }
}

test "sample staging can use the budget when complete coefficient records fit" {
    const allocator = testing.allocator;
    const width = 256;
    const height = 256;
    const blocks = (width / 16) * (height / 16) * 6;
    const scratch = width * height * 3 / 2 - 1;
    const ac_counts = [_]u8{ 1, 0, 0, 0, 1 } ++ @as([11]u8, @splat(0));
    const picture = TestPicture.start ++
        TestPicture.quantizer(1) ++
        TestPicture.segment(0xc4, &(TestPicture.code(0, 0) ++
            [_]u8{0x10} ++
            ac_counts ++
            [_]u8{ 0, 1 })) ++
        TestPicture.segment(0xc0, &.{ 8, 1, 0, 1, 0, 3, 1, 0x22, 0, 2, 0x11, 0, 3, 0x11, 0 }) ++
        TestPicture.segment(0xda, &.{ 3, 1, 0, 2, 0, 3, 0, 0, 63, 0 });
    // Each block codes a zero DC difference, three +1 AC amplitudes, and end-of-block.
    const block_bits: u40 = 0b0_100001_100001_100001_0;
    var pair: [5]u8 = undefined;
    std.mem.writeInt(u40, &pair, (block_bits << 20) | block_bits, .big);
    const packets: [blocks / 2][5]u8 = @splat(pair);
    const wire = picture ++ std.mem.asBytes(&packets).* ++ TestPicture.end;
    const source = try Source.open(&wire, .{});
    const options: RgbaOptions = .{
        .decode = .{
            .limits = .{ .maximum_scratch_bytes = scratch, .maximum_unit_visits = 2 * blocks },
        },
    };
    const plan = (try RgbaDecoder.prepare(u8, source, width, options, .caller)).bands.?;
    try testing.expectEqual(@as(?usize, null), plan.output.staged_blocks);
    try testing.expect(!plan.prefer_native_planes);

    var expected = try rgbaAlloc(u8, allocator, source, .{});
    defer expected.deinit(allocator);
    const pixels = try allocator.alloc([4]u8, width * height);
    defer allocator.free(pixels);
    var sampled = testing.FailingAllocator.init(allocator, .{});
    _ = try rgbaInto(u8, sampled.allocator(), source, pixels, width, options);
    try testing.expectEqualSlices([4]u8, expected.pixels, pixels);
    const window_bytes = plan.window.sample_count;
    const count = RgbaBands.RetainedBands.capacity(&plan.window, scratch - window_bytes);
    const retained_bytes = RgbaBands.RetainedBands.byteCount(&plan.window, count);
    try testing.expectEqual(window_bytes + retained_bytes, sampled.allocated_bytes);
    try testing.expectEqual(sampled.allocated_bytes, sampled.freed_bytes);

    const two_bands = window_bytes + RgbaBands.RetainedBands.byteCount(&plan.window, 1);
    for ([_]usize{ two_bands - 1, two_bands }) |cap| {
        var tight = options;
        tight.decode.limits.maximum_scratch_bytes = cap;
        var tracked = testing.FailingAllocator.init(allocator, .{});
        _ = try rgbaInto(u8, tracked.allocator(), source, pixels, width, tight);
        try testing.expectEqualSlices([4]u8, expected.pixels, pixels);
        const expected_bytes = if (cap == two_bands) two_bands else window_bytes;
        try testing.expectEqual(expected_bytes, tracked.allocated_bytes);
        try testing.expectEqual(tracked.allocated_bytes, tracked.freed_bytes);
    }

    // A caller with enough visits for only one pass can still keep every coefficient record.
    var one_pass = options;
    one_pass.decode.limits.maximum_unit_visits = blocks;
    var recorded = testing.FailingAllocator.init(allocator, .{});
    _ = try rgbaInto(u8, recorded.allocator(), source, pixels, width, one_pass);
    try testing.expectEqualSlices([4]u8, expected.pixels, pixels);
    try testing.expect(recorded.allocated_bytes < sampled.allocated_bytes);

    // Refusing the larger sample allocation also falls back to compact storage.
    const buffer = try allocator.alloc(u8, recorded.allocated_bytes + @alignOf(usize));
    defer allocator.free(buffer);
    var fixed = std.heap.FixedBufferAllocator.init(buffer);
    _ = try rgbaInto(u8, fixed.allocator(), source, pixels, width, options);
    try testing.expectEqualSlices([4]u8, expected.pixels, pixels);
}

test "caller decode falls back when allocation of a padded sample window fails" {
    const allocator = testing.allocator;
    const width = 127;
    const height = 255;
    const blocks = ((width + 15) / 16) * ((height + 7) / 8) * 4;
    const ac_counts = [_]u8{ 1, 0, 0, 0, 1 } ++ @as([11]u8, @splat(0));
    const picture = TestPicture.start ++
        TestPicture.quantizer(1) ++
        TestPicture.segment(0xc4, &(TestPicture.code(0, 0) ++
            [_]u8{0x10} ++
            ac_counts ++
            [_]u8{ 0, 1 })) ++
        TestPicture.segment(
            0xc0,
            &.{ 8, 0, height, 0, width, 3, 1, 0x21, 0, 2, 0x11, 0, 3, 0x11, 0 },
        ) ++
        TestPicture.segment(0xda, &.{ 3, 1, 0, 2, 0, 3, 0, 0, 63, 0 });
    // Three AC amplitudes per block leave enough coded bytes to retain a sample band.
    const block_bits: u40 = 0b0_100001_100001_100001_0;
    var pair: [5]u8 = undefined;
    std.mem.writeInt(u40, &pair, (block_bits << 20) | block_bits, .big);
    const packets: [blocks / 2][5]u8 = @splat(pair);
    const wire = picture ++ std.mem.asBytes(&packets).* ++ TestPicture.end;
    const source = try Source.open(&wire, .{});
    const visible_bytes = 8 * width + 2 * 8 * ((width + 1) / 2);
    const padded_bytes = 2 * 8 * (width + 1);
    var options: RgbaOptions = .{
        .upsampling = .linear_sampling,
        .decode = .{
            .limits = .{
                .maximum_scratch_bytes = 2 * padded_bytes,
                .maximum_unit_visits = 2 * blocks,
            },
        },
    };

    var expected = try rgbaAlloc(u8, allocator, source, options);
    defer expected.deinit(allocator);
    const pixels = try allocator.alloc([4]u8, width * height);
    defer allocator.free(pixels);
    var tracked = testing.FailingAllocator.init(allocator, .{});
    _ = try rgbaInto(u8, tracked.allocator(), source, pixels, width, options);
    try testing.expectEqual(2 * padded_bytes, tracked.allocated_bytes);
    try testing.expectEqual(tracked.allocated_bytes, tracked.freed_bytes);
    try testing.expectEqualSlices([4]u8, expected.pixels, pixels);

    // This allocator can hold the visible window and refuses both padding and a retained band.
    var buffer: [visible_bytes]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    _ = try rgbaInto(u8, fixed.allocator(), source, pixels, width, options);
    try testing.expectEqualSlices([4]u8, expected.pixels, pixels);

    options.decode.limits.maximum_scratch_bytes = visible_bytes - 1;
    try testing.expectError(
        error.ScratchBudgetExceeded,
        rgbaInto(u8, allocator, source, pixels, width, options),
    );
    try testing.expectEqualSlices([4]u8, expected.pixels, pixels);
}

test "fragmented scans retire one-byte input and publish only at EOF" {
    for ([_][]const u8{
        &TestPicture.four_blocks,
        &TestPicture.progressive(0),
        &TestPicture.deferred,
    }) |wire| {
        const allocator = testing.allocator;
        const source = try Source.open(wire, .{});
        var image = try rgbaAlloc(u16, allocator, source, .{});
        defer image.deinit(allocator);
        var tables: Tables = .{};
        var stream: StreamDecoder = .{};
        defer stream.deinit(allocator);
        try stream.reset(
            allocator,
            .{
                .format = .rgba16,
                .height_capacity = 9,
                .rgba = .{ .decode = .{ .tables = &tables } },
            },
        );
        var rows: usize = 0;
        for (wire) |byte| {
            var fragment = [1]u8{byte};
            const progress = try stream.step(allocator, .{ .bytes = &fragment });
            fragment[0] = 0xa5;
            try testing.expectEqual(1, progress.consumed);
            if (progress.event == .need_input) continue;
            try testing.expectEqual(.row, std.meta.activeTag(progress.event));
            try testing.expectEqualSlices(
                [4]u16,
                image.row(rows).?,
                progress.event.row.pixels.rgba16,
            );
            rows += 1;
        }
        while (true) {
            const progress = try stream.step(allocator, .{});
            try testing.expectEqual(0, progress.consumed);
            if (progress.event == .need_input) break;
            try testing.expectEqualSlices(
                [4]u16,
                image.row(rows).?,
                progress.event.row.pixels.rgba16,
            );
            rows += 1;
        }
        try testing.expectEqual(source.header, stream.header().?);
        try testing.expectEqual(source.header.height, rows);
        try testing.expectEqual(null, tables.quantizers[0]);
        const progress = try stream.step(allocator, .{ .final = true });
        try testing.expectEqual(.complete, std.meta.activeTag(progress.event));
        try testing.expectEqual(1, tables.quantizers[0].?.values[0]);
    }
}

test "fragment EOF and cancellation discard reusable table updates" {
    const allocator = testing.allocator;
    var tables: Tables = .{};
    const options: StreamDecoder.Options = .{ .rgba = .{ .decode = .{ .tables = &tables } } };
    var stream: StreamDecoder = .{};
    defer stream.deinit(allocator);
    try stream.reset(allocator, options);
    const row = try stream.step(allocator, .{ .bytes = &TestPicture.baseline });
    try testing.expectEqual(.row, std.meta.activeTag(row.event));
    try testing.expectError(error.TrailingData, stream.step(allocator, .{ .bytes = &.{0} }));
    try testing.expectEqual(null, tables.quantizers[0]);

    try stream.reset(allocator, options);
    const before_cancel = try stream.step(allocator, .{ .bytes = &TestPicture.baseline });
    try testing.expectEqual(.row, std.meta.activeTag(before_cancel.event));
    stream.cancel(allocator);
    const canceled = try stream.step(allocator, .{ .bytes = &.{0}, .final = true });
    try testing.expectEqual(0, canceled.consumed);
    try testing.expectEqual(.canceled, std.meta.activeTag(canceled.event));
    try testing.expectEqual(null, tables.quantizers[0]);

    try stream.reset(allocator, options);
    const truncated = TestPicture.baseline[0 .. TestPicture.baseline.len - 1];
    try testing.expectError(
        error.TruncatedJpeg,
        stream.step(allocator, .{ .bytes = truncated, .final = true }),
    );
    try testing.expectEqual(null, tables.quantizers[0]);
    try stream.reset(allocator, options);
    _ = try stream.step(allocator, .{ .bytes = &TestPicture.baseline, .final = true });
    const final = try stream.step(allocator, .{});
    try testing.expectEqual(.complete, std.meta.activeTag(final.event));
}

test "JFIF and JFXX thumbnails select packed RGB, palette and JPEG pixels" {
    const jfif = TestPicture.segment(
        0xe0,
        &.{ 'J', 'F', 'I', 'F', 0, 1, 2, 0, 0, 1, 0, 1, 2, 1, 5, 10, 20, 255, 0, 50 },
    );
    const palette = comptime palette: {
        var bytes: [776 + 2]u8 = @splat(0);
        bytes[0..8].* = .{ 'J', 'F', 'X', 'X', 0, 0x11, 2, 1 };
        bytes[8 + 3 * 7 ..][0..3].* = .{ 60, 70, 80 };
        bytes[8 + 3 * 255 ..][0..3].* = .{ 90, 100, 110 };
        bytes[776..778].* = .{ 7, 255 };
        break :palette TestPicture.segment(0xe0, &bytes);
    };
    const packed_rgb = TestPicture.segment(
        0xe0,
        &.{ 'J', 'F', 'X', 'X', 0, 0x13, 1, 1, 45, 50, 55 },
    );
    const jpeg_header = [_]u8{ 'J', 'F', 'X', 'X', 0, 0x10 };
    const embedded_jpeg = TestPicture.segment(0xe0, &(jpeg_header ++ TestPicture.baseline));
    const body = TestPicture.baseline[2..].*;
    const parent = TestPicture.start ++ jfif ++ palette ++ packed_rgb ++ embedded_jpeg ++ body;
    const source = try Source.open(&parent, .{});
    var thumbnails = source.thumbnails(.{});
    const rgb = (try thumbnails.next()).?;
    try testing.expectEqual(.jfif, rgb.origin);
    try testing.expectEqual([3]u8{ 5, 10, 20 }, rgb.rgbAt(0, 0).?);
    try testing.expectEqual(null, rgb.rgbAt(2, 0));

    const indexed = (try thumbnails.next()).?;
    try testing.expectEqual(.jfxx, indexed.origin);
    const region: ImageRegion = .{ .x = 1, .y = 0, .width = 1, .height = 1 };
    var destination: [2][4]u16 = @splat(.{ 0, 0, 0, 0 });
    const view = try thumbnailInto(
        u16,
        testing.allocator,
        indexed,
        &destination,
        2,
        .{ .region = region },
    );
    try testing.expectEqual(1, view.width);
    try testing.expectEqual(1, view.height);
    try testing.expectEqual(2, view.stride);
    try testing.expectEqual(1, view.pixels.len);
    try testing.expectEqual([4]u16{ 23130, 25700, 28270, 65535 }, view.row(0).?[0]);
    try testing.expectEqual([4]u16{ 0, 0, 0, 0 }, destination[1]);
    var reusable: Tables = .{};
    const overlapping = std.mem.bytesAsSlice([4]u8, std.mem.asBytes(&reusable)[0..4]);
    try testing.expectError(
        error.OverlappingStorage,
        thumbnailInto(
            u8,
            testing.allocator,
            indexed,
            overlapping,
            0,
            .{ .decode = .{ .tables = &reusable }, .region = region },
        ),
    );

    const packed_pixels = (try thumbnails.next()).?;
    try testing.expectEqual(.jfxx, packed_pixels.origin);
    try testing.expectEqual([3]u8{ 45, 50, 55 }, packed_pixels.rgbAt(0, 0).?);

    const compressed = (try thumbnails.next()).?;
    var embedded_pixels: [1][4]u8 = undefined;
    const embedded = try thumbnailInto(u8, testing.allocator, compressed, &embedded_pixels, 0, .{});
    try testing.expectEqual(1, embedded.stride);
    try testing.expectEqualSlices([4]u8, &.{.{ 129, 129, 129, 255 }}, embedded.row(0).?);
    var decoded = try thumbnailAlloc(u8, testing.allocator, compressed, .{});
    defer decoded.deinit(testing.allocator);
    try testing.expectEqual([4]u8{ 129, 129, 129, 255 }, decoded.pixels[0]);
    try testing.expectEqual(null, try thumbnails.next());

    const interrupted = TestPicture.start ++
        jfif ++
        TestPicture.segment(0xfe, &.{}) ++
        palette ++
        body;
    var invalid = (try Source.open(&interrupted, .{})).thumbnails(.{});
    _ = try invalid.next();
    try testing.expectError(error.InvalidThumbnail, invalid.next());
}

test "Exif IFD1 selects TIFF RGB strips and a bounded JPEG picture" {
    const raw = comptime tiff: {
        var bytes: [140]u8 = @splat(0);
        bytes[0..8].* = .{ 'I', 'I', 42, 0, 8, 0, 0, 0 };
        bytes[10] = 14;
        bytes[14] = 9;
        const items = [_][4]u16{
            .{ 0x0100, 3, 1, 2 },
            .{ 0x0101, 3, 1, 1 },
            .{ 0x0102, 3, 3, 128 },
            .{ 0x0103, 3, 1, 1 },
            .{ 0x0106, 3, 1, 2 },
            .{ 0x0111, 4, 1, 134 },
            .{ 0x0115, 3, 1, 3 },
            .{ 0x0116, 4, 1, 1 },
            .{ 0x0117, 4, 1, 6 },
        };
        for (items, 0..) |item, index| {
            const field = bytes[16 + 12 * index ..][0..12];
            std.mem.writeInt(u16, field[0..2], item[0], .little);
            std.mem.writeInt(u16, field[2..4], item[1], .little);
            std.mem.writeInt(u32, field[4..8], item[2], .little);
            std.mem.writeInt(u32, field[8..12], item[3], .little);
        }
        bytes[128..140].* = .{ 8, 0, 8, 0, 8, 0, 150, 10, 5, 17, 20, 30 };
        break :tiff bytes;
    };
    const jpeg_tiff = comptime tiff: {
        var bytes: [56]u8 = @splat(0);
        bytes[0..8].* = .{ 'I', 'I', 42, 0, 8, 0, 0, 0 };
        bytes[10] = 14;
        bytes[14] = 3;
        bytes[16..28].* = .{ 3, 1, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0 };
        bytes[28..40].* = .{ 1, 2, 4, 0, 1, 0, 0, 0, 56, 0, 0, 0 };
        bytes[40..52].* = .{ 2, 2, 4, 0, 1, 0, 0, 0, TestPicture.baseline.len, 0, 0, 0 };
        break :tiff bytes ++ TestPicture.baseline;
    };
    const exif_signature = [_]u8{ 'E', 'x', 'i', 'f', 0, 0 };
    const previews = [_][]const u8{ &(exif_signature ++ raw), &(exif_signature ++ jpeg_tiff) };
    inline for (previews, 0..) |payload, index| {
        const app1 = TestPicture.segment(0xe1, payload);
        const wire = TestPicture.start ++ app1 ++ TestPicture.baseline[2..].*;
        var iterator = (try Source.open(&wire, .{})).thumbnails(.{});
        const selected = (try iterator.next()).?;
        try testing.expectEqual(.exif, selected.origin);
        var image = try thumbnailAlloc(u8, testing.allocator, selected, .{});
        defer image.deinit(testing.allocator);
        if (index == 0) {
            try testing.expectEqual(2, image.width);
            try testing.expectEqual([4]u8{ 17, 20, 30, 255 }, image.pixels[1]);
        } else try testing.expectEqual([4]u8{ 129, 129, 129, 255 }, image.pixels[0]);
        try testing.expectEqual(null, try iterator.next());
    }
}
