//! Read a complete RIFF/WAVE or RF64 file and write mono or stereo PCM16 WAVE files. A frame
//! contains one sample per channel. Decoding returns interleaved f32 samples in file order,
//! preserving the sample rate and optional speaker mask.
//!
//! Start with [decodeAlloc](#wingman.wav.decodeAlloc) for independently owned audio. To reuse your
//! buffers, call [decodeRequirements](#wingman.wav.decodeRequirements) and
//! [decodeInto](#wingman.wav.decodeInto). Use [Container](#wingman.wav.Container) to inspect chunks
//! without converting samples.
//!
//! Integer PCM, G.711 and four-bit Microsoft and IMA/DVI ADPCM decode to normalized samples. Finite
//! binary32 values can exceed that range. Integer PCM with more than 25 meaningful bits can round
//! according to the target and executing thread's floating-point environment. Parallel workers can
//! have different rounding modes.
//!
//! Keep the complete file unchanged while decoding. Top-level data chunks can precede the format
//! and must each contain whole frames or ADPCM blocks. The ADPCM fact count limits output while
//! every block is checked. RIFX, Wave64, BW64 and audio inside LIST/wavl are outside this reader's
//! scope.
//!
//! Use [encodePcm16Into](#wingman.wav.encodePcm16Into) for a byte buffer or
//! [writePcm16](#wingman.wav.writePcm16) for a writer. Both take normalized f32 samples and store
//! signed 16-bit integers in an ordinary RIFF file.

const std = @import("std");
const spans = @import("common/byte_ranges.zig");
const builtin = @import("builtin");
const riff = @import("riff.zig");
const lpcm = @import("lpcm.zig");
const allocation = @import("common/allocation.zig");
const sample_decode = @import("wav/sample_decode.zig");
const testing = std.testing;
const fixtures = @import("wav/fixtures.zig");

pub const Container = @import("wav/Container.zig");
pub const Format = @import("wav/Format.zig");
pub const Audio = @import("wav/Audio.zig");
pub const Channels = Format.Channels;
pub const DecodeWorker = sample_decode.DecodeWorker;
pub const ParallelOptions = sample_decode.ParallelOptions;

/// Invalid or unsupported WAVE data, a size overflow, or insufficient or overlapping directory
/// storage.
pub const DecodeRequirementsError = Container.Iterator.InitError || Format.Error || Format
    .CountError;

/// Complete-file decoding also rejects invalid sample values and insufficient sample capacity.
pub const DecodeError = DecodeRequirementsError || error{ InvalidSamples, DestinationTooSmall };

/// An invalid or unsupported file, bad sample, size overflow, allocation failure or overlapping
/// storage. The decoder releases partial allocations before returning.
pub const DecodeAllocError = Format.Error || DecodeWorker.Error || std.mem.Allocator.Error || error{
    OverlappingStorage,
};

/// Caller-buffer decoding can also be canceled. Discard the requested output on error.
pub const ParallelDecodeError = DecodeError || std.Io.Cancelable;

/// Allocating parallel decode adds cancellation to the allocating decoder's errors.
pub const ParallelDecodeAllocError = DecodeAllocError || std.Io.Cancelable;

/// Invalid rate/layout/samples or unrepresentable PCM16 RIFF output.
pub const EncodeRequirementsError = error{
    InvalidSamples,
    SizeOverflow,
    InvalidRate,
    UnsupportedWave,
};

/// Caller-buffer encoding also rejects insufficient or aliased output.
pub const EncodeError = EncodeRequirementsError || error{ DestinationTooSmall, OverlappingStorage };

/// Storage needed to decode the file. Use samples to size an f32 slice and sample_bytes for a byte
/// budget. The decoder still needs to check sample values and predictor state. Microsoft ADPCM
/// coefficients in format borrow the file bytes.
pub const DecodeRequirements = struct {
    /// Codec and file metadata. Microsoft coefficients still borrow the file.
    format: Format,
    /// Decoded frames after applying any ADPCM fact prefix.
    frames: usize,
    /// Interleaved sample values, equal to frames times the channel count.
    samples: usize,
    /// Bytes occupied by the f32 samples, excluding any alignment padding.
    sample_bytes: usize,
    /// RF64 index entries required for each active container pass.
    directory_entries: usize,
};

/// Calculates output size across all data chunks, including any ADPCM frame limit. First call
/// [Container.parse](#wingman.wav.Container.parse) and reserve
/// [scratchCount](#wingman.wav.Container.scratchCount) directory entries. Pass an empty slice for
/// ordinary RIFF.
///
/// Use the samples field for the length of your f32 destination. Each stereo frame takes two sample
/// slots. Sizing checks the file layout. Decoding can still fail on a nonfinite sample or an
/// invalid ADPCM block.
///
/// Only this pass may use the entries during the call. You can reuse them immediately afterward.
/// The result can borrow Microsoft ADPCM coefficients from the file.
pub fn decodeRequirements(
    source: []const u8,
    directory_index: []Container.Iterator.IndexEntry,
) DecodeRequirementsError!DecodeRequirements {
    const view = try Container.parse(source);
    var chunks = try view.iterator(directory_index);
    return inspectDataChunks(&chunks, null);
}

/// Returns an [Audio](#wingman.wav.Audio) independent of the file. Call
/// [deinit](#wingman.wav.Audio.deinit) once with the same allocator after using the samples. The
/// decoder releases temporary storage on every exit and partial results on failure. Zero frames
/// need no sample storage.
///
/// Data chunks are decoded in file order. Unknown padded chunks are skipped. Duplicate format
/// chunks and bytes after the container are rejected.
pub fn decodeAlloc(allocator: std.mem.Allocator, source: []const u8) DecodeAllocError!Audio {
    return decodeOwned(false, allocator, undefined, source, &.{}, .{});
}

test decodeAlloc {
    var bytes: [56]u8 = undefined;
    const source: Audio.View = .{
        .sample_rate = 48000,
        .channels = .stereo,
        .samples = &.{ -1, 1, -0.5, 0.5, 0, 0.25 },
    };
    const encoded = try encodePcm16Into(source, &bytes);
    var audio = try decodeAlloc(testing.allocator, encoded);
    defer audio.deinit(testing.allocator);
    try testing.expectEqual(48000, audio.sample_rate);
    try testing.expectEqual(3, audio.samples.len / @as(usize, @backingInt(audio.channels)));
}

/// Decodes without allocating. The returned [Audio.View](#wingman.wav.Audio.View) borrows only the
/// samples written at the start of the destination. You can reuse the file and directory storage
/// after return.
///
/// See [decodeRequirements](#wingman.wav.decodeRequirements) for buffer sizes. Keep the entire
/// destination, used directory entries and file bytes disjoint. Capacity and overlap errors leave
/// samples unchanged. Discard the requested output on a content error because some samples may
/// already have been written.
pub fn decodeInto(
    source: []const u8,
    destination: []f32,
    directory_index: []Container.Iterator.IndexEntry,
) DecodeError!Audio.View {
    const view = try Container.parse(source);
    try admitStorage(view, destination, directory_index, &.{});
    var chunks = try view.iterator(directory_index);
    var single_data: SingleData = .{};
    const requirements = try inspectDataChunks(
        &chunks,
        if (view.rf64 == null) &single_data else null,
    );
    if (destination.len < requirements.samples) return error.DestinationTooSmall;
    const output = destination[0..requirements.samples];
    if (single_data.admitted) {
        const data = single_data.bytes.?;
        if (data.len != 0) {
            try @call(.never_inline, sample_decode.convert, .{ requirements.format, data, output });
        }
    } else {
        chunks.restart();
        try decodeDataChunks(false, undefined, &chunks, requirements.format, output, &.{}, .{});
    }
    return audioView(requirements.format, output);
}

test decodeInto {
    var encoded: [48]u8 = undefined;
    const source: Audio.View = .{
        .sample_rate = 8000,
        .channels = .mono,
        .samples = &.{ -1, 0.5 },
    };
    const bytes = try encodePcm16Into(source, &encoded);
    const container_view = try Container.parse(bytes);
    // Ordinary RIFF has no RF64 directory, so this example needs no index entries.
    try testing.expectEqual(0, container_view.scratchCount());
    const required = try decodeRequirements(bytes, &.{});
    var samples: [2]f32 = undefined;
    const audio = try decodeInto(bytes, &samples, &.{});
    try testing.expectEqual(required.samples, audio.samples.len);
    try testing.expectEqualSlices(f32, source.samples, audio.samples);
}

/// Returns owned audio like [decodeAlloc](#wingman.wav.decodeAlloc). Keep the worker array separate
/// from the file. Its length limits participation including the caller. The provider can run jobs
/// inline and controls its scheduling allocations.
///
/// All jobs finish before return, even on cancellation. The decoder releases partial results on
/// failure. Wide integer rounding can vary between workers.
pub fn decodeParallelAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    source: []const u8,
    workers: []DecodeWorker,
    options: ParallelOptions,
) ParallelDecodeAllocError!Audio {
    if (spans.overlaps(source, std.mem.sliceAsBytes(workers))) return error.OverlappingStorage;
    return decodeOwned(true, allocator, io, source, workers, options);
}

test decodeParallelAlloc {
    if (builtin.single_threaded) return error.SkipZigTest;
    const allocator = testing.allocator;
    var provider = std.Io.Threaded.init(allocator, .{ .async_limit = .limited(3) });
    defer provider.deinit();
    var bytes: [56]u8 = undefined;
    const source: Audio.View = .{
        .sample_rate = 48000,
        .channels = .stereo,
        .samples = &.{ -1, 1, -0.5, 0.5, 0, 0.25 },
    };
    const encoded = try encodePcm16Into(source, &bytes);
    var workers: [4]DecodeWorker = undefined;
    var audio = try decodeParallelAlloc(allocator, provider.io(), encoded, &workers, .{});
    defer audio.deinit(allocator);
    try testing.expectEqual(6, audio.samples.len);
}

