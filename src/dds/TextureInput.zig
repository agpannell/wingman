//! Build a DDS file from existing texels or compressed blocks. Supply every mip level. Use
//! Source.payload when the bytes already match the file layout or Source.slices to copy planes with
//! independent row pitches. To generate samples directly in the output buffer, use
//! [TextureOutput](#wingman.dds.TextureOutput).
//!
//! [encodeInto](#wingman.dds.TextureInput.encodeInto) writes to your buffer.
//! [encodeAlloc](#wingman.dds.TextureInput.encodeAlloc) allocates an independent file. Both borrow
//! the inputs only for the duration of the call.

const std = @import("std");
const dds = @import("../dds.zig");
const topology = @import("topology.zig");
const RowLayout = @import("RowLayout.zig");
const byte_ranges = @import("../common/byte_ranges.zig");
const wire_header = @import("header.zig");
const output_plan = @import("output_plan.zig");
const TextureInfo = dds.TextureInfo;
const TextureInput = @This();

/// Dimensions, array elements, faces, mip count and sample description for the whole file.
texture: TextureInfo,
/// Keep the descriptors and all required sample bytes alive and unchanged during each call.
source: Source,

/// Supplies the stored samples as individual planes or a complete file payload.
pub const Source = union(enum) {
    /// One entry per plane in layer, present face, mip and depth order. The writer skips gaps
    /// between input rows and fills any output padding with zeros.
    slices: []const Slice,
    /// Exact file-order bytes after the header, starting at the first plane. Include any padding
    /// required by WriteOptions.row_alignment. The writer copies these bytes as supplied.
    payload: []const u8,
};

/// Stored samples for one plane. The format and dimensions come from its position in the input.
pub const Slice = struct {
    /// Little-endian texels or complete BC blocks. Copying reads only active texel or block bytes.
    /// Supply bytes through the end of the last active row. The overlap check covers this range,
    /// including gaps between rows. Padding after the last row is optional.
    data: []const u8,
    /// Distance in bytes between input row starts. Zero uses the active row size. An explicit pitch
    /// must be at least that size. WriteOptions.row_alignment controls output separately.
    row_pitch: usize = 0,
};

/// Invalid or unsupported input, a size or limit error, insufficient space or overlapping storage.
pub const EncodeIntoError = dds.Error || dds.OutputStorageError;

/// Input validation errors plus allocator exhaustion or overlap with the returned allocation.
pub const EncodeError = dds.Error || std.mem.Allocator.Error || error{OverlappingStorage};

/// Checks the texture, options and source ranges without allocating. Returns the byte count
/// including the header and output padding. Use the same options when writing. The writer checks
/// destination capacity and overlap once it has a buffer.
pub fn encodedSize(self: *const TextureInput, options: dds.WriteOptions) dds.Error!usize {
    switch (self.source) {
        inline else => |source, kind| {
            var mips: MipStorage = undefined;
            return (try checkInput(self.texture, kind, source, options, &mips)).file_size;
        },
    }
}

test encodedSize {
    const input: TextureInput = .{
        .texture = .{ .width = 2, .array_count = 2, .mip_count = 2, .format = .r8 },
        .source = .{ .payload = &.{ 10, 30, 20, 50, 90, 70 } },
    };
    try std.testing.expectEqual(154, try input.encodedSize(.{}));
    // Two levels in each of two array elements need four planes in the file.
    const limits: dds.Limits = .{ .maximum_mip_count = 2, .maximum_slices = 3 };
    try std.testing.expectError(error.LimitExceeded, input.encodedSize(.{ .limits = limits }));
}

test "DDS writer reports the exact size with a DX10 header" {
    const input: TextureInput = .{
        .texture = .{ .width = 2, .format = .r8 },
        .source = .{ .slices = &.{.{ .data = &.{ 41, 185 } }} },
    };
    // R8 is a DXGI format. Its extension places the two texels after byte 148.
    try std.testing.expectEqual(150, try input.encodedSize(.{}));
}

/// Validates the input and allocates one complete file. Free the returned bytes with the same
/// allocator. If the allocation overlaps protected input, the writer releases it and returns
/// OverlappingStorage before copying any bytes.
pub fn encodeAlloc(
    self: *const TextureInput,
    allocator: std.mem.Allocator,
    options: dds.WriteOptions,
) EncodeError![]u8 {
    return switch (self.source) {
        inline else => |source, kind| self.encodeSource(kind, source, allocator, options),
    };
}

