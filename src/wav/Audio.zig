//! Owns interleaved samples independently of the file. Use [view](#wingman.wav.Audio.view) to share
//! read-only samples with their metadata. Copies of Audio share one allocation. After all views are
//! finished, call [deinit](#wingman.wav.Audio.deinit) exactly once with the allocator used to
//! decode. The owner stores no allocator.

const std = @import("std");
const Format = @import("Format.zig");
const Audio = @This();

/// Original frame rate in frames per second.
sample_rate: u32,
/// Interleaved sample values per frame, in source channel order.
channels: Format.Channels,
/// Mutable samples in file order. Finish using all views before modifying them.
samples: []f32,
/// Full byte allocation including padding for sample alignment. Release it through deinit.
allocation: []u8,
/// Extensible speaker mask. Null means ordinary WAVE, zero means unspecified speaker assignments.
channel_mask: ?u32 = null,

/// A read-only slice of complete frames with copied metadata. Construct a view directly over your
/// own samples or borrow them from an Audio. Keep the samples alive and unchanged while using any
/// copy of the view.
pub const View = struct {
    /// Frame rate in frames per second.
    sample_rate: u32,
    /// Interleaved sample values per frame, in source channel order.
    channels: Format.Channels,
    /// Borrowed complete frames. Finite floating-point samples can lie outside [-1, 1].
    samples: []const f32,
    /// Extensible speaker mask. Null means ordinary WAVE, zero means unspecified assignments.
    channel_mask: ?u32 = null,
};

/// Copies the metadata and borrows the samples. The view expires when you change or release the
/// samples.
pub fn view(self: Audio) View {
    return .{
        .sample_rate = self.sample_rate,
        .channels = self.channels,
        .samples = self.samples,
        .channel_mask = self.channel_mask,
    };
}

/// Frees the full allocation, including alignment padding, with the original allocator. This
/// invalidates all copies of the owner and all sample views.
pub fn deinit(self: *Audio, allocator: std.mem.Allocator) void {
    allocator.free(self.allocation);
    self.* = undefined;
}
