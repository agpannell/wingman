# Radiance HDR

Radiance pictures store light intensities in four bytes per pixel for uses such as environment
lighting and rendered HDR images. RGBE stores red, green and blue mantissas. XYZE uses the same
layout for CIE XYZ. Both use one exponent byte shared by the three components. The resolution
record describes dimensions and which rows or columns the file stores first.
[Radiance picture format](https://radsite.lbl.gov/radiance/refer/filefmts.pdf#page=28).

Run `zig build radiance-example` to write a small RGBE picture, open its header and verify the
decoded pixels. [Executable example](../examples/radiance.zig).

| Task | Public API |
| --- | --- |
| Inspect an immutable picture and its original header records | `Source.open`, `Source.records` |
| Recover exact four-byte samples in file order | `Source.scanlines` |
| Decode a whole image or a crop | `decode.alloc`, `decode.into`, `decode.regionInto` |
| Consume rows from complete or incremental input | `decode.RowReader`, `decode.StreamDecoder` |
| Write floating-point pixels as a picture | `ImageInput`, `encode.alloc`, `encode.into` |
| Write one file-order scanline at a time | `encode.StreamEncoder` |
| Re-encode packets while preserving the header and words | `encode.repackAlloc`, `encode.repackInto` |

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

## Write or repack

Describe top-left row-major samples with `ImageInput`. Its layout selects file order and its
basis selects RGBE or XYZE. Float input must be finite and nonnegative, with each value below 2^127.
Metadata declares the color and brightness the supplied samples already have. The default
black cutoff is the Radiance cutoff at 1e-32. Use `encode.Quantization.full_range` to preserve
greatest components down to 2^-128.

The default traversal is `-Y +X`. Automatic packet selection uses component RLE for scanlines
17 through 32767 pixels long and flat storage elsewhere. Explicit component RLE also supports
lengths from 8 through 16. Flat and legacy RLE can write wider scanlines under the selected
limits. The packet mode stays uniform throughout the picture.

Use `encode.scratchBytes` to size workspace and `encode.encodedSize` for the exact byte count.
`encode.alloc` returns an exact-length allocation after encoding into a bounded reservation.
Free the returned bytes with the original allocator. `encode.into` preserves the destination
on failure and returns the used prefix on success.

`encode.StreamEncoder` sends complete rows or columns in file order to a caller's
`std.Io.Writer`. It validates each scanline before writing it. An I/O failure can leave a prefix
and ends the session. `finish` checks that the declared number of scanlines was supplied. The
caller flushes the writer.

Use repacking to change packet coding while keeping the original header, record order and exact
stored words. When a flat or legacy literal would be interpreted as a packet marker, the repack
reports `ReservedPacketMarker`. Component RLE can represent those words at supported lengths.

## Resource limits

`Limits` bounds dimensions, encoded and decoded sizes, header bytes and record count, scratch and
work. Stage scratch separately from immutable input and caller output. Work counts bytes and
codec passes, including verification before a transactional write. Header inspection can succeed
before a later packet or color failure. [Limit fields](../src/radiance/Limits.zig).