test encodeAlloc {
    const bytes = [_]u8{ 1, 2, 3, 0xf1, 4, 5, 6, 0xf2, 7, 0xf3, 0xf4, 0xf5 };
    const input: TextureInput = .{
        .texture = .{ .width = 3, .height = 2, .mip_count = 2, .format = .l8 },
        .source = .{ .payload = &bytes },
    };
    const options: dds.WriteOptions = .{ .row_alignment = .dword };
    try std.testing.expectEqual(140, try input.encodedSize(options));
    try std.testing.expectError(error.InvalidDds, input.encodedSize(.{}));

    const allocator = std.testing.allocator;
    const file = try input.encodeAlloc(allocator, options);
    defer allocator.free(file);
    const container = try dds.Container.open(file, .{});
    try std.testing.expectEqual(4, container.layout.row_alignment);
    try std.testing.expectEqualSlices(u8, &bytes, file[container.layout.header_size..]);
}

fn encodeSource(
    self: *const TextureInput,
    comptime kind: SourceKind,
    source: @FieldType(Source, @tagName(kind)),
    allocator: std.mem.Allocator,
    options: dds.WriteOptions,
) EncodeError![]u8 {
    var mips: MipStorage = undefined;
    const texture = self.texture;
    const plan = try checkInput(texture, kind, source, options, &mips);
    const geometry = if (kind == .slices) mips[0..texture.mip_count] else &.{};
    // The typed allocator helpers can fill storage before we have checked for aliasing.
    const return_address = @returnAddress();
    const bytes = allocator.rawAlloc(
        plan.file_size,
        .@"1",
        return_address,
    ) orelse return error.OutOfMemory;
    const output = bytes[0..plan.file_size];
    errdefer allocator.rawFree(output, .@"1", return_address);
    try self.checkOverlap(kind, source, output, geometry);
    writeFile(texture, kind, source, output, plan.header, geometry);
    return output;
}

/// Writes one complete DDS file and returns the used prefix, without allocating. Checks the input,
/// capacity and overlap before writing. The file prefix must be disjoint from the input record,
/// slice descriptors, and protected source bytes. A packed source protects its entire range. A
/// strided slice protects through its last active byte, including gaps between rows. On success
/// only the file prefix is written. On failure the destination is untouched.
pub fn encodeInto(
    self: *const TextureInput,
    destination: []u8,
    options: dds.WriteOptions,
) EncodeIntoError![]u8 {
    return switch (self.source) {
        inline else => |source, kind| self.encodeSourceInto(kind, source, destination, options),
    };
}

fn encodeSourceInto(
    self: *const TextureInput,
    comptime kind: SourceKind,
    source: @FieldType(Source, @tagName(kind)),
    destination: []u8,
    options: dds.WriteOptions,
) EncodeIntoError![]u8 {
    var mips: MipStorage = undefined;
    const texture = self.texture;
    const plan = try checkInput(texture, kind, source, options, &mips);
    const geometry = if (kind == .slices) mips[0..texture.mip_count] else &.{};
    if (destination.len < plan.file_size) return error.DestinationTooSmall;
    const output = destination[0..plan.file_size];
    try self.checkOverlap(kind, source, output, geometry);
    writeFile(texture, kind, source, output, plan.header, geometry);
    return output;
}

test encodeInto {
    const input: TextureInput = .{
        .texture = .{ .width = 1, .format = .rgba8 },
        .source = .{ .slices = &.{.{ .data = &.{ 183, 39, 16, 255 } }} },
    };
    var storage: [140]u8 = @splat(0xa5);
    const file = try input.encodeInto(&storage, .{});
    const container = try dds.Container.open(file, .{});
    try std.testing.expectEqual(132, file.len);
    try std.testing.expectEqualSlices(u8, &.{ 183, 39, 16, 255 }, container.slice(.{}).?.data);
    try std.testing.expectEqual(@as([8]u8, @splat(0xa5)), storage[132..].*);
}

test "DDS writer admits an exact payload and checks overlap before writing" {
    var storage: [156]u8 = @splat(0xaf);
    const texture: TextureInfo = .{ .width = 2, .height = 2, .format = .r8 };
    const input: TextureInput = .{ .texture = texture, .source = .{ .payload = storage[4..8] } };
    const short: TextureInput = .{ .texture = texture, .source = .{ .payload = storage[4..7] } };
    try std.testing.expectError(error.InvalidDds, short.encodeInto(&storage, .{}));
    try std.testing.expectError(error.OverlappingStorage, input.encodeInto(&storage, .{}));
    var fixed: std.heap.FixedBufferAllocator = .init(&storage);
    try std.testing.expectError(
        error.OverlappingStorage,
        input.encodeAlloc(fixed.allocator(), .{}),
    );
    try std.testing.expectEqual(0, fixed.end_index);
    try std.testing.expectEqual(@as([156]u8, @splat(0xaf)), storage);

    const spare: TextureInput = .{ .texture = texture, .source = .{ .payload = storage[152..] } };
    try std.testing.expectError(
        error.LimitExceeded,
        spare.encodeInto(&storage, .{ .limits = .{ .maximum_slices = 0 } }),
    );
    const file = try spare.encodeInto(&storage, .{});
    try std.testing.expectEqual(152, file.len);
    try std.testing.expectEqualSlices(u8, &.{ 0xaf, 0xaf, 0xaf, 0xaf }, file[148..]);
    try std.testing.expectEqual(@as([4]u8, @splat(0xaf)), storage[152..].*);
}

