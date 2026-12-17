//! Writes JPEG from native sample planes. DCT coding quantizes frequency coefficients and supports
//! sequential and progressive scans. Predictive coding records differences from neighboring samples
//! and can recover the original codes exactly when its point transform is zero.
//!
//! Use `alloc` for owned bytes, `into` for caller storage, or `Prepared.initAlloc` to count once
//! and emit repeatedly. Supply components with the desired sampling and color meaning before
//! encoding.

const std = @import("std");
const dct = @import("dct.zig");
const decode = @import("decode.zig");
const HuffmanTable = @import("HuffmanTable.zig");
const ImageInput = @import("ImageInput.zig");
const PictureEncoder = @import("PictureEncoder.zig");
const PictureWriter = @import("PictureWriter.zig");
const Source = @import("Source.zig");
const testing = std.testing;

pub const Prepared = @import("PreparedEncoding.zig");
pub const ArithmeticConditioning = @import("ArithmeticConditioning.zig");
pub const HuffmanDefinition = HuffmanTable.Definition;
pub const Quantization = dct.Quantization;

/// Bounds for one picture. The output limit applies even when the caller provides a larger
/// destination. Check the dimensions and total pixel count before raising either limit.
pub const Limits = struct {
    /// Maximum stored width or height.
    maximum_dimension: u16 = 4096,
    /// Maximum pixels on the stored grid before subsampling.
    maximum_pixels: usize = 64 * 1024 * 1024,
    /// Maximum encoded bytes, including headers and metadata.
    maximum_output_bytes: usize = 160 * 1024 * 1024,
    /// Maximum simultaneously live heap bytes for coefficients and progressive table preparation.
    maximum_scratch_bytes: usize = 192 * 1024 * 1024,
    /// Maximum application and comment bytes, including marker and length bytes. This also counts
    /// an Adobe marker added by the writer for the selected color model.
    maximum_metadata_bytes: usize = 1024 * 1024,
    /// Maximum scans in a custom script or generated progression.
    maximum_scans: usize = 1024,
    /// Maximum unit visits in one traversal of all scans. Count coded blocks or predictive samples,
    /// including padding and refinements.
    maximum_unit_visits: usize = 64 * 1024 * 1024,
};

/// Codes for the symbols the encoder will write. Fill the slots selected by the components'
/// `dc_table` and `ac_table` indices. Leave unused slots null. A picture can need symbols that were
/// absent from another picture even if both have the same dimensions.
pub const HuffmanTables = struct {
    /// Categories describing the size of a difference between block averages or between a sample
    /// and its prediction. Predictive coding uses only these slots.
    dc: [4]?HuffmanDefinition = @splat(null),
    /// Symbols describing runs of zeros and the size of the next nonzero detail coefficient.
    ac: [4]?HuffmanDefinition = @splat(null),
};

/// Huffman table selection for an image.
pub const Huffman = union(enum) {
    /// Build deterministic codes of at most sixteen bits from the emitted symbols. Progressive AC
    /// scans can share or replace tables according to estimated size, within the scratch limit.
    optimized,
    /// Use the supplied definitions for all scans. Each selected table must cover every symbol its
    /// scans need. Preparation copies the tables, so the originals can be released after
    /// `Prepared.initAlloc` succeeds.
    custom: *const HuffmanTables,
};

/// How to pack the coefficients or prediction differences into bits. This choice applies to every
/// scan. It can change the file size without changing the recovered samples.
pub const Entropy = union(enum) {
    /// Use canonical Huffman codes.
    huffman: Huffman,
    /// Adapt probability estimates as the scan progresses. Use `.{}` for the JPEG defaults.
    /// Baseline JPEG requires Huffman coding. Automatic DCT switches to extended sequential coding
    /// when you choose arithmetic coding.
    arithmetic: ArithmeticConditioning,
};

