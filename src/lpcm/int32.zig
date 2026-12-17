//! Convert integer audio without rounding. [decodeInto](#wingman.lpcm.int32.decodeInto) centers
//! unsigned values at zero and puts the meaningful bits at the top of each i32. For example, signed
//! 16-bit value 1 becomes 65536. The normalized amplitude is the result divided by 2^31, so the
//! largest positive value falls just short of +1.
//!
//! Use [validate](#wingman.lpcm.int32.validate) to check whether a new
//! [Format](#wingman.lpcm.Format) can store the samples exactly. Both output operations reject
//! precision loss and clear low padding bits. Float encodings are invalid. Operations allocate
//! nothing and retain no references.

const std = @import("std");
const memory = @import("../common/byte_ranges.zig");
const testing = std.testing;
const Format = @import("Format.zig");

/// Invalid format, incomplete sample, insufficient space or overlap with the output.
pub const DecodeError = Format.CountError || error{ DestinationTooSmall, OverlappingStorage };

/// Invalid format, encoded size overflow or loss of meaningful integer bits.
pub const ValidateError = Format.Error || error{ SizeOverflow, PrecisionLoss };

/// Encoding also requires enough space and disjoint source and output ranges.
pub const EncodeError = ValidateError || error{ DestinationTooSmall, OverlappingStorage };

/// Decodes complete integer containers into a borrowed i32 prefix. Low padding bits are ignored.
/// Format, extent, capacity and used-prefix overlap failures occur before any output is written.
pub fn decodeInto(source: []const u8, destination: []i32, format: Format) DecodeError![]i32 {
    // All geometry and overlap checks precede writes; integer conversion has no later value error.
    const bits = try integerPrecisionBits(format);
    const width = format.encoding.byteCount();
    if (source.len % width != 0) return error.InvalidData;
    const count = source.len / width;
    if (destination.len < count) return error.DestinationTooSmall;

    const output = destination[0..count];
    if (memory.overlaps(source, std.mem.sliceAsBytes(output))) return error.OverlappingStorage;

    const padding: u5 = @intCast(32 - bits);
    const mask = @as(u32, std.math.maxInt(u32)) << padding;
    if (format.encoding == .unsigned8) {
        decodeWords(source, output, mask, 1, .little, true);
    } else if (switch (format.encoding) {
        .unsigned16, .unsigned24, .unsigned32 => true,
        else => false,
    }) switch (format.endian) {
        .little => decodeInteger(source, output, width, mask, .little, true),
        .big => decodeInteger(source, output, width, mask, .big, true),
    } else switch (format.endian) {
        .little => decodeInteger(source, output, width, mask, .little, false),
        .big => decodeInteger(source, output, width, mask, .big, false),
    }
    return output;
}

test decodeInto {
    var samples: [3]i32 = undefined;
    const result = try decodeInto(&.{ 0, 128, 255 }, &samples, .{ .encoding = .unsigned8 });
    try testing.expectEqualSlices(i32, &.{ std.math.minInt(i32), 0, 0x7f00_0000 }, result);
}

fn decodeInteger(
    source: []const u8,
    output: []i32,
    width: usize,
    mask: u32,
    comptime endian: std.lang.Endian,
    comptime unsigned: bool,
) void {
    switch (width) {
        1 => decodeWords(source, output, mask, 1, endian, unsigned),
        2 => decodeWords(source, output, mask, 2, endian, unsigned),
        3 => decodeWords(source, output, mask, 3, endian, unsigned),
        4 => decodeWords(source, output, mask, 4, endian, unsigned),
        else => unreachable,
    }
}

