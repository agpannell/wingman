//! DDS texture geometry and stored sample declarations. Layout supplies the values read from a
//! file. For writing, supply positive base extents and use one for each unused spatial axis.

const dds = @import("../dds.zig");

/// Logical width of mip zero, in texels.
width: u32,
/// Logical height of mip zero, in texels. A 1D texture uses one.
height: u32 = 1,
/// Number of depth planes at mip zero. Only volumes can use more than one.
depth: u32 = 1,
/// Number of spatial axes, independently of array layers or cube faces.
dimension: Dimension = .two,
/// Number of array elements, counting cubes as elements. A volume uses one.
array_count: u32 = 1,
/// Bits in Face order. Zero denotes a texture without cube faces. Nonzero requires a square 2D
/// texture. DX10 cubes use all six bits, and legacy cubes may omit faces.
face_mask: u6 = 0,
/// Number of stored mips including the base. Count at least one and stop at or before 1×1×1.
mip_count: u32 = 1,
/// Concrete storage layout for each texel or compressed block.
format: dds.Format,
/// Declared color transfer, separate from storage layout.
transfer: Transfer = .unspecified,
/// Declared meaning and association of alpha samples.
alpha_mode: AlphaMode = .unknown,

/// DDS spatial dimensionality. A 3D texture stores consecutive depth planes at each mip.
pub const Dimension = enum { one, two, three };

/// Cube face order in DDS storage. The names describe the file's coordinate convention.
pub const Face = enum(u3) {
    positive_x,
    negative_x,
    positive_y,
    negative_y,
    positive_z,
    negative_z,

    /// Returns this face's bit in TextureInfo.face_mask.
    pub fn bit(self: Face) u6 {
        return @as(u6, 1) << @backingInt(self);
    }
};

/// Bits for all six cube faces in TextureInfo.face_mask.
pub const all_faces: u6 = 0b111111;

/// Color transfer declared by a concrete DXGI format.
pub const Transfer = enum {
    /// The format makes no explicit transfer declaration.
    unspecified,
    /// The format declares sRGB for its color channels.
    srgb,
};

/// Alpha interpretation from a DX10 header or the implied premultiplication of DXT2 and DXT4.
/// Reading and writing preserve the stored samples for every mode.
pub const AlphaMode = enum(u3) {
    /// The file leaves alpha interpretation to the caller.
    unknown = 0,
    /// Color samples are independent of alpha.
    straight = 1,
    /// Color samples are already scaled by alpha.
    premultiplied = 2,
    /// The file declares that the alpha content is fully opaque.
    @"opaque" = 3,
    /// The fourth channel carries data with caller-defined meaning.
    custom = 4,
};
