//! Encode two BC1 mips directly into a DDS buffer, then reconstruct the smaller mip.

const std = @import("std");
const wingman = @import("wingman");
const bc = wingman.bc;
const dds = wingman.dds;

pub fn main(init: std.process.Init) !void {
    // Supply both levels. DDS describes their layout and BC compresses each independently.
    const black = [4]u8{ 0, 0, 0, 255 };
    const white = [4]u8{ 255, 255, 255, 255 };
    const clear = [4]u8{ 0, 0, 0, 0 };
    const top = [7][4]u8{ black, black, white, white, clear, clear, clear };
    const bottom = [7][4]u8{ clear, clear, black, black, white, white, white };
    const base = [5][7][4]u8{ top, top, bottom, bottom, bottom };
    const smaller_mip = [2][3][4]u8{ .{ black, white, clear }, .{ clear, black, white } };
    const plan = try dds.TextureOutput.init(
        .{ .width = 7, .height = 5, .mip_count = 2, .format = .bc1, .alpha_mode = .straight },
        .{ .header = .dx10 },
    );
    const allocator = init.gpa;
    const file_storage = try allocator.alloc(u8, plan.layout.file_size);
    defer allocator.free(file_storage);

    const mips = [_][]const u8{ std.mem.asBytes(&base), std.mem.asBytes(&smaller_mip) };
    for (mips, 0..) |samples, index| {
        const span = plan.layout.slice(.{ .mip = @intCast(index) }) orelse return error.MissingMip;
        const image: bc.TexelImage = .{
            .width = span.width,
            .height = span.height,
            .samples = .{ .rgba8 = samples },
        };
        // Even the 3×2 mip occupies a complete 4×4 block.
        const blocks = file_storage[span.offset..][0..span.byte_count];
        _ = try image.encodeInto(
            .bc1_rgba,
            blocks,
            span.row_pitch,
            null,
            .{ .fitting = .{ .alpha_threshold = 128 } },
        );
    }
    const file = try plan.finish(file_storage);
    const texture = try dds.Container.open(file, .{});
    const description = texture.layout.texture;
    if (description.format != .bc1 or description.alpha_mode != .straight) {
        return error.UnsupportedTexture;
    }
    const mip = texture.slice(.{ .mip = 1 }) orelse return error.MissingMip;
    const source: bc.EncodedImage = .{
        .width = mip.span.width,
        .height = mip.span.height,
        .format = .bc1_rgba,
        .data = mip.data,
        .block_row_pitch = mip.span.row_pitch,
    };
    var texels: [2][3][4]u8 = undefined;
    if (source.width != 3 or source.height != 2) return error.UnexpectedExtent;
    try source.decodeInto(u8, std.mem.asBytes(&texels), 0, null, .{});
    // These three colors fit the BC1 RGBA palette exactly. Other inputs can lose precision.
    if (!std.mem.eql(u8, std.mem.asBytes(&texels), std.mem.asBytes(&smaller_mip))) {
        return error.UnexpectedTexels;
    }

    var buffer: [256]u8 = undefined;
    var output: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    try output.interface.print("DDS mip 1, {d} × {d} RGBA8\n", .{ source.width, source.height });
    for (texels) |row| {
        for (row) |texel|
            try output.interface.print(
                "({d}, {d}, {d}, {d})",
                .{ texel[0], texel[1], texel[2], texel[3] },
            );
        try output.interface.writeByte('\n');
    }
    try output.interface.flush();
}