fn decodeWords(
    source: []const u8,
    output: []i32,
    mask: u32,
    comptime width: usize,
    comptime endian: std.lang.Endian,
    comptime unsigned: bool,
) void {
    // Assemble wire bytes explicitly for unaligned input and either byte order. In the left-aligned
    // word, XOR with the sign bit removes unsigned bias; the mask drops padding.
    const lanes = std.simd.suggestVectorLength(i32) orelse 1;
    const Block = @Vector(lanes * width, u8);
    const Bytes = @Vector(lanes, u8);
    const Words = @Vector(lanes, u32);
    const Samples = @Vector(lanes, i32);
    var index: usize = 0;
    while (index + lanes <= output.len) : (index += lanes) {
        const bytes: Block = source[index * width ..][0 .. lanes * width].*;
        var words: Words = @splat(if (unsigned) 0x8000_0000 else 0);
        inline for (0..width) |byte| {
            const indices: [lanes]i32 = comptime indices: {
                var values: [lanes]i32 = undefined;
                for (&values, 0..) |*value, lane| value.* = @intCast(lane * width + byte);
                break :indices values;
            };
            const selected: Bytes = @shuffle(u8, bytes, undefined, indices);
            const wide: Words = @intCast(selected);
            const position = if (endian == .little) byte else width - 1 - byte;
            words ^= wide << @splat(32 - width * 8 + position * 8);
        }
        const samples: Samples = @bitCast(words & @as(Words, @splat(mask)));
        output[index..][0..lanes].* = samples;
    }
    while (index < output.len) : (index += 1) {
        var word: u32 = if (unsigned) 0x8000_0000 else 0;
        inline for (0..width) |byte| {
            const position = if (endian == .little) byte else width - 1 - byte;
            word ^= @as(u32, source[index * width + byte]) << (32 - width * 8 + position * 8);
        }
        output[index] = @bitCast(word & mask);
    }
}

/// Checks the integer format, encoded byte count and every sample without writing. For n valid
/// output bits, the lowest 32 - n bits of each i32 must be zero, even for negative samples.
/// Otherwise validation returns PrecisionLoss.
pub fn validate(source: []const i32, format: Format) ValidateError!void {
    const bits = try integerPrecisionBits(format);
    const width = format.encoding.byteCount();
    if (source.len > std.math.maxInt(usize) / width) return error.SizeOverflow;
    const shift: u5 = @intCast(32 - bits);
    const discarded = ~(@as(u32, std.math.maxInt(u32)) << shift);
    for (source) |sample| {
        const word: u32 = @bitCast(sample);
        if (word & discarded != 0) return error.PrecisionLoss;
    }
}

test validate {
    const format: Format = .{ .encoding = .signed24 };
    try validate(&.{ std.math.minInt(i32), 0, 0x7fff_ff00 }, format);
    try testing.expectError(error.PrecisionLoss, validate(&.{1}, format));
}

test "unsigned precision refusal precedes output and writer mutation" {
    // The pre-existing byte and untouched suffix show refusal before publishing more bytes.
    for ([_]Format.Encoding{ .unsigned16, .unsigned24, .unsigned32 }) |encoding| {
        const format: Format = .{ .encoding = encoding, .valid_bits = 7 };
        var bytes: [4]u8 = @splat(0xa5);
        try testing.expectError(error.PrecisionLoss, encodeInto(&.{1}, &.{}, format));
        var writer: std.Io.Writer = .fixed(&bytes);
        try writer.writeByte(0x42);
        try testing.expectError(error.PrecisionLoss, writeAll(&.{1}, &writer, format));
        try testing.expectEqualSlices(u8, &.{0x42}, writer.buffered());
        try testing.expect(std.mem.allEqual(u8, bytes[1..], 0xa5));
    }
}

/// Returns the bytes written at the start of the destination, with any padding cleared. Checks
/// format, byte count, precision, capacity and overlap with the bytes to write in that order. Any
/// error leaves the whole destination unchanged.
pub fn encodeInto(source: []const i32, destination: []u8, format: Format) EncodeError![]u8 {
    try validate(source, format);
    const bytes = source.len * format.encoding.byteCount();
    if (destination.len < bytes) return error.DestinationTooSmall;
    const output = destination[0..bytes];
    if (memory.overlaps(std.mem.sliceAsBytes(source), output)) return error.OverlappingStorage;
    encodeSamples(source, output, format);
    return output;
}