/// Compresses eight-by-eight blocks. The discrete cosine transform (DCT) describes each block by
/// its average (DC) and 63 amounts of detail (AC). Quantization rounds these coefficients. Scans
/// determine how the file carries the rounded values.
pub const Dct = struct {
    /// Frame coding process. Automatic uses baseline when precision, coding and selectors fit.
    process: Process = .automatic,
    /// Component grouping or progressive scan script.
    scans: Scans = .automatic,
    /// One to four tables in slot order. Each component selects one with `quantization_table`.
    /// Larger steps round away more detail. Eight-bit pictures require steps from 1 to 255.
    quantization_tables: []const Quantization = &default_quantizers,
    /// Rounding for AC coefficients. DC always rounds to nearest.
    ac_rounding: AcRounding = .nearest,

    /// Selects which small AC coefficients become zero before entropy coding.
    pub const AcRounding = enum {
        /// Round to the nearest multiple of the quantizer, with ties away from zero.
        nearest,
        /// Zero magnitudes below five eighths of the quantizer step, rounding that threshold up to
        /// a half coefficient. Larger magnitudes still round to nearest.
        wider_zero_bin,
    };

    /// DCT frame organization. Extended sequential and progressive support either entropy coder.
    pub const Process = enum {
        /// Baseline for eight-bit Huffman coding with DC and AC slots 0 or 1. Otherwise use
        /// extended sequential coding.
        automatic,
        /// SOF0, eight-bit sequential coding.
        baseline,
        /// Eight- or twelve-bit sequential coding (SOF1 for Huffman, SOF9 for arithmetic).
        extended_sequential,
        /// Eight- or twelve-bit progressive coding (SOF2 for Huffman, SOF10 for arithmetic).
        progressive,
    };

    /// A scan carries some or all of the coefficients for selected components. Sequential scans
    /// carry complete blocks. Progressive scans can separate averages from detail and send
    /// additional bits of the same coefficients later.
    pub const Scans = union(enum) {
        /// Group sequential components or progressive DC together. With optimized progressive
        /// Huffman coding, split full-precision AC bands when they are likely to use fewer bits.
        automatic,
        /// Use one sequential scan, or one progressive DC scan followed by one AC scan per
        /// component.
        interleaved,
        /// Give each component its own sequential or DC scan.
        separate,
        /// Progressive only. Send DC and AC down to bit one, then send the remaining low bits.
        successive_approximation,
        /// Process these scans in order, using zero-based frame indices.
        custom: []const Scan,
    };

    /// One pass in a custom script. In progressive pictures send each component's DC value before
    /// its AC bands. Each AC scan covers one component. Finish every coefficient at bit zero,
    /// including any bands split across several passes.
    pub const Scan = struct {
        /// Increasing zero-based indices into `ImageInput.components`. Select at least one.
        components: []const u2,
        /// First coefficient in JPEG zigzag order.
        spectral_start: u8 = 0,
        /// Last coefficient in JPEG zigzag order, inclusive.
        spectral_end: u8 = 63,
        /// Zero for a band's first scan. For a refinement, supply the previous lowest bit and set
        /// `current_bit` one lower.
        previous_bit: u4 = 0,
        /// Lowest bit carried by this scan. Sequential scans use zero.
        current_bit: u4 = 0,
        /// Interval in scan MCUs. Null inherits the picture interval.
        restart_interval: ?u16 = null,
    };

    /// Luminance and chrominance matrices from T.81 Annex K, scaled by one half with rounding up.
    pub const default_quantizers = [_]Quantization{
        halfQuantizer(.{
            16,  11, 10, 16,  24,  40,  51, 61,  12,  12, 14, 19, 26, 58, 60,  55,  14,  13,  16,
            24,  40, 57, 69,  56,  14,  17, 22,  29,  51, 87, 80, 62, 18, 22,  37,  56,  68,  109,
            103, 77, 24, 35,  55,  64,  81, 104, 113, 92, 49, 64, 78, 87, 103, 121, 120, 101, 72,
            92,  95, 98, 112, 100, 103, 99,
        }),
        halfQuantizer(.{
            17, 18, 24, 47, 99, 99, 99, 99, 18, 21, 26, 66, 99, 99, 99, 99, 24, 26, 56, 99, 99, 99,
            99, 99, 47, 66, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99,
            99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99,
        }),
    };

    /// Generates natural-order Y, Cb and Cr tables for eight-bit 4:2:0 YCbCr. Supply them as
    /// `quantization_tables` and select destinations 0, 1 and 2 on the respective components. The
    /// arguments set the Y and Cb DC steps. Cr starts with a step one tenth larger than Cb. Steps
    /// grow with horizontal and vertical frequency, round to nearest, and stay in 1–255.
    pub fn ycbcr420Quantizers(luma_dc_step: u8, blue_dc_step: u8) [3]Quantization {
        var tables: [3]Quantization = undefined;
        // The far corner is seven positions along each axis. Its step is 60% larger for luminance
        // and 40% larger for chroma than at DC.
        const scale = 10 * (7 + 7);
        for (0..64) |index| {
            const frequency: u32 = @intCast(index / 8 + index % 8);
            const luma = @as(u32, luma_dc_step) * (scale + 6 * frequency);
            const blue = @as(u32, blue_dc_step) * (scale + 4 * frequency);
            tables[0][index] = roundedQuantizer(luma, scale);
            tables[1][index] = roundedQuantizer(blue, scale);
            tables[2][index] = roundedQuantizer(11 * blue, 10 * scale);
        }
        return tables;
    }

    fn roundedQuantizer(numerator: u32, comptime scale: u32) u16 {
        return @intCast(std.math.clamp((numerator + scale / 2) / scale, 1, 255));
    }

    fn halfQuantizer(values: Quantization) Quantization {
        var result: Quantization = undefined;
        for (&result, values) |*entry, value| entry.* = (value + 1) / 2;
        return result;
    }
};

/// Encodes the difference between each sample and a prediction from its neighbors. The predictor
/// can change the file size. Only the point transform discards sample bits.
pub const Predictive = struct {
    /// Neighbor predictor for generated scans, from 1 through 7. The default uses the sample on the
    /// left where available.
    predictor: u3 = 1,
    /// Low bits erased in generated scans. Zero preserves every sample.
    point_transform: u4 = 0,
    /// Grouping or explicit scan descriptions.
    scans: Scans = .interleaved,

    /// Predictive component grouping.
    pub const Scans = union(enum) {
        /// Group all components into one scan.
        interleaved,
        /// Give each component its own scan.
        separate,
        /// Include each component exactly once. Each scan supplies its own predictor and point
        /// transform, independent of the settings for generated scans.
        custom: []const Scan,
    };

    /// One predictive scan with an independent predictor and point transform.
    pub const Scan = struct {
        /// Increasing zero-based indices into `ImageInput.components`. Select at least one.
        components: []const u2,
        /// Neighbor predictor, from 1 through 7.
        predictor: u3 = 1,
        /// Low bits erased before prediction. Must be less than frame precision.
        point_transform: u4 = 0,
        /// Interval in scan MCUs, a multiple of the scan's MCU columns. Null inherits.
        restart_interval: ?u16 = null,
    };
};

