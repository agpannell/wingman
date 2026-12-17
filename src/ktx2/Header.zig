//! Describes the largest stored level and how the texture is arranged. You can keep a copy after
//! releasing the file. When writing, supply the same declarations to TextureInput. Use levelCount
//! to iterate stored levels even when the file declares zero.
const ktx2 = @import("../ktx2.zig");
const Header = @This();

/// Vulkan VkFormat numeric identifier, or zero when the descriptor alone identifies the format.
vk_format: u32,
/// Component or packed-word size in bytes. Block-compressed and undefined formats use one.
type_size: u32 = 1,
/// Nonzero width of the largest mip in texels.
width: u32,
/// Height of the largest mip in texels, or zero for a one-dimensional texture.
height: u32 = 0,
/// Depth of the largest mip in texels, or zero for a non-volume texture.
depth: u32 = 0,
/// Declared array layers; zero means a non-array texture, distinct from a one-element array.
layers: u32 = 0,
/// One for ordinary textures, six for cube faces in +X, -X, +Y, -Y, +Z, -Z order.
faces: u32 = 1,
/// A zero count stores one level and asks the caller to generate smaller levels. Wingman does not
/// generate them. Block-compressed formats need an explicit count.
levels: u32 = 1,
/// Extra compression applied to the texture data for storage.
supercompression: ktx2.Supercompression = .none,

/// Number of encoded levels, including the one stored when the declaration is zero.
pub fn levelCount(self: Header) u32 {
    return @max(1, self.levels);
}
