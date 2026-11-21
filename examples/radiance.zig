//! Write an RGBE picture and recover its stored intensities as floating-point pixels.
const std = @import("std");
const radiance = @import("wingman").radiance;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const pixels = [_][3]f32{ .{ 2, 0.5, 0.25 }, .{ 0, 0, 0 } };
    const encoded = try radiance.encode.alloc(
        allocator,
        .{ .layout = .{ .width = 2, .height = 1 }, .pixels = &pixels },
        .{},
    );
    defer allocator.free(encoded);

    const source = try radiance.Source.open(encoded, .{});
    var decoded = try radiance.decode.alloc(allocator, source, .{});
    defer decoded.deinit(allocator);

    // The first pixel has a shared exponent byte of 130, which makes each bin 1/64 wide.
    const expected = [_][3]f32{ .{ 128.5 / 64.0, 32.5 / 64.0, 16.5 / 64.0 }, .{ 0, 0, 0 } };
    if (decoded.width != 2 or decoded.height != 1 or !std.mem.eql(
        u8,
        std.mem.sliceAsBytes(decoded.pixels),
        std.mem.sliceAsBytes(&expected),
    )) return error.UnexpectedPixels;

    var buffer: [256]u8 = undefined;
    var output: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    try output.interface.print(
        "Radiance RGBE {d} x {d}, {d} encoded bytes, stored midpoints verified\n",
        .{ decoded.width, decoded.height, encoded.len },
    );
    try output.interface.flush();
}
