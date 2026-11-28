//! Native samples to encode as one JPEG frame. Component dimensions follow the frame's sampling
//! factors. Samples already have the selected color meaning, polarity and orientation.

const ImageInput = @This();

/// Stored width in samples of the largest horizontal sampling factor.
width: u16,
/// Stored height in lines of the largest vertical sampling factor.
height: u16,
/// Bits per native sample. DCT uses 8 or 12. Predictive coding uses 2 through 16.
precision: u8 = 8,
/// One through four components in frame order, with distinct identifiers.
components: []const Component,
/// Color meaning and polarity of the supplied components.
color: Color = .unspecified,

/// Meaning and polarity of native samples. Encoding applies the declared coding to these channels.
pub const Color = enum {
    /// Omit a color declaration.
    unspecified,
    /// One luminance component.
    grayscale,
    /// Red, green and blue. Emit Adobe transform zero.
    rgb,
    /// Luma, blue difference and red difference. Emit JFIF or Adobe transform one.
    ycbcr,
    /// Direct cyan, magenta, yellow and black. Zero means no ink.
    cmyk,
    /// Inverted CMYK. Emit Adobe transform zero.
    adobe_cmyk,
    /// YCbCr with inverted black. Emit Adobe transform two.
    ycck,
};

/// Strided native samples for one component. Storage can interleave several components.
pub const Component = struct {
    /// Identifier stored in the frame and its scan headers.
    id: u8,
    /// Horizontal sampling factor from 1 through 4.
    horizontal_sampling: u8 = 1,
    /// Vertical sampling factor from 1 through 4.
    vertical_sampling: u8 = 1,
    /// Unscaled codes, starting at this component's first sample.
    samples: Samples,
    /// Elements between adjacent samples. Use the channel count for packed pixels.
    pixel_stride: usize = 1,
    /// Elements between row starts. Zero uses logical width times pixel stride.
    row_stride: usize = 0,
    /// Entropy table destination for DC coefficients or predictive differences.
    dc_table: u2 = 0,
    /// Entropy table destination for DCT AC coefficients.
    ac_table: u2 = 0,
    /// Quantization table destination for DCT coding.
    quantization_table: u2 = 0,
};

/// Storage for a component's native sample codes.
pub const Samples = union(enum) {
    /// Unscaled codes of at most eight bits.
    bytes: []const u8,
    /// Unscaled codes of up to sixteen bits in native byte order.
    words: []const u16,
};