/// Optional records written before the frame. Keep borrowed slices unchanged through encoding,
/// including repeated writes from a prepared encoder. The input color model determines whether the
/// writer adds an Adobe marker.
pub const Metadata = struct {
    /// JFIF 1.02 for eight-bit grayscale or YCbCr. Component identifiers must start at one and
    /// increase by one in frame order.
    jfif: ?Jfif = null,
    /// TIFF bytes without the Exif signature. The writer adds the signature and copies the bytes
    /// without parsing the directories. Empty omits the record.
    exif: []const u8 = &.{},
    /// Original ICC bytes. The writer splits them into numbered APP2 records without checking the
    /// profile contents. Empty omits the profile.
    icc_profile: []const u8 = &.{},
    /// Raw comments in file order. Each has its own COM record and can hold up to 65533 bytes.
    comments: []const []const u8 = &.{},

    /// Pixel density and an optional preview. The default ratio of one to one describes square
    /// pixels without specifying a print size.
    pub const Jfif = struct {
        /// Interpretation of both density fields.
        density_unit: Source.Jfif.DensityUnit = .aspect_ratio,
        /// Stored horizontal pixel density. Must be nonzero.
        horizontal_density: u16 = 1,
        /// Stored vertical pixel density. Must be nonzero.
        vertical_density: u16 = 1,
        /// Optional packed thumbnail stored alongside the density fields.
        thumbnail: ?Thumbnail = null,

        /// Preview supplied as RGB triples, starting at the top left. Supply the preview pixels
        /// separately from the main picture.
        pub const Thumbnail = struct {
            /// Nonzero width in pixels.
            width: u8,
            /// Nonzero height in pixels.
            height: u8,
            /// Exactly width times height RGB triples in row order.
            pixels: []const [3]u8,
        };
    };
};

/// Picture coding, table selection and resource policy.
pub const Options = struct {
    /// Process and scan settings.
    coding: Coding = .{ .dct = .{} },
    /// Entropy coding and its table policy for all scans.
    entropy: Entropy = .{ .huffman = .optimized },
    /// Number of minimum coded units (MCUs) between resets of the coding state. For predictive
    /// coding, choose a whole number of scan rows. Zero disables restart markers.
    restart_interval: u16 = 0,
    /// Optional metadata emitted alongside the frame declarations.
    metadata: Metadata = .{},
    /// Independent dimension, storage and traversal limits.
    limits: Limits = .{},

    /// Compression process for the supplied native components.
    pub const Coding = union(enum) {
        /// Quantized sequential or progressive frequency blocks.
        dct: Dct,
        /// Sample differences at two through sixteen bits.
        predictive: Predictive,
    };
};

/// Invalid image, samples, scan order, table settings, metadata or resource limits.
pub const Error = error{
    InvalidImage,
    InvalidSample,
    InvalidQuantization,
    InvalidScanScript,
    InvalidHuffmanTable,
    InvalidConditioning,
    MissingHuffmanSymbol,
    InvalidMetadata,
    DimensionBudgetExceeded,
    PixelBudgetExceeded,
    ScratchBudgetExceeded,
    OutputBudgetExceeded,
    MetadataLimitExceeded,
    WorkBudgetExceeded,
    SizeOverflow,
};

/// An encoding failure or an exhausted allocator.
pub const AllocError = Error || std.mem.Allocator.Error;

/// Caller storage is too small or overlaps the prepared inputs or scratch.
pub const WriteError = error{ DestinationTooSmall, OverlappingStorage };

/// Preparation or caller storage failure.
pub const IntoError = AllocError || WriteError;

/// Allocates and returns one complete JPEG. Pass `.{}` for sequential DCT with optimized Huffman
/// codes. The result can outlive the input samples. Free it with `allocator`. The buffer grows up
/// to the output limit. Single-scan sequential arithmetic DCT uses fixed-size coefficient workspace
/// on the stack.
pub fn alloc(allocator: std.mem.Allocator, image: ImageInput, options: Options) AllocError![]u8 {
    var writer = PictureWriter.growing(allocator, options.limits.maximum_output_bytes);
    defer writer.deinit();
    // Retire the coefficients before resizing the allocation to its exact length.
    {
        var picture = try PictureEncoder.init(allocator, image, options, .owned);
        defer picture.deinit(allocator);
        try picture.write(&writer);
    }
    return writer.toOwnedSlice();
}

/// Writes one JPEG into caller storage. Save or send just the returned slice. It borrows the start
/// of `destination` and leaves spare capacity untouched. Failure preserves the entire buffer. Keep
/// output and scratch storage separate from each other and from the input. Use `Prepared` directly
/// to learn the exact size before choosing a buffer.
pub fn into(
    scratch_allocator: std.mem.Allocator,
    image: ImageInput,
    destination: []u8,
    options: Options,
) IntoError![]u8 {
    var prepared = try Prepared.initAlloc(scratch_allocator, image, options);
    defer prepared.deinit(scratch_allocator);
    return prepared.writeInto(destination);
}

test alloc {
    const allocator = testing.allocator;
    const samples = [_]u16{ 0, 1023, 553 };
    const input: ImageInput = .{
        .width = samples.len,
        .height = 1,
        .precision = 10,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .words = &samples } }},
    };
    const bytes = try alloc(
        allocator,
        input,
        .{ .coding = .{ .predictive = .{} }, .entropy = .{ .arithmetic = .{} } },
    );
    defer allocator.free(bytes);

    const source = try Source.open(bytes, .{});
    var decoded = try decode.nativeAlloc(u16, allocator, source, .{});
    defer decoded.deinit(allocator);
    try testing.expectEqualSlices(u16, &samples, decoded.plane(0).?.samples);

    // DCT uses eight or twelve bits.
    try testing.expectError(error.InvalidImage, alloc(allocator, input, .{}));
}

