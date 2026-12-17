//! A Radiance picture in memory. Opening reads the header and resolution. To check the pixel data
//! too, decode the picture or call `Scanlines.next` until it returns null.
//!
//! Keep the encoded bytes alive and unchanged while using the source or any borrowed records. A
//! copy of `header` can outlive the bytes.

const std = @import("std");
const byte_ranges = @import("../common/byte_ranges.zig");
const ColorDescription = @import("ColorDescription.zig");
const HeaderParser = @import("HeaderParser.zig");
const Limits = @import("Limits.zig");
const ScanLayout = @import("ScanLayout.zig");
const ScanlineDecoder = @import("ScanlineDecoder.zig");
const Source = @This();
const testing = std.testing;

/// Immutable bytes of the supplied picture. The suffix after the header is checked by scanlines.
bytes: []const u8,
/// Geometry and numeric declarations copied independently of the encoded bytes.
header: Header,
/// Initial identifier text after `#?`, if present. Borrows the source bytes.
identifier: ?[]const u8,
/// Borrowed record section with line endings, between the identifier and the blank separator.
record_bytes: []const u8,
/// The policy established at open, also used for scanline traversal.
limits: Limits,

/// Which three color components share the fourth byte as their exponent.
pub const Format = enum {
    /// Radiance RGB.
    rgbe,
    /// CIE XYZ.
    xyze,
};

/// Picture layout and declarations copied from the header. These fields own no slices.
pub const Header = struct {
    /// Image dimensions and order of samples in the encoded scanlines.
    layout: ScanLayout,
    /// Declared or explicitly assumed storage basis.
    format: Format,
    /// Byte offset just past the resolution line, where pixel data should begin.
    pixel_data_offset: usize,
    /// Numeric declarations about the stored picture.
    metadata: Metadata,
};

/// Numeric header values in their declared basis. String records such as VIEW and SOFTWARE are
/// available from records in their original order.
pub const Metadata = struct {
    /// Product of the positive EXPOSURE multipliers already applied to samples.
    exposure: f64 = 1,
    /// Per-component products of positive COLORCORR multipliers already applied to samples.
    color_correction: [3]f64 = .{ 1, 1, 1 },
    /// Product of PIXASPECT records, expressed as pixel height divided by width.
    pixel_aspect_ratio: f64 = 1,
    /// Last declared RGB and white xy pairs in red, green, blue, white order. This records finite
    /// coordinates, including virtual primaries. A conversion checks its own requirements.
    primaries: ?ColorDescription.Primaries = null,
    /// Last positive producer GAMMA declaration. Interpretation of the value is producer-specific.
    gamma: ?f64 = null,
};

/// Resource limits and the policy for historical pictures with no FORMAT assignment.
pub const Options = struct {
    /// Independent inspection and scanline traversal ceilings.
    limits: Limits = .{},
    /// Assume RGBE when FORMAT is absent and the identifier is RADIANCE or RGBE.
    assume_legacy_rgbe: bool = false,
};

/// Header syntax, truncation, format or budget failures. A recognized unsupported FORMAT never
/// falls back to an assumed format.
pub const OpenError = ScanLayout.ParseError || error{
    EncodedBudgetExceeded,
    MetadataLimitExceeded,
    DimensionBudgetExceeded,
    WorkBudgetExceeded,
    TruncatedHeader,
    InvalidHeader,
    MissingFormat,
    DuplicateFormat,
    UnsupportedFormat,
    InvalidMetadata,
};

/// Inspects one header through its resolution line without allocation. Accepts LF and CRLF and
/// permits a missing identifier when FORMAT is present. Known numeric records must be well-formed
/// and finite. Header lines permit tabs and reject other embedded ASCII control bytes. The encoded
/// packet bytes remain unexamined.
pub fn open(bytes: []const u8, options: Options) OpenError!Source {
    const limits = options.limits;
    if (bytes.len > limits.maximum_encoded_bytes) return error.EncodedBudgetExceeded;

    var parser: HeaderParser = .{ .options = options };
    const progress = parser.push(bytes, &.{}, true) catch |err| switch (err) {
        error.HeaderStorageTooSmall => unreachable,
        else => |open_error| return open_error,
    };
    return .{
        .bytes = bytes,
        .header = progress.header.?,
        .identifier = if (parser.identifier_end) |end| bytes[2..end] else null,
        .record_bytes = bytes[parser.record_start..parser.record_end],
        .limits = limits,
    };
}

