//! Select fonts from a Macintosh data-fork resource file (.dfont). Its resource map lists named
//! kinds of data. Each `sfnt` reference counts as one face, in list order.
//!
//! Call [Container.open](#wingman.dfont.Container.open) on the complete file, then
//! [faceBytes](#wingman.dfont.Container.faceBytes) with a zero-based index. Pass just those bytes
//! to [Directory.open](#wingman.sfnt.Directory.open). Table offsets start at the beginning of the
//! selected font. All views share the original bytes, so keep them alive and unchanged. No
//! allocation is needed.
//!
//! This reader works on resource file bytes supplied by the caller. It does not locate resource
//! forks, unpack AppleDouble or MacBinary wrappers, decompress resources or read NFNT/POST fonts.

pub const Container = @import("dfont/Container.zig");

test {
    _ = Container;
}
