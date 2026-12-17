//! Controls which observations share a probability estimate during arithmetic coding. Keep `.{}`
//! for the JPEG defaults. Changing these groups affects how many bits the encoder uses, while
//! preserving the values it encodes.
//!
//! Each component selects slots with `dc_table` and `ac_table`. Only selected slots that differ
//! from the defaults need a Define Arithmetic Conditioning (DAC) record in the file.

/// Classify differences in block averages or predictive samples by magnitude and sign.
dc: [4]Difference = @splat(.{}),
/// Last zigzag position in the low-frequency group for AC magnitude coding. Each slot accepts 1
/// through 63. The default groups positions 1 through 5 together.
ac: [4]u6 = @splat(5),

/// Exponents that separate the zero, small and large difference classes. The default puts zero in
/// its own class, magnitudes 1 and 2 in the small classes and larger magnitudes in the large
/// classes. Positive and negative differences have separate small and large classes.
pub const Difference = struct {
    /// Magnitudes up to 2^(lower−1) share the zero class. At zero, only zero does. This exponent
    /// must be no greater than `upper`.
    lower: u4 = 0,
    /// Remaining magnitudes up to 2^upper belong to the small classes.
    upper: u4 = 1,
};
