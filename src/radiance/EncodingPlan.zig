//! Resource admission shared by complete, transactional, and streaming Radiance writers.

const Limits = @import("Limits.zig");
const ScanLayout = @import("ScanLayout.zig");
const ScanlineEncoder = @import("ScanlineEncoder.zig");

const EncodingPlan = @This();

layout: ScanLayout,
scanline: ScanlineEncoder.Plan,
byte_limit: usize,
limit_error: BudgetError,

/// Invalid dimensions, unavailable packet mode, or an exceeded encoding resource limit.
pub const Error = ScanlineEncoder.PlanError || BudgetError || error{
    InvalidExtent,
    DimensionBudgetExceeded,
    PixelBudgetExceeded,
    ScratchBudgetExceeded,
};

/// Encoded bytes or their work allowance are exhausted.
pub const BudgetError = error{ EncodedBudgetExceeded, WorkBudgetExceeded };

pub fn init(
    layout: ScanLayout,
    mode: ScanlineEncoder.PacketMode,
    limits: Limits,
    passes: u2,
    source_work: u128,
) Error!EncodingPlan {
    if (layout.width == 0 or layout.height == 0) return error.InvalidExtent;
    if (layout.width > limits.maximum_dimension or layout.height > limits.maximum_dimension)
        return error.DimensionBudgetExceeded;
    const pixels = layout.pixelCount();
    if (pixels > limits.maximum_pixels) return error.PixelBudgetExceeded;
    const scanline: ScanlineEncoder.Plan = try .init(layout.scanlineLength(), mode);
    if (scanline.scratch_bytes > limits.maximum_scratch_bytes) return error.ScratchBudgetExceeded;

    // Budget fixed per-pixel work up front, then charge the actual header and packet bytes on each
    // pass. Repacking adds its stored-sample input traversal.
    const visits: u128 = switch (scanline.mode) {
        .flat => 1,
        .legacy_rle => 2,
        .component_rle => 5,
        .automatic => unreachable,
    };
    const fixed_work = (pixels * visits + source_work) * passes;
    if (fixed_work > limits.maximum_work_units) return error.WorkBudgetExceeded;
    const available = (limits.maximum_work_units - @as(usize, @intCast(fixed_work))) / passes;
    return .{
        .layout = layout,
        .scanline = scanline,
        .byte_limit = @min(limits.maximum_encoded_bytes, available),
        .limit_error = if (limits.maximum_encoded_bytes <= available)
            error.EncodedBudgetExceeded
        else
            error.WorkBudgetExceeded,
    };
}

pub fn charge(self: EncodingPlan, written: usize, bytes: usize) BudgetError!usize {
    if (bytes > self.byte_limit - written) return self.limit_error;
    return written + bytes;
}

pub fn outputCapacity(self: EncodingPlan, header_size: usize) usize {
    return @intCast(@min(self.maximumSize(header_size), self.byte_limit));
}

pub fn maximumSize(self: EncodingPlan, header_size: usize) u128 {
    return @as(
        u128,
        self.scanline.maximum_packet_bytes,
    ) * self.layout.scanlineCount() + header_size;
}
