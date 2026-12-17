//! A view of one JPEG picture. Use [open](#wingman.jpeg.Source.open) for a complete file or
//! [openPrefix](#wingman.jpeg.Source.openPrefix) for a picture at the start of a larger buffer.
//! Both check the structure without decoding pixels. Keep the view and the original bytes unchanged
//! while using the source or any borrowed results.
//!
//! Copy [Header](#wingman.jpeg.Source.Header) to keep the stored dimensions after releasing the
//! file. A component is one channel of the picture. A frame describes a set of components. One or
//! more scans carry their compressed data. Several frames can build up a single still picture.

const std = @import("std");
const application_headers = @import("application_headers.zig");
const byte_ranges = @import("../common/byte_ranges.zig");
const ExifMetadata = @import("../exif.zig").Metadata;
const FrameDeclaration = @import("FrameDeclaration.zig");
const MarkerReader = @import("MarkerReader.zig");
const Source = @This();
const testing = std.testing;

/// Original bytes through the end-of-image marker, including any initial marker fill. After
/// `openPrefix`, use `bytes.len` to find the first byte following this picture.
bytes: []const u8,
/// Copied geometry and coding declarations for the completed picture.
header: Header,
/// Borrowed layout component records. Use `component` for their decoded fields.
component_records: []const u8,
/// Bytes from the first application marker through the last, including any intervening data. Empty
/// when none are present. Use the metadata methods to interpret individual records.
application_span: []const u8,
/// True when the first application marker immediately follows the start of the picture. The JFIF
/// reader checks this placement.
first_application_follows_soi: bool,
/// Number of markers, including the start, end and any restarts within scans.
marker_count: usize = 0,
/// Total payload bytes in application (APP) and comment (COM) records, even those you skip.
metadata_bytes: usize = 0,

/// Limits for inspecting a picture. Each limit is independent. Zero allows none of that resource.
/// Decoding has separate storage and work limits.
pub const Limits = struct {
    /// Maximum bytes from the initial marker fill or SOI through EOI, inclusive.
    maximum_encoded_bytes: usize = 160 * 1024 * 1024,
    /// Largest width or height, including the hierarchy layout and any later height declaration.
    maximum_dimension: u16 = 4096,
    /// Maximum markers, including SOI, EOI and in-scan restart markers.
    maximum_markers: usize = 1024 * 1024,
    /// Maximum combined APP and COM payload bytes, including unselected records.
    maximum_metadata_bytes: usize = 1024 * 1024,
};

/// Malformed or truncated framing, an unsupported marker, trailing bytes after exact inspection, or
/// an exceeded inspection ceiling.
pub const OpenError = MarkerReader.Error || error{
    /// The input to `open` or the picture sought by `openPrefix` exceeds the byte limit.
    EncodedBudgetExceeded,
    /// A declared width or height exceeds `maximum_dimension`.
    DimensionBudgetExceeded,
    /// The combined application and comment payloads exceed `maximum_metadata_bytes`.
    MetadataLimitExceeded,
    /// More bytes follow the picture. Use `openPrefix` if you expect a suffix.
    TrailingData,
};

pub const Process = FrameDeclaration.Process;
pub const Component = FrameDeclaration.Component;

/// Stored layout of the complete picture, before any display rotation or color conversion. All
/// fields are copies. In a hierarchy, individual frames can have smaller dimensions.
pub const Header = struct {
    /// Stored image width, in samples of the widest component.
    width: u16,
    /// Stored image height, in lines of the tallest component, with deferred height resolved.
    height: u16,
    /// Native sample precision, in bits.
    precision: u8,
    /// Coding process of the first frame. Hierarchical pictures can use more than one process.
    first_process: Process,
    /// Number of declared components in the completed picture.
    component_count: u8,
    /// Number of frames used to build this picture. A progressive picture can have many scans in
    /// just one frame.
    frame_count: usize,
    /// Total number of scans across the frames.
    scan_count: usize,
    /// True when a Define Hierarchical Progression (DHP) marker describes the final layout.
    hierarchical: bool,
};

/// Checks one complete JPEG without allocating. The whole slice must fit `maximum_encoded_bytes`.
/// If bytes follow the end marker, use [openPrefix](#wingman.jpeg.Source.openPrefix) instead.
///
/// Inspection checks frame declarations, scan component order and any deferred height. Decoding
/// checks the tables, scan parameters and compressed samples. Use the metadata methods to check
/// individual application records.
pub fn open(bytes: []const u8, limits: Limits) OpenError!Source {
    if (bytes.len > limits.maximum_encoded_bytes) return error.EncodedBudgetExceeded;
    const source = try inspect(bytes, limits);
    if (source.bytes.len != bytes.len) return error.TrailingData;
    return source;
}

/// Reads a JPEG starting at the first byte, without allocating or searching for a later start. The
/// byte limit applies only through the end of this picture. On success, `bytes[source.bytes.len..]`
/// is the untouched suffix. The caller decides what follows.
pub fn openPrefix(bytes: []const u8, limits: Limits) OpenError!Source {
    const available = @min(bytes.len, limits.maximum_encoded_bytes);
    return inspect(bytes[0..available], limits) catch |err| {
        if (err == error.TruncatedJpeg and available < bytes.len)
            return error.EncodedBudgetExceeded;
        return err;
    };
}

