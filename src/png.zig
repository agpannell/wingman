//! Read and write PNG pictures and animated PNG (APNG) frames. A PNG stores a compressed stream of
//! pixel rows in one or more IDAT chunks. Each chunk has a checksum. APNG adds frame data, timing
//! and instructions for combining frames.
//!
//! Use [Source.open](#wingman.png.Source.open) to inspect a complete file without allocating. Keep
//! the encoded bytes unchanged while using the source, its metadata or its chunks. To keep just the
//! dimensions and sample layout, copy the [header](#wingman.png.Source.header).
//!
//! For pixels, pass the encoded bytes directly to [rgbaAlloc](#wingman.png.decode.rgbaAlloc).
//! Choose `u8` or `u16` per channel. Release the result with `image.deinit(allocator)`. Decoding
//! preserves separate alpha and leaves color and orientation transforms to the caller.
//! [Limits](#wingman.png.Limits) bounds storage and work independently of the image dimensions.
//!
//! Use `decode.Workspace` and `decode.rgbaInto` to reuse storage. Errors preserve the destination
//! unless you explicitly allow partial output. Region and row readers select a rectangle.
//! `decode.StreamDecoder` accepts fragments. Its sequential rows remain provisional until
//! completion.
//!
//! `AnimationSource` inspects APNG controls. `decode.animation.alloc` owns each local frame.
//! `Animation(Sample).Player` borrows the animation and composes frames on a retained canvas
//! without allocating during playback. Schedule the next frame using `FrameControl.Delay`.
//!
//! Use `ImageInput` for one picture and `AnimationInput` for a sequence. `encode.alloc` returns
//! owned PNG bytes. `encode.into` uses caller storage. Both static and animated encoders support
//! metadata, filtering and Adam7 interlacing. For individual records, use `Chunk.Iterator` and
//! `Chunk.writeInto`. See the [PNG specification](https://www.w3.org/TR/2025/REC-png-3-20250624/).

const std = @import("std");
const image_decoding = @import("png/image_decode.zig");
const region_decoding = @import("png/region_decode.zig");
const row_reading = @import("png/row_reader.zig");
const stream_decoding = @import("png/stream_decoder.zig");
const raster_decoding = @import("png/raster_decoder.zig");
const decode_backing = @import("png/decode_workspace.zig");
const animation_decoding = @import("png/animation.zig");
const image_encoding = @import("png/image_encode.zig");
const animation_encoding = @import("png/animation_encode.zig");
const raster_encoding = @import("png/raster_encode.zig");
const encode_backing = @import("png/encode_workspace.zig");
const metadata_encoding = @import("png/metadata_encode.zig");
const metadata = @import("png/metadata.zig");
const filters = @import("png/scanline_filters.zig");
const RgbaConverter = @import("png/RgbaConverter.zig");
const ChunkWriter = @import("png/ChunkWriter.zig");
const format = @import("png/format.zig");
const zlib = @import("zlib.zig");
const allocation = @import("common/allocation.zig");
const TestImage = @import("png/testdata/TestImage.zig");

pub const Source = @import("png/Source.zig");
pub const Header = @import("png/Header.zig");
pub const Chunk = @import("png/Chunk.zig");
pub const Limits = @import("png/Limits.zig");
pub const ImageInput = @import("png/ImageInput.zig");
pub const AnimationInput = @import("png/AnimationInput.zig");
pub const AnimationSource = @import("png/AnimationSource.zig");
pub const FrameControl = @import("png/FrameControl.zig");
pub const DecodedImage = image_decoding.DecodedImage;
pub const Animation = animation_decoding.Animation;
pub const Metadata = metadata.Metadata;
pub const ColorType = format.ColorType;
pub const Samples = format.Samples;
pub const Transparency = format.Transparency;
pub const Interlace = format.Interlace;