const one_code: HuffmanDefinition = .{
    .counts = .{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
};
const zeros: HuffmanTables = .{
    .dc = .{ one_code, null, null, null },
    .ac = .{ one_code, null, null, null },
};

test "one-block baseline JPEG matches authored marker and entropy bytes" {
    const image: ImageInput = .{
        .width = 1,
        .height = 1,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &.{128} } }},
    };
    const quantizers = [_]Quantization{@splat(1)};
    const options: Options = .{
        .coding = .{ .dct = .{ .quantization_tables = &quantizers } },
        .entropy = .{ .huffman = .{ .custom = &zeros } },
    };
    // Both Huffman symbols are zero with code zero. Six one bits seal the scan byte.
    const expected = [_]u8{ 0xff, 0xd8, 0xff, 0xdb, 0, 67, 0 } ++
        @as([64]u8, @splat(1)) ++
        [_]u8{ 0xff, 0xc0, 0, 11, 8, 0, 1, 0, 1, 1, 1, 0x11, 0 } ++
        [_]u8{ 0xff, 0xc4, 0, 38, 0, 1 } ++
        @as([16]u8, @splat(0)) ++
        [_]u8{ 0x10, 1 } ++
        @as([16]u8, @splat(0)) ++
        [_]u8{ 0xff, 0xda, 0, 8, 1, 1, 0, 0, 63, 0, 0x3f, 0xff, 0xd9 };

    const allocator = testing.allocator;
    var prepared = try Prepared.initAlloc(allocator, image, options);
    defer prepared.deinit(allocator);
    try testing.expectEqual(expected.len, prepared.encodedSize());
    var destination: [expected.len + 1]u8 = @splat(0xa5);
    try testing.expectError(
        error.DestinationTooSmall,
        prepared.writeInto(destination[0 .. expected.len - 1]),
    );
    try testing.expectEqual(@as([expected.len + 1]u8, @splat(0xa5)), destination);
    for (0..2) |_| {
        const replay = try prepared.writeInto(&destination);
        try testing.expectEqualSlices(u8, &expected, replay);
        try testing.expectEqual(0xa5, destination[expected.len]);
    }
    const source = try Source.open(&expected, .{});
    var native = try decode.nativeAlloc(u8, allocator, source, .{});
    defer native.deinit(allocator);
    try testing.expectEqualSlices(u8, &.{128}, native.storage);
    try testing.checkAllAllocationFailures(allocator, encodeOne, .{ image, options });

    var corrupt = image;
    corrupt.components = &.{.{ .id = 1, .samples = .{ .bytes = &.{129} } }};
    @memset(&destination, 0xa5);
    try testing.expectError(
        error.MissingHuffmanSymbol,
        into(allocator, corrupt, &destination, options),
    );
    try testing.expectEqual(@as([expected.len + 1]u8, @splat(0xa5)), destination);

    destination[0] = 128;
    corrupt.components = &.{.{ .id = 1, .samples = .{ .bytes = destination[0..1] } }};
    try testing.expectError(
        error.OverlappingStorage,
        into(allocator, corrupt, &destination, options),
    );
    try testing.expectEqual(128, destination[0]);
}

fn encodeOne(allocator: std.mem.Allocator, image: ImageInput, options: Options) !void {
    const bytes = try alloc(allocator, image, options);
    defer allocator.free(bytes);
    try testing.expectEqualSlices(u8, &.{ 0xff, 0xd8 }, bytes[0..2]);
}

test "owned output grows within its limit and frees partial allocations" {
    const allocator = testing.allocator;
    const pixels = [_]u16{ 4095, 31, 2048, 7 };
    const image: ImageInput = .{
        .width = 2,
        .height = 2,
        .precision = 12,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .words = &pixels } }},
    };
    const comment: [3001]u8 = @splat(0x43);
    const options: Options = .{
        .coding = .{ .predictive = .{} },
        .entropy = .{ .arithmetic = .{} },
        .metadata = .{ .comments = &.{ &comment, &comment, &comment } },
    };
    var prepared = try Prepared.initAlloc(allocator, image, options);
    defer prepared.deinit(allocator);
    const expected = try allocator.alloc(u8, prepared.encodedSize());
    defer allocator.free(expected);
    _ = try prepared.writeInto(expected);

    var limited = options;
    limited.limits.maximum_output_bytes = expected.len;
    const wire = try alloc(allocator, image, limited);
    defer allocator.free(wire);
    try testing.expectEqualSlices(u8, expected, wire);

    limited.limits.maximum_output_bytes -= 1;
    try testing.expectError(error.OutputBudgetExceeded, alloc(allocator, image, limited));

    // Force allocation and copy when the destination grows or shrinks.
    var no_remap = testing.FailingAllocator.init(allocator, .{ .resize_fail_index = 0 });
    try testing.checkAllAllocationFailures(no_remap.allocator(), encodeOne, .{ image, options });
}