fn inspect(bytes: []const u8, limits: Limits) OpenError!Source {
    var reader: MarkerReader = .{ .bytes = bytes, .remaining_markers = limits.maximum_markers };
    const first = (try reader.next()) orelse return error.TruncatedJpeg;
    if (first.marker != .start_of_image) return error.InvalidJpeg;
    const after_soi = reader.offset;

    var frame: ?FrameDeclaration = null;
    var hierarchy: ?Hierarchy = null;
    var first_process: ?Process = null;
    var frame_count: usize = 0;
    var scan_count: usize = 0;
    var frame_scans: usize = 0;
    var pending_expansion = false;
    var metadata_remaining = limits.maximum_metadata_bytes;
    var first_application_offset: ?usize = null;
    var application_end: usize = 0;

    while (try reader.next()) |record| {
        if (record.ends_scan and frame_scans == 1 and frame.?.height == 0 and record.marker !=
            .define_number_of_lines) return error.InvalidJpeg;

        if (record.marker.isApplication() or record.marker == .comment) {
            if (record.payload.len > metadata_remaining) return error.MetadataLimitExceeded;
            metadata_remaining -= record.payload.len;
            if (record.marker.isApplication()) {
                if (first_application_offset == null) first_application_offset = record.offset;
                application_end = reader.offset;
            }
            continue;
        }
        if (FrameDeclaration.processForMarker(record.marker)) |process| {
            const layout = try FrameDeclaration.parse(
                record.payload,
                process,
                limits.maximum_dimension,
            );
            if (frame != null and frame_scans == 0) return error.InvalidJpeg;
            if (pending_expansion and !FrameDeclaration.isDifferential(
                process,
            )) return error.InvalidJpeg;
            if (hierarchy) |*progress| {
                if (frame) |previous| progress.observeHeight(previous.height);
                try progress.admitFrame(layout, process);
            } else if (frame != null or FrameDeclaration.isDifferential(
                process,
            )) return error.InvalidJpeg;
            if (first_process == null) first_process = process;
            frame = layout;
            frame_count += 1;
            frame_scans = 0;
            pending_expansion = false;
            continue;
        }
        switch (record.marker) {
            .start_of_scan => {
                const layout = frame orelse return error.InvalidJpeg;
                if (pending_expansion) return error.InvalidJpeg;
                try layout.checkScanComponents(record.payload);
                scan_count += 1;
                frame_scans += 1;
            },
            .define_number_of_lines => {
                // T.81 B.2.5 allows the first scan to define or revise the frame height.
                if (!record.ends_scan or frame_scans != 1 or record.payload.len != 2)
                    return error.InvalidJpeg;
                const height = std.mem.readInt(u16, record.payload[0..2], .big);
                if (height == 0) return error.InvalidJpeg;
                if (height > limits.maximum_dimension) return error.DimensionBudgetExceeded;
                if (hierarchy) |progress| try progress.checkHeight(height);
                frame.?.height = height;
            },
            .define_hierarchy => {
                if (hierarchy != null or frame != null) return error.InvalidJpeg;
                const layout = try FrameDeclaration.parse(
                    record.payload,
                    null,
                    limits.maximum_dimension,
                );
                hierarchy = .{ .layout = layout, .declared_components = layout.componentIds() };
            },
            .expand_reference => {
                const payload = record.payload;
                if (hierarchy == null or frame_scans == 0 or pending_expansion)
                    return error.InvalidJpeg;
                if (payload.len != 1) return error.InvalidJpeg;
                // The JPEG committee reference writer emits EXP even when both axes are zero.
                switch (payload[0]) {
                    0x00, 0x01, 0x10, 0x11 => pending_expansion = true,
                    else => return error.InvalidJpeg,
                }
            },
            .end_of_image => {
                const last = frame orelse return error.InvalidJpeg;
                if (frame_scans == 0 or last.height == 0 or pending_expansion)
                    return error.InvalidJpeg;
                var layout = last;
                if (hierarchy) |*progress| {
                    progress.observeHeight(last.height);
                    layout = try progress.complete();
                }
                return .{
                    .bytes = bytes[0..reader.offset],
                    .header = .{
                        .width = layout.width,
                        .height = layout.height,
                        .precision = layout.precision,
                        .first_process = first_process.?,
                        .component_count = layout.componentCount(),
                        .frame_count = frame_count,
                        .scan_count = scan_count,
                        .hierarchical = hierarchy != null,
                    },
                    .component_records = layout.component_records,
                    .application_span = if (first_application_offset) |start|
                        bytes[start..application_end]
                    else
                        &.{},
                    .first_application_follows_soi = first_application_offset == after_soi,
                    .marker_count = limits.maximum_markers - reader.remaining_markers,
                    .metadata_bytes = limits.maximum_metadata_bytes - metadata_remaining,
                };
            },
            .huffman_tables,
            .arithmetic_conditioning,
            .quantization_tables,
            .restart_interval,
            .temporary,
            => {},
            .start_of_image => return error.InvalidJpeg,
            else => if (!record.marker.isRestart()) return error.UnsupportedJpeg,
        }
    }
    return error.TruncatedJpeg;
}