test "DDS packed writer checks payload length before narrowing the header pitch" {
    const input: TextureInput = .{
        .texture = .{ .width = 1 << 30, .format = .rgba8 },
        .source = .{ .payload = &.{0} },
    };
    const options: dds.WriteOptions = .{
        .limits = .{
            .maximum_extent = input.texture.width,
            .maximum_encoded_bytes = std.math.maxInt(usize),
        },
    };
    const expected = if (@bitSizeOf(usize) >= 64) error.InvalidDds else error.SizeOverflow;
    try std.testing.expectError(expected, input.encodedSize(options));
    try std.testing.expectError(error.SizeOverflow, dds.TextureOutput.init(input.texture, options));
}

// A u32 extent needs at most 32 different mip geometries. Reuse these for every layer and face.
const MipStorage = [topology.maximum_mip_count]RowLayout.Mip;

const SourceKind = std.meta.Tag(Source);

const CheckedInput = struct { header: wire_header.Output, file_size: usize };

// Sliced and packed inputs share format and size admission. Keep the source representation known
// through validation, overlap checks and writing, so each path walks only the data it needs.
fn checkInput(
    texture: TextureInfo,
    comptime kind: SourceKind,
    source: @FieldType(Source, @tagName(kind)),
    options: dds.WriteOptions,
    storage: *MipStorage,
) dds.Error!CheckedInput {
    const sliced = kind == .slices;
    const output = try output_plan.measure(
        texture,
        options,
        if (sliced) .{ .all = storage } else .none,
    );
    const mips = if (sliced) storage[0..texture.mip_count] else null;
    const footprint = output.footprint;
    const header_size = output.header.byteCount();
    const expected = if (sliced) footprint.slice_count else footprint.file_size - header_size;
    if (source.len != expected) return error.InvalidDds;

    // Check source length before narrowing the pitch word. Sliced row checks use the same measured
    // geometry retained for the copy.
    const header = if (sliced) try output.headerForBaseMip(
        texture.format,
        mips[0],
    ) else try output.headerForPayload(texture);
    if (sliced) try checkPlanes(source, mips);
    return .{ .header = header, .file_size = footprint.file_size };
}

// Chains with one plane per mip repeat the same geometry for each layer and present face. A chain
// with multiple planes at its base repeats each mip's geometry for its consecutive depth planes.
// The copying loops and PlaneCursor follow the same order.
fn checkPlanes(source: []const Slice, mips: []const RowLayout.Mip) dds.Error!void {
    if (mips.len == 1) {
        for (source) |slice|
            try checkPlane(slice, &mips[0]);
        return;
    }

    var remaining = source;
    if (mips[0].extent.depth == 1) {
        while (remaining.len != 0) {
            for (remaining[0..mips.len], mips) |slice, *mip|
                try checkPlane(slice, mip);
            remaining = remaining[mips.len..];
        }
    } else {
        try checkVolumePlanes(source, mips);
    }
}

noinline fn checkVolumePlanes(source: []const Slice, mips: []const RowLayout.Mip) dds.Error!void {
    var remaining = source;
    for (mips) |*mip| {
        const depth = mip.extent.depth;
        const pitch = mip.row_pitch;
        // Accept zero stride in the fast path only when the active row fills the stored pitch.
        // Otherwise both comparisons accept only the stored pitch.
        const stored_pitch_or_tight = if (mip.active_row_bytes == pitch) 0 else pitch;
        const required = mip.plane_bytes - (pitch - mip.active_row_bytes);
        // Every plane of this mip shares the minimum size at the admitted pitch.
        for (remaining[0..depth]) |slice| {
            if (slice.row_pitch == pitch or slice.row_pitch == stored_pitch_or_tight) {
                if (slice.data.len < required) return error.InvalidDds;
            } else try checkPlane(slice, mip);
        }
        remaining = remaining[depth..];
    }
}