test "one arithmetic DCT block emits the independently selected interval" {
    const image: ImageInput = .{
        .width = 1,
        .height = 1,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &.{129} } }},
    };
    const quantizers = [_]Quantization{@splat(8)};
    var options: Options = .{
        .coding = .{ .dct = .{ .quantization_tables = &quantizers } },
        .entropy = .{ .arithmetic = .{} },
    };
    // The DC difference is +1, so the decisions are nonzero, positive and unit magnitude, followed
    // by AC end-of-block. The final interval contains the binary fraction 0xb800/65536.
    const expected = [_]u8{ 0xff, 0xd8, 0xff, 0xdb, 0, 67, 0 } ++
        @as([64]u8, @splat(8)) ++
        [_]u8{ 0xff, 0xc9, 0, 11, 8, 0, 1, 0, 1, 1, 1, 0x11, 0 } ++
        [_]u8{ 0xff, 0xda, 0, 8, 1, 1, 0, 0, 63, 0, 0xb8, 0xff, 0xd9 };

    const allocator = testing.allocator;
    var prepared = try Prepared.initAlloc(allocator, image, options);
    defer prepared.deinit(allocator);
    var destination: [expected.len + 1]u8 = @splat(0xa5);
    try testing.expectEqual(expected.len, prepared.encodedSize());
    try testing.expectError(error.DestinationTooSmall, prepared.writeInto(destination[0..4]));
    try testing.expectEqual(@as([expected.len + 1]u8, @splat(0xa5)), destination);
    for (0..2) |_|
        try testing.expectEqualSlices(u8, &expected, try prepared.writeInto(&destination));
    try testing.expectEqual(0xa5, destination[expected.len]);
    const source = try Source.open(&expected, .{});
    var native = try decode.nativeAlloc(u8, allocator, source, .{});
    defer native.deinit(allocator);
    try testing.expectEqualSlices(u8, &.{129}, native.storage);
    try testing.checkAllAllocationFailures(allocator, encodeOne, .{ image, options });

    options.entropy.arithmetic.ac[0] = 0;
    @memset(&destination, 0xa5);
    try testing.expectError(
        error.InvalidConditioning,
        into(allocator, image, &destination, options),
    );
    try testing.expectEqual(@as([expected.len + 1]u8, @splat(0xa5)), destination);
}

test "owned single-scan arithmetic DCT matches prepared output with padded MCUs and restarts" {
    const allocator = testing.allocator;
    const width = 19;
    const height = 19;
    const stride = width * 2 + 3;
    const chroma_area = ((width + 1) / 2) * ((height + 1) / 2);
    var luma: [stride * height]u16 = @splat(4096);
    var blue: [chroma_area]u16 = undefined;
    var red: [chroma_area]u16 = undefined;
    for (0..height) |y| {
        for (0..width) |x| luma[y * stride + x * 2] = @intCast((241 * x + 319 * y) % 4096);
    }
    for (&blue, &red, 0..) |*cb, *cr, i| {
        cb.* = @intCast((117 * i + 181) % 4096);
        cr.* = @intCast((277 * i + 493) % 4096);
    }
    const image: ImageInput = .{
        .width = width,
        .height = height,
        .precision = 12,
        .color = .ycbcr,
        .components = &.{
            .{
                .id = 1,
                .horizontal_sampling = 2,
                .vertical_sampling = 2,
                .pixel_stride = 2,
                .row_stride = stride,
                .samples = .{ .words = &luma },
            },
            .{ .id = 2, .quantization_table = 1, .ac_table = 1, .samples = .{ .words = &blue } },
            .{ .id = 3, .quantization_table = 1, .ac_table = 1, .samples = .{ .words = &red } },
        },
    };
    const comment: [997]u8 = @splat(0x4a);
    var options: Options = .{
        .coding = .{
            .dct = .{
                .quantization_tables = &.{ @splat(19), @splat(513) },
                .ac_rounding = .wider_zero_bin,
                .scans = .{ .custom = &.{.{ .components = &.{ 0, 1, 2 }, .restart_interval = 1 }} },
            },
        },
        .entropy = .{ .arithmetic = .{ .ac = .{ 8, 22, 5, 5 } } },
        .restart_interval = 7,
        .metadata = .{ .comments = &.{&comment} },
    };
    var prepared = try Prepared.initAlloc(allocator, image, options);
    defer prepared.deinit(allocator);
    const destination = try allocator.alloc(u8, prepared.encodedSize());
    defer allocator.free(destination);
    const expected = try prepared.writeInto(destination);

    options.limits.maximum_scratch_bytes = 0;
    options.limits.maximum_output_bytes = expected.len;
    options.limits.maximum_unit_visits = 24; // Four MCUs of six blocks each.
    const wire = try alloc(allocator, image, options);
    defer allocator.free(wire);
    try testing.expectEqualSlices(u8, expected, wire);
    const source = try Source.open(wire, .{});
    try testing.expectEqual(.arithmetic_sequential, source.header.first_process);
    var native = try decode.nativeAlloc(u16, allocator, source, .{});
    defer native.deinit(allocator);
    try testing.expectEqual(width, native.width);
    try testing.expectEqual(height, native.height);

    var no_remap = testing.FailingAllocator.init(allocator, .{ .resize_fail_index = 0 });
    try testing.checkAllAllocationFailures(no_remap.allocator(), encodeOne, .{ image, options });
    try testing.expectError(
        error.ScratchBudgetExceeded,
        Prepared.initAlloc(allocator, image, options),
    );
    options.limits.maximum_output_bytes -= 1;
    try testing.expectError(error.OutputBudgetExceeded, alloc(allocator, image, options));
    options.limits.maximum_output_bytes = expected.len;
    options.limits.maximum_unit_visits -= 1;
    try testing.expectError(error.WorkBudgetExceeded, alloc(allocator, image, options));
    options.limits.maximum_unit_visits = 24;
    options.coding.dct.scans = .separate;
    try testing.expectError(error.ScratchBudgetExceeded, alloc(allocator, image, options));
}

