//! Walks JPEG-1 markers and their segment payloads in a contiguous byte span. Scan data is skipped
//! using JPEG byte stuffing and the markers that can occur inside a scan.

const std = @import("std");
const builtin = @import("builtin");
const MarkerReader = @This();
const testing = std.testing;

bytes: []const u8,
offset: usize = 0,
remaining_markers: usize = std.math.maxInt(usize),
in_scan: bool = false,

pub const MarkerCodeError = error{ InvalidJpeg, TruncatedJpeg };
pub const Error = MarkerCodeError || Marker.LengthError || error{MarkerLimitExceeded};

pub const Marker = enum(u8) {
    temporary = 0x01,
    huffman_tables = 0xc4,
    arithmetic_conditioning = 0xcc,
    start_of_image = 0xd8,
    end_of_image = 0xd9,
    start_of_scan = 0xda,
    quantization_tables = 0xdb,
    define_number_of_lines = 0xdc,
    restart_interval = 0xdd,
    define_hierarchy = 0xde,
    expand_reference = 0xdf,
    app0 = 0xe0,
    app1 = 0xe1,
    app2 = 0xe2,
    app14 = 0xee,
    comment = 0xfe,
    _,

    pub fn isApplication(marker: Marker) bool {
        const code = @backingInt(marker);
        return code >= 0xe0 and code <= 0xef;
    }

    pub fn isRestart(marker: Marker) bool {
        const code = @backingInt(marker);
        return code >= 0xd0 and code <= 0xd7;
    }

    pub const LengthError = error{UnsupportedJpeg};

    /// Reports whether this supported marker has a length field.
    pub fn hasLength(marker: Marker) LengthError!bool {
        return switch (@backingInt(marker)) {
            0x01, 0xd0...0xd9 => false,
            0xc0...0xc7, 0xc9...0xcf, 0xda...0xef, 0xfe => true,
            else => error.UnsupportedJpeg,
        };
    }
};

pub const Record = struct {
    marker: Marker,
    /// Payload borrowed from the input after the marker and length field.
    payload: []const u8,
    /// Offset of the first marker prefix byte, including any fill.
    offset: usize,
    /// The marker terminates the preceding entropy-coded scan.
    ends_scan: bool,
};

pub const MarkerCode = struct { marker: u8, end: usize };

/// Reads the marker prefix including optional fill. A zero code can be a stuffed byte, which the
/// surrounding reader checks against its scan state and the number of FF bytes.
pub fn readMarkerCode(bytes: []const u8, offset: usize) MarkerCodeError!MarkerCode {
    if (offset >= bytes.len) return error.TruncatedJpeg;
    if (bytes[offset] != 0xff) return error.InvalidJpeg;
    var code_offset = offset + 1;
    while (code_offset < bytes.len and bytes[code_offset] == 0xff) code_offset += 1;
    if (code_offset == bytes.len) return error.TruncatedJpeg;
    return .{ .marker = bytes[code_offset], .end = code_offset + 1 };
}

/// Returns a marker and its borrowed payload, or null at the end of a span outside a scan. On
/// success `offset` advances past the complete marker and payload.
pub fn next(self: *MarkerReader) Error!?Record {
    if (!self.in_scan and self.offset == self.bytes.len) return null;
    if (self.remaining_markers == 0) return error.MarkerLimitExceeded;

    var scan_candidate: ?usize = if (prefer_vector_marker_search and self.in_scan) findScanMarker(
        self.bytes,
        self.offset,
    ) else null;
    while (true) {
        const marker_offset = if (self.in_scan) scan_candidate orelse std.mem.findScalarPos(
            u8,
            self.bytes,
            self.offset,
            0xff,
        ) orelse return error.TruncatedJpeg else self.offset;
        const code = readMarkerCode(self.bytes, marker_offset) catch |err| {
            if (!prefer_vector_marker_search or scan_candidate == null) return err;
            // Advance past earlier stuffed bytes before reporting an incomplete fill run.
            scan_candidate = null;
            continue;
        };
        self.offset = code.end;

        if (code.marker == 0) {
            if (!self.in_scan or code.end - marker_offset != 2) return error.InvalidJpeg;
            continue;
        }
        const marker: Marker = @fromBackingInt(code.marker);
        const stays_in_scan = marker.isRestart() or marker == .temporary;
        if (stays_in_scan and !self.in_scan) return error.InvalidJpeg;
        const ends_scan = self.in_scan and !stays_in_scan;
        const payload: []const u8 = if (try marker.hasLength()) try self.readPayload() else &.{};
        self.in_scan = stays_in_scan or marker == .start_of_scan;
        self.remaining_markers -= 1;
        return .{
            .marker = marker,
            .payload = payload,
            .offset = marker_offset,
            .ends_scan = ends_scan,
        };
    }
}

const prefer_vector_marker_search = switch (builtin.cpu.arch) {
    .x86, .x86_64 => std.Target.x86.featureSetHas(builtin.cpu.features, .sse2),
    else => false,
};

