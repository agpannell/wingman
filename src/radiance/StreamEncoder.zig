//! Writes one complete row or column at a time to a borrowed writer. Supply both the scanlines and
//! their pixels in the order specified by the layout. Call finish to check the picture, then flush
//! the writer yourself.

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
/// Layout, packet mode and resource limits fixed by init.
plan: EncodingPlan,
/// Borrowed workspace for one scanline. Keep the full slice separate from input and output.
scratch: []u8,
/// Shared-exponent quantization policy for float input.
quantizer: quantization.Quantization,
/// Number of declared scanlines still to supply.
remaining: u32,
/// Bytes accepted for the header and complete scanlines. This excludes any partial scanline left by
/// a writer failure and does not indicate how many bytes have been flushed.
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

/// Checks the layout, metadata and buffers, then writes the header. A writer error can leave part
/// of the header in the output. Size scratch with encode.scratchBytes. Keep the writer, its buffer
/// and scratch alive and separate throughout encoding. The metadata records and their text are
/// borrowed only for this call.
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

/// Quantizes one row or column in file order. Supply exactly layout.scanlineLength() pixels
/// separate from scratch, the writer and its buffer. You can reuse the pixels on return. Validation
/// errors leave this scanline pending. A writer failure can leave a partial scanline in the output
/// and ends the session.
pub fn writeScanline(self: *StreamEncoder, pixels: []const [3]f32) WriteError!void {
    try self.checkInput(pixels.len, std.mem.sliceAsBytes(pixels));
    var scanline: ScanlineEncoder = .init(self.plan.scanline, self.scratch);
    for (
        pixels,
        scanline.words,
    ) |pixel, *word| word.* = try quantization.quantize(pixel, self.quantizer);
    try self.writePackets(scanline.encode());
}

/// Writes a row or column of four-byte RGBE or XYZE pixels without quantizing them. Even the
/// component bytes of a black pixel with exponent zero are preserved. Flat and legacy modes reject
/// words that resemble packet markers. The input lifetime, order and retry rules are the same as
/// for writeScanline.
pub fn writeStoredScanline(self: *StreamEncoder, words: []const [4]u8) WriteStoredError!void {
    try self.checkInput(words.len, std.mem.sliceAsBytes(words));
    var scanline: ScanlineEncoder = .init(self.plan.scanline, self.scratch);
    @memcpy(scanline.words, words);
    try scanline.checkStored();
    try self.writePackets(scanline.encode());
}

/// Checks that the writer accepted every scanline. After IncompletePicture, supply the missing
/// scanlines and try again. This call writes no bytes and leaves flushing to the caller.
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
