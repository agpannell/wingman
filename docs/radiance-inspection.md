# Inspect a Radiance picture

Use `radiance.Source.open` to find the picture dimensions, color format
and storage order before allocating space for pixels. Opening reads
through the resolution line. It leaves the pixel data unchecked.

| What you want to keep | How long it stays valid |
| --- | --- |
| A copy of `source.header` | Independent of the file bytes |
| `source`, its identifier and original records | While the input bytes stay alive and unchanged |
| A scanline's pixels | Until you advance the iterator or reuse or free its buffer |

Run each test with the [package setup](../README.md#use-it-in-a-project).
For a first look at how the pixels store light, see [Radiance HDR](radiance.md).

## Read the header and original records

A producer can record exposure more than once. The header gives you
the combined factor. The record iterator shows each original line,
including unknown settings and text such as the command that created
the picture.

This example stops the input after the resolution line on purpose.
The header is complete, but the first attempt to read pixels fails.

```zig
const std = @import("std");
const radiance = @import("wingman").radiance;

test "inspect exposure and producer notes before reading pixels" {
    const text = "#?RADIANCE\n" ++
        "render indoor scene\n" ++
        "FORMAT=32-bit_rle_rgbe\n" ++
        "EXPOSURE=4\n" ++
        "SOFTWARE= Studio A\n" ++
        "EXPOSURE=0.5\n\n" ++
        "-Y 1 +X 2\n";
    const source = try radiance.Source.open(text, .{});
    try std.testing.expectEqualStrings("RADIANCE", source.identifier.?);
    try std.testing.expectEqual(radiance.Source.Format.rgbe, source.header.format);
    try std.testing.expectEqual(2.0, source.header.metadata.exposure);
    try std.testing.expectEqual(text.len, source.header.pixel_data_offset);

    var records = source.records();
    const command = records.next() orelse return error.MissingCommand;
    try std.testing.expectEqualStrings("render indoor scene", command.text);
    try std.testing.expect(command.assignment() == null);

    var exposures: usize = 0;
    var software: ?[]const u8 = null;
    while (records.next()) |record| {
        const field = record.assignment() orelse continue;
        if (std.mem.eql(u8, field.name, "EXPOSURE")) exposures += 1;
        if (std.mem.eql(u8, field.name, "SOFTWARE")) software = field.value;
    }
    try std.testing.expectEqual(2, exposures);
    try std.testing.expectEqualStrings(" Studio A", software.?);

    var scratch: [2][4]u8 = undefined;
    var lines = try source.scanlines(&scratch);
    try std.testing.expectError(error.TruncatedPixels, lines.next());
}
```

`Source.bytes` is the full slice passed to `open`. `identifier` is the
optional text after the initial `#?`. `record_bytes` keeps the lines
between that identifier and the blank separator, including their line
endings. `records()` starts a fresh `Source.RecordIterator` there.
Its `remaining` slice shrinks as `next()` returns each `Source.Record`,
then `null`. Earlier records still refer to the original file.

`record.text` omits the LF or CRLF line ending. `assignment()` returns
a `Record.Assignment` when the line starts with a name immediately
followed by `=`. The name starts with an ASCII letter or underscore
and can also contain digits after the first character. Case matters.
The `value` keeps everything after the first equals sign, including
the space before “Studio A”.

### Use the copied values

`Source.Header.layout` describes the pixel grid. `pixel_data_offset`
is the byte offset where the first pixel packet should start.
`format` is a `Source.Format` selected by the `FORMAT` record.

| Record value | Format | Components |
| --- | --- | --- |
| `32-bit_rle_rgbe` | `.rgbe` | Red, green, blue |
| `32-bit_rle_xyze` | `.xyze` | CIE X, Y, Z |

`header.metadata` holds a `Source.Metadata` value. The first three
settings below multiply together across repeated records. A missing
multiplier defaults to 1. The last two fields default to `null`.

| Record | Field | Meaning |
| --- | --- | --- |
| `EXPOSURE` | `exposure` | Brightness multiplier already applied to the samples |
| `COLORCORR` | `color_correction` | Three multipliers, accumulated separately for each component |
| `PIXASPECT` | `pixel_aspect_ratio` | Physical pixel height divided by width |
| `PRIMARIES` | `primaries` | Last set of xy coordinates for red, green, blue and white, in that order |
| `GAMMA` | `gamma` | Last positive gamma value supplied by the producer |

In the test the exposure is 4 × 0.5 = 2. The default decoder keeps
the stored brightness. See [how to undo exposure](radiance-color.md#undo-exposure-and-color-correction)
when comparing pictures from different exposures.

### Open older files

The usual `Source.Options` value is `.{}`. A file with a supported
`FORMAT` can omit the identifier. If you know an older producer
omitted `FORMAT`, set `.assume_legacy_rgbe = true`. This works only
with `#?RADIANCE` or `#?RGBE` and a missing format. An explicit
unsupported format still fails.

## Follow the file order

A **scanline** is one complete row or column in the file. The first
axis on the resolution line tells you how to move from one scanline
to the next. The second tells you how to move within each one.

| Sign and axis | Direction | `ScanLayout.Order` field |
| --- | --- | --- |
| `+X` | Left to right | `horizontal = .left_to_right` |
| `-X` | Right to left | `horizontal = .right_to_left` |
| `-Y` | Top to bottom | `vertical = .top_to_bottom` |
| `+Y` | Bottom to top | `vertical = .bottom_to_top` |

For the [letter grid](image-region.md#choose-the-pixels), the default
`-Y 3 +X 4` stores three rows of four pixels. Switching to `+X 4 +Y 3`
stores four columns of three pixels. The picture stays the same.

```text
Top-left picture       File order
A B C D                -Y 3 +X 4    ABCD  EFGH  IJKL
E F G H                +X 4 +Y 3    IEA   JFB   KGC   LHD
I J K L
```

`ScanLayout.width` and `height` always refer to the picture.
`order.scanlines` is `.rows` for Y first or `.columns` for X first.
Use `source.header.layout` for an opened file. If you already have
just the resolution text, parse it directly.

```zig
const std = @import("std");
const radiance = @import("wingman").radiance;

test "map the first stored column back to the picture" {
    const layout = try radiance.ScanLayout.parseResolution("+X 4 +Y 3");
    try std.testing.expectEqual(12, layout.pixelCount());
    try std.testing.expectEqual(4, layout.scanlineCount());
    try std.testing.expectEqual(3, layout.scanlineLength());

    const bottom = layout.rasterPosition(0, 0).?;
    try std.testing.expectEqual(0, bottom.x);
    try std.testing.expectEqual(2, bottom.y);
    try std.testing.expectEqual(0, layout.rasterPosition(0, 2).?.y);
    try std.testing.expect(layout.rasterPosition(4, 0) == null);

    var buffer: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try layout.writeResolution(&writer);
    try std.testing.expectEqualStrings("+X 4 +Y 3\n", writer.buffered());
}
```

`pixelCount()` returns the exact product as a `u64`. `scanlineCount()`
counts stored rows or columns. `scanlineLength()` counts pixels in
one such line. `rasterPosition(line, offset)` takes two zero-based
indices and returns a `ScanLayout.Position` or `null` outside the grid.
Its `x` counts from the left and `y` from the top. The first stored
pixel here is I at (0, 2).

`parseResolution` takes the line **without** its terminator. Give each
signed uppercase axis once with a positive decimal `u32` dimension.
Spaces and tabs separate the parts. `ScanLayout.ParseError` contains
`InvalidResolution`. The standalone parser checks syntax and range.
Opening a picture also applies your dimension limit.

`writeResolution` writes a single space between parts and adds LF.
`ScanLayout.WriteError` includes `InvalidExtent` for a zero dimension
before any write and `WriteFailed` if the writer fails, possibly after
writing a prefix. Flush a buffered file writer yourself.

## Read stored scanlines

Use `source.scanlines` to recover the exact four bytes of each pixel
before [floating-point conversion](radiance.md#why-four-bytes-become-three-numbers).
A packet describes one or more samples. Wingman unpacks plain samples,
legacy runs of repeated pixels and runs stored separately for each
component. The iterator gives you the same pixel layout in every case.

The test uses the column order above. It also tries a file with one
extra byte. Both inputs produce four columns. Only the next call can
confirm that the picture ended exactly there.

```zig
const std = @import("std");
const radiance = @import("wingman").radiance;

test "recover the picture and check the byte after its last column" {
    const header = "FORMAT=32-bit_rle_rgbe\n\n+X 4 +Y 3\n";
    var file: [header.len + 12 * 4 + 1]u8 = undefined;
    @memcpy(file[0..header.len], header);
    for ("IEAJFBKGCLHD", 0..) |letter, i| {
        file[header.len + i * 4 ..][0..4].* = .{ letter, 0, 0, 136 };
    }
    file[file.len - 1] = 0xff;

    const picture = file[0 .. file.len - 1];
    const source = try radiance.Source.open(picture, .{});
    const layout = source.header.layout;
    var scratch: [3][4]u8 = undefined;
    var lines = try source.scanlines(&scratch);
    var letters: [12]u8 = @splat(0);
    while (try lines.next()) |line| {
        for (line.pixels, 0..) |pixel, offset| {
            const pos = layout.rasterPosition(line.index, @intCast(offset)).?;
            letters[pos.y * 4 + pos.x] = pixel[0];
        }
    }
    try std.testing.expectEqualStrings("ABCDEFGHIJKL", &letters);

    const extra = try radiance.Source.open(&file, .{});
    var unchecked = try extra.scanlines(&scratch);
    for (0..4) |_| _ = try unchecked.next();
    try std.testing.expectError(error.TrailingData, unchecked.next());
}
```

Supply at least `layout.scanlineLength()` elements of type `[4]u8`.
Keep the entire buffer separate from the file. `Source.ScanlinesError`
reports `ScratchTooSmall` for a short slice, `OverlappingStorage` for
overlap, `ScratchBudgetExceeded` for a line over the scratch limit or
`SizeOverflow` if its byte size cannot fit on this platform.

`Source.Scanlines.next` returns a `Scanlines.Scanline`. Its `index`
counts from zero in file order. Its `pixels` borrow the same `storage`
prefix each time. Copy any samples you need before advancing, even
if the next call might fail. A final `null` confirms exact end of input.

The iterator tracks the next `index`, `scanlines_left`, `remaining`
bytes and `work_left`. Let `next` manage these fields. A
`Source.Scanlines.Error` can mean `InvalidPacket`, `TruncatedPixels`,
`TrailingData` or `WorkBudgetExceeded`. Scratch can change on failure.
The iterator saves the first error in `failure` and repeats it on
further calls. Start again with `source.scanlines` for a fresh traversal.

## Check inspection limits and errors

Set `Source.Options.limits` before opening. The source keeps a copy in
`limits` for later traversal. These [resource limits](radiance.md#resource-limits)
apply independently. Zero allows no use of that resource.

| `radiance.Limits` field | Default | What counts |
| --- | --- | --- |
| `maximum_encoded_bytes` | 160 MiB | Entire input, including the header |
| `maximum_header_bytes` | 1 MiB | Through the LF ending the resolution line |
| `maximum_header_records` | 4096 | Nonempty lines between the optional identifier and the blank separator |
| `maximum_dimension` | 65,536 | Width or height in pixels |
| `maximum_scratch_bytes` | 192 MiB | For raw traversal, one complete scanline |
| `maximum_work_units` | 1,073,741,824 | Header bytes, then packet bytes and reconstructed pixels during traversal |

`Source.OpenError` identifies what stopped inspection.

| Error | What to check |
| --- | --- |
| `TruncatedHeader` | Look for a missing line ending, separator or resolution line. |
| `InvalidHeader` | Check for an empty identifier or embedded control characters. Tabs are allowed. |
| `MissingFormat`, `DuplicateFormat`, `UnsupportedFormat` | Check the spelling and number of `FORMAT` assignments. |
| `InvalidMetadata` | Check numeric syntax, finite values and positive multipliers, including their products. |
| `InvalidResolution` | Check the signed axes and dimensions. |
| `EncodedBudgetExceeded`, `MetadataLimitExceeded` | Check total bytes, header bytes and record count. |
| `DimensionBudgetExceeded`, `WorkBudgetExceeded` | Check the dimensions and the work needed to read the header. |

[Back to Radiance HDR](radiance.md) · [Source](../src/radiance/Source.zig) ·
[Scan layout](../src/radiance/ScanLayout.zig)
