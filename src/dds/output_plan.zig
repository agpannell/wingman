//! Checked header and physical layout shared by the DDS writers.

const std = @import("std");
const dds = @import("../dds.zig");
const topology = @import("topology.zig");
const RowLayout = @import("RowLayout.zig");
const wire_header = @import("header.zig");
const mip_chain_size = @import("mip_chain_size.zig");
const TextureInfo = dds.TextureInfo;

/// Admitted output geometry and the selected wire declaration. The base mip supplies the pitch word
/// before serialization.
pub const MeasuredOutput = struct {
    // The header selection is ready. The pitch word awaits the base mip measurement.
    header: wire_header.Output,
    row_alignment: u32,
    chain_bytes: usize,
    footprint: mip_chain_size.FileFootprint,
    // Cached pitch or linear size for a packed single-mip input. Zero means derive it from the
    // geometry. The packed writer narrows this word after validating the source length.
    single_mip_pitch_word: usize,

    pub inline fn headerForBaseMip(
        self: MeasuredOutput,
        format: dds.Format,
        mip: RowLayout.Mip,
    ) dds.Error!wire_header.Output {
        // DirectXTex's compressed pitch calculation uses the base width and height, even for
        // volumes. Record one plane's byte count to follow that convention.
        const pitch = if (format.isBlockCompressed()) mip.plane_bytes else mip.row_pitch;
        return self.headerWithPitch(pitch);
    }

    pub inline fn headerForPayload(
        self: MeasuredOutput,
        texture: TextureInfo,
    ) dds.Error!wire_header.Output {
        if (self.single_mip_pitch_word != 0) return self.headerWithPitch(
            self.single_mip_pitch_word,
        );
        const rows: RowLayout = .init(texture.format, self.row_alignment);
        const base = try rows.measure(.base(texture));
        return self.headerForBaseMip(texture.format, base);
    }

    inline fn headerWithPitch(self: MeasuredOutput, pitch: usize) dds.Error!wire_header.Output {
        var header = self.header;
        header.pitch_or_linear_size = std.math.cast(u32, pitch) orelse return error.SizeOverflow;
        return header;
    }
};

/// Which measured mip geometries the caller needs after sizing the output.
pub const RetainedMips = union(enum) {
    none,
    base: *RowLayout.Mip,
    /// Storage with at least one slot per mip level.
    all: []RowLayout.Mip,
};

/// Admits the complete output layout and stores the requested geometry.
pub inline fn measure(
    texture: TextureInfo,
    options: dds.WriteOptions,
    retained: RetainedMips,
) dds.Error!MeasuredOutput {
    try topology.checkOutputShape(texture, options.limits);
    var header = try wire_header.selectOutput(texture, options.header);
    const compressed = texture.format.isBlockCompressed();
    const alignment: u32 = switch (options.row_alignment) {
        .tight => 1,
        .dword => 4,
    };
    if (alignment != 1 and (header.isDx10() or compressed)) {
        if (compressed or options.header != .automatic) return error.UnsupportedFormat;
        // An explicit row policy takes precedence over the automatic header preference.
        header = try wire_header.selectOutput(texture, .legacy);
    }
    var single_mip_pitch_word: usize = 0;
    const chain = switch (retained) {
        .none => payload: {
            if (texture.mip_count != 1) {
                break :payload try mip_chain_size.measureChain(texture, alignment, null);
            }
            var base: RowLayout.Mip = undefined;
            const measured = try mip_chain_size.measureChainAndBase(
                texture,
                .init(texture.format, alignment),
                options.limits,
                &base,
            );
            single_mip_pitch_word = if (compressed) base.plane_bytes else base.row_pitch;
            break :payload measured;
        },
        .all => |storage| try mip_chain_size.measureChain(texture, alignment, storage),
        .base => |base| try mip_chain_size.measureChainAndBase(
            texture,
            .init(texture.format, alignment),
            options.limits,
            base,
        ),
    };
    const chain_count = try topology.chainCount(texture);
    const footprint = try chain.fileFootprint(chain_count, header.byteCount());
    try footprint.checkLimits(options.limits);
    return .{
        .header = header,
        .row_alignment = alignment,
        .chain_bytes = chain.byte_count,
        .footprint = footprint,
        .single_mip_pitch_word = single_mip_pitch_word,
    };
}