/// Copies a component from the completed layout. Pass a zero-based position, independent of the
/// component identifier stored in the file. Returns null outside `header.component_count`.
pub fn component(self: Source, index: usize) ?Component {
    return FrameDeclaration.componentAt(self.component_records, index);
}

/// The layout at the start of one frame. The component records borrow the original file. Use
/// [Header](#wingman.jpeg.Source.Header) for the final dimensions.
pub const Frame = struct {
    /// Declared frame width, which can be smaller than the completed hierarchical width.
    width: u16,
    /// Original frame height. A Define Number of Lines (DNL) marker after the first scan can supply
    /// a deferred height (zero) or revise a previously declared height.
    declared_height: u16,
    /// Native sample precision, in bits.
    precision: u8,
    /// Coding process of this frame.
    process: Process,
    /// Number of components declared for this frame.
    component_count: u8,
    /// Borrowed component records in wire order. Use `component` for their decoded fields.
    component_records: []const u8,
    /// How to enlarge earlier components before applying this frame's corrections. Null means no
    /// expansion marker. An explicit marker can leave both axes unchanged.
    expansion: ?Expansion,

    /// Axes on which the EXP marker asks the decoder to double reference component resolution.
    pub const Expansion = struct {
        /// Double the reference resolution horizontally.
        horizontal: bool,
        /// Double the reference resolution vertically.
        vertical: bool,
    };

    /// Copies one component from this frame, or returns null when `index` is out of range.
    pub fn component(self: Frame, index: usize) ?Component {
        return FrameDeclaration.componentAt(self.component_records, index);
    }
};

/// Walks frame headers in file order without allocating. Let `next` manage both fields.
pub const FrameIterator = struct {
    /// Unvisited bytes of the picture. Keep unchanged except through `next`.
    remaining_bytes: []const u8,
    /// Number of frame headers still to return. Keep unchanged except through `next`.
    remaining_frames: usize,

    /// Returns the next declared frame, or null after the final frame header.
    pub fn next(self: *FrameIterator) ?Frame {
        if (self.remaining_frames == 0) return null;
        var reader: MarkerReader = .{ .bytes = self.remaining_bytes };
        var expansion: ?Frame.Expansion = null;
        while (reader.next() catch unreachable) |record| {
            if (record.marker == .expand_reference) {
                expansion = .{
                    .horizontal = record.payload[0] & 0x10 != 0,
                    .vertical = record.payload[0] & 1 != 0,
                };
            }
            const process = FrameDeclaration.processForMarker(record.marker) orelse continue;
            const layout = FrameDeclaration.read(record.payload);
            self.remaining_bytes = self.remaining_bytes[reader.offset..];
            self.remaining_frames -= 1;
            return .{
                .width = layout.width,
                .declared_height = layout.height,
                .precision = layout.precision,
                .process = process,
                .component_count = layout.componentCount(),
                .component_records = layout.component_records,
                .expansion = expansion,
            };
        }
        unreachable;
    }
};

/// Starts a fresh traversal of the frame declarations. Each frame borrows the original JPEG
/// independently of the iterator. Advancing leaves earlier frames usable.
pub fn frames(self: Source) FrameIterator {
    return .{ .remaining_bytes = self.bytes, .remaining_frames = self.header.frame_count };
}

pub const Jfif = application_headers.Jfif;

/// Reads the pixel density and optional RGB preview. A JFIF record must appear exactly once,
/// immediately after the start-of-image marker, if present. Returns null when no APP0 record
/// carries the JFIF signature. The preview borrows the JPEG bytes.
pub fn jfif(self: Source) Jfif.Error!?Jfif {
    var reader: MarkerReader = .{ .bytes = self.application_span };
    var found: ?Jfif = null;
    while (reader.next() catch unreachable) |record| {
        if (record.marker != .app0) continue;
        const first = self.first_application_follows_soi and record.offset == 0;
        if (try application_headers.jfif(record.payload, first)) |fields| found = fields;
    }
    return found;
}

pub const Adobe = application_headers.Adobe;

/// Copies the Adobe color declaration from APP14, or returns null when absent. Interpret
/// `transform` together with `header.component_count`. Repeated records must agree on the version,
/// both flags and the transform. Extra bytes are ignored.
pub fn adobe(self: Source) Adobe.Error!?Adobe {
    var reader: MarkerReader = .{ .bytes = self.application_span };
    var found: ?Adobe = null;
    while (reader.next() catch unreachable) |record| {
        if (record.marker == .app14) found = try application_headers.adobe(record.payload, found);
    }
    return found;
}

pub const Thumbnail = @import("Thumbnail.zig");

/// Starts a fresh search for previews in file order. Call `try iterator.next()` until it returns
/// null. Each [Thumbnail](#wingman.jpeg.Source.Thumbnail) borrows the original JPEG and remains
/// usable after the iterator advances. Use [MultiPicture](#wingman.jpeg.MultiPicture) for an index
/// of complete pictures.
pub fn thumbnails(self: Source, options: Thumbnail.Options) Thumbnail.Iterator {
    return .{ .parent = self, .options = options, .records = .{ .bytes = self.application_span } };
}

