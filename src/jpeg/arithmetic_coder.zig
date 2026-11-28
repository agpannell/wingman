//! T.81 Annex D's binary arithmetic coder. Contexts store a probability state and a predicted bit.
//! A decision narrows the interval and changes its context only when the interval needs rescaling.
//! The coding models choose the contexts. The coder handles byte stuffing and scan boundaries.

const std = @import("std");
const MarkerReader = @import("MarkerReader.zig");
const PictureWriter = @import("PictureWriter.zig");

pub const Context = packed struct(u8) { index: u7 = 0, most_likely: bool = false };

const Transition = packed struct(u32) {
    minority_width: u16,
    after_majority: Context,
    after_minority: Context,
};

fn transition(width: u16, minority: u7, majority: u7, flip: bool) Transition {
    return .{
        .minority_width = width,
        .after_majority = .{ .index = majority },
        .after_minority = .{ .index = minority, .most_likely = flip },
    };
}

/// A fixed decision still partitions the interval, but never adapts its estimate or prediction.
pub const fixed_context: Context = .{ .index = 113 };

// The 113 adaptive states are transcribed from T.81 Table D.3 in index order. The final row is the
// non-adapting estimate used for AC signs and progressive DC refinements.
const transitions = [_]Transition{
    transition(0x5a1d, 1, 1, true),
    transition(0x2586, 14, 2, false),
    transition(0x1114, 16, 3, false),
    transition(0x080b, 18, 4, false),
    transition(0x03d8, 20, 5, false),
    transition(0x01da, 23, 6, false),
    transition(0x00e5, 25, 7, false),
    transition(0x006f, 28, 8, false),
    transition(0x0036, 30, 9, false),
    transition(0x001a, 33, 10, false),
    transition(0x000d, 35, 11, false),
    transition(0x0006, 9, 12, false),
    transition(0x0003, 10, 13, false),
    transition(0x0001, 12, 13, false),
    transition(0x5a7f, 15, 15, true),
    transition(0x3f25, 36, 16, false),
    transition(0x2cf2, 38, 17, false),
    transition(0x207c, 39, 18, false),
    transition(0x17b9, 40, 19, false),
    transition(0x1182, 42, 20, false),
    transition(0x0cef, 43, 21, false),
    transition(0x09a1, 45, 22, false),
    transition(0x072f, 46, 23, false),
    transition(0x055c, 48, 24, false),
    transition(0x0406, 49, 25, false),
    transition(0x0303, 51, 26, false),
    transition(0x0240, 52, 27, false),
    transition(0x01b1, 54, 28, false),
    transition(0x0144, 56, 29, false),
    transition(0x00f5, 57, 30, false),
    transition(0x00b7, 59, 31, false),
    transition(0x008a, 60, 32, false),
    transition(0x0068, 62, 33, false),
    transition(0x004e, 63, 34, false),
    transition(0x003b, 32, 35, false),
    transition(0x002c, 33, 9, false),
    transition(0x5ae1, 37, 37, true),
    transition(0x484c, 64, 38, false),
    transition(0x3a0d, 65, 39, false),
    transition(0x2ef1, 67, 40, false),
    transition(0x261f, 68, 41, false),
    transition(0x1f33, 69, 42, false),
    transition(0x19a8, 70, 43, false),
    transition(0x1518, 72, 44, false),
    transition(0x1177, 73, 45, false),
    transition(0x0e74, 74, 46, false),
    transition(0x0bfb, 75, 47, false),
    transition(0x09f8, 77, 48, false),
    transition(0x0861, 78, 49, false),
    transition(0x0706, 79, 50, false),
    transition(0x05cd, 48, 51, false),
    transition(0x04de, 50, 52, false),
    transition(0x040f, 50, 53, false),
    transition(0x0363, 51, 54, false),
    transition(0x02d4, 52, 55, false),
    transition(0x025c, 53, 56, false),
    transition(0x01f8, 54, 57, false),
    transition(0x01a4, 55, 58, false),
    transition(0x0160, 56, 59, false),
    transition(0x0125, 57, 60, false),
    transition(0x00f6, 58, 61, false),
    transition(0x00cb, 59, 62, false),
    transition(0x00ab, 61, 63, false),
    transition(0x008f, 61, 32, false),
    transition(0x5b12, 65, 65, true),
    transition(0x4d04, 80, 66, false),
    transition(0x412c, 81, 67, false),
    transition(0x37d8, 82, 68, false),
    transition(0x2fe8, 83, 69, false),
    transition(0x293c, 84, 70, false),
    transition(0x2379, 86, 71, false),
    transition(0x1edf, 87, 72, false),
    transition(0x1aa9, 87, 73, false),
    transition(0x174e, 72, 74, false),
    transition(0x1424, 72, 75, false),
    transition(0x119c, 74, 76, false),
    transition(0x0f6b, 74, 77, false),
    transition(0x0d51, 75, 78, false),
    transition(0x0bb6, 77, 79, false),
    transition(0x0a40, 77, 48, false),
    transition(0x5832, 80, 81, true),
    transition(0x4d1c, 88, 82, false),
    transition(0x438e, 89, 83, false),
    transition(0x3bdd, 90, 84, false),
    transition(0x34ee, 91, 85, false),
    transition(0x2eae, 92, 86, false),
    transition(0x299a, 93, 87, false),
    transition(0x2516, 86, 71, false),
    transition(0x5570, 88, 89, true),
    transition(0x4ca9, 95, 90, false),
    transition(0x44d9, 96, 91, false),
    transition(0x3e22, 97, 92, false),
    transition(0x3824, 99, 93, false),
    transition(0x32b4, 99, 94, false),
    transition(0x2e17, 93, 86, false),
    transition(0x56a8, 95, 96, true),
    transition(0x4f46, 101, 97, false),
    transition(0x47e5, 102, 98, false),
    transition(0x41cf, 103, 99, false),
    transition(0x3c3d, 104, 100, false),
    transition(0x375e, 99, 93, false),
    transition(0x5231, 105, 102, false),
    transition(0x4c0f, 106, 103, false),
    transition(0x4639, 107, 104, false),
    transition(0x415e, 103, 99, false),
    transition(0x5627, 105, 106, true),
    transition(0x50e7, 108, 107, false),
    transition(0x4b85, 109, 103, false),
    transition(0x5597, 110, 109, false),
    transition(0x504f, 111, 107, false),
    transition(0x5a10, 110, 111, true),
    transition(0x5522, 112, 109, false),
    transition(0x59eb, 112, 111, true),
    transition(0x5a1d, 113, 113, false),
};

