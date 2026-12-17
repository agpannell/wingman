//! Inspect the color profile that accompanies a picture. An ICC profile describes how device values
//! relate to reference colors. A color management system uses that information to convert pixels
//! for another device.
//!
//! Start with the complete uncompressed profile. For JPEG, assemble the numbered fragments. For
//! PNG, expand the compressed profile. Pass exactly the resulting bytes and a tag count limit to
//! [Profile.open](#wingman.icc.Profile.open).
//!
//! Read the header fields, [list tags](#wingman.icc.Profile.tag) in table order or
//! [find a tag](#wingman.icc.Profile.find) by its four-byte signature. Keep the source alive and
//! unchanged while using a profile, tag or body slice. Inspection needs no allocator or cleanup.
//!
//! Wingman checks v2 and v4 storage. It leaves tag contents, required tags, agreement with image
//! channels and color conversion to the caller.
//!
//! [ICC v2](https://www.color.org/specification/ICC.1-2001-04.pdf) and
//! [ICC v4](https://www.color.org/specification/ICC.1-2022-05.pdf) define the profile layouts.

pub const Profile = @import("icc/Profile.zig");

test {
    _ = Profile;
}
