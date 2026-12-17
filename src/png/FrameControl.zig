//! Instructions for displaying one rectangle on an animated PNG canvas. Draw it using `blend`, show
//! it for `delay`, then apply `dispose` before drawing the next frame in this play. The values are
//! copies and can outlive the PNG.

const FrameControl = @This();

/// Sequence number shared by frame control and frame data chunks. Use the frame's `index` to find
/// its position in the animation.
sequence: u32,
/// Nonzero frame raster width in stored pixels.
width: u32,
/// Nonzero frame raster height in stored pixels.
height: u32,
/// Left edge in stored pixels within the complete canvas.
x: u32,
/// Top edge in stored pixels within the complete canvas.
y: u32,
/// Exact declared display interval.
delay: Delay,
/// Disposal applied before advancing beyond this displayed frame.
dispose: Disposal,
/// Composition of this frame onto the current output buffer.
blend: Blend,

/// Display time in seconds is `numerator` divided by `effectiveDenominator()`. Keep the fraction
/// until converting to your clock's units to avoid rounding short delays down to zero.
pub const Delay = struct {
    /// Encoded numerator; zero requests the next frame as soon as the caller can show it.
    numerator: u16,
    /// Encoded denominator; preserved even when zero has the effective value 100.
    denominator: u16,

    /// Returns 100 for an encoded zero, otherwise the original denominator. The player leaves
    /// waiting and any minimum delay to your application.
    pub fn effectiveDenominator(self: Delay) u16 {
        return if (self.denominator == 0) 100 else self.denominator;
    }
};

/// Before drawing the next frame, `none` keeps the picture, `background` clears this rectangle to
/// transparent black and `previous` restores what was underneath. On the first frame, `previous`
/// clears the rectangle.
pub const Disposal = enum(u8) { none, background, previous };

/// `source` replaces every pixel in the rectangle, including transparent pixels. `over` uses alpha
/// to mix the new colors with the existing picture.
pub const Blend = enum(u8) { source, over };