const normalized = 0x8000;
const initial_width = 0x10000;

inline fn adapt(context: *Context, next: Transition, minority: bool) void {
    const update = if (minority) next.after_minority else next.after_majority;
    context.* = .{
        .index = update.index,
        .most_likely = context.most_likely != update.most_likely,
    };
}

pub const Decoder = struct {
    bytes: []const u8,
    offset: usize,
    state: *State,

    pub const Error = MarkerReader.MarkerCodeError;

    pub const State = struct {
        width: u32 = initial_width,
        code: u32 = 0,
        bits_left: u4 = 0,
        initialized: bool = false,
    };

    pub fn decision(self: *Decoder, context: *Context) Error!bool {
        const state = self.state;
        if (!state.initialized) {
            const high: u32 = try self.nextByte();
            const low: u32 = try self.nextByte();
            state.code = (high << 24) | (low << 16);
            state.initialized = true;
        }
        if (state.width < normalized) try self.rescale();

        const next = transitions[context.index];
        const majority = state.width - next.minority_width;
        const upper = state.code >> 16 >= majority;
        if (upper) state.code -= majority << 16;
        state.width = if (upper) next.minority_width else majority;

        // Conditional exchange gives the predicted decision the wider half of the partition.
        const minority = upper != (majority < next.minority_width);
        const value = context.most_likely != minority;
        if (state.width < normalized) adapt(context, next, minority);
        return value;
    }

    fn rescale(self: *Decoder) Error!void {
        const state = self.state;
        var needed: u5 = @intCast(@clz(state.width) - 16);
        while (needed != 0) {
            if (state.bits_left == 0) {
                state.code |= @as(u32, try self.nextByte()) << 8;
                state.bits_left = 8;
            }
            const shift: u4 = @intCast(@min(needed, state.bits_left));
            state.code <<= shift;
            state.width <<= shift;
            state.bits_left -= shift;
            needed -= shift;
        }
    }

    fn nextByte(self: *Decoder) Error!u8 {
        const available = self.bytes[self.offset..];
        if (available.len == 0) return error.TruncatedJpeg;
        if (available[0] != 0xff) {
            self.offset += 1;
            return available[0];
        }
        if (available.len < 2) return error.TruncatedJpeg;
        if (available[1] != 0) {
            // The marker supplies an implicit zero tail. Its prefix stays available to the scan.
            return 0;
        }
        self.offset += 2;
        return 0xff;
    }

    /// A producer may retain final zero bytes. Leave any marker or unexpected data untouched.
    pub fn skipFinalZeros(self: *Decoder) void {
        while (self.offset < self.bytes.len and self.bytes[self.offset] == 0) self.offset += 1;
    }

    pub fn restart(self: *Decoder, index: u3) Error!void {
        self.skipFinalZeros();
        const marker = try MarkerReader.readMarkerCode(self.bytes, self.offset);
        if (marker.marker != 0xd0 + @as(u8, index)) return error.InvalidJpeg;
        self.offset = marker.end;
        self.state.* = .{};
    }

    pub fn scanEnd(self: *Decoder) Error!usize {
        self.skipFinalZeros();
        const code = try MarkerReader.readMarkerCode(self.bytes, self.offset);
        const marker: MarkerReader.Marker = @fromBackingInt(code.marker);
        if (code.marker == 0 or marker.isRestart() or marker == .temporary)
            return error.InvalidJpeg;
        return self.offset;
    }
};