/// Returns a view of caller samples like [decodeInto](#wingman.wav.decodeInto). Keep the file,
/// entire sample buffer, used directory entries and entire worker array pairwise disjoint. Wingman
/// allocates nothing. The provider can run jobs inline and controls its own scheduling allocations.
///
/// Every job finishes before return. On error or cancellation discard the requested output even if
/// some jobs completed. Wide integer rounding can vary between workers.
pub fn decodeParallelInto(
    io: std.Io,
    source: []const u8,
    destination: []f32,
    directory_index: []Container.Iterator.IndexEntry,
    workers: []DecodeWorker,
    options: ParallelOptions,
) ParallelDecodeError!Audio.View {
    const view = try Container.parse(source);
    try admitStorage(view, destination, directory_index, workers);
    var chunks = try view.iterator(directory_index);
    const requirements = try inspectDataChunks(&chunks, null);
    if (destination.len < requirements.samples) return error.DestinationTooSmall;
    const output = destination[0..requirements.samples];
    chunks.restart();
    try decodeDataChunks(true, io, &chunks, requirements.format, output, workers, options);
    return audioView(requirements.format, output);
}

fn audioView(info: Format, samples: []const f32) Audio.View {
    return .{
        .sample_rate = info.sample_rate,
        .channels = info.channels(),
        .samples = samples,
        .channel_mask = info.channel_mask,
    };
}

fn admitStorage(
    view: Container,
    destination: []f32,
    directory_index: []Container.Iterator.IndexEntry,
    workers: []DecodeWorker,
) Container.Iterator.InitError!void {
    const entries = view.scratchCount();
    if (directory_index.len < entries) return error.InsufficientScratch;
    const index_bytes = std.mem.sliceAsBytes(directory_index[0..entries]);
    const samples = std.mem.sliceAsBytes(destination);
    const work = std.mem.sliceAsBytes(workers);
    if (spans.overlaps(
        view.source,
        samples,
    ) or spans.overlaps(
        view.source,
        index_bytes,
    ) or spans.overlaps(
        view.source,
        work,
    ) or spans.overlaps(
        samples,
        index_bytes,
    ) or spans.overlaps(
        samples,
        work,
    ) or spans.overlaps(index_bytes, work)) return error.OverlappingStorage;
}

fn decodeOwned(
    comptime scheduled: bool,
    allocator: std.mem.Allocator,
    io: std.Io,
    source: []const u8,
    workers: []DecodeWorker,
    options: ParallelOptions,
) (if (scheduled) ParallelDecodeAllocError else DecodeAllocError)!Audio {
    const view = try Container.parse(source);
    const requirements = blk: {
        const index = try allocator.alloc(Container.Iterator.IndexEntry, view.scratchCount());
        defer allocator.free(index);
        var chunks = view.iterator(index) catch |err| switch (err) {
            error.InsufficientScratch => unreachable, // The allocator supplied the exact count.
            error.OverlappingStorage => return error.OverlappingStorage,
        };
        break :blk try inspectDataChunks(&chunks, null);
    };
    const owner = try allocation.AlignedAllocation(
        f32,
    ).initStorage(allocator, requirements.samples);
    errdefer allocator.free(owner.storage);
    // Retire inspection scratch before samples exist, then reacquire conversion scratch above them.
    // This order lets a tail-reclaiming allocator free both the index and all sample padding.
    const index = try allocator.alloc(Container.Iterator.IndexEntry, view.scratchCount());
    defer allocator.free(index);
    var chunks = view.iterator(index) catch |err| switch (err) {
        error.InsufficientScratch => unreachable, // The allocator supplied the exact count.
        error.OverlappingStorage => return error.OverlappingStorage,
    };
    try decodeDataChunks(
        scheduled,
        io,
        &chunks,
        requirements.format,
        owner.samples,
        workers,
        options,
    );
    return .{
        .sample_rate = requirements.format.sample_rate,
        .channels = requirements.format.channels(),
        .samples = owner.samples,
        .allocation = owner.storage,
        .channel_mask = requirements.format.channel_mask,
    };
}

// Retains one caller-buffer RIFF data span until its format and geometry are admitted.
const SingleData = struct {
    bytes: ?[]const u8 = null,
    multiple: bool = false,
    admitted: bool = false,
};

fn inspectDataChunks(
    chunks: *Container.Iterator,
    single_data: ?*SingleData,
) (Format.Error || Format.CountError)!DecodeRequirements {
    const view = chunks.container;
    var format_bytes: ?[]const u8 = null;
    var fact_frames: ?u32 = null;
    var saw_data = false;
    while (try chunks.next()) |chunk| {
        if (std.mem.eql(u8, chunk.id, "fmt ")) {
            if (format_bytes != null) return error.UnsupportedWave;
            format_bytes = chunk.data;
        } else if (std.mem.eql(u8, chunk.id, "data")) {
            if (single_data) |single| {
                if (saw_data) {
                    single.multiple = true;
                } else {
                    single.bytes = chunk.data;
                }
            }
            saw_data = true;
        } else if (std.mem.eql(u8, chunk.id, "fact")) {
            if (fact_frames != null or chunk.data.len < 4) return error.InvalidWave;
            fact_frames = std.mem.readInt(u32, chunk.data[0..4], .little);
        }
    }
    const info = try Format.parse(format_bytes orelse return error.InvalidWave);
    if (!saw_data) return error.InvalidWave;
    const complete = complete: {
        if (single_data) |single| {
            if (!single.multiple and info.encoding == .g711) {
                const data = single.bytes.?;
                // G.711 stores one byte per sample; first admit complete channel frames.
                _ = try info.frameCount(data.len);
                single.admitted = true;
                break :complete data.len;
            }
        }
        chunks.restart();
        break :complete try countDataSamples(chunks, info);
    };
    const count: usize = blk: {
        if (info.encoding != .adpcm) break :blk complete;
        const fact = fact_frames orelse break :blk complete;
        const frames: u64 = if (fact == std.math.maxInt(
            u32,
        ) and view.rf64 != null) view.rf64.?.frame_count else fact;
        const channels: usize = @backingInt(info.channels());
        if (frames > complete / channels) return error.InvalidWave;
        break :blk @as(usize, @intCast(frames)) * channels;
    };
    const bytes = std.math.mul(usize, count, @sizeOf(f32)) catch return error.SizeOverflow;
    return .{
        .format = info,
        .frames = count / @as(usize, @backingInt(info.channels())),
        .samples = count,
        .sample_bytes = bytes,
        .directory_entries = view.scratchCount(),
    };
}

fn countDataSamples(chunks: *Container.Iterator, info: Format) Format.CountError!usize {
    var count: usize = 0;
    while (try chunks.next()) |chunk| {
        if (std.mem.eql(u8, chunk.id, "data")) {
            const frames = try info.frameCount(chunk.data.len);
            const samples = std.math.mul(
                usize,
                frames,
                @backingInt(info.channels()),
            ) catch return error.SizeOverflow;
            count = std.math.add(usize, count, samples) catch return error.SizeOverflow;
        }
    }
    return count;
}

fn decodeDataChunks(
    comptime scheduled: bool,
    io: std.Io,
    chunks: *Container.Iterator,
    info: Format,
    samples: []f32,
    workers: []DecodeWorker,
    options: ParallelOptions,
) (if (scheduled) sample_decode.ParallelError else DecodeWorker.Error)!void {
    var offset: usize = 0;
    while (try chunks.next()) |chunk| {
        if (std.mem.eql(u8, chunk.id, "data")) {
            if (chunk.data.len == 0) continue;
            const frames = try info.frameCount(chunk.data.len);
            const count = std.math.mul(
                usize,
                frames,
                @backingInt(info.channels()),
            ) catch return error.SizeOverflow;
            const complete_end = std.math.add(usize, offset, count) catch return error.SizeOverflow;
            const end = @min(complete_end, samples.len);
            // Keep complete conversion independent from container-directory register state. Even an
            // empty retained prefix must validate every omitted ADPCM block.
            if (scheduled) {
                try @call(
                    .never_inline,
                    sample_decode.convertParallel,
                    .{ io, info, chunk.data, samples[offset..end], workers, options },
                );
            } else {
                try @call(
                    .never_inline,
                    sample_decode.convert,
                    .{ info, chunk.data, samples[offset..end] },
                );
            }
            offset = end;
        }
    }
    if (offset != samples.len) return error.InvalidWave;
}

/// Returns the total file size in bytes, including the 44-byte header. Checks the nonzero sample
/// rate, whole mono or stereo frames, RIFF size and byte rate limits, and every sample. Supply
/// finite values from -1 through +1.
pub fn encodePcm16Requirements(source: Audio.View) EncodeRequirementsError!usize {
    const channels: u32 = @backingInt(source.channels);
    if (source.sample_rate == 0) return error.InvalidRate;
    if (channels == 0) return error.InvalidSamples;
    if (channels > 2) return error.UnsupportedWave;
    if (source.samples.len % channels != 0) return error.InvalidSamples;
    if (source.samples.len > (std.math.maxInt(u32) - 36) / 2) return error.SizeOverflow;
    _ = std.math.mul(u32, source.sample_rate, channels * 2) catch return error.InvalidRate;
    lpcm.validate(source.samples, .{ .encoding = .signed16 }) catch |err| switch (err) {
        error.InvalidFormat => unreachable,
        error.InvalidSamples, error.SizeOverflow => |e| return e,
    };
    return std.math.add(usize, 44, source.samples.len * 2) catch error.SizeOverflow;
}

/// Writes a complete mono or stereo PCM16 RIFF file after checking all input. Keep samples separate
/// from writer storage. Invalid input leaves the writer unchanged. A writer failure can leave some
/// bytes buffered or sent. Flush it yourself.
///
/// Samples scale by 32768 with halfway cases rounded away from zero and no dither. The endpoints
/// become -32768 and 32767. Speaker masks are omitted.
pub fn writePcm16(
    source: Audio.View,
    writer: *std.Io.Writer,
) (EncodeRequirementsError || std.Io.Writer.Error)!void {
    const bytes = try encodePcm16Requirements(source);
    try writePcm16Admitted(source, bytes, writer);
}

test writePcm16 {
    const source: Audio.View = .{
        .sample_rate = 8000,
        .channels = .mono,
        .samples = &.{ -1, 0.5 },
    };
    var bytes: [48]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try writePcm16(source, &writer);
    try testing.expectEqual(48, writer.buffered().len);
    try testing.expectEqualSlices(u8, &.{ 0, 128, 0, 64 }, writer.buffered()[44..]);
}

/// Writes a complete file using the same conversion as [writePcm16](#wingman.wav.writePcm16). The
/// returned slice borrows the bytes filled at the start of the destination. Use
/// [encodePcm16Requirements](#wingman.wav.encodePcm16Requirements) to size it.
///
/// Checks input, capacity and then overlap between samples and the bytes to write. Any error leaves
/// the whole destination unchanged. Spare bytes stay untouched.
pub fn encodePcm16Into(source: Audio.View, destination: []u8) EncodeError![]u8 {
    const bytes = try encodePcm16Requirements(source);
    if (destination.len < bytes) return error.DestinationTooSmall;
    const output = destination[0..bytes];
    if (spans.overlaps(
        std.mem.sliceAsBytes(source.samples),
        output,
    )) return error.OverlappingStorage;
    var writer = std.Io.Writer.fixed(output);
    writePcm16Admitted(source, bytes, &writer) catch unreachable;
    return output;
}

