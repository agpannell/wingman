//! Admits Radiance header lines for both an opened picture and disposable input fragments. Complete
//! lines parse in place. The caller's temporary buffer holds only the current split line.

const std = @import("std");
const ascii_number = @import("../common/ascii_number.zig");
const ScanLayout = @import("ScanLayout.zig");
const Source = @import("Source.zig");

const HeaderParser = @This();
const Format = Source.Format;
const Metadata = Source.Metadata;
const OpenError = Source.OpenError;
const Record = Source.Record;

options: Source.Options,
bytes: usize = 0,
line_bytes: usize = 0,
phase: enum { first_line, records, resolution } = .first_line,
fields: HeaderFields = .{},
legacy_identifier: bool = false,
identifier_end: ?usize = null,
record_start: usize = 0,
record_end: usize = 0,
record_count: usize = 0,

pub const Error = OpenError || error{HeaderStorageTooSmall};

pub const Progress = struct { consumed: usize, header: ?Source.Header = null };

/// Stops at the resolution line's LF. An incomplete nonfinal line must fit in storage, which
/// remains live for the next call. A complete header retains no pointer into input or storage.
pub fn push(self: *HeaderParser, input: []const u8, storage: []u8, final: bool) Error!Progress {
    const limits = self.options.limits;
    const bound = @min(
        limits.maximum_encoded_bytes,
        limits.maximum_header_bytes,
        limits.maximum_work_units,
    );
    var consumed: usize = 0;
    while (consumed < input.len) {
        const remaining = input[consumed..];
        const bounded = remaining[0..@min(remaining.len, bound - self.bytes)];
        if (std.mem.indexOfScalar(u8, bounded, '\n')) |lf| {
            const tail = bounded[0 .. lf + 1];
            const line = if (self.line_bytes == 0) tail else try self.copyLine(storage, tail);
            self.bytes += tail.len;
            self.line_bytes = 0;
            consumed += tail.len;
            if (try self.admitLine(
                line,
            )) |header| return .{ .consumed = consumed, .header = header };
        } else {
            if (bounded.len != remaining.len) {
                if (bound == limits.maximum_encoded_bytes) return error.EncodedBudgetExceeded;
                if (limits.maximum_work_units < limits.maximum_header_bytes)
                    return error.WorkBudgetExceeded;
                return error.MetadataLimitExceeded;
            }
            if (final) return error.TruncatedHeader;
            _ = try self.copyLine(storage, bounded);
            self.bytes += bounded.len;
            consumed += bounded.len;
        }
    }
    if (final) return error.TruncatedHeader;
    return .{ .consumed = consumed };
}

fn copyLine(
    self: *HeaderParser,
    storage: []u8,
    tail: []const u8,
) error{HeaderStorageTooSmall}![]const u8 {
    if (tail.len > storage.len - self.line_bytes) return error.HeaderStorageTooSmall;
    @memcpy(storage[self.line_bytes..][0..tail.len], tail);
    self.line_bytes += tail.len;
    return storage[0..self.line_bytes];
}

/// Removes the line terminator from a complete LF or CRLF line.
pub fn lineText(line: []const u8) []const u8 {
    const end = line.len - 1;
    return line[0..if (end > 0 and line[end - 1] == '\r') end - 1 else end];
}