pub const RestartInterval = struct {
    decoder: Decoder.State = .{},
    remaining: u16,
    index: u3 = 0,

    pub fn needsMarker(self: RestartInterval, length: u16) bool {
        return length != 0 and self.remaining == 0;
    }

    /// Returns true at the first MCU after an accepted restart marker.
    pub fn beginMcu(self: *RestartInterval, reader: *Decoder, length: u16) Decoder.Error!bool {
        if (length == 0) return false;
        const restarted = self.remaining == 0;
        if (restarted) {
            try reader.restart(self.index);
            self.index +%= 1;
            self.remaining = length;
        }
        self.remaining -= 1;
        return restarted;
    }
};

pub const Encoder = struct {
    writer: *PictureWriter,
    width: u32 = initial_width,
    code: u32 = 0,
    until_byte: u4 = 11,
    delayed_byte: ?u8 = null,
    delayed_ff: usize = 0,
    final_zeroes: usize = 0,

    pub inline fn decision(
        self: *Encoder,
        context: *Context,
        value: bool,
    ) PictureWriter.Error!void {
        const next = transitions[context.index];
        const majority = self.width - next.minority_width;
        const minority = value != context.most_likely;
        const upper = minority != (majority < next.minority_width);
        if (upper) self.code += majority;
        self.width = if (upper) next.minority_width else majority;
        if (self.width >= normalized) return;

        adapt(context, next, minority);
        const shift: u4 = @intCast(@clz(self.width) - 16);
        self.width <<= shift;
        if (shift < self.until_byte) {
            self.code <<= shift;
            self.until_byte -= shift;
            return;
        }
        try self.emitShift(shift);
    }

    noinline fn emitShift(self: *Encoder, shift_count: u4) PictureWriter.Error!void {
        var needed = shift_count;
        while (needed != 0) {
            const shift = @min(needed, self.until_byte);
            self.code <<= shift;
            self.until_byte -= shift;
            needed -= shift;
            if (self.until_byte == 0) {
                try self.releaseByte();
                self.until_byte = 8;
            }
        }
    }

    fn releaseByte(self: *Encoder) PictureWriter.Error!void {
        const candidate = self.code >> 19;
        self.code &= 0x7ffff;
        if (candidate == 0xff) {
            // A subsequent carry can turn this entire suffix into zeroes.
            self.delayed_ff = try addCount(self.delayed_ff, 1);
            return;
        }
        try self.resolveSuffix(candidate > 0xff);
        self.delayed_byte = @truncate(candidate);
    }

    fn resolveSuffix(self: *Encoder, carry: bool) PictureWriter.Error!void {
        if (self.delayed_byte) |byte| try self.writeResolved(byte + @as(u8, @intFromBool(carry)));
        if (carry) {
            self.final_zeroes = try addCount(self.final_zeroes, self.delayed_ff);
        } else {
            for (0..self.delayed_ff) |_|
                try self.writeResolved(0xff);
        }
        self.delayed_ff = 0;
    }

    fn writeResolved(self: *Encoder, byte: u8) PictureWriter.Error!void {
        if (byte == 0) {
            self.final_zeroes = try addCount(self.final_zeroes, 1);
            return;
        }
        for (0..self.final_zeroes) |_|
            try self.writer.byte(0);
        self.final_zeroes = 0;
        try self.writer.entropyByte(byte);
    }

    fn addCount(count: usize, extra: usize) PictureWriter.Error!usize {
        return std.math.add(usize, count, extra) catch error.OutputBudgetExceeded;
    }

    /// Selects an in-range code with a zero suffix, then discards unneeded final zero bytes.
    pub fn finish(self: *Encoder) PictureWriter.Error!void {
        const boundary = (self.code + self.width - 1) & ~@as(u32, 0xffff);
        self.code = if (boundary < self.code) boundary + normalized else boundary;
        self.code <<= self.until_byte;
        try self.releaseByte();
        self.code <<= 8;
        try self.releaseByte();
        try self.resolveSuffix(false);
    }

    pub fn restart(self: *Encoder, index: u3) PictureWriter.Error!void {
        try self.finish();
        try self.writer.marker(0xd0 + @as(u8, index));
        self.* = .{ .writer = self.writer };
    }
};

