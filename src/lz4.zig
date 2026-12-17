//! Compress bytes for fast recovery by replacing repetitions with backward references. A raw
//! [block](#wingman.lz4.block) relies on its surrounding record for the encoded boundary. A
//! [frame](#wingman.lz4.frame) carries its own block sizes, options, and optional checksums.
//!
//! Use [block.encode.into](#wingman.lz4.block.encode.into) and
//! [block.decode.into](#wingman.lz4.block.decode.into) for complete raw blocks. Complete raw
//! decoding defaults to an exact output length. [HC](#wingman.lz4.block.encode.hc) uses separate
//! scratch and a bounded search to choose matches for the same block format.
//!
//! Use [frame.encode.into](#wingman.lz4.frame.encode.into) and
//! [frame.decode.into](#wingman.lz4.frame.decode.into) for standard version-1 frames. Decoding
//! defaults to the first frame and accepts spare output capacity. Use streaming workers when input
//! or output arrives in pieces, and advance by their returned progress counts.
//!
//! Use each encoder's bound to reserve complete output. The result borrows its used prefix. Codec
//! calls allocate nothing. Release allocated workspaces with their original allocator, and keep a
//! streaming worker's reservations stable and exclusive. Publish output after its selected block or
//! frame boundary and any required enclosing check succeeds.

pub const block = @import("lz4/block.zig");
pub const frame = @import("lz4/frame.zig");

/// Input for one raw or frame decoding step. Retire accepted bytes and preserve the final flag on
/// any unconsumed suffix.
pub const InputFragment = struct {
    /// Encoded bytes borrowed for this call.
    bytes: []const u8,
    /// This slice reaches the raw block boundary or the end of the frame input.
    final: bool = false,
};

/// Decoded extent for a complete operation. Both policies verify the selected encoded input. Raw
/// blocks default to exact output. Frames default to bounded output.
pub const OutputSize = enum {
    /// Accept spare destination capacity and return the number of bytes produced.
    bounded,
    /// Require the produced byte count to equal the destination length.
    exact,
};

test {
    _ = block;
    _ = frame;
}
