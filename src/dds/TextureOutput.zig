//! Generate texels or compressed blocks directly in a caller-owned DDS buffer. If you already have
//! the samples, [TextureInput](#wingman.dds.TextureInput) can copy them for you.
//!
//! Call [init](#wingman.dds.TextureOutput.init) once for a given texture description. For each
//! file, reserve layout.file_size bytes, fill the [payload](#wingman.dds.TextureOutput.payload)
//! including padding and call [finish](#wingman.dds.TextureOutput.finish) on the full buffer. Keep
//! both fields intact so the header agrees with the [Layout](#wingman.dds.Layout).

const std = @import("std");
const dds = @import("../dds.zig");
const RowLayout = @import("RowLayout.zig");
const byte_ranges = @import("../common/byte_ranges.zig");
const wire_header = @import("header.zig");
const mip_chain_size = @import("mip_chain_size.zig");
const output_plan = @import("output_plan.zig");
const TextureOutput = @This();

/// Checked dimensions, file size and placement of every plane.
layout: dds.Layout,
/// Serialized header for the layout above. Keep this field intact when using the plan.
internal: State,

const State = struct { header_bytes: [wire_header.extended_size]u8 };

/// Checks the texture and write options and prepares the header without allocating. The plan
/// retains no buffer. Reuse it for files with the same description and different sample values.
pub fn init(texture: dds.TextureInfo, options: dds.WriteOptions) dds.Error!TextureOutput {
    var base: RowLayout.Mip = undefined;
    const plan = try output_plan.measure(texture, options, .{ .base = &base });
    const header = try plan.headerForBaseMip(texture.format, base);
    // The admitted single-mip geometry and extent bound let the layout keep a narrow pitch.
    const cache_pitch = texture.depth == 1 and mip_chain_size.canMeasureBoundedMip(
        texture,
        options.limits,
    );
    const header_size = header.byteCount();
    var output: TextureOutput = .{
        .layout = .{
            .texture = texture,
            .header_size = header_size,
            .file_size = plan.footprint.file_size,
            .row_alignment = plan.row_alignment,
            .interpretation = null,
            .chain_bytes = plan.chain_bytes,
            .internal = .{ .single_plane_pitch = if (cache_pitch) @intCast(base.row_pitch) else 0 },
        },
        .internal = undefined,
    };
    const bytes = &output.internal.header_bytes;
    header.write(texture, bytes[0..header_size]);
    @memset(bytes[header_size..], 0);
    return output;
}

/// Checks capacity and overlap with the plan, then returns the writable bytes after the header. The
/// slice includes all planes and row padding. No bytes are initialized here. Subtract
/// layout.header_size from a span's file offset to index this slice.
pub fn payload(self: *const TextureOutput, destination: []u8) dds.OutputStorageError![]u8 {
    const file = try self.admit(destination);
    return file[self.layout.header_size..];
}

/// Writes only the header and returns the complete file within destination. Pass the same full
/// buffer you filled, including space for the header. This call checks capacity and overlap with
/// the plan. It cannot tell whether you initialized every sample and padding byte. On error it
/// leaves the buffer as it was when called.
pub fn finish(self: *const TextureOutput, destination: []u8) dds.OutputStorageError![]u8 {
    const file = try self.admit(destination);
    const header_size = self.layout.header_size;
    @memcpy(file[0..header_size], self.internal.header_bytes[0..header_size]);
    return file;
}

test finish {
    const plan = try TextureOutput.init(.{ .width = 2, .format = .l8 }, .{});
    var storage: [130]u8 = undefined;
    const samples = try plan.payload(&storage);
    samples[0] = 20;
    samples[1] = 60;

    const file = try plan.finish(&storage);
    const image = try dds.Container.open(file, .{});
    try std.testing.expectEqualSlices(u8, &.{ 20, 60 }, image.slice(.{}).?.data);
}

fn admit(self: *const TextureOutput, destination: []u8) dds.OutputStorageError![]u8 {
    if (destination.len < self.layout.file_size) return error.DestinationTooSmall;
    const file = destination[0..self.layout.file_size];
    if (byte_ranges.overlaps(file, std.mem.asBytes(self))) return error.OverlappingStorage;
    return file;
}

