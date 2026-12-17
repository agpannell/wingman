//! Writes Radiance RGBE and XYZE pictures. Use alloc for an owned file, into for a caller buffer or
//! StreamEncoder for one row or column at a time in file order. To change compression while
//! preserving the original header and four-byte pixels, repack an opened source.

const std = @import("std");
const byte_ranges = @import("../common/byte_ranges.zig");
const ColorDescription = @import("ColorDescription.zig");
const EncodingPlan = @import("EncodingPlan.zig");
const ImageInput = @import("ImageInput.zig");
const Limits = @import("Limits.zig");
const PictureHeader = @import("PictureHeader.zig");
const quantization = @import("quantization.zig");
const ScanLayout = @import("ScanLayout.zig");
const ScanlineEncoder = @import("ScanlineEncoder.zig");
const Source = @import("Source.zig");
const testing = std.testing;

pub const StreamEncoder = @import("StreamEncoder.zig");
pub const Metadata = PictureHeader.Metadata;
pub const PacketMode = ScanlineEncoder.PacketMode;
pub const Quantization = quantization.Quantization;
pub const QuantizeError = quantization.Error;
pub const quantize = quantization.quantize;
pub const PlanError = EncodingPlan.Error;

/// Packet coding, sample quantization, header declarations and resource policy.
pub const Options = struct {
    /// How to store the four-byte pixels. Changing packet mode does not change their values.
    packets: PacketMode = .automatic,
    /// Black cutoff for floating-point input.
    quantization: Quantization = .radiance,
    /// Header values describing adjustments already applied to the pixels.
    metadata: Metadata = .{},
    /// Independent output, geometry, header, workspace and work ceilings.
    limits: Limits = .{},
};

/// Changes how an opened picture stores its pixels. The header, scan order and four-byte pixel
/// values come from the source.
pub const RepackOptions = struct {
    /// One coding for every output scanline.
    packets: PacketMode = .automatic,
    /// Ceilings applied to the new picture. The source also retains its own read policy.
    limits: Limits = .{},
};

/// A caller slice is too small or complete offered spans overlap.
const BackingError = error{ ScratchTooSmall, OverlappingStorage };
const PictureError = PlanError || PictureHeader.Error;
const StoredInputError = Source.ScanlinesError || Source.Scanlines.Error || ScanlineEncoder
    .StoredError;

/// Header, layout, workspace, resource or floating-point value failure.
pub const Error = PictureError || Raster.ShapeError || BackingError || QuantizeError;

/// A picture failure or insufficient caller destination capacity.
pub const IntoError = Error || error{DestinationTooSmall};

/// A picture failure or allocator failure.
pub const AllocError = Error || std.mem.Allocator.Error;

/// A source packet, header, resource or workspace failure, or a packet marker collision.
pub const RepackError = PictureError || BackingError || StoredInputError;

/// A repack failure or insufficient caller destination capacity.
pub const RepackIntoError = RepackError || error{DestinationTooSmall};

/// A repack failure or allocator failure.
pub const RepackAllocError = RepackError || std.mem.Allocator.Error;

/// Returns the temporary byte count for one row or column and its packet buffers. Use the same
/// layout, packet mode and limits when writing. Header and pixel values are checked separately.
pub fn scratchBytes(layout: ScanLayout, packets: PacketMode, limits: Limits) PlanError!usize {
    const plan: EncodingPlan = try .init(layout, packets, limits, 1, 0);
    return plan.scanline.scratch_bytes;
}

/// Validates the picture and counts all file bytes, including the header. Keep the pixels and
/// options unchanged to use this size with into. Scratch can change. This call budgets one pass,
/// while into requires a work allowance for two.
pub fn encodedSize(image: ImageInput, scratch: []u8, options: Options) Error!usize {
    const raster: Raster = try .init(image, options.quantization);
    const picture = try prepareImage(image, options, 1);
    try checkStorage(picture, raster, scratch, &.{});
    return render(picture, raster, scratch, null);
}

/// Returns the part of destination containing the file. Spare capacity stays untouched and every
/// error preserves the entire destination. Scratch can change. Keep both full buffers separate from
/// each other, the input pixels, the metadata records and their text.
pub fn into(image: ImageInput, destination: []u8, scratch: []u8, options: Options) IntoError![]u8 {
    const raster: Raster = try .init(image, options.quantization);
    const picture = try prepareImage(image, options, 2);
    return encodeInto(picture, raster, destination, scratch);
}