test encodeInto {
    var storage: [6]u8 = undefined;
    const bytes = try encodeInto(
        &.{ std.math.minInt(i32), 0x7fff_ff00 },
        &storage,
        .{ .encoding = .signed24, .endian = .big },
    );
    try testing.expectEqualSlices(u8, &.{ 0x80, 0, 0, 0x7f, 0xff, 0xff }, bytes);
}

/// Writes all samples using the conversion rules of [encodeInto](#wingman.lpcm.int32.encodeInto).
/// Validation finishes before the first write. A writer failure can leave some bytes buffered or
/// sent. Keep the source separate from writer storage and flush the writer yourself.
pub fn writeAll(
    source: []const i32,
    writer: *std.Io.Writer,
    format: Format,
) (ValidateError || std.Io.Writer.Error)!void {
    try validate(source, format);
    const width = format.encoding.byteCount();
    var index: usize = 0;
    while (index < source.len) {
        const available = writer.unusedCapacitySlice();
        const count = @min(available.len / width, source.len - index);
        if (count == 0) {
            var bytes: [4]u8 = undefined;
            encodeSamples(source[index..][0..1], bytes[0..width], format);
            try writer.writeAll(bytes[0..width]);
            index += 1;
            continue;
        }
        encodeSamples(source[index..][0..count], available[0 .. count * width], format);
        writer.advance(count * width);
        index += count;
    }
}

test writeAll {
    var storage: [3]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&storage);
    try writeAll(&.{std.math.minInt(i32)}, &writer, .{ .encoding = .signed24, .endian = .big });
    try testing.expectEqualSlices(u8, &.{ 0x80, 0, 0 }, writer.buffered());
}

test "Writer exhaustion publishes only the encoded byte prefix" {
    // A writer may stop between bytes of a sample; its prefix must still match the wire encoding.
    const source = [_]i32{ std.math.minInt(i32), 0, 0x7fff_ff00 };
    const expected = [_]u8{ 0, 0, 0x80, 0, 0, 0, 0xff, 0xff, 0x7f };
    for (0..expected.len + 1) |capacity| {
        var storage: [expected.len + 1]u8 = @splat(0xa5);
        var writer: std.Io.Writer = .fixed(storage[0..capacity]);
        if (capacity == expected.len) {
            try writeAll(&source, &writer, .{ .encoding = .signed24 });
        } else {
            try testing.expectError(
                error.WriteFailed,
                writeAll(&source, &writer, .{ .encoding = .signed24 }),
            );
        }
        try testing.expectEqualSlices(u8, expected[0..capacity], writer.buffered());
        try testing.expect(std.mem.allEqual(u8, storage[capacity..], 0xa5));
    }
}

fn integerPrecisionBits(format: Format) Format.Error!u16 {
    if (format.encoding == .float32 or format.encoding == .float64) return error.InvalidFormat;
    return format.validBitCount();
}

fn encodeSamples(source: []const i32, output: []u8, format: Format) void {
    const width = format.encoding.byteCount();
    const alignment: u5 = @intCast(32 - width * 8);
    const bias: u32 = switch (format.encoding) {
        .unsigned8, .unsigned16, .unsigned24, .unsigned32 => 0x8000_0000,
        else => 0,
    };
    for (source, 0..) |sample, index| {
        var word: u32 = @as(u32, @bitCast(sample)) ^ bias;
        word >>= alignment;
        const bytes = output[index * width ..][0..width];
        switch (width) {
            1 => bytes[0] = @intCast(word),
            2 => std.mem.writeInt(u16, bytes[0..2], @intCast(word), format.endian),
            3 => if (format.endian == .little) {
                bytes[0..3].* = .{ @truncate(word), @truncate(word >> 8), @truncate(word >> 16) };
            } else {
                bytes[0..3].* = .{ @truncate(word >> 16), @truncate(word >> 8), @truncate(word) };
            },
            4 => std.mem.writeInt(u32, bytes[0..4], word, format.endian),
            else => unreachable,
        }
    }
}

