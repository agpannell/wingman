//! Resource shape and file order of array elements and cube faces.

const std = @import("std");
const dds = @import("../dds.zig");
const TextureInfo = dds.TextureInfo;

pub const maximum_mip_count = @bitSizeOf(u32);

/// Checks geometry and caller bounds and returns the number of stored chains per array element. The
/// header reader normalizes unused dimensions to one and supplies a positive mip count.
pub fn checkShape(texture: TextureInfo, limits: dds.Limits) dds.Error!u3 {
    if (texture.width == 0 or texture.array_count == 0) return error.InvalidDds;
    var chains_per_element: u3 = 1;
    const largest = if (texture.face_mask != 0) cube: {
        if (texture.dimension != .two or texture.width != texture.height) return error.InvalidDds;
        chains_per_element = @popCount(texture.face_mask);
        break :cube texture.width;
    } else if (texture.dimension == .three) volume: {
        if (texture.height == 0 or texture.depth == 0 or texture.array_count != 1)
            return error.InvalidDds;
        break :volume @max(texture.width, texture.height, texture.depth);
    } else plane: {
        if (texture.height == 0) return error.InvalidDds;
        break :plane @max(texture.width, texture.height);
    };
    if (texture.mip_count > 1) {
        const complete_mip_count = @as(u32, std.math.log2_int(u32, largest)) + 1;
        if (texture.mip_count > complete_mip_count) return error.InvalidDds;
    }
    if (largest > limits.maximum_extent or texture.mip_count > limits.maximum_mip_count) {
        return error.LimitExceeded;
    }
    return chains_per_element;
}

/// An ordinary texture has one chain per element and a zero face mask.
pub fn chainsPerElement(faces: u6) usize {
    return if (faces == 0) 1 else @popCount(faces);
}

pub fn storedFaceIndex(faces: u6, face: TextureInfo.Face) ?usize {
    // Complete cubes store faces in enum order. Partial cubes only store the present faces.
    if (faces == TextureInfo.all_faces) return @backingInt(face);
    const bit = face.bit();
    if (faces & bit == 0) return null;
    return @popCount(faces & (bit - 1));
}

/// Removes the next present face in file order. An ordinary texture has no face.
pub fn takeFace(faces: *u6) ?TextureInfo.Face {
    const mask = faces.*;
    if (mask == 0) return null;
    faces.* = mask & (mask - 1);
    return @fromBackingInt(@intCast(@ctz(mask)));
}

/// Whether an explicit face is the first one stored. A zero mask matches no face.
pub inline fn isFirstFace(faces: u6, face: TextureInfo.Face) bool {
    return @backingInt(face) == @ctz(faces);
}