// Find the first FF prefix followed by a nonzero byte. The caller checks the rest of the marker.
fn findScanMarker(bytes: []const u8, start: usize) ?usize {
    const width = 32;
    const Lanes = @Vector(width, u8);
    var offset = start;
    while (bytes.len - offset > width) : (offset += width) {
        const prefixes: Lanes = bytes[offset..][0..width].*;
        const codes: Lanes = bytes[offset + 1 ..][0..width].*;
        // FF followed by zero is stuffed data. A nonzero follower opens a marker or fill.
        const markers = @select(
            u8,
            prefixes == @as(Lanes, @splat(0xff)),
            codes,
            @as(Lanes, @splat(0)),
        );
        const mask: u32 = @bitCast(markers != @as(Lanes, @splat(0)));
        if (mask != 0) return offset + @ctz(mask);
    }
    while (bytes.len - offset > 1) : (offset += 1) {
        if (bytes[offset] == 0xff and bytes[offset + 1] != 0) return offset;
    }
    return null;
}

fn readPayload(self: *MarkerReader) Error![]const u8 {
    const remaining = self.bytes[self.offset..];
    if (remaining.len < 2) return error.TruncatedJpeg;
    const length = std.mem.readInt(u16, remaining[0..2], .big);
    if (length < 2) return error.InvalidJpeg;
    if (length > remaining.len) return error.TruncatedJpeg;
    self.offset += length;
    return remaining[2..length];
}

test next {
    const bytes = [_]u8{
        0xff, 0xff, 0xd8, 0xff, 0xda, 0, 2, 23, 0xff, 0, 42, 0xff, 0xd2, 0xff, 0xff, 0xdc, 0, 4, 0,
        2,    0xff, 0xd9,
    };
    var reader: MarkerReader = .{ .bytes = &bytes };
    try testing.expectEqual(.start_of_image, (try reader.next()).?.marker);
    try testing.expectEqual(.start_of_scan, (try reader.next()).?.marker);
    const restart = (try reader.next()).?;
    try testing.expect(restart.marker.isRestart());
    try testing.expect(!restart.ends_scan);
    try testing.expectEqual(11, restart.offset);
    const height = (try reader.next()).?;
    try testing.expectEqual(.define_number_of_lines, height.marker);
    try testing.expect(height.ends_scan);
    try testing.expectEqualSlices(u8, &.{ 0, 2 }, height.payload);
    try testing.expectEqual(.end_of_image, (try reader.next()).?.marker);
    try testing.expectEqual(null, try reader.next());
}

test "lengths, marker fill and stuffing have distinct boundaries" {
    const malformed = [_][]const u8{
        &.{ 0xff, 0xe0, 0, 1 },
        &.{ 0xff, 0 },
        &.{ 0xff, 0xd0 },
        &.{ 0xff, 0xff, 0 },
    };
    for (malformed) |bytes| {
        var reader: MarkerReader = .{ .bytes = bytes };
        try testing.expectError(error.InvalidJpeg, reader.next());
    }
    var stuffed_fill: MarkerReader = .{ .bytes = &.{ 0xff, 0xff, 0 }, .in_scan = true };
    try testing.expectError(error.InvalidJpeg, stuffed_fill.next());
    var truncated: MarkerReader = .{ .bytes = &.{ 0xff, 0xe0, 0, 3 } };
    try testing.expectError(error.TruncatedJpeg, truncated.next());
    var reserved: MarkerReader = .{ .bytes = &.{ 0xff, 0xc8 } };
    try testing.expectError(error.UnsupportedJpeg, reserved.next());
}

test "scan marker search preserves stuffing and fill across vector boundaries" {
    const start = 3;
    for (30..36) |relative| {
        const escape = start + relative;
        var bytes: [116]u8 = @splat(0x35);
        bytes[start + 10 ..][0..2].* = .{ 0xff, 0 };
        bytes[escape..][0..2].* = .{ 0xff, 0 };
        bytes[71..][0..3].* = .{ 0xff, 0xff, 0xd3 };
        try testing.expectEqual(71, findScanMarker(&bytes, start));
        try testing.expectEqual(71, findScanMarker(bytes[0..74], start));

        var reader: MarkerReader = .{ .bytes = &bytes, .offset = start, .in_scan = true };
        const restart = (try reader.next()).?;
        try testing.expect(restart.marker.isRestart());
        try testing.expectEqual(71, restart.offset);
        try testing.expectEqual(74, reader.offset);

        // Only a single FF may be followed by a stuffed zero.
        bytes[escape..][0..3].* = .{ 0xff, 0xff, 0 };
        try testing.expectEqual(escape, findScanMarker(&bytes, start));
        reader = .{ .bytes = &bytes, .offset = start, .in_scan = true };
        try testing.expectError(error.InvalidJpeg, reader.next());

        bytes[escape..][0..4].* = .{ 0xff, 0, 0xff, 0xff };
        const lone_prefix = bytes[0 .. escape + 3];
        const unfinished_fill = bytes[0 .. escape + 4];
        try testing.expectEqual(null, findScanMarker(lone_prefix, start));
        try testing.expectEqual(escape + 2, findScanMarker(unfinished_fill, start));
        for ([_][]const u8{ lone_prefix, unfinished_fill }) |truncated| {
            reader = .{ .bytes = truncated, .offset = start, .in_scan = true };
            try testing.expectError(error.TruncatedJpeg, reader.next());
            try testing.expectEqual(escape + 2, reader.offset);
        }
    }
}
