//! Lends rows from a verified JPEG picture. Initialization reconstructs its native component
//! planes. Iteration converts one row at a time and reuses the same RGBA storage. Choose this
//! reader to avoid allocating a complete RGBA image when you already have all the encoded bytes.
//! For input arriving in pieces, use `StreamDecoder`.

const std = @import("std");
const byte_ranges = @import("../common/byte_ranges.zig");
const CodingTables = @import("CodingTables.zig");
const RgbaRenderer = @import("RgbaRenderer.zig");
const decode = @import("decode.zig");
const FrameDecoder = @import("FrameDecoder.zig");
const FrameLayout = @import("FrameLayout.zig");
const PictureDecoder = @import("PictureDecoder.zig");
const RgbaRowConverter = @import("RgbaRowConverter.zig");
const Source = @import("Source.zig");
const RowReader = @This();

/// Owned row conversion state. Advance it with `next` and release it with `deinit`.
rows: RgbaRowConverter,
/// Native planes backing the rows. Released by `deinit` after the last row borrow.
native: FrameDecoder.Storage,

pub const Format = RgbaRowConverter.Format;
pub const Row = RgbaRowConverter.Row;

/// Validates and reconstructs the whole JPEG. On success you can release the encoded bytes and use
/// any updated coding tables. A crop narrows the output row but the reader still keeps the full
/// native planes. The row must fit `maximum_row_bytes` and counts toward the scratch limit. Use the
/// same allocator to release the reader after the last use of a borrowed row.
pub fn initAlloc(
    allocator: std.mem.Allocator,
    source: Source,
    format: Format,
    options: decode.RgbaOptions,
) decode.AllocError!RowReader {
    const layout = try FrameLayout.fromSource(source);
    const limits = options.decode.limits;
    if (layout.width > limits.maximum_source_pixels / layout.height)
        return error.PixelBudgetExceeded;
    if (options.decode.tables) |tables| {
        if (byte_ranges.overlaps(
            std.mem.asBytes(tables),
            source.bytes,
        )) return error.OverlappingStorage;
    }
    const converter = try RgbaRenderer.prepare(source, layout, options.color, options.upsampling);
    const region = try FrameLayout.selectImageRegion(
        @intCast(layout.width),
        @intCast(layout.height),
        options.region,
    );
    const row_bytes = RgbaRowConverter.rowBytes(format, region.width);
    if (row_bytes > limits.maximum_row_bytes) return error.OutputBudgetExceeded;
    const native_bytes = try layout.nativeBytes();
    // The row buffer and taps are allocated after reconstruction frees its coefficients.
    const additional = @max(
        try layout.coefficientBytes(),
        RgbaRowConverter.scratchBytes(&converter, region, format),
    );
    if (native_bytes > limits.maximum_scratch_bytes or additional > limits.maximum_scratch_bytes -
        native_bytes) return error.ScratchBudgetExceeded;

    const native = try FrameDecoder.Storage.alloc(allocator, layout);
    errdefer native.deinit(allocator);
    var tables: CodingTables = undefined;
    switch (native) {
        inline else => |samples| try PictureDecoder.readPlanes(
            @TypeOf(samples[0]),
            allocator,
            source,
            layout,
            samples,
            options.decode,
            native_bytes,
            &tables,
        ),
    }
    const rows = try RgbaRowConverter.init(allocator, converter, region, format);
    if (options.decode.tables) |saved| saved.* = tables.definitions;
    return .{ .native = native, .rows = rows };
}

/// Returns rows from top to bottom, then null. Copy any pixels you need to keep before calling
/// `next` or `deinit` again. Iteration allocates nothing.
pub fn next(self: *RowReader) ?Row {
    return self.rows.next(self.native);
}

/// Releases the reader's temporary storage with the construction allocator.
pub fn deinit(self: *RowReader, allocator: std.mem.Allocator) void {
    self.rows.deinit(allocator);
    self.native.deinit(allocator);
    self.* = undefined;
}