test encodePcm16Into {
    var bytes: [48]u8 = undefined;
    const audio: Audio.View = .{ .sample_rate = 8000, .channels = .mono, .samples = &.{ -1, 1 } };
    const encoded = try encodePcm16Into(audio, &bytes);
    var decoded = try decodeAlloc(testing.allocator, encoded);
    defer decoded.deinit(testing.allocator);
    try testing.expectEqualSlices(f32, &.{ -1, 32767.0 / 32768.0 }, decoded.samples);
}

fn writePcm16Admitted(
    source: Audio.View,
    bytes: usize,
    writer: *std.Io.Writer,
) riff.WriteError!void {
    const channels: u32 = @backingInt(source.channels);
    try riff.writeHeader("WAVE".*, bytes - 12, writer, .{});
    try riff.writeChunkHeader("fmt ".*, 16, writer, .{});
    try writer.writeInt(u16, 1, .little);
    try writer.writeInt(u16, @intCast(channels), .little);
    try writer.writeInt(u32, source.sample_rate, .little);
    try writer.writeInt(u32, source.sample_rate * channels * 2, .little);
    try writer.writeInt(u16, @intCast(channels * 2), .little);
    try writer.writeInt(u16, 16, .little);
    try riff.writeChunkHeader("data".*, source.samples.len * 2, writer, .{});
    lpcm.writeAll(source.samples, writer, .{ .encoding = .signed16 }) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
        else => unreachable,
    };
}

test {
    _ = Container;
    _ = Format;
    _ = Audio;
    _ = sample_decode;
}

fn testParallelDecode(allocator: std.mem.Allocator, source: []const u8) !Audio {
    var provider: TestIo = .{};
    var workers: [4]DecodeWorker = undefined;
    defer std.debug.assert(provider.count == 0);
    return decodeParallelAlloc(
        allocator,
        provider.io(),
        source,
        &workers,
        .{ .minimum_bytes = 0, .minimum_job_bytes = 1 },
    );
}

const TestIo = struct {
    const Pending = struct {
        context: [@sizeOf(*DecodeWorker)]u8 align(@alignOf(*DecodeWorker)),
        start: *const fn (*const anyopaque) void,
    };
    pending: [7]Pending = undefined,
    count: usize = 0,
    submitted: usize = 0,
    joined: usize = 0,
    canceled: bool = false,

    const vtable: std.Io.VTable = blk: {
        var table = std.Io.failing.vtable.*;
        table.groupAsync = groupAsync;
        table.groupAwait = groupAwait;
        table.groupCancel = groupCancel;
        break :blk table;
    };

    fn groupAsync(
        pointer: ?*anyopaque,
        group: *std.Io.Group,
        context: []const u8,
        alignment: std.mem.Alignment,
        start: *const fn (*const anyopaque) void,
    ) void {
        const self: *TestIo = @ptrCast(@alignCast(pointer.?));
        std.debug.assert(context.len == @sizeOf(*DecodeWorker));
        std.debug.assert(alignment == std.mem.Alignment.of(*DecodeWorker));
        std.debug.assert(self.count < self.pending.len);
        const task = &self.pending[self.count];
        @memcpy(&task.context, context);
        task.start = start;
        self.count += 1;
        self.submitted += 1;
        group.token.store(self, .release);
    }

    fn drain(self: *TestIo, group: *std.Io.Group) void {
        while (self.count != 0) {
            self.count -= 1;
            const task = &self.pending[self.count];
            task.start(&task.context);
        }
        group.token.store(null, .release);
        self.joined += 1;
    }

    fn groupAwait(
        pointer: ?*anyopaque,
        group: *std.Io.Group,
        _: *anyopaque,
    ) std.Io.Cancelable!void {
        const self: *TestIo = @ptrCast(@alignCast(pointer.?));
        self.drain(group);
        if (self.canceled) return error.Canceled;
    }

    fn groupCancel(pointer: ?*anyopaque, group: *std.Io.Group, _: *anyopaque) void {
        const self: *TestIo = @ptrCast(@alignCast(pointer.?));
        self.drain(group);
    }

    fn io(self: *TestIo) std.Io {
        return .{ .userdata = self, .vtable = &vtable };
    }
};

test "invalid PCM preserves output and writer exhaustion is returned" {
    var bytes: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try writer.writeByte(0x55);
    try std.testing.expectError(
        error.InvalidRate,
        writePcm16(.{ .sample_rate = 0, .channels = .mono, .samples = &.{} }, &writer),
    );
    try std.testing.expectError(
        error.InvalidRate,
        writePcm16(
            .{ .sample_rate = std.math.maxInt(u32), .channels = .stereo, .samples = &.{} },
            &writer,
        ),
    );
    try std.testing.expectError(
        error.UnsupportedWave,
        writePcm16(
            .{ .sample_rate = 48000, .channels = @fromBackingInt(@intCast(6)), .samples = &.{} },
            &writer,
        ),
    );
    try std.testing.expectError(
        error.InvalidSamples,
        writePcm16(.{ .sample_rate = 48000, .channels = .stereo, .samples = &.{0} }, &writer),
    );
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -1.01, 1.01 }) |value| {
        try std.testing.expectError(
            error.InvalidSamples,
            writePcm16(.{ .sample_rate = 48000, .channels = .mono, .samples = &.{value} }, &writer),
        );
    }
    try std.testing.expectEqualSlices(u8, &.{0x55}, writer.buffered());
    var short = std.Io.Writer.fixed(bytes[0..43]);
    try std.testing.expectError(
        error.WriteFailed,
        writePcm16(.{ .sample_rate = 48000, .channels = .mono, .samples = &.{0} }, &short),
    );
}

test "stereo RIFF bytes carry exact sizes rates order and signed PCM endpoints" {
    var bytes: [56]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try writePcm16(
        .{ .sample_rate = 48000, .channels = .stereo, .samples = &.{ -1, 1, -0.5, 0.5, 0, 0.25 } },
        &writer,
    );
    try std.testing.expectEqualSlices(u8, fixtures.stereo, writer.buffered());
}

test "mono zero-frame WAV has a complete empty data chunk" {
    var bytes: [44]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try writePcm16(.{ .sample_rate = 8000, .channels = .mono, .samples = &.{} }, &writer);
    try std.testing.expectEqualSlices(u8, fixtures.empty_mono, writer.buffered());
}

test "decoder reads interleaved PCM16 into owned normalized samples" {
    var audio = try decodeAlloc(std.testing.allocator, fixtures.stereo);
    defer audio.deinit(std.testing.allocator);
    try std.testing.expectEqual(48000, audio.sample_rate);
    try std.testing.expectEqual(Channels.stereo, audio.channels);
    try std.testing.expectEqualSlices(
        f32,
        &.{ -1, 0.999969482421875, -0.5, 0.5, 0, 0.25 },
        audio.samples,
    );
}

test "decoder concatenates multiple frame-aligned data chunks" {
    var audio = try decodeAlloc(std.testing.allocator, fixtures.stereo_split_data);
    defer audio.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(
        f32,
        &.{ -1, 0.999969482421875, -0.5, 0.5, 0, 0.25 },
        audio.samples,
    );
}

test "decoder accepts RF64 64-bit chunk sizes" {
    var audio = try decodeAlloc(std.testing.allocator, fixtures.rf64_stereo_with_table);
    defer audio.deinit(std.testing.allocator);
    try std.testing.expectEqual(48000, audio.sample_rate);
    try std.testing.expectEqual(Channels.stereo, audio.channels);
    try std.testing.expectEqualSlices(
        f32,
        &.{ -1, 0.999969482421875, -0.5, 0.5, 0, 0.25 },
        audio.samples,
    );
}

test "decoder consumes the RF64 data size once across multiple data chunks" {
    var audio = try decodeAlloc(std.testing.allocator, fixtures.rf64_split_data);
    defer audio.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(f32, &.{ 0, 0.9921875 }, audio.samples);

    var repeated_sentinel = fixtures.rf64_split_data.*;
    const second_data = std.mem.lastIndexOf(u8, &repeated_sentinel, "data") orelse unreachable;
    std.mem.writeInt(
        u32,
        repeated_sentinel[second_data + 4 ..][0..4],
        std.math.maxInt(u32),
        .little,
    );
    try std.testing.expectError(
        error.InvalidWave,
        decodeAlloc(std.testing.allocator, &repeated_sentinel),
    );
}

test "decoder resolves repeated RF64 table IDs using each entry once" {
    var audio = try decodeAlloc(std.testing.allocator, fixtures.rf64_repeated_unknown_chunks);
    defer audio.deinit(std.testing.allocator);
    try std.testing.expectEqual(8000, audio.sample_rate);
    try std.testing.expectEqual(Channels.mono, audio.channels);
    try std.testing.expectEqualSlices(f32, &.{0}, audio.samples);
}

test "RF64 decoding reuses bounded storage after temporary table usage" {
    const backing = try std.testing.allocator.alignedAlloc(u8, .of(f32), 64);
    defer std.testing.allocator.free(backing);

    for ([_]bool{ false, true }) |use_executor| {
        var fixed = std.heap.FixedBufferAllocator.init(backing);
        const allocator = fixed.allocator();
        const retained = try allocator.alloc(u32, 1);
        defer allocator.free(retained);
        retained[0] = 0x12345678;
        const retained_end = fixed.end_index;

        for (0..32) |iteration| {
            {
                var audio = if (use_executor) try testParallelDecode(
                    allocator,
                    fixtures.rf64_repeated_unknown_chunks,
                ) else try decodeAlloc(allocator, fixtures.rf64_repeated_unknown_chunks);
                defer audio.deinit(allocator);
                try std.testing.expectEqual(8000, audio.sample_rate);
                try std.testing.expectEqual(Channels.mono, audio.channels);
                try std.testing.expectEqualSlices(f32, &.{0}, audio.samples);
                try std.testing.expectEqual(retained_end + @sizeOf(f32), fixed.end_index);
            }
            try std.testing.expectEqual(retained_end, fixed.end_index);
            try std.testing.expectEqual(0x12345678, retained[0]);
            if (iteration == 0) {
                // The fixture has three RF64 table entries and one output sample. Leave room for
                // one decode, so leaked scratch prevents reuse.
                fixed.buffer = backing[0 .. retained_end + @sizeOf(
                    f32,
                ) + 3 * @sizeOf(Container.Iterator.IndexEntry)];
            }
        }
    }
}

