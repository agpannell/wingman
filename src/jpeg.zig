//! Read or write a JPEG picture. Start with [Source.open](#wingman.jpeg.Source.open) for one
//! complete picture or [Source.openPrefix](#wingman.jpeg.Source.openPrefix) when more bytes follow.
//! Read `source.header` for dimensions and precision. Use
//! [rgbaAlloc](#wingman.jpeg.decode.rgbaAlloc) for display pixels or
//! [nativeAlloc](#wingman.jpeg.decode.nativeAlloc) for the original sample layout. Keep the JPEG
//! bytes alive and unchanged while using the source.
//!
//! Read display density from JFIF, color declarations from Adobe markers, and camera attributes
//! such as orientation from Exif. Assemble ICC color profile fragments before calling
//! `wingman.icc.Profile.open`. Use `Source.thumbnails` to find previews and `decode` to recover
//! their pixels. `MultiPicture` selects complete JPEGs from a Multi-Picture Format index, as in an
//! MPO file. Keep the encoded bytes alive and unchanged while using borrowed views.
//!
//! Inspection checks marker, frame and scan structure and leaves table and coded-sample
//! interpretation to pixel decoders. JFIF follows ITU-T T.871 and ICC fragmentation follows ICC.1.
//! See [ITU-T T.81](https://www.w3.org/Graphics/JPEG/itu-t81.pdf) for the picture framing.
//!
//! `decode` reads baseline Huffman JPEG and both Huffman and arithmetic variants of sequential and
//! progressive DCT at eight or twelve bits and predictive coding at two through sixteen bits. A
//! hierarchical picture can refine its component planes over several frames. Choose native planes,
//! opaque RGBA or an RGBA crop on the stored grid. The complete-source row reader verifies the
//! picture before lending rows. The fragment decoder lends rows after the end-of-image marker. Wait
//! for its completion event before publishing those rows.
//! [RowReader](#wingman.jpeg.decode.RowReader) and
//! [StreamDecoder](#wingman.jpeg.decode.StreamDecoder).
//!
//! `ImageInput` describes native samples for `encode` to write as one JPEG frame. Choose sequential
//! or progressive DCT, or predictive coding with a point transform. Select Huffman tables or
//! arithmetic conditioning and set sampling, color, restarts and application metadata. Preparation
//! reports the exact byte count for repeated writes into caller storage.

pub const ImageInput = @import("jpeg/ImageInput.zig");
pub const MultiPicture = @import("jpeg/MultiPicture.zig");
pub const Source = @import("jpeg/Source.zig");
pub const decode = @import("jpeg/decode.zig");
pub const encode = @import("jpeg/encode.zig");

test {
    _ = Source;
    _ = ImageInput;
    _ = MultiPicture;
    _ = decode;
    _ = encode;
}