test open {
    const header_text =
        "#?RADIANCE\r\nproducer --view=linear\r\nFORMAT=32-bit_rle_xyze\r\nEXPOSURE=4\r\n" ++
        "EXPOSURE=0.125\r\nCOLORCORR=.5 4 2\r\nCOLORCORR=.5 .25 8\r\nVIEW= -vtv\r\n" ++
        "SOFTWARE= Independent test\r\nVIEW= -vh 50\r\nPIXASPECT=2\r\nPIXASPECT=.75\r\n" ++
        "PRIMARIES=-.1 .3 .29 .6 .15 .06 .33 .33\r\nGAMMA=2\r\nGAMMA=1.25\r\n" ++
        "STUDIO_NOTE= unhandled\r\n\r\n-X 3 +Y 2\r\n";
    const bytes = header_text ++ [_]u8{0xff};
    const source = try open(bytes, .{});
    try testing.expectEqualStrings("RADIANCE", source.identifier.?);
    try testing.expectEqual(.xyze, source.header.format);
    try testing.expectEqual(
        ScanLayout{
            .width = 3,
            .height = 2,
            .order = .{
                .scanlines = .columns,
                .horizontal = .right_to_left,
                .vertical = .bottom_to_top,
            },
        },
        source.header.layout,
    );
    try testing.expectEqual(header_text.len, source.header.pixel_data_offset);
    try testing.expectEqual(
        Metadata{
            .exposure = 0.5,
            .color_correction = .{ 0.25, 1, 16 },
            .pixel_aspect_ratio = 1.5,
            .primaries = .{
                .red = .{ -0.1, 0.3 },
                .green = .{ 0.29, 0.6 },
                .blue = .{ 0.15, 0.06 },
                .white = .{ 0.33, 0.33 },
            },
            .gamma = 1.25,
        },
        source.header.metadata,
    );

    var iterator = source.records();
    const history = iterator.next().?;
    try testing.expectEqualStrings("producer --view=linear", history.text);
    try testing.expect(history.assignment() == null);
    const expected = [_][]const u8{ " -vtv", " Independent test", " -vh 50", " unhandled" };
    var found: usize = 0;
    while (iterator.next()) |record| {
        const assignment = record.assignment().?;
        if (std.mem.eql(
            u8,
            assignment.name,
            "VIEW",
        ) or std.mem.eql(
            u8,
            assignment.name,
            "SOFTWARE",
        ) or std.mem.eql(u8, assignment.name, "STUDIO_NOTE")) {
            try testing.expect(found < expected.len);
            try testing.expectEqualStrings(expected[found], assignment.value);
            found += 1;
        }
    }
    try testing.expectEqual(expected.len, found);
    try testing.expect(iterator.next() == null);
}

test "exact FORMAT and explicitly identified legacy RGBE" {
    const identified = "#?RGBE\nold render\n\n-Y 1 +X 1\n";
    try testing.expectError(error.MissingFormat, open(identified, .{}));
    const legacy = try open(identified, .{ .assume_legacy_rgbe = true });
    try testing.expectEqual(.rgbe, legacy.header.format);
    try testing.expectEqual(Metadata{}, legacy.header.metadata);
    try testing.expectError(
        error.MissingFormat,
        open("old render\n\n-Y 1 +X 1\n", .{ .assume_legacy_rgbe = true }),
    );
    try testing.expectError(
        error.MissingFormat,
        open("#?OTHER\n\n-Y 1 +X 1\n", .{ .assume_legacy_rgbe = true }),
    );
    try testing.expectError(
        error.UnsupportedFormat,
        open("#?RADIANCE\nFORMAT=32-bit_unknown\n\n-Y 1 +X 1\n", .{ .assume_legacy_rgbe = true }),
    );
    const unmarked = try open("FORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 1\n", .{});
    try testing.expect(unmarked.identifier == null);
    try testing.expectEqual(.rgbe, unmarked.header.format);
    try testing.expectError(
        error.DuplicateFormat,
        open("FORMAT=32-bit_rle_rgbe\nFORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 1\n", .{}),
    );
}