test "decoder rejects incorrect explicit RF64 outer lengths" {
    var invalid_rf64 = fixtures.rf64_stereo_with_table.*;
    for ([_]usize{ invalid_rf64.len - 9, invalid_rf64.len - 7 }) |incorrect| {
        std.mem.writeInt(u32, invalid_rf64[4..8], @intCast(incorrect), .little);
        try std.testing.expectError(
            error.InvalidWave,
            decodeAlloc(std.testing.allocator, &invalid_rf64),
        );
    }
}

test "decoder accepts an empty PCM data chunk" {
    var audio = try decodeAlloc(std.testing.allocator, fixtures.empty_mono);
    defer audio.deinit(std.testing.allocator);
    try std.testing.expectEqual(8000, audio.sample_rate);
    try std.testing.expectEqual(Channels.mono, audio.channels);
    try std.testing.expectEqual(@as(usize, 0), audio.samples.len);
}

test "decoder skips padded metadata and accepts chunk reordering" {
    var audio = try decodeAlloc(std.testing.allocator, fixtures.padded_mono_u8);
    defer audio.deinit(std.testing.allocator);
    try std.testing.expectEqual(8000, audio.sample_rate);
    try std.testing.expectEqual(Channels.mono, audio.channels);
    try std.testing.expectEqualSlices(f32, &.{ -1, 0, 0.9921875 }, audio.samples);
}

test "decoder accepts G.711 mu-law and A-law WAV tags" {
    var mulaw = try decodeAlloc(std.testing.allocator, fixtures.mulaw_mono);
    defer mulaw.deinit(std.testing.allocator);
    try std.testing.expectEqual(8000, mulaw.sample_rate);
    try std.testing.expectEqual(Channels.mono, mulaw.channels);
    try std.testing.expectEqualSlices(
        f32,
        &.{ 0, 0, -0.9803466796875, 0.9803466796875 },
        mulaw.samples,
    );

    var alaw = try decodeAlloc(std.testing.allocator, fixtures.alaw_mono);
    defer alaw.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(
        f32,
        &.{ 0.000244140625, -0.000244140625, -0.16796875, 0.16796875 },
        alaw.samples,
    );

    var invalid_bits = fixtures.mulaw_mono.*;
    std.mem.writeInt(u16, invalid_bits[34..36], 16, .little);
    try std.testing.expectError(
        error.UnsupportedWave,
        decodeAlloc(std.testing.allocator, &invalid_bits),
    );
}

test "caller G.711 decode preserves admission and data ordering" {
    const cases = .{
        .{ fixtures.mulaw_mono, [_]f32{ 0, 0, -0.9803466796875, 0.9803466796875 } },
        .{ fixtures.alaw_mono, [_]f32{ 0.000244140625, -0.000244140625, -0.16796875, 0.16796875 } },
    };
    inline for (cases) |case| {
        const source = case[0];
        const expected = case[1];
        var reordered: [48]u8 = undefined;
        @memcpy(reordered[0..12], source[0..12]);
        @memcpy(reordered[12..24], source[36..48]);
        @memcpy(reordered[24..48], source[12..36]);
        var empty_second: [56]u8 = undefined;
        @memcpy(empty_second[0..48], source);
        @memcpy(empty_second[48..56], &[_]u8{ 'd', 'a', 't', 'a', 0x00, 0x00, 0x00, 0x00 });
        std.mem.writeInt(u32, empty_second[4..8], 48, .little);
        for ([_][]const u8{ source, &reordered, &empty_second }) |input| {
            var output: [6]f32 = @splat(123);
            try testing.expectError(
                error.DestinationTooSmall,
                decodeInto(input, output[1..4], &.{}),
            );
            try testing.expect(std.mem.allEqual(f32, &output, 123));
            const audio = try decodeInto(input, output[1..5], &.{});
            try testing.expectEqual(8000, audio.sample_rate);
            try testing.expectEqual(Channels.mono, audio.channels);
            try testing.expectEqualSlices(f32, &expected, audio.samples);
            try testing.expectEqual(123, output[0]);
            try testing.expectEqual(123, output[5]);
        }
        var empty: [44]u8 = undefined;
        @memcpy(&empty, source[0..44]);
        std.mem.writeInt(u32, empty[4..8], 36, .little);
        std.mem.writeInt(u32, empty[40..44], 0, .little);
        var output: [1]f32 = .{123};
        const audio = try decodeInto(&empty, &output, &.{});
        try testing.expectEqual(0, audio.samples.len);
        try testing.expectEqual(123, output[0]);
    }
}

test "caller G.711 decode validates stereo geometry and extensible subformats" {
    var stereo = fixtures.mulaw_mono.*;
    std.mem.writeInt(u16, stereo[22..24], 2, .little);
    std.mem.writeInt(u32, stereo[28..32], 16000, .little);
    std.mem.writeInt(u16, stereo[32..34], 2, .little);
    var output: [6]f32 = @splat(123);
    const audio = try decodeInto(&stereo, output[1..5], &.{});
    try testing.expectEqual(Channels.stereo, audio.channels);
    try testing.expectEqualSlices(
        f32,
        &.{ 0, 0, -0.9803466796875, 0.9803466796875 },
        audio.samples,
    );
    try testing.expectEqual(123, output[0]);
    try testing.expectEqual(123, output[5]);
    std.mem.writeInt(u32, stereo[40..44], 3, .little);
    @memset(&output, 123);
    try testing.expectError(error.InvalidWave, decodeInto(&stereo, output[0..0], &.{}));
    try testing.expect(std.mem.allEqual(f32, &output, 123));
    const inputs = [_][]const u8{ fixtures.extensible_mulaw_mono, fixtures.extensible_alaw_mono };
    const expected = [_][4]f32{
        .{ 0, 0, -0.9803466796875, 0.9803466796875 },
        .{ 0.000244140625, -0.000244140625, -0.16796875, 0.16796875 },
    };
    for (inputs, expected) |input, samples| {
        @memset(&output, 123);
        const decoded = try decodeInto(input, output[1..5], &.{});
        try testing.expectEqualSlices(f32, &samples, decoded.samples);
        try testing.expectEqual(123, output[0]);
        try testing.expectEqual(123, output[5]);
    }
}

test "caller extensible G.711 retains multichannel layout and frame alignment" {
    const inputs = [_][]const u8{ fixtures.extensible_mulaw_mono, fixtures.extensible_alaw_mono };
    const expected = [_][3]f32{
        .{ 0, 0, -0.9803466796875 },
        .{ 0.000244140625, -0.000244140625, -0.16796875 },
    };
    for (inputs, expected) |input, samples| {
        var source: [72]u8 = undefined;
        @memcpy(&source, input);
        std.mem.writeInt(u16, source[22..24], 3, .little);
        std.mem.writeInt(u32, source[28..32], 24000, .little);
        std.mem.writeInt(u16, source[32..34], 3, .little);
        std.mem.writeInt(u32, source[40..44], 7, .little);
        std.mem.writeInt(u32, source[64..68], 3, .little);
        var reordered: [72]u8 = undefined;
        @memcpy(reordered[0..12], source[0..12]);
        @memcpy(reordered[12..24], source[60..72]);
        @memcpy(reordered[24..72], source[12..60]);
        for ([_][]const u8{ &source, &reordered }) |wave| {
            var output: [5]f32 = @splat(123);
            const decoded = try decodeInto(wave, output[1..4], &.{});
            try testing.expectEqual(3, @backingInt(decoded.channels));
            try testing.expectEqual(@as(?u32, 7), decoded.channel_mask);
            try testing.expectEqualSlices(f32, &samples, decoded.samples);
            try testing.expectEqual(123, output[0]);
            try testing.expectEqual(123, output[4]);
        }
        std.mem.writeInt(u16, source[22..24], 4, .little);
        std.mem.writeInt(u32, source[28..32], 32000, .little);
        std.mem.writeInt(u16, source[32..34], 4, .little);
        std.mem.writeInt(u32, source[40..44], 15, .little);
        var output: [5]f32 = @splat(123);
        try testing.expectError(error.InvalidWave, decodeInto(&source, output[0..0], &.{}));
        try testing.expect(std.mem.allEqual(f32, &output, 123));
    }
}

test "caller G.711 decode scans malformed tails before capacity or output" {
    const source = fixtures.mulaw_mono;
    var duplicate: [72]u8 = undefined;
    @memcpy(duplicate[0..48], source);
    @memcpy(duplicate[48..72], source[12..36]);
    std.mem.writeInt(u32, duplicate[4..8], 64, .little);
    var truncated: [55]u8 = undefined;
    @memcpy(truncated[0..48], source);
    @memcpy(truncated[48..55], &[_]u8{ 'J', 'U', 'N', 'K', 0x04, 0x00, 0x00 });
    std.mem.writeInt(u32, truncated[4..8], 47, .little);
    var output: [4]f32 = @splat(123);
    try testing.expectError(error.UnsupportedWave, decodeInto(&duplicate, output[0..0], &.{}));
    try testing.expect(std.mem.allEqual(f32, &output, 123));
    try testing.expectError(error.InvalidWave, decodeInto(&truncated, output[0..0], &.{}));
    try testing.expect(std.mem.allEqual(f32, &output, 123));
    var aliased: [48]u8 align(8) = source.*;
    const alias = std.mem.bytesAsSlice(f32, aliased[44..48]);
    try testing.expectError(error.OverlappingStorage, decodeInto(&aliased, alias, &.{}));
    try testing.expectEqualSlices(u8, source, &aliased);
}

test "decoder accepts extensible G.711 subformat GUIDs" {
    var mulaw = try decodeAlloc(std.testing.allocator, fixtures.extensible_mulaw_mono);
    defer mulaw.deinit(std.testing.allocator);
    try std.testing.expectEqual(Channels.mono, mulaw.channels);
    try std.testing.expectEqualSlices(
        f32,
        &.{ 0, 0, -0.9803466796875, 0.9803466796875 },
        mulaw.samples,
    );

    var alaw = try decodeAlloc(std.testing.allocator, fixtures.extensible_alaw_mono);
    defer alaw.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(
        f32,
        &.{ 0.000244140625, -0.000244140625, -0.16796875, 0.16796875 },
        alaw.samples,
    );

    var invalid_bits = fixtures.extensible_mulaw_mono.*;
    std.mem.writeInt(u16, invalid_bits[34..36], 16, .little);
    try std.testing.expectError(
        error.UnsupportedWave,
        decodeAlloc(std.testing.allocator, &invalid_bits),
    );
}