/// Allocates the file and temporary storage. The encoder reserves room for the output before
/// writing and releases scratch before returning. Free the returned slice with the same allocator.
pub fn alloc(allocator: std.mem.Allocator, image: ImageInput, options: Options) AllocError![]u8 {
    const raster: Raster = try .init(image, options.quantization);
    const picture = try prepareImage(image, options, 1);
    return allocate(allocator, picture, raster, null);
}

/// Allocates the file and borrows reusable scratch sized by scratchBytes. Keep scratch separate
/// from the input pixels, the metadata records and their text. Free the exact returned slice with
/// the same allocator.
pub fn allocWithScratch(
    allocator: std.mem.Allocator,
    image: ImageInput,
    scratch: []u8,
    options: Options,
) AllocError![]u8 {
    const raster: Raster = try .init(image, options.quantization);
    const picture = try prepareImage(image, options, 1);
    return allocate(allocator, picture, raster, scratch);
}

/// Checks every source packet and the end of the file while counting the new file bytes. Size
/// scratch with scratchBytes using the source layout and the requested output settings. Scratch can
/// change.
pub fn repackedSize(source: Source, scratch: []u8, options: RepackOptions) RepackError!usize {
    const picture = try prepareSource(source, options, 1);
    try checkStorage(picture, source, scratch, &.{});
    return render(picture, source, scratch, null);
}

/// Returns the written prefix of destination. The original header bytes and four-byte pixels are
/// preserved. Keep the entire source, destination and scratch slices separate. On failure the
/// destination stays unchanged, but scratch can change.
pub fn repackInto(
    source: Source,
    destination: []u8,
    scratch: []u8,
    options: RepackOptions,
) RepackIntoError![]u8 {
    const picture = try prepareSource(source, options, 2);
    return encodeInto(picture, source, destination, scratch);
}

/// Allocates a complete file with the original header and four-byte pixels. The result is
/// independent of the source. Free the returned slice with the same allocator.
pub fn repackAlloc(
    allocator: std.mem.Allocator,
    source: Source,
    options: RepackOptions,
) RepackAllocError![]u8 {
    const picture = try prepareSource(source, options, 1);
    return allocate(allocator, picture, source, null);
}

const Picture = struct { header: PictureHeader, plan: EncodingPlan, header_size: usize };

fn prepareImage(image: ImageInput, options: Options, passes: u2) PictureError!Picture {
    const plan: EncodingPlan = try .init(image.layout, options.packets, options.limits, passes, 0);
    const header: PictureHeader = .{
        .contents = .{
            .generated = .{
                .layout = image.layout,
                .basis = image.basis,
                .metadata = options.metadata,
            },
        },
    };
    return .{
        .header = header,
        .plan = plan,
        .header_size = try plan.charge(0, try header.size(options.limits)),
    };
}

fn prepareSource(source: Source, options: RepackOptions, passes: u2) PictureError!Picture {
    const layout = source.header.layout;
    const packets = source.bytes.len - source.header.pixel_data_offset;
    const source_work = @as(u128, packets) + layout.pixelCount();
    const plan: EncodingPlan = try .init(
        layout,
        options.packets,
        options.limits,
        passes,
        source_work,
    );
    const header: PictureHeader = .{ .contents = .{ .preserved = source } };
    return .{
        .header = header,
        .plan = plan,
        .header_size = try plan.charge(0, try header.size(options.limits)),
    };
}

fn DataError(comptime Input: type) type {
    return if (Input == Source) StoredInputError else QuantizeError;
}

fn overlaps(picture: Picture, input: anytype, bytes: []const u8) bool {
    if (@TypeOf(
        input,
    ) == Raster and byte_ranges.overlaps(
        std.mem.sliceAsBytes(input.image.pixels),
        bytes,
    )) return true;
    return picture.header.overlaps(bytes);
}

fn checkStorage(picture: Picture, input: anytype, scratch: []u8, output: []u8) BackingError!void {
    if (scratch.len < picture.plan.scanline.scratch_bytes) return error.ScratchTooSmall;
    if (overlaps(
        picture,
        input,
        scratch,
    ) or overlaps(
        picture,
        input,
        output,
    ) or byte_ranges.overlaps(scratch, output)) return error.OverlappingStorage;
}

