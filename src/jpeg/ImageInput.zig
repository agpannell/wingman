//! Describes one picture using borrowed samples. Each component can point into a separate array or
//! into the same packed pixels at a different offset. The encoder reads the supplied colors and
//! sample grids directly. Convert colors, reduce resolution and orient the picture beforehand if
//! needed.
//!
//! Keep the component records and samples alive and unchanged through encoding. When preparing
//! repeated writes, keep them until the prepared picture is released.

const ImageInput = @This();

/// Width of the full picture in pixels, even when some components have fewer columns.
width: u16,
/// Height of the full picture in pixels, even when some components have fewer rows.
height: u16,
/// Bits per native sample. DCT uses 8 or 12. Predictive coding uses 2 through 16.
precision: u8 = 8,
/// One through four components in frame order, with distinct identifiers.
components: []const Component,
/// Color meaning and polarity of the supplied components.
color: Color = .unspecified,

/// What each component means, in frame order. For example, selecting `rgb` tells the writer that
/// the first three components already contain red, green and blue samples.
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

/// One channel of the picture. To find its column count, multiply the picture width by this
/// component's horizontal sampling factor, divide by the largest horizontal factor and round up.
/// Apply the same rule vertically. Equal factors give full resolution.
pub const Component = struct {
    /// Unique identifier stored in the frame and its scan headers. It can differ from the array
    /// index.
    id: u8,
    /// Horizontal sampling factor from 1 through 4.
    horizontal_sampling: u8 = 1,
    /// Vertical sampling factor from 1 through 4.
    vertical_sampling: u8 = 1,
    /// Unscaled codes, starting at this component's first sample.
    samples: Samples,
    /// Distance to the next sample of this component in the same row, in elements. Use 1 for a
    /// separate plane or 3 for packed RGB triples.
    pixel_stride: usize = 1,
    /// Distance between row starts, in elements including any padding. Zero uses this component's
    /// column count times `pixel_stride`.
    row_stride: usize = 0,
    /// Entropy table destination for DC coefficients or predictive differences.
    dc_table: u2 = 0,
    /// Entropy table destination for DCT AC coefficients.
    ac_table: u2 = 0,
    /// Quantization table destination for DCT coding.
    quantization_table: u2 = 0,
};

/// Storage starting at this component's first sample. Count strides in elements of the selected
/// slice. For example, a stride of 3 in `words` advances by six bytes.
pub const Samples = union(enum) {
    /// Unscaled codes of at most eight bits.
    bytes: []const u8,
    /// Unscaled codes of up to sixteen bits in native byte order.
    words: []const u16,
};