test "decoder follows G.711 A-law segment boundaries" {
    var audio = try decodeAlloc(std.testing.allocator, fixtures.alaw_segment_boundaries);
    defer audio.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(
        f32,
        &.{
            -0.000244140625, 0.000244140625, -0.008056640625, 0.008056640625, -0.01611328125,
            0.01611328125,   -0.0322265625,  0.0322265625,    -0.064453125,   0.064453125,
            -0.12890625,     0.12890625,     -0.2578125,      0.2578125,      -0.515625,
            0.515625,
        },
        audio.samples,
    );
}

test "decoder accepts extensible 24-bit PCM and float sources" {
    var pcm24 = try decodeAlloc(std.testing.allocator, fixtures.extensible_pcm24);
    defer pcm24.deinit(std.testing.allocator);
    try std.testing.expectEqual(48000, pcm24.sample_rate);
    try std.testing.expectEqualSlices(f32, &.{ -1, 0, 0.9999998807907104 }, pcm24.samples);

    var extensible_float = try decodeAlloc(std.testing.allocator, fixtures.extensible_float32);
    defer extensible_float.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(f32, &.{0.5}, extensible_float.samples);
}

test "decoder rejects a truncated extensible format extension" {
    var truncated = fixtures.extensible_pcm24.*;
    std.mem.writeInt(u16, truncated[36..38], 23, .little);
    try std.testing.expectError(error.InvalidWave, decodeAlloc(std.testing.allocator, &truncated));
}

test "decoder accepts extensible multichannel and reduced-precision PCM" {
    var multichannel = try decodeAlloc(std.testing.allocator, fixtures.extensible_pcm6);
    defer multichannel.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(Channels, @fromBackingInt(@intCast(6))), multichannel.channels);
    try std.testing.expectEqualSlices(
        f32,
        &.{ -1, -0.5, 0, 0.5, 0.999969482421875, -0.000030517578125 },
        multichannel.samples,
    );

    var reduced = try decodeAlloc(std.testing.allocator, fixtures.extensible_pcm20);
    defer reduced.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(f32, &.{ -1, 0.9999980926513672 }, reduced.samples);

    var reduced_u8 = try decodeAlloc(std.testing.allocator, fixtures.extensible_pcm4_u8);
    defer reduced_u8.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(f32, &.{ -1, 0, 0.875 }, reduced_u8.samples);
}

test "decoder preserves finite IEEE float values without clamping" {
    var audio = try decodeAlloc(std.testing.allocator, fixtures.float32);
    defer audio.deinit(std.testing.allocator);
    try std.testing.expectEqual(44100, audio.sample_rate);
    try std.testing.expectEqualSlices(f32, &.{ -0.5, 0.25, 2 }, audio.samples);
}

test "decoder reads mono IMA ADPCM blocks" {
    var audio = try decodeAlloc(std.testing.allocator, fixtures.ima_adpcm_mono);
    defer audio.deinit(std.testing.allocator);
    try std.testing.expectEqual(8000, audio.sample_rate);
    try std.testing.expectEqual(Channels.mono, audio.channels);
    try std.testing.expectEqualSlices(
        f32,
        &.{
            0,                 0.000030517578125, 0.00006103515625, 0.00018310546875,
            0.000274658203125, 0.000274658203125, 0.00048828125,    0,
            0.00103759765625,
        },
        audio.samples,
    );

    var invalid = fixtures.ima_adpcm_mono.*;
    invalid[50] = 89;
    try std.testing.expectError(error.InvalidWave, decodeAlloc(std.testing.allocator, &invalid));
}

test "decoder reads IMA seed-only blocks in both channel layouts" {
    const cases = .{
        .{ fixtures.ima_header_mono, Channels.mono, &[_]f32{ -1, 0.999969482421875 } },
        .{
            fixtures.ima_header_stereo,
            Channels.stereo,
            &[_]f32{ -1, 0.999969482421875, 0.5, -0.5 },
        },
    };
    inline for (cases) |case| {
        const info = try Format.parse(case[0][20..40]);
        try std.testing.expectEqual(1, info.blockLayout().frames_per_block);
        try std.testing.expectEqual(2, try info.frameCount(case[0].len - 48));
        var serial = try decodeAlloc(std.testing.allocator, case[0]);
        defer serial.deinit(std.testing.allocator);
        try std.testing.expectEqual(case[1], serial.channels);
        try std.testing.expectEqual(8000, serial.sample_rate);
        try std.testing.expectEqualSlices(f32, case[2], serial.samples);
        var dispatched = try testParallelDecode(std.testing.allocator, case[0]);
        defer dispatched.deinit(std.testing.allocator);
        try std.testing.expectEqualSlices(f32, case[2], dispatched.samples);

        var invalid = case[0][20..40].*;
        for ([_]u16{ 0, 2 }) |frames| {
            std.mem.writeInt(u16, invalid[18..20], frames, .little);
            try std.testing.expectError(error.InvalidWave, Format.parse(&invalid));
        }
    }
}

test "decoder rejects incomplete IMA mono data words before allocating output" {
    var no_storage: [0]u8 = .{};
    var allocator = std.heap.FixedBufferAllocator.init(&no_storage);
    for ([_]usize{ 1, 2, 3, 5, 6, 7 }) |encoded_bytes| {
        var source: [64]u8 = undefined;
        @memcpy(source[0..48], fixtures.ima_partial_word[0..48]);
        const block_bytes = 4 + encoded_bytes;
        const frames = 1 + encoded_bytes * 2;
        const length = 48 + block_bytes + (block_bytes & 1);
        std.mem.writeInt(u32, source[4..8], @intCast(length - 8), .little);
        std.mem.writeInt(u32, source[28..32], @intCast(8000 * block_bytes / frames), .little);
        std.mem.writeInt(u16, source[32..34], @intCast(block_bytes), .little);
        std.mem.writeInt(u16, source[38..40], @intCast(frames), .little);
        std.mem.writeInt(u32, source[44..48], @intCast(block_bytes), .little);
        @memset(source[48..length], 0);
        try std.testing.expectError(
            error.InvalidWave,
            decodeAlloc(allocator.allocator(), source[0..length]),
        );
        try std.testing.expectError(
            error.InvalidWave,
            testParallelDecode(allocator.allocator(), source[0..length]),
        );
    }
    try std.testing.expectError(
        error.OutOfMemory,
        decodeAlloc(allocator.allocator(), fixtures.ima_header_mono),
    );
}

test "decoder validates IMA seed-only headers beyond the fact prefix" {
    var source = fixtures.ima_header_stereo_fact.*;
    const expected = [_]f32{ -1, 0.999969482421875, 0.5, -0.5 };
    for (0..3) |frames| {
        std.mem.writeInt(u32, source[48..52], @intCast(frames), .little);
        var serial = try decodeAlloc(std.testing.allocator, &source);
        defer serial.deinit(std.testing.allocator);
        try std.testing.expectEqualSlices(f32, expected[0 .. frames * 2], serial.samples);
        var dispatched = try testParallelDecode(std.testing.allocator, &source);
        defer dispatched.deinit(std.testing.allocator);
        try std.testing.expectEqualSlices(f32, expected[0 .. frames * 2], dispatched.samples);

        // The second block is padding when fact retains zero or one frame.
        source[70] = 89;
        try std.testing.expectError(error.InvalidWave, decodeAlloc(std.testing.allocator, &source));
        try std.testing.expectError(
            error.InvalidWave,
            testParallelDecode(std.testing.allocator, &source),
        );
        source[70] = 88;
    }
}

test "decoder reads interleaved stereo IMA ADPCM channel groups" {
    var audio = try decodeAlloc(std.testing.allocator, fixtures.ima_adpcm_stereo);
    defer audio.deinit(std.testing.allocator);
    try std.testing.expectEqual(Channels.stereo, audio.channels);
    try std.testing.expectEqualSlices(
        f32,
        &.{
            0,                 0.030517578125,    0.000030517578125, 0.030548095703125,
            0.00006103515625,  0.03057861328125,  0.00018310546875,  0.03070068359375,
            0.000274658203125, 0.030792236328125, 0.000274658203125, 0.030792236328125,
            0.00048828125,     0.031005859375,    0,                 0.030517578125,
            0.00103759765625,  0.03155517578125,
        },
        audio.samples,
    );
}

test "decoder reads Microsoft ADPCM seed samples in time order" {
    var mono = try decodeAlloc(std.testing.allocator, fixtures.ms_adpcm_mono);
    defer mono.deinit(std.testing.allocator);
    try std.testing.expectEqual(Channels.mono, mono.channels);
    try std.testing.expectEqualSlices(
        f32,
        &.{
            0.06103515625,    0.030517578125, 0.030517578125, 0.05792236328125, 0.0333251953125,
            -0.1434326171875,
        },
        mono.samples,
    );

    var stereo = try decodeAlloc(std.testing.allocator, fixtures.ms_adpcm_stereo);
    defer stereo.deinit(std.testing.allocator);
    try std.testing.expectEqual(Channels.stereo, stereo.channels);
    try std.testing.expectEqualSlices(
        f32,
        &.{
            0.06103515625,   -0.06103515625,   0.030517578125,   -0.030517578125, 0.030517578125,
            -0.030517578125, 0.03753662109375, -0.0445556640625,
        },
        stereo.samples,
    );
}

test "Microsoft ADPCM signed prediction matches independent PCM through both decode paths" {
    const cases = .{
        .{ fixtures.ms_prediction_mono, fixtures.ms_prediction_mono_samples, Channels.mono },
        .{ fixtures.ms_prediction_stereo, fixtures.ms_prediction_stereo_samples, Channels.stereo },
    };
    inline for (cases) |case| {
        for ([_]bool{ false, true }) |scheduled| {
            var audio = if (scheduled) try testParallelDecode(
                std.testing.allocator,
                case[0],
            ) else try decodeAlloc(std.testing.allocator, case[0]);
            defer audio.deinit(std.testing.allocator);
            try std.testing.expectEqual(8000, audio.sample_rate);
            try std.testing.expectEqual(case[2], audio.channels);
            try expectPcm16Reference(case[1], audio.samples);
        }
    }
}