fn encodeInto(
    picture: Picture,
    input: anytype,
    destination: []u8,
    scratch: []u8,
) (DataError(
    @TypeOf(input),
) || EncodingPlan.BudgetError || BackingError || error{DestinationTooSmall})![]u8 {
    try checkStorage(picture, input, scratch, destination);
    if (@TypeOf(input) == Raster) {
        const bound = picture.plan.maximumSize(picture.header_size);
        if (bound <= @min(destination.len, picture.plan.byte_limit)) {
            try input.validate();
            const written = render(picture, input, scratch, destination) catch unreachable;
            return destination[0..written];
        }
    }
    const exact = try render(picture, input, scratch, null);
    if (destination.len < exact) return error.DestinationTooSmall;
    const output = destination[0..exact];
    // The same samples, header and mode already passed validation and exact sizing.
    _ = render(picture, input, scratch, output) catch unreachable;
    return output;
}

fn allocate(
    allocator: std.mem.Allocator,
    picture: Picture,
    input: anytype,
    caller_scratch: ?[]u8,
) (DataError(
    @TypeOf(input),
) || EncodingPlan.BudgetError || BackingError || std.mem.Allocator.Error)![]u8 {
    if (caller_scratch) |scratch| try checkStorage(picture, input, scratch, &.{});
    const output = try allocator.alloc(u8, picture.plan.outputCapacity(picture.header_size));
    errdefer allocator.free(output);
    const written = size: {
        // Reserve output first so a stack-like allocator can reclaim scratch before shrinking it.
        const scratch = caller_scratch orelse try allocator.alloc(
            u8,
            picture.plan.scanline.scratch_bytes,
        );
        defer if (caller_scratch == null) allocator.free(scratch);
        try checkStorage(picture, input, scratch, output);
        break :size try render(picture, input, scratch, output);
    };
    return allocator.realloc(output, written);
}

fn render(
    picture: Picture,
    input: anytype,
    scratch: []u8,
    output: ?[]u8,
) (DataError(@TypeOf(input)) || EncodingPlan.BudgetError)!usize {
    if (output) |destination| {
        var writer: std.Io.Writer = .fixed(destination[0..picture.header_size]);
        picture.header.write(&writer) catch unreachable;
    }
    var encoder: ScanlineEncoder = .init(picture.plan.scanline, scratch);
    const repacking = @TypeOf(input) == Source;
    var scanlines = if (repacking) try input.scanlines(encoder.words) else {};
    var written = picture.header_size;
    for (0..picture.plan.layout.scanlineCount()) |index| {
        if (repacking) {
            _ = (try scanlines.next()).?;
            try encoder.checkStored();
        } else {
            try input.fill(@intCast(index), encoder.words);
        }
        if (output) |destination| {
            const packets = encoder.encode();
            const end = try picture.plan.charge(written, packets.len);
            @memcpy(destination[written..end], packets);
            written = end;
        } else {
            written = try picture.plan.charge(written, encoder.encodedSize());
        }
    }
    if (repacking) _ = try scanlines.next();
    return written;
}

