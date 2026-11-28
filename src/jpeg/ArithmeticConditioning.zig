//! Parameters that classify arithmetic-coded differences by magnitude and AC coefficients by
//! frequency. The selected class determines which probability estimate to update for each binary
//! decision. The JPEG defaults apply until a Define Arithmetic Conditioning record replaces them.

/// Difference magnitude bounds for DCT DC and predictive scans.
dc: [4]Difference = @splat(.{}),
/// Last zigzag position in the low-frequency AC group, from 1 through 63 at each destination.
ac: [4]u6 = @splat(5),

/// JPEG's logarithmic bounds for the small difference class, with `lower <= upper`.
pub const Difference = struct {
    /// Magnitudes up through 2^(lower−1) use the zero class. At zero, only zero does.
    lower: u4 = 0,
    /// Remaining magnitudes up through 2^upper use the small positive or negative class.
    upper: u4 = 1,
};