test "Microsoft ADPCM signed prediction preserves fact prefixes under reversed execution" {
    const cases = .{
        .{ fixtures.ms_prediction_mono, fixtures.ms_prediction_mono_samples },
        .{ fixtures.ms_prediction_stereo, fixtures.ms_prediction_stereo_samples },
    };
    inline for (cases) |case| {
        const channels = std.mem.readInt(u16, case[0][22..24], .little);
        const frames = case[1].len / 2 / channels;
        for ([_]usize{ 0, 1, 2, 3, 17, 18, 19, frames - 1, frames }) |retained_frames| {
            var source = case[0].*;
            std.mem.writeInt(u32, source[78..82], @intCast(retained_frames), .little);
            for ([_]bool{ false, true }) |scheduled| {
                var audio = if (scheduled) try testParallelDecode(
                    std.testing.allocator,
                    &source,
                ) else try decodeAlloc(std.testing.allocator, &source);
                defer audio.deinit(std.testing.allocator);
                try expectPcm16Reference(
                    case[1][0 .. retained_frames * channels * 2],
                    audio.samples,
                );
            }
        }
    }
}

test "decoder honors ADPCM fact frames without publishing block padding" {
    const cases = .{
        .{ fixtures.ima_mono, Channels.mono, &[_]f32{ 0, 0.000030517578125, 0.00006103515625 } },
        .{
            fixtures.extended_fact,
            Channels.mono,
            &[_]f32{ 0, 0.000030517578125, 0.00006103515625 },
        },
        .{
            fixtures.ima_stereo,
            Channels.stereo,
            &[_]f32{
                0,                 0.030517578125,    0.000030517578125, 0.030548095703125,
                0.00006103515625,  0.03057861328125,  0.00018310546875,  0.03070068359375,
                0.000274658203125, 0.030792236328125,
            },
        },
        .{
            fixtures.ms_mono,
            Channels.mono,
            &[_]f32{
                0.06103515625, 0.030517578125, 0.030517578125, 0.05792236328125, 0.0333251953125,
            },
        },
        .{
            fixtures.ms_stereo,
            Channels.stereo,
            &[_]f32{
                0.06103515625,   -0.06103515625, 0.030517578125, -0.030517578125, 0.030517578125,
                -0.030517578125,
            },
        },
    };
    inline for (cases) |case| {
        var audio = try decodeAlloc(std.testing.allocator, case[0]);
        defer audio.deinit(std.testing.allocator);
        try std.testing.expectEqual(case[1], audio.channels);
        try std.testing.expectEqualSlices(f32, case[2], audio.samples);
        var scheduled = try testParallelDecode(std.testing.allocator, case[0]);
        defer scheduled.deinit(std.testing.allocator);
        try std.testing.expectEqualSlices(f32, case[2], scheduled.samples);
    }
}

test "decoder resolves RF64 ADPCM fact sentinels and retains explicit counts" {
    var audio = try decodeAlloc(std.testing.allocator, fixtures.rf64_ima_mono);
    defer audio.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(
        f32,
        &.{ 0, 0.000030517578125, 0.00006103515625 },
        audio.samples,
    );

    var explicit = fixtures.rf64_ima_mono.*;
    std.mem.writeInt(u32, explicit[84..88], 2, .little);
    var shorter = try decodeAlloc(std.testing.allocator, &explicit);
    defer shorter.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(f32, &.{ 0, 0.000030517578125 }, shorter.samples);
}

test "RF64 explicit outer sizes reach requirements and all complete decode operations" {
    const source = fixtures.rf64_explicit_lengths;
    const requirements = try decodeRequirements(source, &.{});
    try testing.expectEqual(1, requirements.frames);
    try testing.expectEqual(1, requirements.samples);
    try testing.expectEqual(4, requirements.sample_bytes);
    const expected = [_]f32{127.0 / 128.0};
    var samples: [2]f32 = @splat(-9);
    const decoded = try decodeInto(source, &samples, &.{});
    try testing.expectEqualSlices(f32, &expected, decoded.samples);
    try testing.expectEqual(-9, samples[1]);
    var owned = try decodeAlloc(testing.allocator, source);
    defer owned.deinit(testing.allocator);
    try testing.expectEqualSlices(f32, &expected, owned.samples);
    var workers: [2]DecodeWorker = undefined;
    const scheduled = try decodeParallelInto(std.Io.failing, source, &samples, &.{}, &workers, .{});
    try testing.expectEqualSlices(f32, &expected, scheduled.samples);
    var scheduled_owner = try decodeParallelAlloc(
        testing.allocator,
        std.Io.failing,
        source,
        &workers,
        .{},
    );
    defer scheduled_owner.deinit(testing.allocator);
    try testing.expectEqualSlices(f32, &expected, scheduled_owner.samples);
}

test "ADPCM fact counts span blocks and data chunks under reordered execution" {
    const expected = [_]f32{
        0,                 0.000030517578125, 0.00006103515625, 0.00018310546875, 0.000274658203125,
        0.000274658203125, 0.00048828125,     0,                0.00103759765625, 0,
        0.000030517578125, 0.00006103515625,
    };
    for ([_][]const u8{ fixtures.ima_two_blocks, fixtures.ima_split_data }) |source| {
        var audio = try decodeAlloc(std.testing.allocator, source);
        defer audio.deinit(std.testing.allocator);
        try std.testing.expectEqualSlices(f32, &expected, audio.samples);
        var scheduled = try testParallelDecode(std.testing.allocator, source);
        defer scheduled.deinit(std.testing.allocator);
        try std.testing.expectEqualSlices(f32, &expected, scheduled.samples);
    }
}

test "ADPCM fact counts can end inside seed samples or publish no frames" {
    const cases = [_]struct {
        source: []const u8,
        count_offset: usize,
        expected: []const f32,
    }{
        .{
            .source = fixtures.ima_mono,
            .count_offset = 48,
            .expected = &.{ 0, 0.000030517578125 },
        },
        .{
            .source = fixtures.ms_stereo,
            .count_offset = 78,
            .expected = &.{ 0.06103515625, -0.06103515625, 0.030517578125, -0.030517578125 },
        },
    };
    for (cases) |case| {
        const bytes = try std.testing.allocator.dupe(u8, case.source);
        defer std.testing.allocator.free(bytes);
        for ([_]u32{ 0, 1, 2 }) |frames| {
            std.mem.writeInt(u32, bytes[case.count_offset..][0..4], frames, .little);
            var audio = try decodeAlloc(std.testing.allocator, bytes);
            defer audio.deinit(std.testing.allocator);
            const sample_count = frames * @backingInt(audio.channels);
            try std.testing.expectEqualSlices(f32, case.expected[0..sample_count], audio.samples);
            var scheduled = try testParallelDecode(std.testing.allocator, bytes);
            defer scheduled.deinit(std.testing.allocator);
            try std.testing.expectEqualSlices(f32, audio.samples, scheduled.samples);
        }
    }
}

test "invalid ADPCM fact metadata is rejected before output allocation" {
    var oversized = fixtures.ima_mono.*;
    std.mem.writeInt(u32, oversized[48..52], 10, .little);
    for ([_][]const u8{ &oversized, fixtures.short_fact, fixtures.duplicate_fact }) |source| {
        try std.testing.expectError(
            error.InvalidWave,
            decodeAlloc(std.testing.failing_allocator, source),
        );
    }
    var rf64_oversized = fixtures.rf64_ima_mono.*;
    std.mem.writeInt(u64, rf64_oversized[36..44], 0x1_0000_0000, .little);
    try std.testing.expectError(
        error.InvalidWave,
        decodeAlloc(std.testing.failing_allocator, &rf64_oversized),
    );
}

test "ADPCM padding still validates block headers after all output is complete" {
    var invalid = fixtures.ima_two_blocks.*;
    std.mem.writeInt(u32, invalid[48..52], 0, .little);
    invalid[70] = 89;
    try std.testing.expectError(error.InvalidWave, decodeAlloc(std.testing.allocator, &invalid));
    try std.testing.expectError(
        error.InvalidWave,
        testParallelDecode(std.testing.allocator, &invalid),
    );
}

test "decoder rejects malformed Microsoft ADPCM format and predictor data" {
    var invalid_coefficients = fixtures.ms_adpcm_mono.*;
    invalid_coefficients[40] = 0;
    invalid_coefficients[41] = 0;
    try std.testing.expectError(
        error.InvalidWave,
        decodeAlloc(std.testing.allocator, &invalid_coefficients),
    );

    var invalid_predictor = fixtures.ms_adpcm_mono.*;
    invalid_predictor[78] = 7;
    try std.testing.expectError(
        error.InvalidWave,
        decodeAlloc(std.testing.allocator, &invalid_predictor),
    );
}

test "decoder rejects a Microsoft ADPCM delta that exceeds its supported range" {
    // Extend a valid mono block so repeated high-magnitude codes grow the adaptive delta past the
    // decoder's integer range before the block ends.
    var source: [104]u8 = undefined;
    @memcpy(source[0..87], fixtures.ms_adpcm_mono[0..87]);
    @memset(source[85..103], 0x88);
    source[103] = 0;
    std.mem.writeInt(u32, source[4..8], 96, .little);
    std.mem.writeInt(u16, source[32..34], 25, .little);
    std.mem.writeInt(u16, source[38..40], 38, .little);
    std.mem.writeInt(u32, source[74..78], 25, .little);
    std.mem.writeInt(u16, source[79..81], 65_535, .little);

    try std.testing.expectError(error.InvalidWave, decodeAlloc(std.testing.allocator, &source));
    try std.testing.expectError(
        error.InvalidWave,
        testParallelDecode(std.testing.allocator, &source),
    );
}

