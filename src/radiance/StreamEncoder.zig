//! Writes a Radiance picture as successive scanlines in declared file order. The caller owns the
//! destination writer, its backing and any flushing. The encoder borrows one scanline workspace and
//! validates each complete row or column before writing its packets.

const std = @import("std");
const byte_ranges = @import("../common/byte_ranges.zig");
const ColorDescription = @import("ColorDescription.zig");
const EncodingPlan = @import("EncodingPlan.zig");
const PictureHeader = @import("PictureHeader.zig");
const quantization = @import("quantization.zig");
const ScanLayout = @import("ScanLayout.zig");
const ScanlineEncoder = @import("ScanlineEncoder.zig");
const Options = @import("encode.zig").Options;

const StreamEncoder = @This();
const testing = std.testing;

/// Writer borrowed until finish or the end of use.
writer: *std.Io.Writer,
/// Internal pixel, packet and work admission state.
plan: EncodingPlan,
/// Complete offered workspace. Only the required prefix is used.
scratch: []u8,
/// Shared-exponent quantization policy for float input.
quantizer: quantization.Quantization,
/// Number of declared scanlines still to supply.
remaining: u32,
/// Header and complete packet bytes handed to the writer.
written: usize,
/// An I/O failure ends the picture because the writer may have accepted a partial scanline.
failed: bool = false,

/// Initialization failure. A writer failure may leave a prefix of the header.
pub const InitError = EncodingPlan.Error || PictureHeader.Error || std.Io.Writer.Error || error{
    ScratchTooSmall,
    OverlappingStorage,
};

/// An unavailable scanline, invalid backing, exhausted budget or destination writer failure.
pub const ScanlineError = EncodingPlan.BudgetError || std.Io.Writer.Error || error{
    InvalidScanlineLength,
    PictureComplete,
    OverlappingStorage,
};

/// Scanline writing or floating-point sample failure.
pub const WriteError = ScanlineError || quantization.Error;

/// Scanline writing or a reserved marker in exact stored input.
pub const WriteStoredError = ScanlineError || ScanlineEncoder.StoredError;

/// Picture ended early, or its writer has failed.
pub const FinishError = std.Io.Writer.Error || error{IncompletePicture};

/// Adopts disjoint caller scratch sized by encode.scratchBytes and writes a checked header. Keep
/// the writer, its backing and workspace live and disjoint throughout this operation. Metadata
/// records may retire after this call. An I/O error can leave a header prefix.
pub fn init(
    writer: *std.Io.Writer,
    layout: ScanLayout,
    basis: ColorDescription.Basis,
    scratch: []u8,
    options: Options,
) InitError!StreamEncoder {
    const plan: EncodingPlan = try .init(layout, options.packets, options.limits, 1, 0);
    if (scratch.len < plan.scanline.scratch_bytes) return error.ScratchTooSmall;
    const header: PictureHeader = .{
        .contents = .{
            .generated = .{ .layout = layout, .basis = basis, .metadata = options.metadata },
        },
    };
    const length = try plan.charge(0, try header.size(options.limits));
    if (writerOverlaps(
        writer,
        scratch,
    ) or header.overlaps(
        scratch,
    ) or header.overlaps(
        writer.buffer,
    ) or header.overlaps(std.mem.asBytes(writer))) return error.OverlappingStorage;
    try header.write(writer);
    return .{
        .writer = writer,
        .plan = plan,
        .scratch = scratch,
        .quantizer = options.quantization,
        .remaining = layout.scanlineCount(),
        .written = length,
    };
}

/// Quantizes one complete scanline in file order. Input and workspace must be disjoint. A sample,
/// length, resource or overlap refusal leaves this scanline pending. A writer failure can leave a
/// packet prefix and ends the session.
pub fn writeScanline(self: *StreamEncoder, pixels: []const [3]f32) WriteError!void {
    try self.checkInput(pixels.len, std.mem.sliceAsBytes(pixels));
    var scanline: ScanlineEncoder = .init(self.plan.scanline, self.scratch);
    for (
        pixels,
        scanline.words,
    ) |pixel, *word| word.* = try quantization.quantize(pixel, self.quantizer);
    try self.writePackets(scanline.encode());
}