/// Opens the TIFF data from one Exif APP1 record. Returns null when absent and `InvalidExif` for
/// duplicate records. The result borrows the JPEG bytes. Call `metadata.orientation()` to read the
/// display instruction. Your application decides whether to rotate the pixels.
pub fn exif(self: Source, limits: ExifMetadata.Limits) ExifMetadata.Error!?ExifMetadata {
    var reader: MarkerReader = .{ .bytes = self.application_span };
    var selected_tiff: ?[]const u8 = null;
    while (reader.next() catch unreachable) |record| {
        if (record.marker != .app1) continue;
        const tiff = application_headers.exifTiff(record.payload) orelse continue;
        if (selected_tiff != null) return error.InvalidExif;
        selected_tiff = tiff;
    }
    return if (selected_tiff) |bytes| try ExifMetadata.open(bytes, limits) else null;
}

/// Locates the pieces of an embedded color profile without allocating. Returns null when no ICC
/// fragments are present. The fragments can occur in any order, but each sequence number must
/// appear once and all fragments must agree on the total count.
///
/// `maximum_profile_bytes` limits the combined profile data, excluding fragment headers. Use
/// [assembleInto](#wingman.jpeg.Source.IccChunks.assembleInto) or
/// [assembleAlloc](#wingman.jpeg.Source.IccChunks.assembleAlloc) to join the pieces.
pub fn icc(self: Source, maximum_profile_bytes: usize) IccChunks.Error!?IccChunks {
    var reader: MarkerReader = .{ .bytes = self.application_span };
    var seen: std.bit_set.StaticBitSet(256) = .empty;
    var chunk_count: u8 = 0;
    var byte_count: usize = 0;
    while (reader.next() catch unreachable) |record| {
        const chunk = (try IccChunks.Chunk.select(record)) orelse continue;
        if (chunk_count == 0) chunk_count = chunk.count;
        if (chunk.count != chunk_count or seen.isSet(chunk.sequence)) return error.InvalidIcc;
        seen.set(chunk.sequence);
        if (chunk.data.len > maximum_profile_bytes - byte_count) return error.MetadataLimitExceeded;
        byte_count += chunk.data.len;
    }
    if (chunk_count == 0) return null;
    if (seen.count() != chunk_count) return error.InvalidIcc;
    return .{ .source = self, .chunk_count = chunk_count, .byte_count = byte_count };
}

/// The numbered pieces of one ICC profile. Keep the original JPEG alive and unchanged through
/// assembly. The assembled bytes are independent of the JPEG. Use
/// [Profile.open](#wingman.icc.Profile.open) to inspect their contents.
pub const IccChunks = struct {
    /// Borrowed picture containing the original APP2 records.
    source: Source,
    /// Number of fragments, 1–255.
    chunk_count: u8,
    /// Exact byte count of the assembled profile.
    byte_count: usize,

    /// Incomplete or malformed fragment numbering, or an exceeded profile byte limit.
    pub const Error = error{ InvalidIcc, MetadataLimitExceeded };

    /// Insufficient room or overlap between the output prefix and the encoded picture.
    pub const AssembleError = error{ DestinationTooSmall, OverlappingStorage };

    /// Assembles into caller storage and returns the written prefix. Errors leave the destination
    /// unchanged. The unused suffix is untouched, and the written prefix must be disjoint from the
    /// encoded picture.
    pub fn assembleInto(self: IccChunks, destination: []u8) AssembleError![]u8 {
        if (destination.len < self.byte_count) return error.DestinationTooSmall;
        const output = destination[0..self.byte_count];
        if (byte_ranges.overlaps(output, self.source.bytes)) return error.OverlappingStorage;
        self.copyInto(output);
        return output;
    }

    /// Joins the fragments in sequence order in a new allocation. Keep the bytes while using any
    /// profile that borrows them, then free them with the supplied allocator.
    pub fn assembleAlloc(
        self: IccChunks,
        allocator: std.mem.Allocator,
    ) std.mem.Allocator.Error![]u8 {
        const output = try allocator.alloc(u8, self.byte_count);
        self.copyInto(output);
        return output;
    }

    fn copyInto(self: IccChunks, output: []u8) void {
        var storage: [255][]const u8 = undefined;
        const chunks = storage[0..self.chunk_count];
        var reader: MarkerReader = .{ .bytes = self.source.application_span };
        // Selection already verified that all sequence numbers are present exactly once.
        while (reader.next() catch unreachable) |record| {
            const chunk = (Chunk.select(record) catch unreachable) orelse continue;
            chunks[chunk.sequence - 1] = chunk.data;
        }
        var offset: usize = 0;
        for (chunks) |data| {
            @memcpy(output[offset..][0..data.len], data);
            offset += data.len;
        }
    }

    const Chunk = struct {
        sequence: u8,
        count: u8,
        data: []const u8,

        fn select(record: MarkerReader.Record) Error!?Chunk {
            const payload = record.payload;
            if (record.marker != .app2 or !std.mem.startsWith(
                u8,
                payload,
                &application_headers.icc_signature,
            )) return null;
            const header_bytes = application_headers.icc_header_bytes;
            if (payload.len < header_bytes) return error.InvalidIcc;
            const sequence, const count = payload[application_headers.icc_signature.len..][0..2].*;
            if (sequence == 0 or sequence > count) return error.InvalidIcc;
            return .{ .sequence = sequence, .count = count, .data = payload[header_bytes..] };
        }
    };
};