test "decoder rejects malformed, unsupported, and nonfinite WAV data" {
    try std.testing.expectError(
        error.InvalidWave,
        decodeAlloc(std.testing.allocator, fixtures.stereo[0 .. fixtures.stereo.len - 1]),
    );
    try std.testing.expectError(
        error.InvalidWave,
        decodeAlloc(std.testing.allocator, fixtures.stereo_split_unaligned),
    );

    var unsupported = fixtures.stereo.*;
    unsupported[20] = 2;
    try std.testing.expectError(
        error.UnsupportedWave,
        decodeAlloc(std.testing.allocator, &unsupported),
    );

    var ambiguous_multichannel = fixtures.stereo.*;
    ambiguous_multichannel[22] = 3;
    ambiguous_multichannel[32] = 6;
    try std.testing.expectError(
        error.UnsupportedWave,
        decodeAlloc(std.testing.allocator, &ambiguous_multichannel),
    );

    var invalid_rf64 = fixtures.rf64_stereo_with_table.*;
    invalid_rf64[20] = 0;
    try std.testing.expectError(
        error.InvalidWave,
        decodeAlloc(std.testing.allocator, &invalid_rf64),
    );

    var nonfinite = fixtures.float32.*;
    nonfinite[44] = 0;
    nonfinite[45] = 0;
    nonfinite[46] = 0xc0;
    nonfinite[47] = 0x7f;
    try std.testing.expectError(
        error.InvalidSamples,
        decodeAlloc(std.testing.allocator, &nonfinite),
    );
}

test "decoder releases output and RF64 scratch on allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        decodeWithFailingAllocator,
        .{},
    );
}

test "WAV decoder handles bounded truncation and byte mutations" {
    const backing = try std.testing.allocator.alloc(u8, 64 * 1024);
    defer std.testing.allocator.free(backing);
    const corpus = [_][]const u8{
        fixtures.stereo,          fixtures.empty_mono,         fixtures.rf64_stereo_with_table,
        fixtures.extensible_pcm6, fixtures.extensible_float32, fixtures.mulaw_mono,
        fixtures.alaw_mono,       fixtures.ima_adpcm_mono,     fixtures.ima_adpcm_stereo,
        fixtures.ms_adpcm_mono,   fixtures.ms_adpcm_stereo,    fixtures.ima_mono,
        fixtures.ima_header_mono, fixtures.ima_header_stereo,  fixtures.ima_header_stereo_fact,
        fixtures.extended_fact,   fixtures.ima_stereo,         fixtures.ms_mono,
        fixtures.ms_stereo,       fixtures.rf64_ima_mono,      fixtures.ima_two_blocks,
        fixtures.ima_split_data,
    };
    for (corpus) |source| {
        var seed = try decodeAlloc(std.testing.allocator, source);
        seed.deinit(std.testing.allocator);

        for (0..source.len + 1) |length| {
            try decodeBoundedMutation(backing, source[0..length]);
        }
        const mutated = try std.testing.allocator.dupe(u8, source);
        defer std.testing.allocator.free(mutated);
        for (source, 0..) |original, index| {
            for ([_]u8{ 1, 0x80, 0xff }) |mask| {
                mutated[index] = original ^ mask;
                try decodeBoundedMutation(backing, mutated);
            }
            mutated[index] = original;
        }
    }
}

fn expectPcm16Reference(reference: []const u8, samples: []const f32) !void {
    try std.testing.expectEqual(reference.len / 2, samples.len);
    for (samples, 0..) |sample, index| {
        const expected = std.mem.readInt(i16, reference[index * 2 ..][0..2], .little);
        try std.testing.expectEqual(@as(f32, @floatFromInt(expected)) / 32768, sample);
    }
}

fn decodeWithFailingAllocator(allocator: std.mem.Allocator) !void {
    var audio = try decodeAlloc(allocator, fixtures.stereo);
    defer audio.deinit(allocator);
    var rf64_audio = try decodeAlloc(allocator, fixtures.rf64_repeated_unknown_chunks);
    defer rf64_audio.deinit(allocator);
    var adpcm_audio = try decodeAlloc(allocator, fixtures.rf64_ima_mono);
    defer adpcm_audio.deinit(allocator);
}

fn decodeBoundedMutation(backing: []u8, source: []const u8) !void {
    var fixed = std.heap.FixedBufferAllocator.init(backing);
    const allocator = fixed.allocator();
    // Corrupt format fields may claim large output; each attempt has its own fixed allocation
    // budget, and every accepted result must remain finite.
    if (decodeAlloc(allocator, source)) |value| {
        var audio = value;
        defer audio.deinit(allocator);
        for (audio.samples) |sample| try std.testing.expect(std.math.isFinite(sample));
    } else |_| {}
}

test "WAV owners reclaim padded samples and RF64 scratch across every allocation failure" {
    const allocator = testing.allocator;
    const backing = try allocator.alignedAlloc(u8, .@"8", 1024);
    defer allocator.free(backing);
    const table = try allocator.alloc(fixtures.Rf64Size, 41);
    defer allocator.free(table);
    @memset(table, .{ .id = "JUNK".*, .size = 1 });
    const chunks = try allocator.alloc(fixtures.Rf64Chunk, 40);
    defer allocator.free(chunks);
    @memset(chunks, .{ .id = "JUNK".*, .data = "x" });
    table[40] = .{ .id = "KEEP".*, .size = 0 };
    const indexed = try fixtures.makeRf64Metadata(allocator, table, chunks);
    defer allocator.free(indexed);
    for (
        [_][]const u8{
            fixtures.stereo,         fixtures.rf64_repeated_unknown_chunks, indexed,
            fixtures.ima_two_blocks,
        },
    ) |source| {
        for (0..8) |residue| {
            const prefix = 16 + residue;
            for ([_]bool{ false, true }) |decline_resize| {
                for ([_]bool{ false, true }) |scheduled| {
                    var fail_index: usize = 0;
                    while (true) : (fail_index += 1) {
                        try testing.expect(fail_index < 7);
                        @memset(backing, 0xa5);
                        var fixed = std.heap.FixedBufferAllocator.init(
                            backing[8 .. backing.len - 8],
                        );
                        @memset(try fixed.allocator().alloc(u8, prefix), 0x3c);
                        var failing = testing.FailingAllocator.init(
                            fixed.allocator(),
                            .{
                                .fail_index = fail_index,
                                .resize_fail_index = if (decline_resize) 0 else std.math.maxInt(
                                    usize,
                                ),
                            },
                        );
                        const result = if (scheduled) testParallelDecode(
                            failing.allocator(),
                            source,
                        ) else decodeAlloc(failing.allocator(), source);
                        var succeeded = false;
                        if (result) |value| {
                            var audio = value;
                            try testing.expect(audio.samples.len != 0);
                            try testing.expectEqual(
                                @as(usize, 0),
                                @intFromPtr(audio.samples.ptr) % @alignOf(f32),
                            );
                            audio.deinit(failing.allocator());
                            succeeded = true;
                        } else |failure| try testing.expectEqual(error.OutOfMemory, failure);
                        try testing.expectEqual(prefix, fixed.end_index);
                        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
                        try testing.expect(std.mem.allEqual(u8, fixed.buffer[0..prefix], 0x3c));
                        try testing.expect(std.mem.allEqual(u8, backing[0..8], 0xa5));
                        try testing.expect(std.mem.allEqual(u8, backing[backing.len - 8 ..], 0xa5));
                        if (succeeded) break;
                    }
                }
            }
        }
    }
    var empty = try decodeAlloc(testing.failing_allocator, fixtures.empty_mono);
    try testing.expectEqual(0, empty.samples.len);
    empty.deinit(testing.failing_allocator);
}

test "content failure and std.Io cancellation release complete owners after all jobs finish" {
    var invalid = fixtures.float32[0..fixtures.float32.len].*;
    std.mem.writeInt(u32, invalid[48..52], 0x7fc00000, .little);
    var backing: [1024]u8 align(8) = undefined;
    for (0..8) |residue| {
        const prefix = 16 + residue;
        for ([_]bool{ false, true }) |canceled| {
            @memset(&backing, 0xa5);
            var fixed = std.heap.FixedBufferAllocator.init(backing[8 .. backing.len - 8]);
            @memset(try fixed.allocator().alloc(u8, prefix), 0x3c);
            var provider: TestIo = .{ .canceled = canceled };
            var workers: [3]DecodeWorker = undefined;
            const source: []const u8 = if (canceled) fixtures.rf64_stereo_with_table else &invalid;
            const result = decodeParallelAlloc(
                fixed.allocator(),
                provider.io(),
                source,
                &workers,
                .{ .minimum_bytes = 0, .minimum_job_bytes = 1 },
            );
            if (canceled) try testing.expectError(
                error.Canceled,
                result,
            ) else try testing.expectError(error.InvalidSamples, result);
            try testing.expectEqual(prefix, fixed.end_index);
            try testing.expectEqual(0, provider.count);
            try testing.expectEqual(2, provider.submitted);
            try testing.expectEqual(1, provider.joined);
            for (workers) |worker| {
                try testing.expectEqual(0, worker.source.len);
                try testing.expectEqual(0, worker.destination.len);
                if (worker.format.encoding == .adpcm) try testing.expectEqual(
                    0,
                    worker.format.encoding.adpcm.coefficients.len,
                );
            }
            try testing.expect(std.mem.allEqual(u8, fixed.buffer[0..prefix], 0x3c));
            try testing.expect(std.mem.allEqual(u8, backing[0..8], 0xa5));
            try testing.expect(std.mem.allEqual(u8, backing[backing.len - 8 ..], 0xa5));
        }
    }
}

test "caller output admission preserves guards and sizing does not validate sample contents" {
    var output: [8]f32 = @splat(123);
    const needs = try decodeRequirements(fixtures.stereo, &.{});
    try testing.expectEqual(3, needs.frames);
    try testing.expectEqual(6, needs.samples);
    try testing.expectEqual(24, needs.sample_bytes);
    try testing.expectError(
        error.DestinationTooSmall,
        decodeInto(fixtures.stereo, output[0..5], &.{}),
    );
    try testing.expect(std.mem.allEqual(f32, &output, 123));
    const audio = try decodeInto(fixtures.stereo, output[1..7], &.{});
    try testing.expectEqual(6, audio.samples.len);
    try testing.expectEqual(123, output[0]);
    try testing.expectEqual(123, output[7]);
    var invalid = fixtures.float32[0..fixtures.float32.len].*;
    std.mem.writeInt(u32, invalid[44..48], 0x7f800000, .little);
    try testing.expectEqual(3, (try decodeRequirements(&invalid, &.{})).samples);
    try testing.expectError(error.InvalidSamples, decodeInto(&invalid, &output, &.{}));
    var source: [56]u8 align(8) = fixtures.stereo[0..56].*;
    const alias: []f32 = @alignCast(std.mem.bytesAsSlice(f32, source[44..56]));
    try testing.expectError(error.OverlappingStorage, decodeInto(&source, alias, &.{}));
    try testing.expectEqualSlices(u8, fixtures.stereo, &source);
    var short_index: [2]Container.Iterator.IndexEntry = @splat(.{
        .table_index = 77,
        .next_match = 88,
    });
    const view = try Container.parse(fixtures.rf64_repeated_unknown_chunks);
    try testing.expectError(error.InsufficientScratch, view.iterator(&short_index));
    try testing.expectEqual(77, short_index[0].table_index);
    var index: [4]Container.Iterator.IndexEntry = @splat(.{ .table_index = 77, .next_match = 88 });
    _ = try view.iterator(&index);
    try testing.expectEqual(77, index[3].table_index);
}