test "progressive spectral and refinement scans preserve sequential DCT reconstruction" {
    const width = 35;
    const height = 19;
    var luma: [width * height]u8 = undefined;
    var blue: [18 * 10]u8 = undefined;
    var red: [18 * 10]u8 = undefined;
    for (&luma, 0..) |*value, index| value.* = @truncate(21 * index + 131 * (index / width));
    for (&blue, &red, 0..) |*cb, *cr, index| {
        cb.* = @truncate(255 - (index * 17 % 256));
        cr.* = @truncate(index * 33);
    }
    const components: [3]ImageInput.Component = .{
        .{
            .id = 1,
            .horizontal_sampling = 2,
            .vertical_sampling = 2,
            .samples = .{ .bytes = &luma },
        },
        .{
            .id = 2,
            .dc_table = 1,
            .ac_table = 1,
            .quantization_table = 1,
            .samples = .{ .bytes = &blue },
        },
        .{
            .id = 3,
            .dc_table = 1,
            .ac_table = 1,
            .quantization_table = 1,
            .samples = .{ .bytes = &red },
        },
    };
    const image: ImageInput = .{
        .width = width,
        .height = height,
        .color = .ycbcr,
        .components = &components,
    };
    const allocator = testing.allocator;
    const wire = try alloc(allocator, image, .{ .restart_interval = 2 });
    defer allocator.free(wire);
    var expected = try decode.nativeAlloc(u8, allocator, try Source.open(wire, .{}), .{});
    defer expected.deinit(allocator);
    const conditioning: ArithmeticConditioning = .{
        .dc = .{ .{ .lower = 1, .upper = 5 }, .{}, .{}, .{} },
        .ac = .{ 9, 18, 5, 5 },
    };
    for ([_]Entropy{ .{ .huffman = .optimized }, .{ .arithmetic = conditioning } }) |entropy| {
        for ([_]Dct.Scans{ .interleaved, .separate, .successive_approximation }) |scans| {
            const progressive = try alloc(
                allocator,
                image,
                .{
                    .coding = .{ .dct = .{ .process = .progressive, .scans = scans } },
                    .entropy = entropy,
                    .restart_interval = 2,
                },
            );
            defer allocator.free(progressive);
            var actual = try decode.nativeAlloc(
                u8,
                allocator,
                try Source.open(progressive, .{}),
                .{},
            );
            defer actual.deinit(allocator);
            try testing.expectEqualSlices(u8, expected.storage, actual.storage);
        }
    }
}

test "predictive script uses per-scan point transforms, sampled planes and restarts" {
    const luma = [_]u16{ 0, 32768, 65535, 1, 23, 25, 74, 29, 88, 250, 0, 255, 32768, 77, 7 };
    const blue = [_]u16{ 1, 6, 65535, 8, 3, 19 };
    const red = [_]u16{ 65535, 128, 32768, 129, 0, 63 };
    const components: [3]ImageInput.Component = .{
        .{
            .id = 1,
            .horizontal_sampling = 2,
            .vertical_sampling = 2,
            .samples = .{ .words = &luma },
        },
        .{ .id = 2, .dc_table = 2, .samples = .{ .words = &blue } },
        .{ .id = 3, .dc_table = 3, .samples = .{ .words = &red } },
    };
    const image: ImageInput = .{
        .width = 5,
        .height = 3,
        .precision = 16,
        .color = .ycbcr,
        .components = &components,
    };
    const script = [_]Predictive.Scan{
        .{ .components = &.{0}, .predictor = 4, .restart_interval = 5 },
        .{ .components = &.{1}, .predictor = 7, .point_transform = 1, .restart_interval = 3 },
        .{ .components = &.{2}, .predictor = 5, .point_transform = 2 },
    };
    const allocator = testing.allocator;
    const conditioning: ArithmeticConditioning = .{
        .dc = .{ .{}, .{}, .{ .lower = 2, .upper = 4 }, .{ .upper = 3 } },
    };
    for ([_]Entropy{ .{ .huffman = .optimized }, .{ .arithmetic = conditioning } }) |entropy| {
        const wire = try alloc(
            allocator,
            image,
            .{
                .coding = .{ .predictive = .{ .scans = .{ .custom = &script } } },
                .entropy = entropy,
            },
        );
        defer allocator.free(wire);
        const source = try Source.open(wire, .{});
        const process: Source.Process = if (entropy == .arithmetic)
            .arithmetic_lossless
        else
            .lossless;
        try testing.expectEqual(process, source.header.first_process);
        try testing.expectEqual(3, source.header.scan_count);
        var picture = try decode.nativeAlloc(u16, allocator, source, .{});
        defer picture.deinit(allocator);
        try testing.expectEqualSlices(u16, &luma, picture.plane(0).?.samples);
        try testing.expectEqualSlices(u16, &.{ 0, 6, 65534, 8, 2, 18 }, picture.plane(1).?.samples);
        try testing.expectEqualSlices(
            u16,
            &.{ 65532, 128, 32768, 128, 0, 60 },
            picture.plane(2).?.samples,
        );

        const interleaved = try alloc(
            allocator,
            image,
            .{
                .coding = .{ .predictive = .{ .predictor = 6 } },
                .entropy = entropy,
                .restart_interval = 3,
            },
        );
        defer allocator.free(interleaved);
        var lossless = try decode.nativeAlloc(
            u16,
            allocator,
            try Source.open(interleaved, .{}),
            .{},
        );
        defer lossless.deinit(allocator);
        try testing.expectEqualSlices(u16, &luma, lossless.plane(0).?.samples);
        try testing.expectEqualSlices(u16, &blue, lossless.plane(1).?.samples);
        try testing.expectEqualSlices(u16, &red, lossless.plane(2).?.samples);
    }
}