// T.81 B.3 and Annex J bound the layout and the sequence of coding processes. Checks that require
// reference sample planes, including their exact sizes after EXP, belong to decoding.
const Hierarchy = struct {
    layout: FrameDeclaration,
    declared_components: FrameDeclaration.ComponentIds,
    started: FrameDeclaration.ComponentIds = .empty,
    finished_with_lossless: FrameDeclaration.ComponentIds = .empty,
    processes: FrameDeclaration.HierarchyProcesses = .{},
    tallest_frame: u16 = 0,

    fn admitFrame(self: *Hierarchy, frame: FrameDeclaration, process: Process) OpenError!void {
        if (frame.width > self.layout.width or frame.precision != self.layout.precision)
            return error.InvalidJpeg;
        try self.checkHeight(frame.height);
        try self.processes.admit(process);

        const differential = FrameDeclaration.isDifferential(process);
        const frame_ids = frame.componentIds();
        var ids = frame_ids.iterator(.{});
        while (ids.next()) |id| {
            if (!self.declared_components.isSet(
                id,
            ) or self.finished_with_lossless.isSet(
                id,
            ) or self.started.isSet(id) != differential) return error.InvalidJpeg;
            self.started.set(id);
            if (differential and FrameDeclaration.isLossless(
                process,
            ) and !self.processes.initial_lossless.?) self.finished_with_lossless.set(id);
        }
    }

    fn checkHeight(self: Hierarchy, height: u16) OpenError!void {
        if (self.layout.height != 0 and height > self.layout.height) return error.InvalidJpeg;
    }

    fn observeHeight(self: *Hierarchy, height: u16) void {
        self.tallest_frame = @max(self.tallest_frame, height);
    }

    fn complete(self: Hierarchy) OpenError!FrameDeclaration {
        if (self.started.count() != self.declared_components.count()) return error.InvalidJpeg;
        var layout = self.layout;
        if (layout.height == 0) layout.height = self.tallest_frame;
        return layout;
    }
};

const soi = [_]u8{ 0xff, 0xd8 };
const eoi = [_]u8{ 0xff, 0xd9 };
const grayscale_frame = [_]u8{ 0xff, 0xc0, 0, 11, 8, 0, 1, 0, 1, 1, 1, 0x11, 0 };
const grayscale_scan = [_]u8{ 0xff, 0xda, 0, 8, 1, 1, 0, 0, 63, 0, 0x3f };
const grayscale_body = grayscale_frame ++ grayscale_scan ++ eoi;
const jfif_fields = [_]u8{ 'J', 'F', 'I', 'F', 0, 1, 2, 0, 0, 1, 0, 1, 0, 0 };

fn testSegment(comptime code: u8, comptime payload: []const u8) [4 + payload.len]u8 {
    var bytes: [4 + payload.len]u8 = undefined;
    bytes[0..2].* = .{ 0xff, code };
    std.mem.writeInt(u16, bytes[2..4], payload.len + 2, .big);
    @memcpy(bytes[4..], payload);
    return bytes;
}

test open {
    // One grayscale block with zero DC difference and EOB, each coded as a zero bit.
    const quantizer = [_]u8{0} ++ @as([64]u8, @splat(1));
    const one_symbol = [_]u8{1} ++ @as([16]u8, @splat(0));
    const tables = [_]u8{0} ++ one_symbol ++ [_]u8{0x10} ++ one_symbol;
    const picture = soi ++
        testSegment(0xe0, &jfif_fields) ++
        testSegment(0xdb, &quantizer) ++
        grayscale_frame ++
        testSegment(0xc4, &tables) ++
        grayscale_scan ++
        eoi;
    const source = try open(&picture, .{});
    try testing.expectEqual(
        Header{
            .width = 1,
            .height = 1,
            .precision = 8,
            .first_process = .baseline,
            .component_count = 1,
            .frame_count = 1,
            .scan_count = 1,
            .hierarchical = false,
        },
        source.header,
    );
    const luma: Component = .{
        .id = 1,
        .horizontal_sampling = 1,
        .vertical_sampling = 1,
        .quantization_table = 0,
    };
    try testing.expectEqual(luma, source.component(0).?);
    try testing.expectEqual(null, source.component(1));
    var frame_iterator = source.frames();
    const frame = frame_iterator.next().?;
    try testing.expectEqual(luma, frame.component(0).?);
    try testing.expectEqual(1, frame.declared_height);
    try testing.expectEqual(null, frame_iterator.next());

    for (
        0..picture.len,
    ) |length| try testing.expectError(error.TruncatedJpeg, open(picture[0..length], .{}));
}

test openPrefix {
    const first = [_]u8{ 0xff, 0xff } ++
        soi ++
        grayscale_frame ++
        grayscale_scan ++
        [_]u8{ 0xff, 0xff } ++
        eoi;
    const joined = first ++ soi ++ grayscale_body;
    try testing.expectError(error.TrailingData, open(&joined, .{}));
    const source = try openPrefix(&joined, .{ .maximum_encoded_bytes = first.len });
    try testing.expectEqualSlices(u8, &first, source.bytes);
    try testing.expectEqual(joined[0..].ptr, source.bytes.ptr);
    const second = try open(joined[source.bytes.len..], .{});
    try testing.expectEqualSlices(u8, &(soi ++ grayscale_body), second.bytes);
    try testing.expectError(
        error.EncodedBudgetExceeded,
        openPrefix(&joined, .{ .maximum_encoded_bytes = first.len - 1 }),
    );
    try testing.expectError(
        error.EncodedBudgetExceeded,
        open(&joined, .{ .maximum_encoded_bytes = first.len }),
    );
}

