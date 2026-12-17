//! Describe the canvas and the rectangles to draw in order. The first frame fills the canvas unless
//! you supply a separate poster for still viewers. Every frame and the poster share one color
//! layout. Keep all input slices alive and unchanged until
//! [encoding](#wingman.png.encode.animation.alloc) finishes.

const format = @import("format.zig");
const FrameControl = @import("FrameControl.zig");

const ColorType = format.ColorType;
const Samples = format.Samples;
const Transparency = format.Transparency;
const Delay = FrameControl.Delay;
const Disposal = FrameControl.Disposal;
const Blend = FrameControl.Blend;

/// Positive 31-bit canvas width.
width: u32,
/// Positive 31-bit canvas height.
height: u32,
/// Channels in each pixel, in [ColorType](#wingman.png.ColorType) order.
color_type: ColorType,
/// Bits per channel or palette index, shared by every rectangle and the poster.
bit_depth: u8,
/// Borrowed RGB table, empty by default. Required for indexed color and optional as a suggested
/// palette for truecolor/RGBA; keep it unchanged through encoding.
palette: []const [3]u8 = &.{},
/// Transparent sample values or palette opacity for the entire file. Leave this at `.none` when
/// each pixel already carries alpha.
transparency: Transparency = .none,
/// At least one frame, in display order. A separate poster is outside this list.
frames: []const Frame,
/// Optional full-size picture for still viewers. Playback starts on transparent black even when a
/// poster is present. With null, frame zero must cover the canvas at (0, 0).
poster: ?Samples = null,
/// Number of complete plays, up to 2147483647. The default zero repeats indefinitely.
play_count: u32 = 0,

/// One rectangle to draw. Supply only the pixels inside it. The viewer uses
/// [FrameControl](#wingman.png.FrameControl) to combine them with the previous picture.
pub const Frame = struct {
    /// Width in pixels. Must be positive and fit between `x` and the right edge.
    width: u32,
    /// Height in pixels. Must be positive and fit between `y` and the bottom edge.
    height: u32,
    /// Distance from the left edge of the canvas in pixels.
    x: u32 = 0,
    /// Distance from the top edge of the canvas in pixels.
    y: u32 = 0,
    /// Rows of this rectangle. [Samples](#wingman.png.Samples) defines the stride units.
    samples: Samples,
    /// Display time as a fraction of a second. A denominator of zero means hundredths and is stored
    /// unchanged.
    delay: Delay,
    /// What to do with this rectangle before drawing the next frame. The default keeps it. On frame
    /// zero, `.previous` has the same effect as `.background`.
    dispose: Disposal = .none,
    /// Replace the rectangle with `.source` or mix using alpha with `.over`. Supply colors before
    /// multiplication by alpha in either case.
    blend: Blend = .source,
};