test "JPEG metadata writes the JFIF preview, Exif, split ICC and bounded comments" {
    const image: ImageInput = .{
        .width = 1,
        .height = 1,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &.{128} } }},
    };
    const tiff = [_]u8{
        'I', 'I', 42, 0, 8, 0, 0, 0, 1, 0, 18, 1, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0, 0, 0, 0, 0,
    };
    const allocator = testing.allocator;
    const profile = try allocator.alloc(u8, 65523);
    defer allocator.free(profile);
    for (profile, 0..) |*byte, index| byte.* = @truncate(17 * index);
    var options: Options = .{
        .metadata = .{
            .jfif = .{
                .density_unit = .pixels_per_inch,
                .horizontal_density = 96,
                .vertical_density = 97,
                .thumbnail = .{ .width = 1, .height = 1, .pixels = &.{.{ 4, 17, 63 }} },
            },
            .exif = &tiff,
            .icc_profile = profile,
            .comments = &.{&.{ 0x88, 0xff, 0, 0xd9 }},
        },
    };
    const wire = try alloc(allocator, image, options);
    defer allocator.free(wire);
    const source = try Source.open(wire, .{});
    const jfif = (try source.jfif()).?;
    try testing.expectEqual(options.metadata.jfif.?.density_unit, jfif.density_unit);
    try testing.expectEqual(96, jfif.horizontal_density);
    try testing.expectEqual(97, jfif.vertical_density);
    var thumbnails = source.thumbnails(.{});
    const thumb = (try thumbnails.next()).?;
    try testing.expectEqual([3]u8{ 4, 17, 63 }, thumb.rgbAt(0, 0).?);
    const exif = (try source.exif(.{})).?;
    try testing.expectEqual(.right_top, (try exif.orientation()).?);
    const chunks = (try source.icc(profile.len)).?;
    const assembled = try chunks.assembleAlloc(allocator);
    defer allocator.free(assembled);
    try testing.expectEqualSlices(u8, profile, assembled);
    const com = [_]u8{ 0xff, 0xfe, 0, 6, 0x88, 0xff, 0, 0xd9 };
    try testing.expect(std.mem.indexOf(u8, wire, &com) != null);

    options.limits.maximum_metadata_bytes = 80;
    try testing.expectError(error.MetadataLimitExceeded, alloc(allocator, image, options));
}

test "a reordered progressive script must introduce and refine each band exactly once" {
    const script = [_]Dct.Scan{
        .{ .components = &.{0}, .spectral_end = 0, .current_bit = 2 },
        .{ .components = &.{0}, .spectral_start = 21, .current_bit = 1 },
        .{ .components = &.{0}, .spectral_start = 1, .spectral_end = 20 },
        .{ .components = &.{0}, .spectral_end = 0, .previous_bit = 2, .current_bit = 1 },
        .{ .components = &.{0}, .spectral_end = 0, .previous_bit = 1 },
        .{ .components = &.{0}, .spectral_start = 21, .previous_bit = 1 },
    };
    const image: ImageInput = .{
        .width = 1,
        .height = 1,
        .precision = 12,
        .components = &.{.{ .id = 1, .samples = .{ .words = &.{2050} } }},
    };
    const allocator = testing.allocator;
    var options: Options = .{
        .coding = .{ .dct = .{ .process = .progressive, .scans = .{ .custom = &script } } },
    };
    const wire = try alloc(allocator, image, options);
    defer allocator.free(wire);
    const source = try Source.open(wire, .{});
    try testing.expectEqual(.progressive, source.header.first_process);
    try testing.expectEqual(script.len, source.header.scan_count);
    var decoded = try decode.nativeAlloc(u16, allocator, source, .{});
    defer decoded.deinit(allocator);
    try testing.expectEqualSlices(u16, &.{2050}, decoded.storage);

    options.coding.dct.scans.custom = script[0 .. script.len - 1];
    try testing.expectError(error.InvalidScanScript, alloc(allocator, image, options));
    options.coding.dct.scans.custom = &script;
    options.limits.maximum_output_bytes = wire.len - 1;
    try testing.expectError(error.OutputBudgetExceeded, alloc(allocator, image, options));
}

test "progressive table updates survive counted replay and fall back within the scratch limit" {
    const allocator = testing.allocator;
    const width = 64;
    const height = 48;
    var samples: [width * height]u8 = undefined;
    var random = std.Random.DefaultPrng.init(9301);
    random.random().bytes(&samples);
    const image: ImageInput = .{
        .width = width,
        .height = height,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &samples } }},
    };
    var options: Options = .{
        .coding = .{ .dct = .{ .process = .progressive, .scans = .successive_approximation } },
        .restart_interval = 7,
    };
    var prepared = try Prepared.initAlloc(allocator, image, options);
    defer prepared.deinit(allocator);
    try testing.expect(prepared.picture.entropy.huffman.progressive.updates().len != 0);
    const owned = try alloc(allocator, image, options);
    defer allocator.free(owned);
    const destination = try allocator.alloc(u8, prepared.encodedSize() + 1);
    defer allocator.free(destination);
    const guard = 0xab;
    @memset(destination, guard);
    try testing.expectEqualSlices(u8, owned, try prepared.writeInto(destination));
    try testing.expectEqual(guard, destination[owned.len]);
    try testing.checkAllAllocationFailures(allocator, encodeOne, .{ image, options });

    options.limits.maximum_scratch_bytes = std.mem.sliceAsBytes(
        prepared.picture.encoder.blocks,
    ).len;
    const shared = try alloc(allocator, image, options);
    defer allocator.free(shared);
    try testing.expect(owned.len < shared.len);
    var expected = try decode.nativeAlloc(u8, allocator, try Source.open(shared, .{}), .{});
    defer expected.deinit(allocator);
    var actual = try decode.nativeAlloc(u8, allocator, try Source.open(owned, .{}), .{});
    defer actual.deinit(allocator);
    try testing.expectEqualSlices(u8, expected.storage, actual.storage);
}