/// Writes exact stored words in file order, including noncanonical black samples. Flat and legacy
/// modes refuse words that would be interpreted as packet markers. Length, retry and I/O behavior
/// match writeScanline.
pub fn writeStoredScanline(self: *StreamEncoder, words: []const [4]u8) WriteStoredError!void {
    try self.checkInput(words.len, std.mem.sliceAsBytes(words));
    var scanline: ScanlineEncoder = .init(self.plan.scanline, self.scratch);
    @memcpy(scanline.words, words);
    try scanline.checkStored();
    try self.writePackets(scanline.encode());
}

/// Confirms that every declared scanline was supplied. An incomplete picture can still accept
/// scanlines and finish later. The caller flushes the writer.
pub fn finish(self: *const StreamEncoder) FinishError!void {
    if (self.failed) return error.WriteFailed;
    if (self.remaining != 0) return error.IncompletePicture;
}

fn checkInput(self: *const StreamEncoder, count: usize, bytes: []const u8) ScanlineError!void {
    if (self.failed) return error.WriteFailed;
    if (self.remaining == 0) return error.PictureComplete;
    if (count != self.plan.scanline.length) return error.InvalidScanlineLength;
    if (byte_ranges.overlaps(
        bytes,
        self.scratch,
    ) or writerOverlaps(
        self.writer,
        bytes,
    ) or writerOverlaps(self.writer, self.scratch)) return error.OverlappingStorage;
}

fn writerOverlaps(writer: *std.Io.Writer, bytes: []const u8) bool {
    return byte_ranges.overlaps(
        writer.buffer,
        bytes,
    ) or byte_ranges.overlaps(std.mem.asBytes(writer), bytes);
}

fn writePackets(self: *StreamEncoder, packets: []const u8) ScanlineError!void {
    const end = try self.plan.charge(self.written, packets.len);
    self.writer.writeAll(packets) catch |err| {
        self.failed = true;
        return err;
    };
    self.written = end;
    self.remaining -= 1;
}

test writeScanline {
    const layout: ScanLayout = .{ .width = 1, .height = 2 };
    const header = "#?RADIANCE\nFORMAT=32-bit_rle_xyze\n\n-Y 2 +X 1\n";
    var output: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&output);
    var scratch: [8]u8 = @splat(0x77);
    var encoder = try init(&writer, layout, .xyz, &scratch, .{});
    try testing.expectError(error.IncompletePicture, encoder.finish());
    try testing.expectError(error.InvalidScanlineLength, encoder.writeScanline(&.{}));
    try testing.expectError(
        error.ReservedPacketMarker,
        encoder.writeStoredScanline(&.{.{ 2, 2, 0, 1 }}),
    );
    try testing.expectError(error.InvalidSample, encoder.writeScanline(&.{.{ 1, -1, 0 }}));
    try testing.expectEqualStrings(header, writer.buffered());

    try encoder.writeScanline(&.{.{ 1, 0.5, 0.25 }});
    try encoder.writeStoredScanline(&.{.{ 5, 6, 7, 0 }});
    try encoder.finish();
    try testing.expectError(error.PictureComplete, encoder.writeScanline(&.{.{ 0, 0, 0 }}));
    try testing.expectEqualSlices(
        u8,
        header ++ [_]u8{ 128, 64, 32, 129, 5, 6, 7, 0 },
        writer.buffered(),
    );
    for (scratch[4..]) |byte| try testing.expectEqual(0x77, byte);
}

test "scratch and I/O refusal obey the emitted prefix and terminal state" {
    const layout: ScanLayout = .{ .width = 1, .height = 2 };
    const header = "#?RADIANCE\nFORMAT=32-bit_rle_xyze\n\n-Y 2 +X 1\n";
    var output: [header.len + 6]u8 = @splat(0xdd);
    var writer: std.Io.Writer = .fixed(&output);
    var scratch: [4]u8 = undefined;
    try testing.expectError(
        error.OverlappingStorage,
        init(&writer, layout, .xyz, output[output.len - 4 ..], .{}),
    );
    try testing.expectEqual(0, writer.buffered().len);

    var encoder = try init(&writer, layout, .xyz, &scratch, .{});
    try encoder.writeScanline(&.{.{ 1, 0, 0 }});
    try testing.expectError(error.WriteFailed, encoder.writeScanline(&.{.{ 0, 1, 0 }}));
    try testing.expectError(error.WriteFailed, encoder.writeScanline(&.{.{ 0, 0, 1 }}));
    try testing.expectError(error.WriteFailed, encoder.finish());
    try testing.expectEqual(header.len + 4, encoder.written);
    try testing.expectEqualSlices(
        u8,
        header ++ [_]u8{ 128, 0, 0, 129 },
        output[0 .. header.len + 4],
    );
}