fn checkPlane(slice: Slice, mip: *const RowLayout.Mip) dds.Error!void {
    const pitch_in = sourcePitch(slice, mip);
    // The stored plane's admitted size covers every row at this pitch.
    if (pitch_in == mip.row_pitch and slice.data.len >= mip.plane_bytes) {
        @branchHint(.likely);
        return;
    }
    if (pitch_in < mip.active_row_bytes) return error.InvalidDds;
    const prefix = std.math.mul(usize, mip.row_count - 1, pitch_in) catch return error.SizeOverflow;
    const required = std.math.add(
        usize,
        prefix,
        mip.active_row_bytes,
    ) catch return error.SizeOverflow;
    if (slice.data.len < required) return error.InvalidDds;
}

fn sourcePitch(slice: Slice, mip: *const RowLayout.Mip) usize {
    return if (slice.row_pitch == 0) mip.active_row_bytes else slice.row_pitch;
}

fn checkOverlap(
    self: *const TextureInput,
    comptime kind: SourceKind,
    source: @FieldType(Source, @tagName(kind)),
    output: []const u8,
    mips: []const RowLayout.Mip,
) error{OverlappingStorage}!void {
    if (byte_ranges.overlaps(
        output,
        std.mem.asBytes(self),
    ) or byte_ranges.overlaps(
        output,
        std.mem.sliceAsBytes(source),
    )) return error.OverlappingStorage;
    if (kind == .payload) return;
    // Disjoint slices need no geometry walk. If a slice overlaps, check its used bytes because
    // trailing capacity may overlap the output without losing input.
    for (source) |slice| {
        if (byte_ranges.overlaps(output, slice.data)) break;
    } else return;
    var traversal: PlaneCursor = .{ .mips = mips };
    for (source) |slice| {
        const mip = traversal.next();
        // Preflight established the last active byte. Final-row padding need not be present.
        const used = (mip.row_count - 1) * sourcePitch(slice, mip) + mip.active_row_bytes;
        if (byte_ranges.overlaps(output, slice.data[0..used])) return error.OverlappingStorage;
    }
}

inline fn writeFile(
    texture: TextureInfo,
    comptime kind: SourceKind,
    source: @FieldType(Source, @tagName(kind)),
    output: []u8,
    header: wire_header.Output,
    mips: []const RowLayout.Mip,
) void {
    const offset = header.byteCount();
    header.write(texture, output[0..offset]);
    if (kind == .payload) {
        @memcpy(output[offset..], source);
        return;
    }
    const payload = output[offset..];
    // A single plane can go directly to the copier after preflight.
    if (source.len == 1) {
        const remaining = copyPlane(source[0], &mips[0], payload);
        std.debug.assert(remaining.len == 0);
        return;
    }
    copyPlanes(source, mips, payload);
}

noinline fn copyPlanes(source: []const Slice, mips: []const RowLayout.Mip, output: []u8) void {
    var destination = output;
    var remaining = source;
    if (mips.len == 1) {
        for (source) |slice| destination = copyPlane(slice, &mips[0], destination);
    } else if (mips[0].extent.depth == 1) {
        while (remaining.len != 0) {
            for (remaining[0..mips.len], mips) |slice, *mip| {
                destination = copyPlane(slice, mip, destination);
            }
            remaining = remaining[mips.len..];
        }
    } else {
        return copyVolumePlanes(source, mips, output);
    }
    std.debug.assert(destination.len == 0);
}

noinline fn copyVolumePlanes(
    source: []const Slice,
    mips: []const RowLayout.Mip,
    output: []u8,
) void {
    var remaining = source;
    var destination = output;
    for (mips) |*mip| {
        const depth = mip.extent.depth;
        const planes = remaining[0..depth];
        const tight = mip.row_pitch == mip.active_row_bytes;
        // A long run of small planes pays for selecting the fixed-width copy once per mip.
        if (depth >= 16 and tight and mip.plane_bytes <= 16) {
            copySmallVolumePlanes(planes, mip, destination[0..mip.mip_bytes]);
            destination = destination[mip.mip_bytes..];
        } else {
            for (planes) |slice| destination = copyPlane(slice, mip, destination);
        }
        remaining = remaining[depth..];
    }
    std.debug.assert(destination.len == 0);
}

