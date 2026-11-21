//! Wire markers and limits shared by both Radiance packet directions.

pub const maximum_component_length = 32767;

/// The first word may signal component RLE, subject to the physical scanline length.
pub fn componentLength(word: [4]u8) ?u16 {
    if (word[0] != 2 or word[1] != 2 or word[2] >= 128) return null;
    return (@as(u16, word[2]) << 8) | word[3];
}

pub fn legacyRepeat(word: [4]u8) bool {
    return word[0] == 1 and word[1] == 1 and word[2] == 1;
}