test "header framing and independent limits are exact" {
    const header_text = "FORMAT=32-bit_rle_rgbe\nunknown\n\n-Y 1 +X 2\n";
    const bytes = header_text ++ [_]u8{0xff};
    var options: Options = .{
        .limits = .{
            .maximum_encoded_bytes = bytes.len,
            .maximum_header_bytes = header_text.len,
            .maximum_header_records = 2,
            .maximum_dimension = 2,
            .maximum_work_units = header_text.len,
        },
    };
    _ = try open(bytes, options);
    for (0..header_text.len) |length|
        try testing.expectError(error.TruncatedHeader, open(bytes[0..length], options));
    options.limits.maximum_encoded_bytes -= 1;
    try testing.expectError(error.EncodedBudgetExceeded, open(bytes, options));
    options.limits.maximum_encoded_bytes += 1;
    options.limits.maximum_header_bytes -= 1;
    try testing.expectError(error.MetadataLimitExceeded, open(bytes, options));
    options.limits.maximum_header_bytes += 1;
    options.limits.maximum_header_records = 1;
    try testing.expectError(error.MetadataLimitExceeded, open(bytes, options));
    options.limits.maximum_header_records = 2;
    options.limits.maximum_dimension = 1;
    try testing.expectError(error.DimensionBudgetExceeded, open(bytes, options));
    options.limits.maximum_work_units -= 1;
    try testing.expectError(error.WorkBudgetExceeded, open(bytes, options));

    for ([_][]const u8{ "#?\n", "#? \t\n", "#?NAME\r\r\n", "x\x00\n", "x\x7f\n" }) |first| {
        const bad = try std.mem.concat(testing.allocator, u8, &.{ first, header_text });
        defer testing.allocator.free(bad);
        try testing.expectError(error.InvalidHeader, open(bad, .{}));
    }
    try testing.expectError(
        error.InvalidResolution,
        open("FORMAT=32-bit_rle_rgbe\n\n-X 3 +X 4\n", .{}),
    );
}

test "known numeric metadata refuses malformed values and invalid accumulated products" {
    for ([_][]const u8{
        "EXPOSURE=0\n",                       "EXPOSURE=1e308\nEXPOSURE=4\n",
        "EXPOSURE=1e-300\nEXPOSURE=1e-300\n", "COLORCORR=1 2\n",
        "COLORCORR=1 2 3 4\n",                "COLORCORR=1 -2 3\n",
        "PIXASPECT=inf\n",                    "PIXASPECT=0\n",
        "GAMMA=NaN\n",                        "PRIMARIES=0 0 0 0 0 0 0\n",
    }) |metadata| {
        const wire = try std.mem.concat(
            testing.allocator,
            u8,
            &.{ "FORMAT=32-bit_rle_rgbe\n", metadata, "\n-Y 1 +X 1\n" },
        );
        defer testing.allocator.free(wire);
        try testing.expectError(error.InvalidMetadata, open(wire, .{}));
    }
}

/// One borrowed header line in wire order, including whitespace and producer history.
pub const Record = struct {
    /// Original line without its LF or CRLF terminator.
    text: []const u8,

    /// A left-justified ASCII identifier followed directly by an equals sign.
    pub const Assignment = struct {
        /// Case-sensitive identifier as written.
        name: []const u8,
        /// Bytes after the first equals sign, including any whitespace.
        value: []const u8,
    };

    /// Recognizes assignment syntax. The result borrows the same bytes as the record.
    pub fn assignment(self: Record) ?Assignment {
        const equal = std.mem.indexOfScalar(u8, self.text, '=') orelse return null;
        const name = self.text[0..equal];
        if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return null;
        for (name[1..]) |byte| {
            if (!(std.ascii.isAlphanumeric(byte) or byte == '_')) return null;
        }
        return .{ .name = name, .value = self.text[equal + 1 ..] };
    }
};

/// Visits header lines in file order. Earlier records stay valid as long as the source bytes do.
pub const RecordIterator = struct {
    /// Header bytes still to read. Advance with `next`.
    remaining: []const u8,

    /// Returns the next complete line, or null after the last record.
    pub fn next(self: *RecordIterator) ?Record {
        const end = std.mem.indexOfScalar(u8, self.remaining, '\n') orelse return null;
        const line = HeaderParser.lineText(self.remaining[0 .. end + 1]);
        self.remaining = self.remaining[end + 1 ..];
        return .{ .text = line };
    }
};