// For many tiny planes, choose the copy width once per mip. Two fixed-width copies cover a plane
// without a general memcpy call for each tight input slice.
noinline fn copySmallVolumePlanes(
    source: []const Slice,
    mip: *const RowLayout.Mip,
    destination: []u8,
) void {
    const bytes = mip.plane_bytes;
    switch (std.math.floorPowerOfTwo(usize, bytes)) {
        inline 1, 2, 4, 8, 16 => |copy_width| {
            const tail = bytes - copy_width;
            for (source, 0..) |slice, index| {
                const output = destination[index * bytes ..][0..bytes];
                if (slice.row_pitch == 0 or slice.row_pitch == mip.row_pitch) {
                    output[0..copy_width].* = slice.data[0..copy_width].*;
                    output[tail..][0..copy_width].* = slice.data[tail..][0..copy_width].*;
                } else {
                    copyRows(slice.data, slice.row_pitch, mip, output);
                }
            }
        },
        else => unreachable,
    }
}

// Copy into the destination prefix and return the space for subsequent planes.
inline fn copyPlane(slice: Slice, mip: *const RowLayout.Mip, destination: []u8) []u8 {
    const plane = destination[0..mip.plane_bytes];
    const source_pitch = sourcePitch(slice, mip);
    const active = mip.active_row_bytes;
    if (source_pitch == active and mip.row_pitch == active) {
        @memcpy(plane, slice.data[0..plane.len]);
    } else {
        copyRows(slice.data, source_pitch, mip, plane);
    }
    return destination[plane.len..];
}

noinline fn copyRows(
    source: []const u8,
    source_pitch: usize,
    mip: *const RowLayout.Mip,
    destination: []u8,
) void {
    const active = mip.active_row_bytes;
    for (0..mip.row_count) |row| {
        const bytes = destination[row * mip.row_pitch ..][0..mip.row_pitch];
        @memcpy(bytes[0..active], source[row * source_pitch ..][0..active]);
        @memset(bytes[active..], 0);
    }
}

// Maps input slices to mip geometry in the uncommon overlap check that needs used row spans.
const PlaneCursor = struct {
    mips: []const RowLayout.Mip,
    mip_index: usize = 0,
    depth_index: u32 = 0,

    fn next(self: *PlaneCursor) *const RowLayout.Mip {
        const mip = &self.mips[self.mip_index];
        self.depth_index += 1;
        if (self.depth_index == mip.extent.depth) {
            self.depth_index = 0;
            self.mip_index += 1;
            if (self.mip_index == self.mips.len) self.mip_index = 0;
        }
        return mip;
    }
};

test "DDS writer preserves every supported concrete layout as stored data" {
    const allocator = std.testing.allocator;
    const samples = [_]u8{ 255, 7, 52, 224, 99, 153, 48, 100, 85, 71, 97, 13, 56, 82, 35, 0 };
    for (std.enums.values(dds.Format)) |sample_format| {
        const data = samples[0..sample_format.unitByteCount()];
        const input: TextureInput = .{
            .texture = .{ .width = 1, .format = sample_format },
            .source = .{ .slices = &.{.{ .data = data }} },
        };
        const file = try input.encodeAlloc(allocator, .{});
        defer allocator.free(file);
        const container = try dds.Container.open(file, .{});
        try std.testing.expectEqual(sample_format, container.layout.texture.format);
        try std.testing.expectEqualSlices(u8, data, container.slice(.{}).?.data);
    }
}

test "DDS automatic DWORD rows select literal legacy 10:10:10:2 masks" {
    const pixels = [_]u8{ 0x12, 0x34, 0x56, 0x78 };
    const texture: TextureInfo = .{ .width = 1, .format = .rgba10a2 };
    const input: TextureInput = .{ .texture = texture, .source = .{ .payload = &pixels } };
    const dword: dds.WriteOptions = .{ .row_alignment = .dword };
    var storage: [152]u8 = undefined;
    const legacy = try input.encodeInto(&storage, dword);
    const plan = try dds.TextureOutput.init(texture, dword);
    var destination: [132]u8 = undefined;
    @memcpy(try plan.payload(&destination), &pixels);
    try std.testing.expectEqualSlices(u8, legacy, try plan.finish(&destination));
    const sliced: TextureInput = .{
        .texture = texture,
        .source = .{ .slices = &.{.{ .data = &pixels }} },
    };
    try std.testing.expectEqualSlices(u8, legacy, try sliced.encodeInto(&destination, dword));
    try std.testing.expectEqual([4]u8{ 0xff, 0x03, 0, 0 }, legacy[92..96].*);
    try std.testing.expectEqualSlices(u8, &pixels, legacy[128..]);
    try std.testing.expectEqual(
        .rgba10a2,
        (try dds.Container.open(legacy, .{})).layout.texture.format,
    );
    const dxgi = try input.encodeInto(&storage, .{});
    try std.testing.expectEqual([4]u8{ 24, 0, 0, 0 }, dxgi[128..132].*);
    try std.testing.expectError(
        error.UnsupportedFormat,
        input.encodedSize(.{ .header = .dx10, .row_alignment = .dword }),
    );
    try std.testing.expectError(
        error.UnsupportedFormat,
        dds.TextureOutput.init(.{ .width = 4, .height = 4, .format = .bc1 }, dword),
    );
}

