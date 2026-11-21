# Radiance HDR

Radiance pictures store light intensities in four bytes per pixel for uses such as environment
lighting and rendered HDR images. RGBE stores red, green and blue mantissas. XYZE uses the same
layout for CIE XYZ. Both use one exponent byte shared by the three components. The resolution
record describes dimensions and which rows or columns the file stores first.
[Radiance picture format](https://radsite.lbl.gov/radiance/refer/filefmts.pdf#page=28).

Run `zig build radiance-example` to open a small RGBE picture and verify the decoded pixels.
[Executable example](../examples/radiance.zig).

| Task | Public API |
| --- | --- |
| Inspect an immutable picture and its original header records | `Source.open`, `Source.records` |
| Recover exact four-byte samples in file order | `Source.scanlines` |
| Decode a whole image or a crop | `decode.alloc`, `decode.into`, `decode.regionInto` |
| Consume rows from complete or incremental input | `decode.RowReader`, `decode.StreamDecoder` |

## Inspect and decode

`Source.open` checks the header and resolution record. Keep its encoded bytes live and unchanged
while using the source, its record slices or its raw scanline iterator. `Source.header` copies the
layout and numeric metadata. `Source.Options.assume_legacy_rgbe` accepts missing `FORMAT` only
for an identified `RADIANCE` or `RGBE` header. A complete decode or a scanline traversal through
`null` verifies the packet stream and exact end of the picture.

`decode.alloc` returns a tightly packed, top-left raster of `[3]f32` pixels. Release it with
`DecodedImage.deinit` and the allocator that created it. For reusable storage, ask
`decode.requirements` for the destination and raw scanline lengths in pixels. A caller-buffer
decode preserves the destination on failure and leaves row padding and spare capacity untouched.
Cropping checks every packet and converts only the selected pixels.

```zig
const std = @import("std");
const wingman = @import("wingman");
const radiance = wingman.radiance;

pub fn loadCrop(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    region: wingman.ImageRegion,
    pixels: [][3]f32,
) !radiance.DecodedImage.View {
    const source = try radiance.Source.open(bytes, .{});
    const sizes = try radiance.decode.requirements(source, region, 0);
    const scratch = try allocator.alloc([4]u8, sizes.scanline_pixels);
    defer allocator.free(scratch);
    return radiance.decode.regionInto(source, region, pixels, scratch, .{});
}
```

The crop view borrows `pixels` independently of the temporary scanline. Supply at least
`sizes.destination_pixels` triples. A stride of zero packs the rows tightly. The pixel at
`region.x, region.y` becomes the first pixel of the returned view.

## Interpret stored color

By default, decoded samples preserve the file's component basis and brightness. Each nonblack
component expands to the midpoint `(mantissa + 0.5) * 2^(exponent - 136)`. An exponent byte of
zero produces black. RGBE with omitted primaries uses the Radiance defaults.

`decode.Options` lets the caller choose a target basis, how to interpret a producer's `GAMMA`
record, and whether to undo cumulative `EXPOSURE` and `COLORCORR`. Undoing corrections divides
by their factors in the source basis after any requested linearization. A conversion between
different white points can use Sharp adaptation. The returned `ColorDescription` identifies the
basis, transfer and units. Explicit conversion can yield signed values and reports finite-range
failures. [Radiance RGB and XYZ conversion](https://radsite.lbl.gov/radiance/man_html/ra_xyze.1.html).

## Consume rows

`Source.scanlines` yields exact stored words from one encoded row or column at a time.
`ScanLayout.rasterPosition` maps its scanline and sample indices to top-left coordinates.
`decode.RowReader` instead lends left-to-right floating-point rows from an opened source. Size
its backing with `RowReader.requirements` and use each row before calling `next` again.

When the file stores rows, the reader can lend them as it decodes them. Their `y` coordinates
follow the file's vertical direction and the rows are provisional until verification reaches
the end. When the file stores columns, the reader accumulates the selected rectangle and lends
top-to-bottom rows after it verifies the boundary.

For disposable fragments, reset a `decode.StreamDecoder` with scratch for the longest split
header line, including its terminator. Call `step` and retire the accepted prefix reported in
`consumed`. Resubmit any unconsumed suffix. At `need_storage`, supply disjoint scanline and pixel
backing through `setStorage`. A final fragment can include data or be empty. Continue through
row events to `complete` to verify physical EOF. Row views expire at the next advance.

## Resource limits

`Limits` bounds dimensions, encoded and decoded sizes, header bytes and record count, scratch and
work. Stage scratch separately from immutable input and caller output. Work counts bytes and
codec passes, including packet verification before a caller-buffer decode. Header inspection can succeed
before a later packet or color failure. [Limit fields](../src/radiance/Limits.zig).
