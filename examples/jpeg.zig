//! Encode a twelve-bit grayscale JPEG and verify the recovered native sample codes.
const std = @import("std");
const jpeg = @import("wingman").jpeg;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const width = 3;
    const height = 2;
    const samples = [_]u16{ 0, 512, 4095, 129, 1430, 2311 };
    const image: jpeg.ImageInput = .{
        .width = width,
        .height = height,
        .precision = 12,
        .color = .grayscale,
        .components = &.{.{ .id = 1, .samples = .{ .words = &samples } }},
    };
    const bytes = try jpeg.encode.alloc(
        allocator,
        image,
        .{ .coding = .{ .predictive = .{ .predictor = 4 } }, .restart_interval = width },
    );
    defer allocator.free(bytes);

    const source = try jpeg.Source.open(bytes, .{});
    var native = try jpeg.decode.nativeAlloc(u16, allocator, source, .{});
    defer native.deinit(allocator);
    const plane = native.plane(0).?;
    if (plane.width != width or plane.height != height or native.precision != 12 or !std.mem.eql(
        u16,
        &samples,
        plane.samples,
    )) return error.UnexpectedSamples;

    var buffer: [128]u8 = undefined;
    var output: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    try output.interface.print(
        "JPEG {d} x {d}, {d}-bit predictive, {d} encoded bytes, all samples verified\n",
        .{ plane.width, plane.height, native.precision, bytes.len },
    );
    try output.interface.flush();
}
