//! Convert one 4×4 tile of texture pixels (texels) at a time. Each compressed block occupies eight
//! bytes. Choose the operation from the texture's format. The block carries no format tag.
//!
//! [decodeBlock](#wingman.etc.decodeBlock) reconstructs ETC1 color as opaque RGBA bytes.
//! [decodeAlphaBlock](#wingman.etc.decodeAlphaBlock) returns one opacity byte per texel.
//! [decodeR11Block](#wingman.etc.decodeR11Block) returns unsigned values from 0 through 2047. All
//! three write across each row before moving to the next. Clip edge tiles to the image. For
//! example, a five-texel row needs two blocks across. Keep all four columns of the first tile and
//! only the first column of the second. Both calls need room for a full tile.
//!
//! To compress a tile, supply all sixteen texels, including padding at image edges. Encoding can
//! lose detail. [EncodeOptions](#wingman.etc.EncodeOptions) controls how many alternatives the
//! encoder can try. Each call uses caller storage, allocates nothing and leaves spare capacity
//! untouched. Errors preserve the entire destination.
//!
//! ETC2 RGBA stores alpha8 before color. Only ETC1-compatible color blocks can use decodeBlock.
//! ETC2 T, H and planar modes and signed EAC are unsupported. For unsigned RG11, decode the red and
//! green R11 blocks separately, in that order. The caller combines channels, converts color and
//! handles GPU upload.
//!
//! https://registry.khronos.org/OpenGL/specs/es/3.0/es_spec_3.0.pdf (appendix C)

const std = @import("std");
const memory = @import("common/byte_ranges.zig");
const etc1 = @import("etc/etc1.zig");
const eac = @import("etc/eac.zig");

/// Both unsigned EAC decoders accept all eight-byte patterns.
pub const EacDecodeError = error{
    /// The source contains fewer than eight bytes.
    TruncatedBlock,
    /// The destination cannot hold all sixteen samples.
    DestinationTooSmall,
    /// The eight input bytes overlap the part of the destination used for this tile.
    OverlappingStorage,
};

/// ETC1 checks the same buffer requirements as EAC and also validates differential color.
pub const DecodeError = EacDecodeError || error{
    /// A signed difference would put the second base color outside the five-bit range.
    InvalidBlock,
};

/// How thoroughly to search for an eight-byte approximation. Each wider search keeps earlier
/// candidates, so the sum of squared component errors can only stay the same or decrease. This
/// score measures numerical differences. Perceived quality can vary.
pub const Effort = enum {
    /// Start ETC1 colors at the average of each half, rounded to a stored color. Try four EAC
    /// tables.
    fast,
    /// Recalculate ETC1 base colors after selecting adjustments. Try all sixteen EAC tables.
    balanced,
    /// Also try nearby ETC1 channel values or nearby EAC base and multiplier pairs.
    refined,
};

/// Search settings for one block. A budget below the selected cost rejects the call before writing.
/// The encoder never reduces effort to fit the budget.
pub const EncodeOptions = struct {
    /// Search depth. All sixteen texels participate, including padding at image edges.
    effort: Effort = .fast,
    /// Inclusive work limit for this call. Use [colorWorkUnits](#wingman.etc.colorWorkUnits) for
    /// ETC1 or [scalarWorkUnits](#wingman.etc.scalarWorkUnits) for either EAC format. The default
    /// admits every effort.
    maximum_work_units: u64 = 1024 * 1024,
};

/// Failures shared by all three encoders. The destination stays unchanged.
pub const EncodeError = error{
    /// The destination contains fewer than eight bytes.
    DestinationTooSmall,
    /// The first eight destination bytes overlap the input samples.
    OverlappingStorage,
    /// The selected effort costs more than maximum_work_units.
    WorkBudgetExceeded,
};

pub const decodeBlock = etc1.decodeBlock;
pub const decodeAlphaBlock = eac.decodeAlphaBlock;
pub const decodeR11Block = eac.decodeR11Block;
pub const colorWorkUnits = etc1.colorWorkUnits;
pub const scalarWorkUnits = eac.scalarWorkUnits;

