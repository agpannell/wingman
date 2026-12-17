//! Locate tables in TrueType and OpenType fonts. A table holds one kind of information, such as
//! character mappings or glyph outlines. A directory lists their four-byte names (tags) and where
//! to find their bytes.
//!
//! Use [Directory.open](#wingman.sfnt.Directory.open) on a standalone font or the bytes selected
//! from a [DFONT file](#wingman.dfont.Container). For a TTC or OTC collection, use
//! [Collection.open](#wingman.sfnt.Collection.open) and select a face. Its tables can be shared
//! with other faces, so their offsets refer to the complete collection.
//!
//! Opening a directory checks table ranges. Use [find](#wingman.sfnt.Directory.find) to look up a
//! unique tag or [table](#wingman.sfnt.Directory.table) to inspect records in file order. Check
//! checksums separately. Wingman leaves table interpretation and rendering to the caller. Keep the
//! original bytes alive and unchanged until the last use. No allocation is needed.
//!
//! [OpenType file organization](https://learn.microsoft.com/en-us/typography/opentype/spec/otff)

const checksums = @import("sfnt/checksums.zig");

pub const Directory = @import("sfnt/Directory.zig");
pub const Collection = @import("sfnt/Collection.zig");

pub const checksum = checksums.checksum;
pub const checksum_target = checksums.target;

test {
    _ = Directory;
    _ = Collection;
    _ = checksums;
}