test "DDS output places produced volume planes in the final file" {
    const plan = try init(
        .{
            .width = 3,
            .height = 2,
            .depth = 3,
            .dimension = .three,
            .mip_count = 2,
            .format = .r8,
        },
        .{},
    );
    var storage: [174]u8 = @splat(0xd0);
    const bytes = try plan.payload(&storage);
    try std.testing.expectEqual(19, bytes.len);
    try std.testing.expect(bytes.ptr == storage[148..].ptr);
    try std.testing.expectEqual(@as([174]u8, @splat(0xd0)), storage);

    var mips = plan.layout.mips();
    while (mips.next()) |mip| {
        const span = mip.span;
        for (0..span.depth) |depth| {
            const plane = span.depthSlice(@intCast(depth)).?;
            const value: u8 = @intCast(1 + mip.mip + depth);
            @memset(storage[plane.offset..][0..plane.byte_count], value);
        }
    }
    try std.testing.expectEqual(@as([148]u8, @splat(0xd0)), storage[0..148].*);
    const file = try plan.finish(&storage);
    try std.testing.expectEqual(167, file.len);
    const container = try dds.Container.open(file, .{});
    try std.testing.expectEqual(plan.layout, container.layout);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 3, 3, 3, 3, 3, 3 },
        container.slice(.{ .depth_slice = 2 }).?.data,
    );
    try std.testing.expectEqualSlices(u8, &.{2}, container.volumeMip(1).?.data);
    try std.testing.expectEqual(@as([7]u8, @splat(0xd0)), storage[167..].*);
}

test "DDS output uses the base plane for a block volume's linear size" {
    const output = try init(
        .{ .width = 9, .height = 5, .depth = 3, .dimension = .three, .format = .bc1 },
        .{},
    );
    const first = output.layout.slice(.{}).?;
    try std.testing.expectEqual(24, first.row_pitch);
    try std.testing.expectEqual(48, first.byte_count);
    try std.testing.expectEqual(
        48,
        std.mem.readInt(u32, output.internal.header_bytes[20..24], .little),
    );
    try std.testing.expectEqual(272, output.layout.file_size);
}

test "DDS reports requested DWORD alignment and prefers tight rows when both sizes match" {
    const plan = try init(.{ .width = 4, .format = .l8 }, .{ .row_alignment = .dword });
    var storage: [132]u8 = undefined;
    @memset(try plan.payload(&storage), 0x17);
    const file = try plan.finish(&storage);
    const inferred = try dds.Container.open(file, .{});
    const explicit = try dds.Container.open(file, .{ .row_alignment = 4 });
    try std.testing.expectEqual(4, plan.layout.row_alignment);
    try std.testing.expectEqual(1, inferred.layout.row_alignment);
    try std.testing.expectEqual(plan.layout, explicit.layout);
    try std.testing.expectEqual(plan.layout.slice(.{}), inferred.layout.slice(.{}));
}

test "DDS output checks storage before exposing a payload or writing a header" {
    var plan = try init(.{ .width = 3, .height = 2, .format = .l8 }, .{ .row_alignment = .dword });
    const original = plan;
    const aliased = std.mem.asBytes(&plan);
    try std.testing.expectError(error.OverlappingStorage, plan.payload(aliased));
    try std.testing.expectError(error.OverlappingStorage, plan.finish(aliased));
    try std.testing.expectEqual(original, plan);

    var storage: [136]u8 = @splat(0xc3);
    try std.testing.expectError(error.DestinationTooSmall, plan.payload(storage[0..135]));
    try std.testing.expectError(error.DestinationTooSmall, plan.finish(storage[0..135]));
    try std.testing.expectEqual(@as([136]u8, @splat(0xc3)), storage);
    const bytes = try plan.payload(&storage);
    @memcpy(bytes, &[_]u8{ 1, 2, 3, 0xd1, 4, 5, 6, 0xd2 });
    const file = try plan.finish(&storage);
    const container = try dds.Container.open(file, .{});
    try std.testing.expectEqual(plan.layout, container.layout);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 0xd1, 4, 5, 6, 0xd2 }, file[128..]);
}