/// Fits one ETC1 color block from sixteen RGBA texels in row order. The encoder ignores alpha.
/// Decoding always returns 255 for alpha. Both individual and differential modes compete on squared
/// RGB byte error. The first eight destination bytes must be separate from the input. Only those
/// bytes change on success. Every failure preserves the whole destination.
pub fn encodeBlock(
    texels: *const [16][4]u8,
    destination: []u8,
    options: EncodeOptions,
) EncodeError!void {
    const output = try admit(
        std.mem.asBytes(texels),
        destination,
        options,
        colorWorkUnits(options.effort),
    );
    etc1.fitBlock(texels, options.effort, output);
}

test encodeBlock {
    const texels: [16][4]u8 = @splat(.{ 0, 0, 0, 17 });
    var encoded: [8]u8 = undefined;
    try encodeBlock(&texels, &encoded, .{});
    var rgba: [64]u8 = undefined;
    try decodeBlock(&encoded, &rgba);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, rgba[0..4]);
}

/// Fits sixteen opacity bytes in row order into the first eight destination bytes. Keep these bytes
/// separate from the input. A uniform tile decodes exactly. The encoder always writes a nonzero
/// multiplier, although the decoder accepts zero. In ETC2 RGBA, place this block before the color
/// block.
pub fn encodeAlphaBlock(
    samples: *const [16]u8,
    destination: []u8,
    options: EncodeOptions,
) EncodeError!void {
    const output = try admit(samples, destination, options, scalarWorkUnits(options.effort));
    eac.fitBlock(samples, 8, options.effort, output);
}

test encodeAlphaBlock {
    const samples: [16]u8 = @splat(103);
    var encoded: [8]u8 = undefined;
    try encodeAlphaBlock(&samples, &encoded, .{});
    var alpha: [16]u8 = undefined;
    try decodeAlphaBlock(&encoded, &alpha);
    try std.testing.expectEqualSlices(u8, &samples, &alpha);
}

/// Fits sixteen unsigned bytes in row order into the first eight destination bytes. Keep these
/// bytes separate from the input. Each input byte represents a fraction of 255. The encoder rounds
/// that fraction times 2047 to the nearest integer before measuring error. A uniform tile decodes
/// to that value exactly. For unsigned RG11, encode red first and green second.
pub fn encodeR11Block(
    samples: *const [16]u8,
    destination: []u8,
    options: EncodeOptions,
) EncodeError!void {
    const output = try admit(samples, destination, options, scalarWorkUnits(options.effort));
    eac.fitBlock(samples, 11, options.effort, output);
}

test encodeR11Block {
    const samples: [16]u8 = @splat(103);
    var encoded: [8]u8 = undefined;
    try encodeR11Block(&samples, &encoded, .{});
    var red: [16]u16 = undefined;
    try decodeR11Block(&encoded, &red);
    try std.testing.expect(std.mem.allEqual(u16, &red, 827));
}

fn admit(
    source: []const u8,
    destination: []u8,
    options: EncodeOptions,
    work: u64,
) EncodeError!*[8]u8 {
    if (work > options.maximum_work_units) return error.WorkBudgetExceeded;
    if (destination.len < 8) return error.DestinationTooSmall;
    const output = destination[0..8];
    if (memory.overlaps(source, output)) return error.OverlappingStorage;
    return output;
}

const efforts = [_]Effort{ .fast, .balanced, .refined };