/// Visits all nonempty header records, including unknown ones and repeated VIEW assignments. The
/// initial identifier and resolution line have separate fields.
pub fn records(self: Source) RecordIterator {
    return .{ .remaining = self.record_bytes };
}

/// Insufficient scanline storage, overlapping input, or a scratch requirement outside policy or
/// address space.
pub const ScanlinesError = error{
    ScratchTooSmall,
    OverlappingStorage,
    ScratchBudgetExceeded,
    SizeOverflow,
};

/// Starts reading exact four-byte samples in file order. Supply at least
/// `header.layout.scanlineLength()` elements, enough for a full row or column. Keep the entire
/// slice separate from the source bytes. The iterator uses only the required prefix and starts
/// reading packets on its first call to `next`.
pub fn scanlines(self: Source, storage: [][4]u8) ScanlinesError!Scanlines {
    const count: usize = self.header.layout.scanlineLength();
    const size = std.math.mul(usize, count, @sizeOf([4]u8)) catch return error.SizeOverflow;
    if (size > self.limits.maximum_scratch_bytes) return error.ScratchBudgetExceeded;
    if (storage.len < count) return error.ScratchTooSmall;
    if (byte_ranges.overlaps(self.bytes, std.mem.sliceAsBytes(storage))) {
        return error.OverlappingStorage;
    }
    return .{
        .remaining = self.bytes[self.header.pixel_data_offset..],
        .storage = storage[0..count],
        .scanlines_left = self.header.layout.scanlineCount(),
        .work_left = self.limits.maximum_work_units - self.header.pixel_data_offset,
    };
}

test scanlines {
    const header_text = "FORMAT=32-bit_rle_xyze\n\n+X 3 -Y 8\n";
    const component = [_]u8{ 2, 2, 0, 8, 0, 136, 144, 136, 85, 0, 0, 136, 19, 136, 132 };
    const flat_words: [8][4]u8 = @splat(.{ 2, 2, 128, 129 });
    const flat: [32]u8 = @bitCast(flat_words);
    const legacy = [_]u8{ 250, 45, 90, 130, 1, 1, 1, 7 };
    const bytes = header_text ++ component ++ flat ++ legacy;
    const work = bytes.len + 24;
    const source = try open(bytes, .{ .limits = .{ .maximum_work_units = work } });
    const guard: [4]u8 = .{ 249, 249, 249, 249 };
    var storage: [10][4]u8 = @splat(guard);
    var iterator = try source.scanlines(&storage);
    for (
        [_][4]u8{ .{ 144, 85, 19, 132 }, .{ 2, 2, 128, 129 }, .{ 250, 45, 90, 130 } },
        0..,
    ) |word, index| {
        const scanline = (try iterator.next()).?;
        const expected: [8][4]u8 = @splat(word);
        try testing.expectEqual(index, scanline.index);
        try testing.expectEqualSlices([4]u8, &expected, scanline.pixels);
        try testing.expectEqual(guard, storage[8]);
        try testing.expectEqual(guard, storage[9]);
    }
    try testing.expect((try iterator.next()) == null);
    try testing.expect((try iterator.next()) == null);
    try testing.expectEqual(0, iterator.work_left);

    const limited = try open(bytes, .{ .limits = .{ .maximum_work_units = work - 1 } });
    iterator = try limited.scanlines(&storage);
    _ = try iterator.next();
    _ = try iterator.next();
    try testing.expectError(error.WorkBudgetExceeded, iterator.next());
    try testing.expectError(error.WorkBudgetExceeded, iterator.next());
}

