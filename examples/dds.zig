//! Serialize a two-mip luminance texture and inspect its stored rows in memory.

const std = @import("std");
const dds = @import("wingman").dds;

pub fn main(init: std.process.Init) !void {
    const base_samples = [_]u8{ 20, 60, 110, 132, 173, 220 };
    const tail_samples = [_]u8{119};
    const input: dds.TextureInput = .{
        .texture = .{ .width = 3, .height = 2, .mip_count = 2, .format = .l8 },
        .source = .{ .slices = &.{ .{ .data = &base_samples }, .{ .data = &tail_samples } } },
    };
    // A legacy header and three four-byte rows across the two mips.
    var storage: [128 + 8 + 4]u8 = undefined;
    const file = try input.encodeInto(&storage, .{ .row_alignment = .dword });
    const container = try dds.Container.open(file, .{});
    const texture = container.layout.texture;
    var mips = container.mips();
    const base = (mips.next() orelse return error.MissingBaseMip).view;
    const tail = (mips.next() orelse return error.MissingTailMip).view;
    // The slice writer zero-fills the padding it adds to each row.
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
