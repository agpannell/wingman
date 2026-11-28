//! Inspect an authored grayscale JPEG and verify two cropped pixels.
const std = @import("std");
const wingman = @import("wingman");
const jpeg = wingman.jpeg;

// One 3×2 block, with a unit quantizer and a DC difference of eight from sample level 128.
const grayscale = [_]u8{ 0xff, 0xd8, 0xff, 0xdb, 0, 67, 0 } ++
    @as([64]u8, @splat(1)) ++
    [_]u8{ 0xff, 0xc4, 0, 38, 0, 1 } ++
    @as([15]u8, @splat(0)) ++
    [_]u8{ 4, 0x10, 1 } ++
    @as([16]u8, @splat(0)) ++
    [_]u8{
        0xff, 0xc0, 0, 11, 8, 0, 2, 0, 3, 1, 1, 0x11, 0, 0xff, 0xda, 0, 8, 1, 1, 0, 0, 63, 0, 0x43,
        0xff, 0xd9,
    };

pub fn main(init: std.process.Init) !void {
    const source = try jpeg.Source.open(&grayscale, .{});
    const region: wingman.ImageRegion = .{ .x = 1, .y = 1, .width = 2, .height = 1 };
    var crop: [2][4]u8 = undefined;
    const view = try jpeg.decode.rgbaInto(u8, init.gpa, source, &crop, 0, .{ .region = region });
    const row = view.row(0).?;
    for (row) |pixel| {
        if (!std.mem.eql(u8, &pixel, &.{ 129, 129, 129, 255 })) return error.UnexpectedPixels;
    }

    var buffer: [128]u8 = undefined;
    var output: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    try output.interface.print(
        "JPEG {d} x {d}, crop {d} x {d}, grayscale sample {d}\n",
        .{ source.header.width, source.header.height, view.width, view.height, row[0][0] },
    );
    try output.interface.flush();
}