test "DDS writer removes input row padding and writes zeroed legacy DWORD rows" {
    const pixels = [_]u8{ 1, 2, 3, 0xfe, 0xfd, 4, 5, 6 };
    const input: TextureInput = .{
        .texture = .{ .width = 3, .height = 2, .mip_count = 2, .format = .l8 },
        .source = .{ .slices = &.{ .{ .data = &pixels, .row_pitch = 5 }, .{ .data = &.{7} } } },
    };
    var storage: [152]u8 = @splat(0x98);
    const file = try input.encodeInto(&storage, .{ .row_alignment = .dword });
    try std.testing.expectEqual(140, file.len);
    try std.testing.expectEqual([4]u8{ 4, 0, 0, 0 }, file[20..24].*);
    try std.testing.expectEqual([4]u8{ 0, 0, 2, 0 }, file[80..84].*);
    try std.testing.expectEqual(@as([44]u8, @splat(0)), file[32..76].*);
    try std.testing.expectEqual([12]u8{ 1, 2, 3, 0, 4, 5, 6, 0, 7, 0, 0, 0 }, file[128..140].*);
    const selected = (try dds.Container.open(file, .{})).slice(.{ .mip = 1 }).?;
    try std.testing.expectEqual(4, selected.span.row_pitch);
    try std.testing.expectEqualSlices(u8, &.{ 7, 0, 0, 0 }, selected.data);
    try std.testing.expectEqual(@as([12]u8, @splat(0x98)), storage[140..].*);
}

test "DDS sliced writer accepts omitted final padding at the stored pitch" {
    const pixels = [_]u8{ 1, 2, 3, 0xfe, 4, 5, 6, 0xfd };
    var slices = [_]Slice{.{ .data = &pixels, .row_pitch = 4 }};
    const input: TextureInput = .{
        .texture = .{ .width = 3, .height = 2, .format = .l8 },
        .source = .{ .slices = &slices },
    };
    const options: dds.WriteOptions = .{ .row_alignment = .dword };
    var storage: [136]u8 = undefined;
    for ([_]usize{ pixels.len, pixels.len - 1 }) |length| {
        slices[0].data = pixels[0..length];
        const file = try input.encodeInto(&storage, options);
        try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 0, 4, 5, 6, 0 }, file[128..]);
    }
    slices[0].data = pixels[0..6];
    @memset(&storage, 0x98);
    try std.testing.expectError(error.InvalidDds, input.encodeInto(&storage, options));
    try std.testing.expectEqual(@as([136]u8, @splat(0x98)), storage);
}

test "DDS writer preserves legacy alpha and partial faces and selects DX10 for sRGB" {
    const one_block = @as([16]u8, @splat(0x55));
    const input: TextureInput = .{
        .texture = .{
            .width = 4,
            .height = 4,
            .format = .bc2,
            .alpha_mode = .premultiplied,
            .face_mask = TextureInfo.Face.negative_z.bit(),
        },
        .source = .{ .slices = &.{.{ .data = &one_block }} },
    };
    var storage: [176]u8 = undefined;
    const legacy = try input.encodeInto(&storage, .{});
    try std.testing.expectEqualSlices(u8, "DXT2", legacy[84..88]);
    try std.testing.expectEqual([4]u8{ 0, 0x82, 0, 0 }, legacy[112..116].*);
    const admitted = try dds.Container.open(legacy, .{});
    try std.testing.expectEqual(.premultiplied, admitted.layout.texture.alpha_mode);
    try std.testing.expectEqualSlices(u8, &one_block, admitted.slice(.{}).?.data);
    try std.testing.expectError(error.UnsupportedFormat, input.encodedSize(.{ .header = .dx10 }));

    var srgb = input;
    srgb.texture.face_mask = 0;
    srgb.texture.transfer = .srgb;
    srgb.texture.alpha_mode = .straight;
    const file = try srgb.encodeInto(&storage, .{});
    try std.testing.expectEqualSlices(u8, "DX10", file[84..88]);
    try std.testing.expectEqual([4]u8{ 75, 0, 0, 0 }, file[128..132].*);
    try std.testing.expectEqual([4]u8{ 1, 0, 0, 0 }, file[144..148].*);
}