test "scanline traversal checks storage, truncation and trailing bytes" {
    const header_text = "FORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 8\n";
    const body = [_]u8{ 2, 2, 0, 8, 136, 144, 136, 85, 136, 19, 136, 132 };
    const bytes = header_text ++ body ++ [_]u8{0xff};
    var scratch: [8][4]u8 = undefined;
    const source = try open(bytes, .{});
    var iterator = try source.scanlines(&scratch);
    _ = (try iterator.next()).?;
    try testing.expectError(error.TrailingData, iterator.next());
    try testing.expectError(error.TrailingData, iterator.next());
    try testing.expectError(error.ScratchTooSmall, source.scanlines(scratch[0..7]));
    const small = try open(bytes, .{ .limits = .{ .maximum_scratch_bytes = 31 } });
    try testing.expectError(error.ScratchBudgetExceeded, small.scanlines(&scratch));
    const huge = try open(
        "FORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 1073741824\n",
        .{ .limits = .{ .maximum_dimension = 1 << 30 } },
    );
    const size_error = if (@bitSizeOf(
        usize,
    ) == 32) error.SizeOverflow else error.ScratchBudgetExceeded;
    try testing.expectError(size_error, huge.scanlines(&scratch));

    // The offered span overlaps the header, although its used scanline prefix does not.
    var shared: [128]u8 = undefined;
    @memcpy(shared[64..][0..bytes.len], bytes);
    const borrowed = try open(shared[64..][0..bytes.len], .{});
    const storage = std.mem.bytesAsSlice([4]u8, shared[0..96]);
    try testing.expectError(error.OverlappingStorage, borrowed.scanlines(storage));

    for (0..body.len) |length| {
        const short = try open(bytes[0 .. header_text.len + length], .{});
        iterator = try short.scanlines(&scratch);
        try testing.expectError(error.TruncatedPixels, iterator.next());
    }
    const bad = header_text ++ [_]u8{ 2, 2, 0, 8, 137 };
    iterator = try (try open(bad, .{})).scanlines(&scratch);
    try testing.expectError(error.InvalidPacket, iterator.next());
}

/// Reads rows or columns without allocating. Keep the source and scratch buffer alive throughout
/// the traversal. Each call to `next` can overwrite the previous scanline, even on failure. Call it
/// once more after the last scanline to check for trailing bytes.
pub const Scanlines = struct {
    /// Unconsumed pixel packets and any trailing bytes.
    remaining: []const u8,
    /// Exact scratch prefix reused for each scanline.
    storage: [][4]u8,
    /// Number of stored scanlines still expected.
    scanlines_left: u32,
    /// Zero-based file index of the next scanline.
    index: u32 = 0,
    /// Remaining work allowance after accounting for the header and preceding scanlines.
    work_left: usize,
    /// First terminal failure, if any. Use scanlines to start a new traversal.
    failure: ?Error = null,

    /// A complete stored row or column.
    pub const Scanline = struct {
        /// Zero-based file index. Use ScanLayout to locate these pixels in the image.
        index: u32,
        /// Three component bytes and their shared exponent, in file order. Copy these samples
        /// before advancing if you need to keep them.
        pixels: []const [4]u8,
    };

    /// Malformed packets, incomplete samples, bytes after the picture or exhausted work.
    pub const Error = ScanlineDecoder.Error || error{
        TruncatedPixels,
        TrailingData,
        WorkBudgetExceeded,
    };

    /// Reconstructs the next scanline, or returns null at exact EOF. Failure is terminal and can
    /// partially change scratch. Repeated calls report the stored failure or null.
    pub fn next(self: *Scanlines) Error!?Scanline {
        if (self.failure) |err| return err;
        return self.read() catch |err| {
            self.failure = err;
            return err;
        };
    }

    fn read(self: *Scanlines) Error!?Scanline {
        if (self.scanlines_left == 0) {
            if (self.remaining.len != 0) return error.TrailingData;
            return null;
        }
        if (self.storage.len > self.work_left) return error.WorkBudgetExceeded;
        const available = @min(self.remaining.len, self.work_left - self.storage.len);
        var decoder: ScanlineDecoder = .init(self.storage);
        const consumed = try decoder.push(self.remaining[0..available]);
        if (!decoder.complete()) {
            if (available < self.remaining.len) return error.WorkBudgetExceeded;
            return error.TruncatedPixels;
        }

        const result: Scanline = .{ .index = self.index, .pixels = self.storage };
        self.index += 1;
        self.scanlines_left -= 1;
        self.remaining = self.remaining[consumed..];
        self.work_left -= self.storage.len + consumed;
        return result;
    }
};