const Raster = struct {
    image: ImageInput,
    stride: usize,
    policy: Quantization,

    const ShapeError = error{ InvalidExtent, InvalidStride, SizeOverflow, TooFewPixels };

    fn init(image: ImageInput, policy: Quantization) ShapeError!Raster {
        const layout = image.layout;
        if (layout.width == 0 or layout.height == 0) return error.InvalidExtent;
        const stride = if (image.stride == 0) layout.width else image.stride;
        if (stride < layout.width) return error.InvalidStride;
        const earlier = std.math.mul(
            usize,
            layout.height - 1,
            stride,
        ) catch return error.SizeOverflow;
        const span = std.math.add(usize, earlier, layout.width) catch return error.SizeOverflow;
        if (image.pixels.len < span) return error.TooFewPixels;
        return .{ .image = image, .stride = stride, .policy = policy };
    }

    fn fill(self: Raster, index: u32, words: [][4]u8) QuantizeError!void {
        const layout = self.image.layout;
        const origin = layout.rasterPosition(index, 0).?;
        if (layout.order.scanlines == .rows) {
            const row = self.image.pixels[@as(usize, origin.y) * self.stride ..][0..layout.width];
            if (layout.order.horizontal == .left_to_right) {
                for (row, words) |pixel, *word| word.* = try quantize(pixel, self.policy);
            } else {
                for (words, 0..) |*word, x| word.* = try quantize(row[origin.x - x], self.policy);
            }
        } else {
            const upwards = layout.order.vertical == .bottom_to_top;
            for (words, 0..) |*word, offset| {
                const y = if (upwards) origin.y - offset else offset;
                word.* = try quantize(self.image.pixels[y * self.stride + origin.x], self.policy);
            }
        }
    }

    fn validate(self: Raster) QuantizeError!void {
        const layout = self.image.layout;
        for (0..layout.height) |y| {
            for (self.image.pixels[y * self.stride ..][0..layout.width]) |pixel|
                try quantization.validate(pixel);
        }
    }
};

test {
    _ = StreamEncoder;
}

test into {
    const padding: [3]f32 = @splat(std.math.nan(f32));
    const pixels: [5][3]f32 = .{
        .{ 1, 0.5, 0.25 },
        .{ 0, 2, 0 },
        padding,
        .{ 0, 0, 4 },
        .{ 0, 0, 0 },
    };
    const image: ImageInput = .{
        .layout = .{ .width = 2, .height = 2 },
        .pixels = &pixels,
        .stride = 3,
    };
    const header = "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 2 +X 2\n";
    const body = [_]u8{ 128, 64, 32, 129, 0, 128, 0, 130, 0, 0, 128, 131, 0, 0, 0, 0 };
    var destination: [96]u8 = @splat(0xee);
    var scratch: [16]u8 = @splat(0xae);
    try testing.expectEqual(8, try scratchBytes(image.layout, .automatic, .{}));
    try testing.expectEqual(header.len + body.len, try encodedSize(image, &scratch, .{}));
    const bytes = try into(image, &destination, &scratch, .{});
    try testing.expectEqualSlices(u8, header ++ body, bytes);
    for (destination[bytes.len..]) |byte| try testing.expectEqual(0xee, byte);
    for (scratch[8..]) |byte| try testing.expectEqual(0xae, byte);
    const owned = try alloc(testing.allocator, image, .{});
    defer testing.allocator.free(owned);
    try testing.expectEqualSlices(u8, bytes, owned);
    const borrowed = try allocWithScratch(testing.allocator, image, &scratch, .{});
    defer testing.allocator.free(borrowed);
    try testing.expectEqualSlices(u8, bytes, borrowed);
}

test "raster and writer paths preserve all signed orders across three packet modes" {
    const cases = [_][]const u8{
        "-Y 9 +X 8", "-Y 9 -X 8", "+Y 9 +X 8", "+Y 9 -X 8", "+X 8 -Y 9", "-X 8 -Y 9", "+X 8 +Y 9",
        "-X 8 +Y 9",
    };
    var pixels: [81][3]f32 = @splat(@splat(std.math.nan(f32)));
    for (0..9) |y| {
        for (0..8) |x| {
            const code: f32 = @floatFromInt(128 + y * 8 + x);
            pixels[y * 9 + x] = .{ code / 128, 8.0 / 128.0, 34.0 / 128.0 };
        }
    }
    for (cases) |resolution| {
        const layout = try ScanLayout.parseResolution(resolution);
        const image: ImageInput = .{
            .layout = layout,
            .pixels = &pixels,
            .stride = 9,
            .basis = .xyz,
        };
        for ([_]PacketMode{ .flat, .legacy_rle, .component_rle }) |mode| {
            const options: Options = .{ .packets = mode };
            var scratch: [128]u8 = undefined;
            var backing: [512]u8 = undefined;
            const bytes = try into(image, &backing, &scratch, options);
            const source = try Source.open(bytes, .{});
            try testing.expectEqual(.xyze, source.header.format);
            try testing.expectEqual(layout, source.header.layout);
            var raw: [9][4]u8 = undefined;
            var scanlines = try source.scanlines(&raw);

            var streamed: [512]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&streamed);
            var encoder = try StreamEncoder.init(&writer, layout, .xyz, &scratch, options);
            const columns = resolution[1] == 'X';
            const leftwards = if (columns) resolution[0] == '-' else resolution[5] == '-';
            const upwards = if (columns) resolution[5] == '+' else resolution[0] == '+';
            while (try scanlines.next()) |line| {
                var row: [9][3]f32 = undefined;
                for (line.pixels, 0..) |word, offset| {
                    const first = if (columns) line.index else offset;
                    const second = if (columns) offset else line.index;
                    const x = if (leftwards) 7 - first else first;
                    const y = if (upwards) 8 - second else second;
                    const expected: u8 = @intCast(128 + y * 8 + x);
                    try testing.expectEqual([4]u8{ expected, 8, 34, 129 }, word);
                    row[offset] = pixels[9 * y + x];
                }
                try encoder.writeScanline(row[0..line.pixels.len]);
            }
            try encoder.finish();
            try testing.expectEqualSlices(u8, bytes, writer.buffered());
        }
    }
}