test "DDS writer handles different source pitches across array mip chains" {
    var slices = [_]Slice{
        .{ .data = &.{ 1, 2, 3, 0xee, 0xee, 4, 5, 6 }, .row_pitch = 5 },
        .{ .data = &.{7} },
        .{ .data = &.{ 8, 9, 10, 11, 12, 13, 0xee } },
        .{ .data = &.{} },
    };
    const input: TextureInput = .{
        .texture = .{ .width = 3, .height = 2, .mip_count = 2, .array_count = 2, .format = .r8 },
        .source = .{ .slices = &slices },
    };
    var storage: [166]u8 = @splat(0xa5);
    try std.testing.expectError(error.InvalidDds, input.encodeInto(&storage, .{}));
    try std.testing.expectEqual(@as([166]u8, @splat(0xa5)), storage);

    slices[3] = .{ .data = &.{14} };
    const file = try input.encodeInto(&storage, .{});
    try std.testing.expectEqual(162, try input.encodedSize(.{}));
    try std.testing.expectEqualSlices(
        u8,
        &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14 },
        file[148..],
    );
    try std.testing.expectEqual(@as([4]u8, @splat(0xa5)), storage[162..].*);
}

test "DDS writer serializes every volume plane before the next mip" {
    const input: TextureInput = .{
        .texture = .{
            .width = 3,
            .height = 2,
            .depth = 3,
            .dimension = .three,
            .mip_count = 2,
            .format = .r8,
        },
        .source = .{
            .slices = &.{
                .{ .data = &.{ 1, 2, 3, 4, 5, 6 } },
                .{ .data = &.{ 7, 8, 9, 10, 11, 12 } },
                .{ .data = &.{ 13, 14, 15, 16, 17, 18 } },
                .{ .data = &.{19} },
            },
        },
    };
    var storage: [167]u8 = undefined;
    const file = try input.encodeInto(&storage, .{});
    try std.testing.expectEqualSlices(
        u8,
        &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19 },
        file[148..],
    );
    const volume = (try dds.Container.open(file, .{})).volumeMip(1).?;
    try std.testing.expectEqualSlices(u8, &.{19}, volume.data);
}

test "DDS volume validation handles tight, stored, and independently strided planes" {
    var planes = [_]Slice{
        .{ .data = &.{ 1, 2, 3, 4, 5, 6 } },
        .{ .data = &.{ 7, 8, 9, 0xfe, 10, 11, 12 }, .row_pitch = 4 },
        .{ .data = &.{ 13, 14, 15, 0xfe, 0xfe, 16, 17, 18 }, .row_pitch = 5 },
        .{ .data = &.{19} },
    };
    const input: TextureInput = .{
        .texture = .{
            .width = 3,
            .height = 2,
            .depth = 3,
            .dimension = .three,
            .mip_count = 2,
            .format = .l8,
        },
        .source = .{ .slices = &planes },
    };
    const options: dds.WriteOptions = .{ .row_alignment = .dword };
    var storage: [156]u8 = undefined;
    const file = try input.encodeInto(&storage, options);
    const payload = [_]u8{
        1, 2, 3, 0, 4, 5, 6, 0, 7, 8, 9, 0, 10, 11, 12, 0, 13, 14, 15, 0, 16, 17, 18, 0, 19, 0, 0,
        0,
    };
    try std.testing.expectEqualSlices(u8, &payload, file[128..]);

    planes[1].data = planes[1].data[0..6];
    @memset(&storage, 0xfe);
    try std.testing.expectError(error.InvalidDds, input.encodeInto(&storage, options));
    try std.testing.expectEqual(@as([156]u8, @splat(0xfe)), storage);
}

test "DDS tiny volume planes preserve tight and strided sample order" {
    const tight = [_]u8{ 1, 2, 3 };
    const strided = [_]u8{ 4, 0xff, 5, 0xff, 6 };
    // Sixteen 1×3 planes in the base mip, followed by eight 1×1 planes.
    var slices: [24]Slice = @splat(.{ .data = &tight });
    slices[15] = .{ .data = &strided, .row_pitch = 2 };
    const input: TextureInput = .{
        .texture = .{
            .width = 1,
            .height = 3,
            .depth = 16,
            .dimension = .three,
            .mip_count = 2,
            .format = .r8,
        },
        .source = .{ .slices = &slices },
    };
    var storage: [204]u8 = undefined;
    const file = try input.encodeInto(&storage, .{});
    try std.testing.expectEqual(storage.len, file.len);
    const payload = file[148..];
    for (0..15) |plane|
        try std.testing.expectEqualSlices(u8, &tight, payload[plane * 3 ..][0..3]);
    try std.testing.expectEqualSlices(u8, &.{ 4, 5, 6 }, payload[45..48]);
    try std.testing.expectEqualSlices(u8, &.{ 1, 1, 1, 1, 1, 1, 1, 1 }, payload[48..]);
}

