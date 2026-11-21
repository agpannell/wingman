//! The meaning of a decoded Radiance sample triple. Basis identifies the components, transfer
//! describes their relationship to light, and units reflect the selected exposure and correction
//! policy. This value has no borrowed backing.

/// RGB primaries or CIE 1931 XYZ.
basis: Basis,
/// Linear components or unchanged values with a producer's GAMMA declaration.
transfer: Transfer,
/// Brightness scale of the decoded values.
units: Units,

/// The component basis of a Radiance sample triple.
pub const Basis = union(enum) {
    /// Three RGB components using these chromaticities.
    rgb: Primaries,
    /// The CIE 1931 X, Y and Z tristimulus components.
    xyz,
};

/// CIE 1931 chromaticities. Each pair is in x, y order.
pub const Primaries = struct {
    /// Red primary.
    red: [2]f64,
    /// Green primary.
    green: [2]f64,
    /// Blue primary.
    blue: [2]f64,
    /// White point that unit RGB represents.
    white: [2]f64,

    /// Default Radiance picture primaries and equal-energy white.
    pub const radiance: Primaries = .{
        .red = .{ 0.640, 0.330 },
        .green = .{ 0.290, 0.600 },
        .blue = .{ 0.150, 0.060 },
        .white = .{ 1.0 / 3.0, 1.0 / 3.0 },
    };
};

/// How a sample relates to linear light.
pub const Transfer = union(enum) {
    /// The components describe linear light.
    linear,
    /// Values retain an uninterpreted, non-unit GAMMA declaration.
    producer_gamma: f64,
};

/// Brightness scale after applying the selected correction policy.
pub const Units = enum {
    /// The file's scale, including any exposure and color corrections already applied.
    stored,
    /// Original Radiance RGB scale in watts per square meter per steradian.
    radiometric,
    /// Original XYZ scale. Y represents luminance in candelas per square meter.
    photometric,
};
