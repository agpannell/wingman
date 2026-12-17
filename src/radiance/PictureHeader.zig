//! The header to emit for a new Radiance picture or preserve from an admitted source.

const std = @import("std");
const byte_ranges = @import("../common/byte_ranges.zig");
const ColorDescription = @import("ColorDescription.zig");
const HeaderParser = @import("HeaderParser.zig");
const Limits = @import("Limits.zig");
const ScanLayout = @import("ScanLayout.zig");
const Source = @import("Source.zig");

const PictureHeader = @This();

contents: union(enum) {
    generated: struct { layout: ScanLayout, basis: ColorDescription.Basis, metadata: Metadata },
    preserved: Source,
},

/// Declarations about supplied stored samples. All numeric factors are positive and finite. Writing
/// records these values and leaves the samples in their supplied scale and transfer.
pub const Metadata = struct {
    /// Exposure multiplier already applied to the samples.
    exposure: ?f64 = null,
    /// Per-component multipliers already applied to the samples.
    color_correction: ?[3]f64 = null,
    /// Gamma declared by the producer. Writing this value does not raise samples to a power.
    gamma: ?f64 = null,
    /// Pixel height divided by pixel width.
    pixel_aspect_ratio: ?f64 = null,
    /// Supplemental records, such as VIEW, SOFTWARE, and producer history, in caller order. Supply
    /// nonempty lines without terminators. FORMAT, PRIMARIES and the numeric fields above have
    /// dedicated owners. Keep the records and their text unchanged during the call.
    records: []const Source.Record = &.{},
};

/// Header metadata is invalid, too large, or exceeds the permitted record count.
pub const Error = error{ InvalidMetadata, MetadataLimitExceeded, SizeOverflow };

pub fn size(self: PictureHeader, limits: Limits) Error!usize {
    switch (self.contents) {
        .preserved => |source| {
            const length = source.header.pixel_data_offset;
            if (length > limits.maximum_header_bytes) return error.MetadataLimitExceeded;
            var count: usize = 0;
            var records = source.records();
            while (records.next() != null) : (count += 1) {
                if (count == limits.maximum_header_records) return error.MetadataLimitExceeded;
            }
            return length;
        },
        .generated => |picture| try validate(picture.metadata, picture.basis, limits),
    }
    var buffer: [128]u8 = undefined;
    var counter: std.Io.Writer.Discarding = .init(&buffer);
    self.write(&counter.writer) catch unreachable;
    const count = std.math.cast(usize, counter.fullCount()) orelse return error.SizeOverflow;
    if (count > limits.maximum_header_bytes) return error.MetadataLimitExceeded;
    return count;
}

pub fn overlaps(self: PictureHeader, bytes: []const u8) bool {
    switch (self.contents) {
        .preserved => |source| return byte_ranges.overlaps(source.bytes, bytes),
        .generated => |picture| {
            const records = picture.metadata.records;
            if (byte_ranges.overlaps(std.mem.sliceAsBytes(records), bytes)) return true;
            for (records) |record| {
                if (byte_ranges.overlaps(record.text, bytes)) return true;
            }
            return false;
        },
    }
}

pub fn write(self: PictureHeader, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const picture = switch (self.contents) {
        .generated => |picture| picture,
        .preserved => |source| return writer.writeAll(
            source.bytes[0..source.header.pixel_data_offset],
        ),
    };
    try writer.writeAll("#?RADIANCE\n");
    const metadata = picture.metadata;
    if (metadata.exposure) |value| try writer.print("EXPOSURE={e}\n", .{value});
    if (metadata.color_correction) |values| try writer.print(
        "COLORCORR={e} {e} {e}\n",
        .{ values[0], values[1], values[2] },
    );
    if (metadata.gamma) |value| try writer.print("GAMMA={e}\n", .{value});
    if (metadata.pixel_aspect_ratio) |value| try writer.print("PIXASPECT={e}\n", .{value});
    if (customPrimaries(picture.basis)) |primaries| {
        try writer.print(
            "PRIMARIES={e} {e} {e} {e} {e} {e} {e} {e}\n",
            .{
                primaries.red[0],
                primaries.red[1],
                primaries.green[0],
                primaries.green[1],
                primaries.blue[0],
                primaries.blue[1],
                primaries.white[0],
                primaries.white[1],
            },
        );
    }
    for (metadata.records) |record| {
        try writer.writeAll(record.text);
        try writer.writeByte('\n');
    }
    try writer.writeAll(switch (picture.basis) {
        .rgb => "FORMAT=32-bit_rle_rgbe\n\n",
        .xyz => "FORMAT=32-bit_rle_xyze\n\n",
    });
    picture.layout.writeResolution(writer) catch |err| switch (err) {
        error.InvalidExtent => unreachable,
        error.WriteFailed => return error.WriteFailed,
    };
}

fn validate(metadata: Metadata, basis: ColorDescription.Basis, limits: Limits) Error!void {
    var typed_count: usize = 1; // FORMAT
    for ([_]?f64{ metadata.exposure, metadata.gamma, metadata.pixel_aspect_ratio }) |optional| {
        if (optional) |value| {
            if (!positive(value)) return error.InvalidMetadata;
            typed_count += 1;
        }
    }
    if (metadata.color_correction) |values| {
        for (values) |value| if (!positive(value)) return error.InvalidMetadata;
        typed_count += 1;
    }
    if (customPrimaries(basis)) |primaries| {
        for ([_][2]f64{ primaries.red, primaries.green, primaries.blue, primaries.white }) |pair| {
            if (!std.math.isFinite(
                pair[0],
            ) or !std.math.isFinite(pair[1])) return error.InvalidMetadata;
        }
        typed_count += 1;
    }
    if (typed_count > limits.maximum_header_records or metadata.records.len > limits
        .maximum_header_records - typed_count) return error.MetadataLimitExceeded;

    const reserved = std.StaticStringMap(
        void,
    ).initComptime(.{
        .{ "FORMAT", {} },
        .{ "PRIMARIES", {} },
        .{ "EXPOSURE", {} },
        .{ "COLORCORR", {} },
        .{ "GAMMA", {} },
        .{ "PIXASPECT", {} },
    });
    var remaining = limits.maximum_header_bytes;
    for (metadata.records) |record| {
        if (record.text.len >= remaining) return error.MetadataLimitExceeded;
        remaining -= record.text.len + 1;
        if (record.text.len == 0 or !HeaderParser.validLineText(
            record.text,
        )) return error.InvalidMetadata;
        const trimmed: Source.Record = .{ .text = std.mem.trimStart(u8, record.text, " \t") };
        if (trimmed.assignment()) |assignment| {
            if (reserved.has(assignment.name)) return error.InvalidMetadata;
        }
    }
}

fn customPrimaries(basis: ColorDescription.Basis) ?ColorDescription.Primaries {
    return switch (basis) {
        .rgb => |primaries| if (std.meta.eql(
            primaries,
            ColorDescription.Primaries.radiance,
        )) null else primaries,
        .xyz => null,
    };
}

fn positive(value: f64) bool {
    return std.math.isFinite(value) and value > 0;
}