test "DDS compressed volume records one base slice in its linear size field" {
    const tail = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const plane = tail ++ tail ++ tail ++ tail;
    const input: TextureInput = .{
        .texture = .{
            .width = 7,
            .height = 5,
            .depth = 3,
            .dimension = .three,
            .mip_count = 2,
            .format = .bc1,
        },
        .source = .{
            .slices = &.{
                .{ .data = &plane },
                .{ .data = &plane },
                .{ .data = &plane },
                .{ .data = &tail },
            },
        },
    };
    var storage: [252]u8 = undefined;
    const file = try input.encodeInto(&storage, .{ .header = .dx10 });
    // Four 8-byte blocks per base plane, three planes, and one 8-byte tail.
    try std.testing.expectEqual([4]u8{ 32, 0, 0, 0 }, file[20..24].*);
    try std.testing.expectEqual([4]u8{ 3, 0, 0, 0 }, file[24..28].*);
    try std.testing.expectEqual([4]u8{ 4, 0, 0, 0 }, file[132..136].*);
    const container = try dds.Container.open(file, .{});
    try std.testing.expectEqual(96, container.volumeMip(0).?.data.len);
    try std.testing.expectEqual(244, container.volumeMip(1).?.span.offset);
    try std.testing.expectEqualSlices(u8, &tail, container.volumeMip(1).?.data);
}

test "DDS writer refuses invalid input, budgets and overlap before changing storage" {
    var storage: [160]u8 = @splat(0xf1);
    const input: TextureInput = .{
        .texture = .{ .width = 2, .height = 2, .format = .r8 },
        .source = .{ .slices = &.{.{ .data = storage[2..10], .row_pitch = 5 }} },
    };
    try std.testing.expectError(error.OverlappingStorage, input.encodeInto(&storage, .{}));
    try std.testing.expectError(error.DestinationTooSmall, input.encodeInto(storage[0..151], .{}));
    try std.testing.expectError(
        error.LimitExceeded,
        input.encodeInto(&storage, .{ .limits = .{ .maximum_slices = 0 } }),
    );
    const invalid: TextureInput = .{
        .texture = input.texture,
        .source = .{ .slices = &.{.{ .data = &.{1} }} },
    };
    try std.testing.expectError(error.InvalidDds, invalid.encodeInto(&storage, .{}));
    try std.testing.expectEqual(@as([160]u8, @splat(0xf1)), storage);

    const spare: TextureInput = .{
        .texture = .{ .width = 2, .format = .r8 },
        .source = .{ .slices = &.{.{ .data = storage[158..160] }} },
    };
    const file = try spare.encodeInto(&storage, .{});
    try std.testing.expectEqual(150, file.len);
    try std.testing.expectEqual(@as([10]u8, @splat(0xf1)), storage[150..].*);

    storage[0..2].* = .{ 17, 39 };
    const trailing_capacity: TextureInput = .{
        .texture = spare.texture,
        .source = .{ .slices = &.{.{ .data = &storage }} },
    };
    const shared = try trailing_capacity.encodeInto(storage[4..], .{});
    try std.testing.expectEqualSlices(u8, &.{ 17, 39 }, shared[148..]);
    try std.testing.expectEqualSlices(u8, &.{ 17, 39 }, storage[0..2]);

    try std.testing.expectError(
        error.InvalidDds,
        invalid.encodeAlloc(std.testing.failing_allocator, .{}),
    );
    try std.testing.expectError(
        error.OutOfMemory,
        spare.encodeAlloc(std.testing.failing_allocator, .{}),
    );
}

test "DDS allocating writer releases an overlapping allocation without touching input" {
    var storage: [192]u8 = @splat(0xb3);
    var fixed: std.heap.FixedBufferAllocator = .init(&storage);
    const input: TextureInput = .{
        .texture = .{ .width = 1, .format = .r8 },
        .source = .{ .slices = &.{.{ .data = storage[40..41] }} },
    };
    try std.testing.expectError(
        error.OverlappingStorage,
        input.encodeAlloc(fixed.allocator(), .{}),
    );
    try std.testing.expectEqual(0, fixed.end_index);
    try std.testing.expectEqual(@as([192]u8, @splat(0xb3)), storage);
}
