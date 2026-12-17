//! Measures a JPEG before writing it. Call `initAlloc` once, use `encodedSize` to choose a buffer,
//! then call `writeInto` as often as needed without further allocations. Keep the original picture
//! available until `deinit`. Each finished JPEG lives in its own destination buffer.

const std = @import("std");
const byte_ranges = @import("../common/byte_ranges.zig");
const encode = @import("encode.zig");
const ImageInput = @import("ImageInput.zig");
const PictureEncoder = @import("PictureEncoder.zig");
const PictureWriter = @import("PictureWriter.zig");
const PreparedEncoding = @This();

/// Prepared scans, tables, quantized blocks and borrowed input.
picture: PictureEncoder,
/// Exact byte length of the complete JPEG.
size: usize,

/// Validates the frame, samples, metadata and scan script, then counts the bytes to encode. Keep
/// samples, component descriptors, custom scan scripts and metadata alive and unchanged until
/// `deinit`. Preparation copies quantizers and entropy definitions. Move a prepared image only as
/// an exclusive ownership transfer and release it with the same allocator.
pub fn initAlloc(
    allocator: std.mem.Allocator,
    image: ImageInput,
    options: encode.Options,
) encode.AllocError!PreparedEncoding {
    var picture = try PictureEncoder.init(allocator, image, options, .prepared);
    errdefer picture.deinit(allocator);

    var count = PictureWriter.counting(options.limits.maximum_output_bytes);
    try picture.write(&count);
    return .{ .picture = picture, .size = count.size };
}

/// Releases the quantized blocks and prepared tables with the original allocator.
pub fn deinit(self: *PreparedEncoding, allocator: std.mem.Allocator) void {
    self.picture.deinit(allocator);
    self.* = undefined;
}

/// Returns the exact number of bytes required to emit the complete picture.
pub fn encodedSize(self: *const PreparedEncoding) usize {
    return self.size;
}

/// Returns the part of `destination` containing the JPEG. The rest stays untouched. Keep the used
/// prefix separate from this object and all retained input. A failed write leaves the destination
/// unchanged, so you can retry with another buffer without preparing again.
pub fn writeInto(self: *const PreparedEncoding, destination: []u8) encode.WriteError![]u8 {
    if (destination.len < self.size) return error.DestinationTooSmall;
    const used = destination[0..self.size];
    if (byte_ranges.overlaps(
        std.mem.asBytes(self),
        used,
    ) or self.picture.overlaps(used)) return error.OverlappingStorage;

    // Preparation already ran this writer's encoding operations against the counting sink.
    var writer = PictureWriter.fixed(used);
    self.picture.write(&writer) catch unreachable;
    std.debug.assert(writer.size == used.len);
    return used;
}