test "metadata declarations preserve typed values and supplemental order" {
    var primaries = ColorDescription.Primaries.radiance;
    primaries.white = .{ 0.3127, 0.3290 };
    const image: ImageInput = .{
        .layout = .{ .width = 1, .height = 1 },
        .pixels = &.{.{ 1, 0, 0 }},
        .basis = .{ .rgb = primaries },
    };
    const records = [_]Source.Record{
        .{ .text = "VIEW= -vtv" },
        .{ .text = "SOFTWARE= test producer" },
        .{ .text = "VIEW= -vh 50" },
        .{ .text = "STUDIO_NOTE= keep order" },
    };
    var options: Options = .{
        .metadata = .{
            .records = &records,
            .exposure = 1e-200,
            .color_correction = .{ 0.25, 1, 16 },
            .pixel_aspect_ratio = 1.25,
            .gamma = 2.2,
        },
    };
    var output: [512]u8 = undefined;
    var scratch: [4]u8 = undefined;
    const source = try Source.open(try into(image, &output, &scratch, options), .{});
    try testing.expectEqual(
        Source.Metadata{
            .exposure = 1e-200,
            .color_correction = .{ 0.25, 1, 16 },
            .primaries = primaries,
            .pixel_aspect_ratio = 1.25,
            .gamma = 2.2,
        },
        source.header.metadata,
    );
    var cursor = source.records();
    while (cursor.next()) |record| {
        if (std.mem.eql(u8, record.text, records[0].text)) break;
    } else return error.MissingRecord;
    for (records[1..]) |record|
        try testing.expectEqualStrings(record.text, cursor.next().?.text);

    @memset(&output, 0xdd);
    options.metadata.records = &.{.{ .text = " FORMAT=32-bit_rle_xyze" }};
    try testing.expectError(error.InvalidMetadata, into(image, &output, &scratch, options));
    options.metadata.records = &.{.{ .text = "NOTE= one\nVIEW= injected" }};
    try testing.expectError(error.InvalidMetadata, into(image, &output, &scratch, options));
    options.metadata.records = &records;
    options.limits.maximum_header_records = records.len + 5;
    try testing.expectError(error.MetadataLimitExceeded, into(image, &output, &scratch, options));
    options.limits.maximum_header_records += 1;
    options.limits.maximum_header_bytes = 30;
    try testing.expectError(error.MetadataLimitExceeded, into(image, &output, &scratch, options));
    for (output) |byte|
        try testing.expectEqual(0xdd, byte);
}

