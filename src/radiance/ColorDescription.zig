//! Describes the three numbers in each decoded pixel. Check `basis` for the meaning of each
//! component, `transfer` before doing arithmetic with light, and `units` before comparing
//! brightness across pictures. A copy can outlive both the source and the decoded pixels.

/// RGB primaries or CIE 1931 XYZ.
basis: Basis,
/// Linear components or unchanged values with a producer's GAMMA declaration.
transfer: Transfer,
/// Brightness scale of the decoded values.
units: Units,

/// The color coordinates of the result. These can differ from the file's components when the caller
/// selects a target color space.
pub const Basis = union(enum) {
    /// Three RGB components using these chromaticities.
    rgb: Primaries,
    /// The CIE 1931 X, Y and Z tristimulus components.
    xyz,
};

/// The colors represented by the red, green and blue channels and their reference white. Each pair
/// gives CIE 1931 x and y coordinates, which describe color independently of brightness.
pub const Primaries = struct {
    /// Red primary.
    red: [2]f64,
    /// Green primary.
    green: [2]f64,
    /// Blue primary.
    blue: [2]f64,
    /// White point that unit RGB represents.
    white: [2]f64,

    /// Used for RGBE input without a PRIMARIES record. The equal-energy white has equal X, Y and Z
    /// components.
    pub const radiance: Primaries = .{
        .red = .{ 0.640, 0.330 },
        .green = .{ 0.290, 0.600 },
        .blue = .{ 0.150, 0.060 },
        .white = .{ 1.0 / 3.0, 1.0 / 3.0 },
    };
};

/// How a sample relates to linear light.
pub const Transfer = union(enum) {
    /// Doubling a component represents twice as much light in that component.
    linear,
    /// The producer declared this non-unit GAMMA. The decoder kept the values without applying a
    /// power. Check the producer's convention before treating them as linear.
    producer_gamma: f64,
};

/// Brightness scale after applying the selected correction policy.
pub const Units = enum {
    /// Exposure and color corrections remain in the values, even if the component basis changed.
    /// Check the source metadata before comparing brightness across files.
    stored,
    /// Original Radiance RGB scale in watts per square meter per steradian.
    radiometric,
    /// Original XYZ scale. Y represents luminance in candelas per square meter.
    photometric,
};
