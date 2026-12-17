//! Convert G.711 amplitudes and use the PCM writer to produce little-endian PCM16.
const std = @import("std");
const g711 = @import("wingman").g711;
const lpcm = @import("wingman").lpcm;

pub fn main(init: std.process.Init) !void {
    const codes = [_]u8{ 0, 128, 85, 213, 127, 255 };
    var integers: [codes.len]i16 = undefined;
    var samples: [codes.len]f32 = undefined;
    var pcm16: [codes.len * 2]u8 = undefined;
    var buffer: [512]u8 = undefined;
    var output: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    for ([_]g711.Law{ .alaw, .mulaw }) |law| {
        const signed = try g711.decodeI16Into(&codes, &integers, law);
        const decoded = try g711.decodeInto(&codes, &samples, law);
        const bytes = try lpcm.encodeInto(decoded, &pcm16, .{ .encoding = .signed16 });
        try output.interface.print(
            "{s}: {d} bytes -> {d} samples\n",
            .{ @tagName(law), codes.len, decoded.len },
        );
        for (codes, signed, decoded, 0..) |code, exact, sample, i| {
            if (sample != @as(f32, @floatFromInt(exact)) / 32768) return error.SampleMismatch;
            const written = std.mem.readInt(i16, bytes[i * 2 ..][0..2], .little);
            if (written != exact) return error.PcmMismatch;
            try output.interface.print("  {x:0>2} -> {d:6} -> {d:.6}\n", .{ code, exact, sample });
        }
        try output.interface.writeAll("PCM16 little-endian:");
        for (bytes) |byte| try output.interface.print(" {x:0>2}", .{byte});
        try output.interface.writeByte('\n');
    }
    const amplitudes = [_]i16{ -32768, -1, 0, 32767 };
    var encoded: [amplitudes.len]u8 = undefined;
    var converted: [amplitudes.len]u8 = undefined;
    const mulaw = try g711.encodeI16Into(&amplitudes, &encoded, .mulaw);
    const alaw = try g711.transcodeInto(mulaw, &converted, .mulaw_to_alaw);
    try output.interface.writeAll("PCM16 -> mu-law -> direct A-law:");
    for (mulaw, alaw) |mu, a| try output.interface.print(" {x:0>2}/{x:0>2}", .{ mu, a });
    try output.interface.writeByte('\n');
    try output.interface.flush();
}