test repackInto {
    const header =
        "#?RADIANCE\r\nSTUDIO_NOTE= untouched\r\nFORMAT=32-bit_rle_xyze\r\nVIEW= -vtv\r\n" ++
        "VIEW= -vh 51\r\n\r\n-Y 1 -X 8\r\n";
    const packet = [_]u8{ 2, 2, 0, 8, 136, 1, 136, 1, 136, 1, 136, 0 };
    const source = try Source.open(header ++ packet, .{});
    var scratch: [96]u8 = undefined;
    var output: [200]u8 = @splat(0xcc);
    for ([_]PacketMode{ .flat, .legacy_rle }) |mode| {
        try testing.expectError(
            error.ReservedPacketMarker,
            repackInto(source, &output, &scratch, .{ .packets = mode }),
        );
        for (output) |byte|
            try testing.expectEqual(0xcc, byte);
    }
    const mode: RepackOptions = .{ .packets = .component_rle };
    const output_size = try repackedSize(source, &scratch, mode);
    const bytes = try repackInto(source, &output, &scratch, mode);
    try testing.expectEqual(output_size, bytes.len);
    try testing.expectEqualSlices(u8, header ++ packet, bytes);
    const owned = try repackAlloc(testing.allocator, source, mode);
    defer testing.allocator.free(owned);
    try testing.expectEqualSlices(u8, bytes, owned);

    const invalid = try Source.open(header ++ packet ++ [_]u8{0}, .{});
    @memset(&output, 0xcc);
    try testing.expectError(error.TrailingData, repackInto(invalid, &output, &scratch, mode));
    for (output) |byte| try testing.expectEqual(0xcc, byte);
}

test "caller failures preserve full offered output and enforce work for both passes" {
    var pixels: [3][3]f32 = @splat(.{ 1, 0.5, 0 });
    const image: ImageInput = .{ .layout = .{ .width = 1, .height = 3 }, .pixels = &pixels };
    var output: [96]u8 = @splat(0xdd);
    var scratch: [8]u8 = @splat(0x99);
    const size = try encodedSize(image, &scratch, .{});
    var options: Options = .{
        .limits = .{ .maximum_encoded_bytes = size, .maximum_work_units = 2 * (size + 3) - 1 },
    };
    try testing.expectError(error.WorkBudgetExceeded, into(image, &output, &scratch, options));
    options.limits.maximum_work_units += 1;
    try testing.expectError(
        error.DestinationTooSmall,
        into(image, output[0 .. size - 1], &scratch, options),
    );
    pixels[2][2] = std.math.nan(f32);
    try testing.expectError(error.InvalidSample, into(image, &output, &scratch, options));
    pixels[2][2] = 0;
    try testing.expectError(
        error.OverlappingStorage,
        into(image, &output, output[output.len - scratch.len ..], options),
    );
    for (output) |byte|
        try testing.expectEqual(0xdd, byte);
    try testing.expectEqual(size, (try into(image, &output, &scratch, options)).len);
}

test "tight and worst-case component capacities keep late sample failures transactional" {
    var pixels: [64][3]f32 = @splat(.{ 1, 0.5, 0.25 });
    const image: ImageInput = .{ .layout = .{ .width = 32, .height = 2 }, .pixels = &pixels };
    var scratch: [320]u8 = undefined;
    var output: [400]u8 = @splat(0x69);
    const exact = try encodedSize(image, &scratch, .{});
    const tight = try into(image, output[0..exact], &scratch, .{});
    try testing.expectEqual(exact, tight.len);
    const expected: [24]u8 = .{
        2,  2,   0,   32, 160, 128, 160, 64, 160, 32, 160, 129, 2, 2, 0, 32, 160, 128, 160, 64, 160,
        32, 160, 129,
    };
    try testing.expectEqualSlices(u8, &expected, tight[exact - expected.len ..]);
    @memset(&output, 0x69);
    pixels[63][0] = -1;
    for ([_]usize{ exact, output.len }) |length| {
        try testing.expectError(error.InvalidSample, into(image, output[0..length], &scratch, .{}));
        for (output) |byte|
            try testing.expectEqual(0x69, byte);
    }
}

test "bounded owned output retires scratch for fixed and failing allocators" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseOwnedEncoding, .{});
    var buffer: [1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    try exerciseOwnedEncoding(fixed.allocator());
    try testing.expectEqual(0, fixed.end_index);
}

fn exerciseOwnedEncoding(allocator: std.mem.Allocator) !void {
    const pixels: [32][3]f32 = @splat(.{ 1, 0.5, 0.25 });
    const image: ImageInput = .{ .layout = .{ .width = 32, .height = 1 }, .pixels = &pixels };
    const bytes = try alloc(allocator, image, .{});
    defer allocator.free(bytes);
    try testing.expectEqualSlices(
        u8,
        &.{ 2, 2, 0, 32, 160, 128, 160, 64, 160, 32, 160, 129 },
        bytes[bytes.len - 12 ..],
    );
}
