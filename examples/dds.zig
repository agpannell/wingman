//! Borrow and inspect two stored luminance mips.

const std = @import("std");
const dds = @import("wingman").dds;

// A 3 × 2 luminance texture with two mips and four-byte row alignment.
const luminance_dds = file: {
    var header: [128]u8 = @splat(0);
    header[0..4].* = "DDS ".*;
    // Header size, flags, height, width, pitch, depth, and mip count.
    const geometry = [_]u32{ 124, 0x2100f, 2, 3, 4, 0, 2 };
    for (geometry, 0..) |word, index| {
        std.mem.writeInt(u32, header[4 + index * 4 ..][0..4], word, .little);
    }
    // An eight-bit luminance channel and a mipmapped texture.
    const pixel_format = [_]u32{ 32, 0x20000, 0, 8, 0xff, 0, 0, 0 };
    for (pixel_format, 0..) |word, index| {
        std.mem.writeInt(u32, header[76 + index * 4 ..][0..4], word, .little);
    }
    std.mem.writeInt(u32, header[108..112], 0x401008, .little);
    break :file header ++ [_]u8{ 20, 60, 110, 0, 132, 173, 220, 0, 119, 0, 0, 0 };
};

pub fn main(init: std.process.Init) !void {
    const container = try dds.Container.open(&luminance_dds, .{});
    const texture = container.layout.texture;
    var mips = container.mips();
    const base = (mips.next() orelse return error.MissingBaseMip).view;
    const tail = (mips.next() orelse return error.MissingTailMip).view;
    const padded_base = [_]u8{ 20, 60, 110, 0, 132, 173, 220, 0 };
    const padded_tail = [_]u8{ 119, 0, 0, 0 };
    if (base.span.row_pitch != 4) return error.WrongPitch;
    if (!std.mem.eql(u8, base.data, &padded_base) or !std.mem.eql(u8, tail.data, &padded_tail)) {
        return error.WrongPayload;
    }

    var buffer: [512]u8 = undefined;
    var output: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    try output.interface.print(
        "DDS {s}, {d} × {d}, {d} mips, base row pitch {d} bytes\n",
        .{
            @tagName(texture.format),
            texture.width,
            texture.height,
            texture.mip_count,
            base.span.row_pitch,
        },
    );
    try output.interface.flush();
}
