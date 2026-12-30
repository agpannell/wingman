//! A bit marks one texel in a 4×4 block. Bit zero is the top-left texel and each row uses four
//! consecutive bits. Fitters use these masks to exclude padding or select a palette region.

const std = @import("std");

/// Select the top-left rectangle of logical texels in an edge block.
pub fn rectangle(columns: usize, rows: usize) u16 {
    std.debug.assert(columns >= 1 and columns <= 4);
    std.debug.assert(rows >= 1 and rows <= 4);
    // Repeat the column bits in each row, then discard rows below the image.
    const column_bits = (@as(u16, 1) << @intCast(columns)) - 1;
    const row_bits = @as(u16, 0xffff) >> @intCast(4 * (4 - rows));
    return (column_bits * 0x1111) & row_bits;
}

test rectangle {
    for (1..5) |rows| {
        for (1..5) |columns| {
            const mask = rectangle(columns, rows);
            for (0..16) |index| {
                const inside = index / 4 < rows and index % 4 < columns;
                try std.testing.expectEqual(inside, mask & (@as(u16, 1) << @intCast(index)) != 0);
            }
        }
    }
}

/// Translate a row-major texel mask to the lanes used by the fit scorers.
pub fn lanes(mask: u16) @Vector(16, bool) {
    return @bitCast(mask);
}

test lanes {
    var mask: u16 = 0x8103;
    std.mem.doNotOptimizeAway(&mask);
    const selected: [16]bool = lanes(mask);
    for (selected, 0..) |lane, index| {
        try std.testing.expectEqual(mask & (@as(u16, 1) << @intCast(index)) != 0, lane);
    }
}