test "inspection bounds encoded bytes, dimensions, markers and all APP and COM payloads" {
    const picture = soi ++
        testSegment(0xe9, &.{0xab}) ++
        testSegment(0xfe, &.{ 1, 2 }) ++
        grayscale_frame ++
        grayscale_scan ++
        [_]u8{ 0xff, 0xd0, 0xff, 0, 42 } ++
        eoi;
    var limits: Limits = .{
        .maximum_encoded_bytes = picture.len,
        .maximum_dimension = 1,
        .maximum_markers = 7,
        .maximum_metadata_bytes = 3,
    };
    const source = try open(&picture, limits);
    try testing.expectEqual(null, try source.jfif());
    try testing.expectEqual(null, try source.adobe());
    try testing.expectEqual(null, try source.exif(.{}));
    try testing.expectEqual(null, try source.icc(0));
    limits.maximum_markers = 6;
    try testing.expectError(error.MarkerLimitExceeded, open(&picture, limits));
    limits.maximum_markers = 7;
    limits.maximum_metadata_bytes = 2;
    try testing.expectError(error.MetadataLimitExceeded, open(&picture, limits));
    limits.maximum_metadata_bytes = 3;
    limits.maximum_dimension = 0;
    try testing.expectError(error.DimensionBudgetExceeded, open(&picture, limits));
}

test "DNL defines or revises height only at the end of the first scan" {
    var deferred = grayscale_frame;
    deferred[6] = 0;
    const dnl = testSegment(0xdc, &.{ 0, 2 });
    const first_scan = soi ++ deferred ++ grayscale_scan;
    const picture = first_scan ++ dnl ++ eoi;
    const source = try open(&picture, .{});
    try testing.expectEqual(2, source.header.height);
    var iterator = source.frames();
    try testing.expectEqual(0, iterator.next().?.declared_height);
    const revised = try open(&(soi ++ grayscale_frame ++ grayscale_scan ++ dnl ++ eoi), .{});
    try testing.expectEqual(2, revised.header.height);
    try testing.expectError(
        error.DimensionBudgetExceeded,
        open(&picture, .{ .maximum_dimension = 1 }),
    );
    try testing.expectError(error.InvalidJpeg, open(&(first_scan ++ eoi), .{}));
    try testing.expectError(error.InvalidJpeg, open(&(first_scan ++ dnl ++ dnl ++ eoi), .{}));
    const delayed = first_scan ++ testSegment(0xfe, &.{}) ++ dnl ++ eoi;
    try testing.expectError(error.InvalidJpeg, open(&delayed, .{}));
    const second_scan = soi ++ grayscale_frame ++ grayscale_scan ++ grayscale_scan;
    try testing.expectError(error.InvalidJpeg, open(&(second_scan ++ dnl ++ eoi), .{}));
}

test "scan component order follows the frame and interleaved scans have at most ten units" {
    const frame = testSegment(0xc0, &.{ 8, 0, 2, 0, 3, 2, 9, 0x42, 0, 2, 0x12, 1 });
    const scan = testSegment(0xda, &.{ 2, 9, 0, 2, 0, 0, 63, 0 });
    const head = soi ++ frame;
    _ = try open(&(head ++ scan ++ eoi), .{});
    const reverse = testSegment(0xda, &.{ 2, 2, 0, 9, 0, 0, 63, 0 });
    const repeated = testSegment(0xda, &.{ 2, 9, 0, 9, 0, 0, 63, 0 });
    try testing.expectError(error.InvalidJpeg, open(&(head ++ reverse ++ eoi), .{}));
    try testing.expectError(error.InvalidJpeg, open(&(head ++ repeated ++ eoi), .{}));
    var too_many = soi ++ frame ++ scan ++ eoi;
    too_many[soi.len + 11] = 0x43;
    try testing.expectError(error.InvalidJpeg, open(&too_many, .{}));

    // Component declarations can exceed four when each component has its own scan.
    const five = testSegment(
        0xc1,
        &.{ 12, 0, 1, 0, 1, 5, 1, 0x44, 0, 2, 0x11, 0, 3, 0x11, 0, 4, 0x11, 0, 5, 0x11, 0 },
    );
    const scans: [5][grayscale_scan.len]u8 = @splat(grayscale_scan);
    var picture = soi ++ five ++ @as([5 * grayscale_scan.len]u8, @bitCast(scans)) ++ eoi;
    for (
        0..5,
    ) |index| picture[soi.len + five.len + index * grayscale_scan.len + 5] = @intCast(index + 1);
    const source = try open(&picture, .{});
    try testing.expectEqual(5, source.header.component_count);
    try testing.expectEqual(5, source.header.scan_count);
    try testing.expectEqual(12, source.header.precision);
    try testing.expectEqual(5, source.component(4).?.id);
}