fn admitLine(self: *HeaderParser, raw: []const u8) OpenError!?Source.Header {
    const line = lineText(raw);
    if (!validLineText(line)) return error.InvalidHeader;

    if (self.phase == .first_line) {
        self.phase = .records;
        if (std.mem.startsWith(u8, line, "#?")) {
            const name = line[2..];
            if (std.mem.trim(u8, name, " \t").len == 0) return error.InvalidHeader;
            self.identifier_end = line.len;
            self.record_start = self.bytes;
            self.legacy_identifier = std.mem.eql(
                u8,
                name,
                "RADIANCE",
            ) or std.mem.eql(u8, name, "RGBE");
            return null;
        }
    }

    if (self.phase == .records) {
        if (line.len == 0) {
            if (self.fields.format == null) {
                if (!self.options.assume_legacy_rgbe or !self.legacy_identifier)
                    return error.MissingFormat;
                self.fields.format = .rgbe;
            }
            self.record_end = self.bytes - raw.len;
            self.phase = .resolution;
        } else {
            if (self.record_count == self.options.limits.maximum_header_records)
                return error.MetadataLimitExceeded;
            self.record_count += 1;
            const record: Record = .{ .text = line };
            if (record.assignment()) |assignment| try self.fields.apply(assignment);
        }
        return null;
    }

    const layout = try ScanLayout.parseResolution(line);
    const maximum_dimension = self.options.limits.maximum_dimension;
    if (layout.width > maximum_dimension or layout.height > maximum_dimension)
        return error.DimensionBudgetExceeded;
    return .{
        .layout = layout,
        .format = self.fields.format.?,
        .pixel_data_offset = self.bytes,
        .metadata = self.fields.metadata,
    };
}

/// Header text admits tabs and printable bytes, with line endings handled separately.
pub fn validLineText(text: []const u8) bool {
    for (text) |byte| {
        if ((byte < 0x20 and byte != '\t') or byte == 0x7f) return false;
    }
    return true;
}

const HeaderFields = struct {
    format: ?Format = null,
    metadata: Metadata = .{},

    const Key = enum { format, exposure, correction, aspect, primaries, gamma };
    const keys = std.StaticStringMap(
        Key,
    ).initComptime(.{
        .{ "FORMAT", .format },
        .{ "EXPOSURE", .exposure },
        .{ "COLORCORR", .correction },
        .{ "PIXASPECT", .aspect },
        .{ "PRIMARIES", .primaries },
        .{ "GAMMA", .gamma },
    });
    const formats = std.StaticStringMap(
        Format,
    ).initComptime(.{ .{ "32-bit_rle_rgbe", .rgbe }, .{ "32-bit_rle_xyze", .xyze } });

    fn apply(self: *HeaderFields, assignment: Record.Assignment) OpenError!void {
        const key = keys.get(assignment.name) orelse return;
        const value = std.mem.trim(u8, assignment.value, " \t");
        switch (key) {
            .format => {
                if (self.format != null) return error.DuplicateFormat;
                self.format = formats.get(value) orelse return error.UnsupportedFormat;
            },
            .exposure => {
                const factor = try decimal(value);
                self.metadata.exposure = try positive(self.metadata.exposure * factor);
            },
            .aspect => {
                const factor = try decimal(value);
                self.metadata.pixel_aspect_ratio = try positive(
                    self.metadata.pixel_aspect_ratio * factor,
                );
            },
            .gamma => self.metadata.gamma = try positive(try decimal(value)),
            .correction => {
                const factors = try components(3, value);
                for (&self.metadata.color_correction, factors) |*product, factor| {
                    product.* = try positive(product.* * factor);
                }
            },
            .primaries => {
                const values = try components(8, value);
                self.metadata.primaries = .{
                    .red = values[0..2].*,
                    .green = values[2..4].*,
                    .blue = values[4..6].*,
                    .white = values[6..8].*,
                };
            },
        }
    }

    fn components(comptime count: usize, text: []const u8) error{InvalidMetadata}![count]f64 {
        var tokens = std.mem.tokenizeAny(u8, text, " \t");
        var values: [count]f64 = undefined;
        for (&values) |*value| {
            value.* = try decimal(tokens.next() orelse return error.InvalidMetadata);
        }
        if (tokens.next() != null) return error.InvalidMetadata;
        return values;
    }

    fn decimal(text: []const u8) error{InvalidMetadata}!f64 {
        return ascii_number.decimal(text) catch error.InvalidMetadata;
    }

    fn positive(value: f64) error{InvalidMetadata}!f64 {
        if (!std.math.isFinite(value) or value <= 0) return error.InvalidMetadata;
        return value;
    }
};