test "parallel decoding permits inline providers empty chunks and serial thresholds" {
    var output: [6]f32 = undefined;
    var workers: [3]DecodeWorker = undefined;
    const audio = try decodeParallelInto(
        std.Io.failing,
        fixtures.stereo_empty_data,
        &output,
        &.{},
        &workers,
        .{ .minimum_bytes = 0, .minimum_job_bytes = 1 },
    );
    try testing.expectEqualSlices(
        f32,
        &.{ -1, 32767.0 / 32768.0, -0.5, 0.5, 0, 0.25 },
        audio.samples,
    );
    for (workers) |worker| try testing.expectEqual(0, worker.source.len);
    var refusing: TestIo = .{ .canceled = true };
    _ = try decodeParallelInto(refusing.io(), fixtures.stereo, &output, &.{}, &workers, .{});
    try testing.expectEqual(0, refusing.submitted);
    var empty = try decodeParallelAlloc(
        testing.failing_allocator,
        refusing.io(),
        fixtures.empty_mono,
        &workers,
        .{ .minimum_bytes = 0, .minimum_job_bytes = 0 },
    );
    empty.deinit(testing.failing_allocator);
    try testing.expectEqual(0, refusing.submitted);
}

test "std.Io threaded ADPCM conversion preserves independent samples and releases workers" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const allocator = testing.allocator;
    var provider = std.Io.Threaded.init(allocator, .{ .async_limit = .limited(3) });
    defer provider.deinit();
    var workers: [4]DecodeWorker = undefined;
    var audio = try decodeParallelAlloc(
        allocator,
        provider.io(),
        fixtures.ms_prediction_stereo,
        &workers,
        .{ .minimum_bytes = 0, .minimum_job_bytes = 1 },
    );
    defer audio.deinit(allocator);
    try expectPcm16Reference(fixtures.ms_prediction_stereo_samples, audio.samples);
    for (workers) |worker| {
        try testing.expectEqual(0, worker.source.len);
        try testing.expectEqual(0, worker.destination.len);
        if (worker.format.encoding == .adpcm) try testing.expectEqual(
            0,
            worker.format.encoding.adpcm.coefficients.len,
        );
    }
}

test "cancellation joins pending native jobs before releasing sample and coefficient borrows" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var provider = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(8) });
    defer provider.deinit();
    const io = provider.io();

    // Four complete Microsoft blocks share the literal format; fact retains just the first frame.
    // Every native participant therefore receives encoded work and an empty output prefix.
    var source: [126]u8 = undefined;
    @memcpy(source[0..70], fixtures.ms_adpcm_mono[0..70]);
    std.mem.writeInt(u32, source[4..8], source.len - 8, .little);
    @memcpy(
        source[70..90],
        &[_]u8{ 'f', 'a', 'c', 't', 4, 0, 0, 0, 1, 0, 0, 0, 'd', 'a', 't', 'a', 36, 0, 0, 0 },
    );
    for (0..4) |block| @memcpy(source[90 + block * 9 ..][0..9], fixtures.ms_adpcm_mono[78..87]);
    var sample: [1]f32 = undefined;
    _ = try decodeInto(&source, &sample, &.{});

    var backing: [256]u8 align(16) = @splat(0xa5);
    var fixed = std.heap.FixedBufferAllocator.init(backing[8..248]);
    const prefix = try fixed.allocator().alloc(u8, 37);
    @memset(prefix, 0x3c);
    var workers: [4]DecodeWorker = undefined;
    var probe: PendingDecodeProbe = .{
        .native_io = io,
        .vtable = io.vtable.*,
        .allocator = fixed.allocator(),
        .source = &source,
        .workers = &workers,
    };
    probe.vtable.groupAsync = PendingDecodeProbe.groupAsync;
    var future = std.Io.concurrent(
        io,
        PendingDecodeProbe.decode,
        .{&probe},
    ) catch return error.SkipZigTest;
    defer {
        // A timeout or all-inline fallback can still finish successfully and transfer an owner.
        if (future.cancel(io)) |value| {
            var audio = value;
            audio.deinit(fixed.allocator());
        } else |_| {}
    }

    const timeout: std.Io.Timeout = .{
        .duration = .{ .raw = .fromMilliseconds(5_000), .clock = .awake },
    };
    const deadline = timeout.toDeadline(io);
    while (!probe.ready.isSet()) {
        probe.ready.waitTimeout(io, deadline) catch |err| switch (err) {
            error.Canceled => return err,
            error.Timeout => if (!probe.ready.isSet() and deadline.toDurationFromNow(
                io,
            ).?.raw.nanoseconds <= 0) return err,
        };
    }
    const native_started = probe.native_started.load(.acquire);
    if (native_started == 0) return error.SkipZigTest;
    try testing.expect(probe.finished.load(.acquire) < workers.len - 1);
    try testing.expectError(error.Canceled, future.cancel(io));
    try testing.expectEqual(workers.len - 1, probe.finished.load(.acquire));
    try testing.expectEqual(native_started, probe.canceled.load(.acquire));
    try testing.expect(!probe.borrow_violation.load(.acquire));
    for (workers) |worker| {
        try testing.expectEqual(0, worker.source.len);
        try testing.expectEqual(0, worker.destination.len);
        try testing.expectEqual(0, worker.format.encoding.adpcm.coefficients.len);
    }
    try testing.expectEqual(37, fixed.end_index);
    try testing.expect(std.mem.allEqual(u8, prefix, 0x3c));
    try testing.expect(std.mem.allEqual(u8, backing[0..8], 0xa5));
    try testing.expect(std.mem.allEqual(u8, backing[248..], 0xa5));
}

// Gate real Threaded jobs at a cancelable wait. Keep its native await/cancel contract intact;
// cancellation of the outer Future must finish every gate before decode can retire its borrows.
const PendingDecodeProbe = struct {
    native_io: std.Io,
    vtable: std.Io.VTable,
    allocator: std.mem.Allocator,
    source: []const u8,
    workers: []DecodeWorker,
    decoder_thread: std.Thread.Id = undefined,
    ready: std.Io.Event = .unset,
    gate: std.Io.Event = .unset,
    arrived: std.atomic.Value(usize) = .init(0),
    native_started: std.atomic.Value(usize) = .init(0),
    finished: std.atomic.Value(usize) = .init(0),
    canceled: std.atomic.Value(usize) = .init(0),
    borrow_violation: std.atomic.Value(bool) = .init(false),

    // The copied Io retains Threaded userdata. Only its decode caller needs this probe binding;
    // copied native job contexts carry their own pointer and never read another thread's binding.
    threadlocal var current: *PendingDecodeProbe = undefined;

    fn decode(self: *PendingDecodeProbe) ParallelDecodeAllocError!Audio {
        current = self;
        defer current = undefined;
        self.decoder_thread = std.Thread.getCurrentId();
        return decodeParallelAlloc(
            self.allocator,
            .{ .userdata = self.native_io.userdata, .vtable = &self.vtable },
            self.source,
            self.workers,
            .{ .minimum_bytes = 0, .minimum_job_bytes = 1 },
        );
    }

    const Job = struct {
        probe: *PendingDecodeProbe,
        arguments: [@sizeOf(*DecodeWorker)]u8 align(@alignOf(*DecodeWorker)),
        start: *const fn (*const anyopaque) void,

        fn run(raw: *const anyopaque) void {
            const job: *const Job = @ptrCast(@alignCast(raw));
            const probe = job.probe;
            defer _ = probe.finished.fetchAdd(1, .release);
            const native = std.Thread.getCurrentId() != probe.decoder_thread;
            if (native) _ = probe.native_started.fetchAdd(1, .monotonic);
            if (probe.arrived.fetchAdd(
                1,
                .acq_rel,
            ) + 1 == probe.workers.len - 1) probe.ready.set(probe.native_io);
            // An inline fallback must run immediately, allowing the controller to skip an
            // all-inline provider without trapping its decode caller behind the gate.
            if (native) probe.gate.wait(probe.native_io) catch {
                const worker = std.mem.bytesToValue(*DecodeWorker, &job.arguments);
                if (worker.source.len == 0 or worker.destination.len != 0 or worker.format.encoding
                    .adpcm.coefficients.len == 0) probe.borrow_violation.store(
                    true,
                    .release,
                );
                _ = probe.canceled.fetchAdd(1, .release);
                return;
            };
            job.start(&job.arguments);
        }
    };

    fn groupAsync(
        _: ?*anyopaque,
        group: *std.Io.Group,
        context: []const u8,
        alignment: std.mem.Alignment,
        start: *const fn (*const anyopaque) void,
    ) void {
        std.debug.assert(context.len == @sizeOf(*DecodeWorker));
        std.debug.assert(alignment == std.mem.Alignment.of(*DecodeWorker));
        const self = current;
        var job: Job = .{ .probe = self, .arguments = undefined, .start = start };
        @memcpy(&job.arguments, context);
        self.native_io.vtable.groupAsync(
            self.native_io.userdata,
            group,
            std.mem.asBytes(&job),
            .of(Job),
            Job.run,
        );
    }
};

test "extensible speaker masks are copied without changing source sample order" {
    var source = fixtures.extensible_pcm6[0..fixtures.extensible_pcm6.len].*;
    const mask: u32 = 0x8000003f;
    std.mem.writeInt(u32, source[40..44], mask, .little);
    const info = try Format.parse(source[20..60]);
    try testing.expectEqual(mask, info.channel_mask.?);
    var audio = try decodeAlloc(testing.allocator, &source);
    defer audio.deinit(testing.allocator);
    try testing.expectEqual(mask, audio.channel_mask.?);
    try testing.expectEqual(mask, audio.view().channel_mask.?);
    std.mem.writeInt(u32, source[40..44], 0, .little);
    try testing.expectEqual(mask, audio.channel_mask.?);
    try testing.expectEqual(0, (try Format.parse(source[20..60])).channel_mask.?);
    try testing.expectEqual(null, (try Format.parse(fixtures.stereo[20..36])).channel_mask);
}