test "hierarchical layout and frame expansion have distinct declarations" {
    const layout = testSegment(0xde, &.{ 8, 0, 2, 0, 2, 1, 1, 0x11, 0 });
    const expand = testSegment(0xdf, &.{0x11});
    const larger = testSegment(0xc5, &.{ 8, 0, 2, 0, 2, 1, 1, 0x11, 0 });
    const differential = larger ++ grayscale_scan ++ eoi;
    const head = soi ++ layout ++ grayscale_frame ++ grayscale_scan;
    const source = try open(&(head ++ expand ++ differential), .{});
    try testing.expect(source.header.hierarchical);
    try testing.expectEqual(2, source.header.width);
    try testing.expectEqual(2, source.header.height);
    try testing.expectEqual(2, source.header.frame_count);
    try testing.expectEqual(2, source.header.scan_count);
    var iterator = source.frames();
    const initial = iterator.next().?;
    try testing.expectEqual(1, initial.width);
    try testing.expectEqual(null, initial.expansion);
    const detail = iterator.next().?;
    try testing.expectEqual(.differential_sequential, detail.process);
    try testing.expectEqual(
        Frame.Expansion{ .horizontal = true, .vertical = true },
        detail.expansion.?,
    );
    try testing.expectEqual(null, iterator.next());

    try testing.expectError(error.InvalidJpeg, open(&(soi ++ layout ++ differential), .{}));
    try testing.expectError(error.InvalidJpeg, open(&(head ++ expand ++ grayscale_body), .{}));
    try testing.expectError(error.InvalidJpeg, open(&(head ++ expand ++ eoi), .{}));
    const wrong_component = testSegment(0xc5, &.{ 8, 0, 2, 0, 2, 1, 2, 0x11, 0 });
    try testing.expectError(error.InvalidJpeg, open(&(head ++
        expand ++
        wrong_component ++
        grayscale_scan ++
        eoi), .{}));
    const exceeds_layout = testSegment(0xc5, &.{ 8, 0, 0, 0, 2, 1, 1, 0x11, 0 });
    const too_tall = head ++
        expand ++
        exceeds_layout ++
        grayscale_scan ++
        testSegment(0xdc, &.{ 0, 3 }) ++
        eoi;
    try testing.expectError(error.InvalidJpeg, open(&too_tall, .{}));
}

test "an explicit zero-axis EXP preserves the reference frame size" {
    const layout = testSegment(0xde, grayscale_frame[4..]);
    const no_expansion = testSegment(0xdf, &.{0});
    const same_size = testSegment(0xc7, grayscale_frame[4..]);
    const correction_scan = testSegment(0xda, &.{ 1, 1, 0, 0, 0, 0 });
    const head = soi ++ layout ++ grayscale_frame ++ grayscale_scan;
    const correction_frame = no_expansion ++ same_size ++ correction_scan ++ [_]u8{0x7f};
    const picture = head ++ correction_frame ++ eoi;
    var iterator = (try open(&picture, .{})).frames();
    try testing.expectEqual(1, iterator.next().?.width);
    const correction = iterator.next().?;
    try testing.expectEqual(1, correction.width);
    try testing.expectEqual(.differential_lossless, correction.process);
    try testing.expectEqual(
        Frame.Expansion{ .horizontal = false, .vertical = false },
        correction.expansion.?,
    );
}

test "frame precision follows the declared JPEG coding process" {
    const examples = [_]struct {
        code: u8,
        precision: u8,
        process: Process,
    }{
        .{ .code = 0xc0, .precision = 8, .process = .baseline },
        .{ .code = 0xc1, .precision = 12, .process = .extended_sequential },
        .{ .code = 0xc2, .precision = 12, .process = .progressive },
        .{ .code = 0xc3, .precision = 16, .process = .lossless },
        .{ .code = 0xc9, .precision = 12, .process = .arithmetic_sequential },
        .{ .code = 0xca, .precision = 8, .process = .arithmetic_progressive },
        .{ .code = 0xcb, .precision = 2, .process = .arithmetic_lossless },
    };
    var picture = soi ++ grayscale_body;
    for (examples) |example| {
        picture[soi.len + 1] = example.code;
        picture[soi.len + 4] = example.precision;
        const source = try open(&picture, .{});
        try testing.expectEqual(example.process, source.header.first_process);
        try testing.expectEqual(example.precision, source.header.precision);
    }
    picture[soi.len + 4] = 17;
    try testing.expectError(error.InvalidJpeg, open(&picture, .{}));
    picture[soi.len + 1] = 0xc0;
    picture[soi.len + 4] = 12;
    try testing.expectError(error.InvalidJpeg, open(&picture, .{}));
}

test jfif {
    const fields = [_]u8{ 'J', 'F', 'I', 'F', 0, 1, 2, 1, 0, 72, 0, 72, 1, 1 };
    const app = testSegment(0xe0, &(fields ++ [_]u8{ 21, 63, 82 }));
    const picture = soi ++ app ++ grayscale_body;
    const result = (try (try open(&picture, .{})).jfif()).?;
    try testing.expectEqual(.pixels_per_inch, result.density_unit);
    try testing.expectEqual(72, result.horizontal_density);
    const thumbnail = result.thumbnail.?;
    try testing.expectEqual(1, thumbnail.width);
    try testing.expectEqual(1, thumbnail.height);
    try testing.expectEqualSlices(u8, &.{ 21, 63, 82 }, thumbnail.rgb);
    try testing.expectEqual(picture[soi.len + 4 + 14 ..].ptr, thumbnail.rgb.ptr);

    const late = try open(&(soi ++ testSegment(0xfe, &.{}) ++ app ++ grayscale_body), .{});
    const repeated = try open(&(soi ++ app ++ app ++ grayscale_body), .{});
    const short = try open(&(soi ++ testSegment(0xe0, &fields) ++ grayscale_body), .{});
    try testing.expectError(error.InvalidJfif, late.jfif());
    try testing.expectError(error.InvalidJfif, repeated.jfif());
    try testing.expectError(error.InvalidJfif, short.jfif());
}