test "ETC1 fitting keeps exact binary splits in both orientations and ignores alpha" {
    for ([_]bool{ false, true }) |horizontal| {
        var texels: [16][4]u8 = undefined;
        for (&texels, 0..) |*texel, index| {
            const second = if (horizontal) index >= 8 else index % 4 >= 2;
            const value: u8 = if (second) 255 else 0;
            texel.* = .{ value, value, value, @intCast(index * 17) };
        }
        for (efforts) |effort| {
            var encoded: [11]u8 = @splat(0xa5);
            try encodeBlock(&texels, &encoded, .{ .effort = effort });
            var pixels: [64]u8 = undefined;
            try decodeBlock(&encoded, &pixels);
            for (texels, 0..) |texel, index| {
                try std.testing.expectEqualSlices(u8, texel[0..3], pixels[index * 4 ..][0..3]);
                try std.testing.expectEqual(255, pixels[index * 4 + 3]);
            }
            var other = texels;
            for (&other) |*texel| texel[3] = 255 - texel[3];
            var same: [8]u8 = undefined;
            try encodeBlock(&other, &same, .{ .effort = effort });
            try std.testing.expectEqualSlices(u8, &same, encoded[0..8]);
            try std.testing.expect(std.mem.allEqual(u8, encoded[8..], 0xa5));
        }
    }
}

test "EAC public writers preserve every constant at byte or eleven-bit precision" {
    for (0..256) |value| {
        const samples: [16]u8 = @splat(@intCast(value));
        for (efforts) |effort| {
            var encoded: [11]u8 = @splat(0xa5);
            try encodeAlphaBlock(&samples, &encoded, .{ .effort = effort });
            var alpha: [16]u8 = undefined;
            try decodeAlphaBlock(&encoded, &alpha);
            try std.testing.expectEqualSlices(u8, &samples, &alpha);
            try std.testing.expect(encoded[1] >> 4 != 0);
            if (value == 103) {
                const expected = [_]u8{ 0x67, 0x1d, 0x92, 0x49, 0x24, 0x92, 0x49, 0x24 };
                try std.testing.expectEqualSlices(u8, &expected, encoded[0..8]);
            }
            try encodeR11Block(&samples, &encoded, .{ .effort = effort });
            var red: [16]u16 = undefined;
            try decodeR11Block(&encoded, &red);
            const expected: u16 = @intCast((value * 2047 + 127) / 255);
            try std.testing.expect(std.mem.allEqual(u16, &red, expected));
            try std.testing.expect(std.mem.allEqual(u8, encoded[8..], 0xa5));
        }
    }
}

test "EAC alpha8 writers emit nonzero multipliers across narrow ranges" {
    for (0..256) |minimum| {
        for (1..9) |range| {
            var samples: [16]u8 = undefined;
            for (&samples, 0..) |*sample, pixel| {
                const offset = (pixel * 5 + pixel / 4) % (range + 1);
                sample.* = @intCast(@min(255, minimum + offset));
            }
            for (efforts) |effort| {
                var encoded: [13]u8 = @splat(0xa5);
                try encodeAlphaBlock(&samples, &encoded, .{ .effort = effort });
                try std.testing.expect(encoded[1] >> 4 != 0);
                try std.testing.expect(std.mem.allEqual(u8, encoded[8..], 0xa5));
            }
        }
    }
}

test "EAC alpha8 fits a varying ramp with nonzero multipliers" {
    const samples = [_]u8{
        0, 17, 34, 51, 68, 85, 102, 119, 136, 153, 170, 187, 204, 221, 238, 255,
    };
    for (efforts) |effort| {
        var encoded: [8]u8 = undefined;
        try encodeAlphaBlock(&samples, &encoded, .{ .effort = effort });
        try std.testing.expect(encoded[1] >> 4 != 0);
        var alpha: [16]u8 = undefined;
        try decodeAlphaBlock(&encoded, &alpha);
        try std.testing.expect(!std.mem.allEqual(u8, &alpha, alpha[0]));
    }
}