test "fixed decision interval can terminate with no bytes or a single byte" {
    const testing = std.testing;
    var wire: [32]u8 = undefined;
    var writer = PictureWriter.fixed(&wire);
    var encoder: Encoder = .{ .writer = &writer };
    var fixed = fixed_context;
    try encoder.decision(&fixed, false);
    try encoder.restart(0);
    try testing.expectEqualSlices(u8, &.{ 0xff, 0xd0 }, wire[0..writer.size]);
    try encoder.decision(&fixed, true);
    try encoder.finish();
    try writer.marker(0xd9);
    // 0xc000 is the shortest binary fraction in the final interval [0xa5e3, 0x10000).
    try testing.expectEqualSlices(u8, &.{ 0xff, 0xd0, 0xc0, 0xff, 0xd9 }, wire[0..writer.size]);

    var state: Decoder.State = .{};
    var decoder: Decoder = .{ .bytes = wire[0..writer.size], .offset = 0, .state = &state };
    try testing.expect(!try decoder.decision(&fixed));
    try decoder.restart(0);
    try testing.expect(try decoder.decision(&fixed));
    try testing.expectEqual(3, try decoder.scanEnd());
    try testing.expectEqual(fixed_context, fixed);
}

test "adaptive decisions replay across carries and restarts" {
    const testing = std.testing;
    var wire: [4096]u8 = undefined;
    var writer = PictureWriter.fixed(&wire);
    var encoder: Encoder = .{ .writer = &writer };
    var prng = std.Random.DefaultPrng.init(0x81);
    const random = prng.random();
    var values: [3][4096]bool = undefined;
    for (&values, 0..) |*interval, i| {
        var bins: [7]Context = @splat(.{});
        for (interval, 0..) |*value, index| {
            value.* = random.int(u3) < index % bins.len;
            try encoder.decision(&bins[index % bins.len], value.*);
        }
        if (i < values.len - 1) try encoder.restart(@intCast(i));
    }
    try encoder.finish();
    try writer.marker(0xd9);

    var state: Decoder.State = .{};
    var decoder: Decoder = .{ .bytes = wire[0..writer.size], .offset = 0, .state = &state };
    for (&values, 0..) |interval, i| {
        var bins: [7]Context = @splat(.{});
        for (interval, 0..) |value, index|
            try testing.expectEqual(value, try decoder.decision(&bins[index % bins.len]));
        if (i < values.len - 1) try decoder.restart(@intCast(i));
    }
    try testing.expectEqual(writer.size - 2, try decoder.scanEnd());
}