test "dirty padding is ignored on decode and cleared on encode" {
    // Dirty wire padding must not enter the left-aligned sample or survive re-encoding.
    const format: Format = .{ .encoding = .signed24, .valid_bits = 20, .endian = .big };
    const source = [_]u8{ 0x80, 0, 0x0f, 0x7f, 0xff, 0xff };
    var samples: [2]i32 = undefined;
    _ = try decodeInto(&source, &samples, format);
    try testing.expectEqualSlices(i32, &.{ std.math.minInt(i32), 0x7fff_f000 }, &samples);
    var bytes: [6]u8 = undefined;
    _ = try encodeInto(&samples, &bytes, format);
    try testing.expectEqualSlices(u8, &.{ 0x80, 0, 0, 0x7f, 0xff, 0xf0 }, &bytes);
}

test "signed 8-bit decoding covers vector batches and tails" {
    const bytes = [_]u8{ 0x80, 0xff, 0, 0x7f };
    const expected = [_]i32{ std.math.minInt(i32), -0x0100_0000, 0, 0x7f00_0000 };
    var source: [37]u8 = undefined;
    var wanted: [37]i32 = undefined;
    for (&source, &wanted, 0..) |*byte, *sample, index| {
        byte.* = bytes[index % bytes.len];
        sample.* = expected[index % expected.len];
    }
    for ([_]std.lang.Endian{ .little, .big }) |endian| {
        const format: Format = .{ .encoding = .signed8, .endian = endian };
        var samples: [37]i32 = undefined;
        try testing.expectEqualSlices(i32, &wanted, try decodeInto(&source, &samples, format));
        var encoded: [37]u8 = undefined;
        try testing.expectEqualSlices(u8, &source, try encodeInto(&samples, &encoded, format));
    }
}

test "admission errors precede output and Writer mutation" {
    var destination: [8]u8 = @splat(0xa5);
    const bad: Format = .{ .encoding = .signed24 };
    try testing.expectError(error.PrecisionLoss, encodeInto(&.{1}, destination[0..1], bad));
    try testing.expect(std.mem.allEqual(u8, &destination, 0xa5));
    try testing.expectError(
        error.InvalidFormat,
        encodeInto(&.{}, &destination, .{ .encoding = .float32 }),
    );
    try testing.expectError(error.InvalidFormat, decodeInto(&.{}, &.{}, .{ .encoding = .float64 }));
    try testing.expectError(
        error.InvalidFormat,
        encodeInto(&.{}, &destination, .{ .encoding = .float64 }),
    );
    var writer: std.Io.Writer = .fixed(&destination);
    try writer.writeByte(0x3c);
    const before = destination;
    try testing.expectError(error.PrecisionLoss, writeAll(&.{1}, &writer, bad));
    try testing.expectEqual(@as(usize, 1), writer.buffered().len);
    try testing.expectEqualSlices(u8, &before, &destination);
}

test "overlap is checked against used output only" {
    var storage: [4]i32 = @splat(0);
    const all = std.mem.sliceAsBytes(&storage);
    // The input lies in unused destination capacity; only the first output slot is written.
    std.mem.writeInt(u32, all[8..12], 0x1234_0000, .little);
    const decoded = try decodeInto(all[8..12], storage[0..3], .{ .encoding = .signed32 });
    try testing.expectEqualSlices(i32, &.{0x1234_0000}, decoded);

    const before = storage;
    try testing.expectError(
        error.OverlappingStorage,
        decodeInto(all[0..4], storage[0..1], .{ .encoding = .signed32 }),
    );
    try testing.expectEqualSlices(i32, &before, &storage);

    storage[2] = 0x1234_0000;
    const encoded = try encodeInto(storage[2..3], all, .{ .encoding = .signed16 });
    try testing.expectEqualSlices(u8, &.{ 0x34, 0x12 }, encoded);
    const current = storage;
    try testing.expectError(
        error.OverlappingStorage,
        encodeInto(storage[2..3], all[8..], .{ .encoding = .signed16 }),
    );
    try testing.expectEqualSlices(i32, &current, &storage);
}