test "ETC and EAC wider searches retain complete tile error for mixed and narrow ranges" {
    for (0..32) |case| {
        var texels: [16][4]u8 = undefined;
        var samples: [16]u8 = undefined;
        for (&texels, &samples, 0..) |*texel, *sample, pixel| {
            for (texel, 0..) |*component, channel| {
                component.* = @truncate(case * 97 + pixel * 31 + channel * (pixel + case * 7));
            }
            sample.* = if (case < 16) @intCast(case * 13 + pixel % 5) else texel[3];
        }
        var previous: [3]u64 = @splat(std.math.maxInt(u64));
        for (efforts) |effort| {
            var encoded: [8]u8 = undefined;
            var pixels: [64]u8 = undefined;
            try encodeBlock(&texels, &encoded, .{ .effort = effort });
            try decodeBlock(&encoded, &pixels);
            var errors: [3]u64 = @splat(0);
            for (texels, 0..) |texel, pixel| {
                for (texel[0..3], pixels[pixel * 4 ..][0..3]) |a, b| errors[0] += squared(a, b);
            }
            var alpha: [16]u8 = undefined;
            try encodeAlphaBlock(&samples, &encoded, .{ .effort = effort });
            try std.testing.expect(encoded[1] >> 4 != 0);
            try decodeAlphaBlock(&encoded, &alpha);
            for (samples, alpha) |a, b| errors[1] += squared(a, b);
            var red: [16]u16 = undefined;
            try encodeR11Block(&samples, &encoded, .{ .effort = effort });
            try decodeR11Block(&encoded, &red);
            for (samples, red) |a, b| errors[2] += squared((@as(u32, a) * 2047 + 127) / 255, b);
            for (errors, previous) |current, old|
                try std.testing.expect(current <= old);
            previous = errors;
        }
    }
}

fn squared(a: u32, b: u32) u64 {
    const difference = @as(i64, a) - b;
    return @intCast(difference * difference);
}

test "ETC and EAC writers admit exact work before preserving refused and spare storage" {
    const bounds = [_][2]u64{ .{ 9216, 1280 }, .{ 25600, 4352 }, .{ 91136, 20736 } };
    for (efforts, bounds) |effort, work| {
        try std.testing.expectEqual(work[0], colorWorkUnits(effort));
        try std.testing.expectEqual(work[1], scalarWorkUnits(effort));
        var backing: [80]u8 = @splat(0xa5);
        const texels = std.mem.bytesAsValue([16][4]u8, backing[0..64]);
        const samples = backing[0..16];
        var output: [11]u8 = @splat(0x7b);
        inline for ([_]bool{ false, true }) |r11| {
            const encode = if (r11) encodeR11Block else encodeAlphaBlock;
            try std.testing.expectError(
                error.WorkBudgetExceeded,
                encode(samples, &output, .{ .effort = effort, .maximum_work_units = work[1] - 1 }),
            );
            try std.testing.expectError(
                error.DestinationTooSmall,
                encode(samples, output[0..7], .{}),
            );
            try std.testing.expectError(error.OverlappingStorage, encode(samples, &backing, .{}));
            try std.testing.expect(std.mem.allEqual(u8, &backing, 0xa5));
            try std.testing.expect(std.mem.allEqual(u8, &output, 0x7b));
            try encode(samples, &output, .{ .effort = effort, .maximum_work_units = work[1] });
            try std.testing.expect(std.mem.allEqual(u8, output[8..], 0x7b));
            @memset(&output, 0x7b);
        }
        try std.testing.expectError(
            error.WorkBudgetExceeded,
            encodeBlock(texels, &output, .{ .effort = effort, .maximum_work_units = work[0] - 1 }),
        );
        try std.testing.expectError(
            error.DestinationTooSmall,
            encodeBlock(texels, output[0..7], .{}),
        );
        try std.testing.expectError(error.OverlappingStorage, encodeBlock(texels, &backing, .{}));
        try std.testing.expect(std.mem.allEqual(u8, &backing, 0xa5));
        try std.testing.expect(std.mem.allEqual(u8, &output, 0x7b));
        try encodeBlock(texels, &output, .{ .effort = effort, .maximum_work_units = work[0] });
        try std.testing.expect(std.mem.allEqual(u8, output[8..], 0x7b));

        // Input may occupy spare destination capacity; only the written prefix must be disjoint.
        const spare_texels = std.mem.bytesAsValue([16][4]u8, backing[8..72]);
        try encodeBlock(spare_texels, &backing, .{});
        try std.testing.expect(std.mem.allEqual(u8, backing[8..], 0xa5));
    }
}

test {
    _ = etc1;
    _ = eac;
}