test "automatic sparse progression preserves samples, table choices and scan limits" {
    const allocator = testing.allocator;
    const width = 256;
    const height = 128;
    const blocks = width * height / 64;
    var samples: [width * height]u8 = undefined;
    for (&samples, 0..) |*sample, index| sample.* = @intCast(18 * (index % 8));
    const image: ImageInput = .{
        .width = width,
        .height = height,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = &samples } }},
    };
    const options: Options = .{
        .coding = .{ .dct = .{ .process = .progressive, .quantization_tables = &.{@splat(128)} } },
        .restart_interval = 128,
    };
    const automatic = try alloc(allocator, image, options);
    defer allocator.free(automatic);
    const source = try Source.open(automatic, .{});
    try testing.expectEqual(3, source.header.scan_count);

    var prepared = try Prepared.initAlloc(allocator, image, options);
    defer prepared.deinit(allocator);
    for ([_][2]u8{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, 63 } }, 0..) |band, index| {
        const scan = try prepared.picture.scans.get(index);
        try testing.expectEqual(band, [2]u8{ scan.spectral_start, scan.spectral_end });
        try testing.expectEqual(0, scan.current_bit);
        try testing.expectEqual(options.restart_interval, scan.restart_interval);
    }
    const destination = try allocator.alloc(u8, prepared.encodedSize() + 1);
    defer allocator.free(destination);
    @memset(destination, 0xa5);
    try testing.expectEqualSlices(u8, automatic, try prepared.writeInto(destination));
    try testing.expectEqual(0xa5, destination[automatic.len]);

    var fixed_options = options;
    fixed_options.coding.dct.scans = .interleaved;
    const fixed = try alloc(allocator, image, fixed_options);
    defer allocator.free(fixed);
    try testing.expect(automatic.len < fixed.len);
    var tables: decode.Tables = .{};
    var expected = try decode.nativeAlloc(
        u8,
        allocator,
        try Source.open(fixed, .{}),
        .{ .tables = &tables },
    );
    defer expected.deinit(allocator);
    var actual = try decode.nativeAlloc(u8, allocator, source, .{});
    defer actual.deinit(allocator);
    try testing.expectEqualSlices(u8, expected.storage, actual.storage);

    const definitions: HuffmanTables = .{ .dc = tables.dc, .ac = tables.ac };
    var custom = options;
    custom.entropy = .{ .huffman = .{ .custom = &definitions } };
    const supplied = try alloc(allocator, image, custom);
    defer allocator.free(supplied);
    try testing.expectEqualSlices(u8, fixed, supplied);
    for ([_]Limits{ .{ .maximum_scans = 2 }, .{ .maximum_unit_visits = 2 * blocks } }) |limits| {
        var constrained = options;
        constrained.limits = limits;
        const bounded = try alloc(allocator, image, constrained);
        defer allocator.free(bounded);
        try testing.expectEqualSlices(u8, fixed, bounded);
    }
    // Neither coefficient allocation nor table preparation can publish partial output.
    @memset(destination, 0xa5);
    for (0..2) |fail_index| {
        var failing = testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        try testing.expectError(
            error.OutOfMemory,
            into(failing.allocator(), image, destination, options),
        );
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        for (destination) |byte|
            try testing.expectEqual(0xa5, byte);
    }
}

test "YCbCr 4:2:0 quantizers use natural order and eight-bit steps" {
    const tables = Dct.ycbcr420Quantizers(10, 20);
    try testing.expectEqual([3]u16{ 10, 20, 22 }, .{ tables[0][0], tables[1][0], tables[2][0] });
    try testing.expectEqual([3]u16{ 13, 24, 26 }, .{ tables[0][7], tables[1][7], tables[2][7] });
    for (tables) |table|
        try testing.expectEqual(table[7], table[56]);
    try testing.expectEqual([3]u16{ 16, 28, 31 }, .{ tables[0][63], tables[1][63], tables[2][63] });

    try testing.expectEqual(@as([3]Quantization, @splat(@splat(1))), Dct.ycbcr420Quantizers(0, 0));
    try testing.expectEqual(
        @as([3]Quantization, @splat(@splat(255))),
        Dct.ycbcr420Quantizers(255, 255),
    );
}

test "automatic AC band selection reduces dense output at the same precision" {
    const allocator = testing.allocator;
    const dimension = 256;
    const blocks = dimension * dimension / 64;
    const samples = try allocator.alloc(u8, dimension * dimension);
    defer allocator.free(samples);
    var random = std.Random.DefaultPrng.init(9301);
    random.random().bytes(samples);
    const image: ImageInput = .{
        .width = dimension,
        .height = dimension,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .bytes = samples } }},
    };
    const options: Options = .{
        .coding = .{ .dct = .{ .process = .progressive } },
        .restart_interval = 64,
    };
    var fixed_options = options;
    fixed_options.coding.dct.scans = .interleaved;
    const fixed = try alloc(allocator, image, fixed_options);
    defer allocator.free(fixed);

    const compact = try alloc(allocator, image, options);
    defer allocator.free(compact);
    try testing.expect(compact.len < fixed.len);
    const source = try Source.open(compact, .{});
    try testing.expectEqual(3, source.header.scan_count);
    var expected = try decode.nativeAlloc(u8, allocator, try Source.open(fixed, .{}), .{});
    defer expected.deinit(allocator);
    var actual = try decode.nativeAlloc(u8, allocator, source, .{});
    defer actual.deinit(allocator);
    try testing.expectEqualSlices(u8, expected.storage, actual.storage);

    var bounded = options;
    bounded.limits.maximum_unit_visits = 2 * blocks;
    const constrained = try alloc(allocator, image, bounded);
    defer allocator.free(constrained);
    try testing.expectEqualSlices(u8, fixed, constrained);
}