test adobe {
    const signature = "Adobe";
    const fields = [_]u8{ 0, 100, 0x80, 0, 0, 1, 3 };
    const app = testSegment(0xee, signature ++ fields);
    const picture = try open(&(soi ++ app ++ app ++ grayscale_body), .{});
    try testing.expectEqual(
        Adobe{ .version = 100, .flags0 = 0x8000, .flags1 = 1, .transform = 3 },
        (try picture.adobe()).?,
    );
    const conflict = testSegment(0xee, signature ++ fields[0..6].* ++ [_]u8{2});
    const invalid = try open(&(soi ++ app ++ conflict ++ grayscale_body), .{});
    const short = try open(&(soi ++ testSegment(0xee, signature) ++ grayscale_body), .{});
    try testing.expectError(error.InvalidAdobe, invalid.adobe());
    try testing.expectError(error.InvalidAdobe, short.adobe());
}

test exif {
    // One big-endian IFD with a single inline Orientation value of 6.
    const tiff = [_]u8{
        'M', 'M', 0, 42, 0, 0, 0, 8, 0, 1, 1, 18, 0, 3, 0, 0, 0, 1, 0, 6, 0, 0, 0, 0, 0, 0,
    };
    const signature = [_]u8{ 'E', 'x', 'i', 'f', 0, 0 };
    const app = testSegment(0xe1, &(signature ++ tiff));
    const picture = soi ++ app ++ grayscale_body;
    const source = try open(&picture, .{});
    const selected = (try source.exif(.{})).?;
    try testing.expectEqual(.right_top, (try selected.orientation()).?);
    try testing.expectEqual(picture[soi.len + 4 + 6 ..].ptr, selected.source.ptr);
    try testing.expectError(error.MetadataLimitExceeded, source.exif(.{ .directories = 0 }));

    const duplicate = try open(&(soi ++ app ++ app ++ grayscale_body), .{});
    const malformed = testSegment(0xe1, &signature);
    const invalid = try open(&(soi ++ malformed ++ grayscale_body), .{});
    try testing.expectError(error.InvalidExif, duplicate.exif(.{}));
    try testing.expectError(error.InvalidExif, invalid.exif(.{}));
}

test icc {
    const signature = &[_]u8{ 'I', 'C', 'C', '_', 'P', 'R', 'O', 'F', 'I', 'L', 'E', 0 };
    const first = testSegment(0xe2, signature ++ [_]u8{ 1, 2, 7, 8, 9 });
    const second = testSegment(0xe2, signature ++ [_]u8{ 2, 2, 10, 11 });
    var picture = soi ++ second ++ grayscale_frame ++ grayscale_scan ++ first ++ eoi;
    const source = try open(&picture, .{});
    const chunks = (try source.icc(5)).?;
    try testing.expectEqual(2, chunks.chunk_count);
    try testing.expectEqual(5, chunks.byte_count);
    try testing.expectError(error.MetadataLimitExceeded, source.icc(4));
    var storage: [6]u8 = @splat(0xa5);
    try testing.expectError(error.DestinationTooSmall, chunks.assembleInto(storage[0..4]));
    try testing.expectEqualSlices(u8, &@as([6]u8, @splat(0xa5)), &storage);
    const original = picture;
    try testing.expectError(error.OverlappingStorage, chunks.assembleInto(picture[1..6]));
    try testing.expectEqualSlices(u8, &original, &picture);
    try testing.expectEqualSlices(u8, &.{ 7, 8, 9, 10, 11 }, try chunks.assembleInto(&storage));
    try testing.expectEqual(0xa5, storage[5]);
    const owned = try chunks.assembleAlloc(testing.allocator);
    defer testing.allocator.free(owned);
    try testing.expectEqualSlices(u8, storage[0..5], owned);
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, chunks.assembleAlloc(failing.allocator()));

    const malformed = [_][]const u8{ &(first ++
        first), &first, &(first ++
        testSegment(0xe2, signature ++
            [_]u8{ 2, 3, 6 })), &testSegment(0xe2, signature ++
        [_]u8{ 0, 1, 6 }), &testSegment(0xe2, signature ++
        [_]u8{ 2, 1, 6 }), &testSegment(0xe2, signature ++
        [_]u8{1}) };
    for (malformed) |apps| {
        var bytes: [256]u8 = undefined;
        @memcpy(bytes[0..soi.len], &soi);
        @memcpy(bytes[soi.len..][0..apps.len], apps);
        const body_start = soi.len + apps.len;
        @memcpy(bytes[body_start..][0..grayscale_body.len], &grayscale_body);
        const image = try open(bytes[0 .. body_start + grayscale_body.len], .{});
        try testing.expectError(error.InvalidIcc, image.icc(1024));
    }
}