/// Recover complete images, selected regions, complete-source rows or fragmented-input rows.
/// Backing, publication and borrowed-output contracts are specific to each operation.
pub const decode = struct {
    pub const Options = image_decoding.Options;
    pub const IntoOptions = image_decoding.IntoOptions;
    pub const Storage = decode_backing.Storage;
    pub const Workspace = decode_backing.Workspace;
    pub const Requirements = raster_decoding.Requirements;
    pub const RequirementsError = raster_decoding.Error;
    pub const IntoError = image_decoding.IntoError;
    pub const RegionOptions = region_decoding.Options;
    pub const RegionRequirements = region_decoding.Requirements;
    pub const View = region_decoding.View;
    pub const RowReader = row_reading.RowReader;
    pub const StreamDecoder = stream_decoding.StreamDecoder;
    pub const PaletteIndexPolicy = format.PaletteIndexPolicy;
    pub const Error = IntoError || stream_decoding.StreamError || animation_decoding.Error || std
        .mem.Allocator.Error;

    pub const rgbaAlloc = image_decoding.rgbaAlloc;
    pub const rgbaAllocWithScratch = image_decoding.rgbaAllocWithScratch;
    pub const rgbaInto = image_decoding.rgbaInto;
    pub const requirements = raster_decoding.requirements;
    pub const regionInto = region_decoding.into;
    pub const regionRequirements = region_decoding.requirements;

    /// Decode all frame rectangles. Use [alloc](#wingman.png.decode.animation.alloc) to own the
    /// pixels and [Animation](#wingman.png.Animation)'s Player to see each complete picture.
    pub const animation = struct {
        pub const Options = animation_decoding.Options;
        /// Includes `NotAnimatedPng` for a still picture, `InvalidApng` for broken frame controls
        /// and `FrameLimitExceeded` for too many frames, along with PNG and allocation errors.
        pub const Error = animation_decoding.Error || std.mem.Allocator.Error;
        pub const alloc = animation_decoding.alloc;
        pub const allocWithScratch = animation_decoding.allocWithScratch;
    };
};

/// Save an [ImageInput](#wingman.png.ImageInput) as a PNG. Use [alloc](#wingman.png.encode.alloc)
/// for an owned file or [into](#wingman.png.encode.into) for reusable storage. The animation
/// operations take an [AnimationInput](#wingman.png.AnimationInput) with frame controls.
pub const encode = struct {
    pub const Options = image_encoding.Options;
    pub const Requirements = image_encoding.Requirements;
    pub const Workspace = encode_backing.Workspace;
    /// Errors from writing a still picture or animation. Check the pixel layout, metadata and
    /// [limits](#wingman.png.Limits). A short destination gives `OutputTooSmall` and a short
    /// workspace gives `WorkspaceTooSmall`. Only use the returned bytes after success.
    pub const Error = image_encoding.Error || animation_encoding.Error;
    pub const Compression = zlib.encode.Compression;
    pub const Filter = filters.Filter;
    pub const alloc = image_encoding.alloc;
    pub const allocWithScratch = image_encoding.allocWithScratch;
    pub const allocWithRetention = image_encoding.allocWithRetention;
    pub const into = image_encoding.into;
    pub const requirements = image_encoding.requirements;

    /// Write an animated PNG from an [AnimationInput](#wingman.png.AnimationInput). Choose
    /// [alloc](#wingman.png.encode.animation.alloc) for an owned file or
    /// [into](#wingman.png.encode.animation.into) for a reusable destination.
    pub const animation = struct {
        pub const Options = animation_encoding.Options;
        pub const Requirements = animation_encoding.Requirements;
        pub const Error = animation_encoding.Error;
        pub const alloc = animation_encoding.alloc;
        pub const allocWithScratch = animation_encoding.allocWithScratch;
        pub const into = animation_encoding.into;
        pub const requirements = animation_encoding.requirements;
    };
};

/// Structure, metadata, raster, encoding, backing, allocation and resource failures.
pub const Error = decode.Error || encode.Error || Metadata.Error;

test {
    _ = Source;
    _ = Header;
    _ = Chunk;
    _ = ImageInput;
    _ = AnimationInput;
    _ = AnimationSource;
    _ = FrameControl;
    _ = format;
    _ = metadata;
    _ = Limits;
    _ = image_decoding;
    _ = region_decoding;
    _ = row_reading;
    _ = RgbaConverter;
    _ = filters;
    _ = raster_decoding;
    _ = stream_decoding;
    _ = image_encoding;
    _ = raster_encoding;
    _ = metadata_encoding;
    _ = animation_decoding;
    _ = animation_encoding;
    _ = encode_backing.Workspace;
    _ = decode_backing.Workspace(u8);
    _ = decode_backing.Workspace(u16);
    _ = allocation;
    _ = ChunkWriter;
    _ = TestImage;
}
