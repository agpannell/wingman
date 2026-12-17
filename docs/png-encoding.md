# Write a still PNG

Start with the pixels you have in memory. Describe their layout with
`png.ImageInput`, then choose who supplies the storage for the finished
file. The encoder returns bytes you can save to disk or send over a network.

| What you already have | Where to start |
| --- | --- |
| Four bytes per pixel in red, green, blue, alpha order | [Write a two-pixel PNG](png.md#inspect-and-decode) with `ImageInput.rgba8`. |
| Four 16-bit values per pixel | [Keep all 16 bits](#keep-all-16-bits) with `ImageInput.rgba16`. |
| Grayscale, RGB, a palette or space between rows | [Describe the rows](#describe-the-rows) yourself. |
| A reusable destination and temporary memory | [Reserve storage](#reserve-storage) before calling `encode.into`. |
| Captions, camera settings or a color profile | [Write metadata](png-metadata.md#write-metadata) with the picture. |
| Several frames to play in sequence | Use the [animation encoder](png-animation-encoding.md). |

## Keep all 16 bits

A sample is one number in a pixel, such as its red intensity. A 16-bit
sample has 65536 possible values. Passing a slice of `u16` lets the
encoder arrange each pair of bytes in the order PNG expects.

Run the examples with the [Zig 0.17.0 package setup](../README.md#use-it-in-a-project).

```zig
const std = @import("std");
const png = @import("wingman").png;

test "save and recover a 16-bit pixel" {
    const allocator = std.testing.allocator;
    const pixel = [_]u16{ 0x1234, 0x5678, 0x9abc, 0xffff };
    const input = try png.ImageInput.rgba16(&pixel, 1, 1);
    const bytes = try png.encode.alloc(allocator, input, .{});
    defer allocator.free(bytes);

    var image = try png.decode.rgbaAlloc(u16, allocator, bytes, .{});
    defer image.deinit(allocator);
    try std.testing.expectEqualSlices(u16, &pixel, image.texels);
}
```

`rgba8` and `rgba16` take exactly `width * height * 4` elements. Alpha
is opacity, from zero for transparent to the largest sample for opaque.
Keep the color channels independent of alpha. For example, half-opaque
red in RGBA8 is `.{ 255, 0, 0, 128 }`.

Both helpers borrow your pixels. Keep all inputs, including any palette,
transparency and metadata, alive and unchanged until encoding finishes.
`encode.alloc` uses the supplied allocator for the file and temporary
storage. Only the file remains yours to free.

## Describe the rows

Set `width` and `height` in pixels, each from 1 through 2147483647.
Choose `color_type` from `png.ColorType`. Its `channels()` method counts
the numbers stored per pixel. `bit_depth` gives the bits in each number.

| Color type | Samples in one pixel, in order | Allowed bit depths |
| --- | --- | --- |
| `.grayscale` | Brightness | 1, 2, 4, 8, 16 |
| `.truecolor` | Red, green, blue | 8, 16 |
| `.indexed` | One position in the palette, starting at zero | 1, 2, 4, 8 |
| `.grayscale_alpha` | Brightness, alpha | 8, 16 |
| `.rgba` | Red, green, blue, alpha | 8, 16 |

Supply `samples` as one of two `png.Samples` layouts. In either layout,
start at the top left, move across each row and continue down the picture.

- `.packed_bytes` takes `bytes` and a `stride` in bytes. Below eight bits,
  start with the high bits of each byte. Start every row on a fresh byte.
  At sixteen bits, put the high byte of each sample first.
- `.words` takes `values` and a `stride` in `u16` elements. Use it only
  for sixteen-bit samples in the machine's native order.

Stride is the distance from one row start to the next. Zero, the default,
puts rows back to back. A packed row needs `width * channels * bit_depth`
bits, rounded up to whole bytes. A word row needs `width * channels`
words. A larger stride leaves a gap between rows. You can end the slice
immediately after the last pixel of the last row.

### Pack palette indices and skip padding

Suppose each pixel is either red or blue. A single bit selects one of the
two colors. The first three bits of `0b01000000` select red, blue, red.
The next row reverses them. A spare byte between the rows makes the stride
two. The palette gives red partial opacity and leaves blue opaque.

```zig
const std = @import("std");
const png = @import("wingman").png;

test "write two padded rows of palette indices" {
    const allocator = std.testing.allocator;
    const rows = [_]u8{ 0b01000000, 0xff, 0b10100000 };
    const input: png.ImageInput = .{
        .width = 3,
        .height = 2,
        .color_type = .indexed,
        .bit_depth = 1,
        .samples = .{ .packed_bytes = .{ .bytes = &rows, .stride = 2 } },
        .palette = &.{ .{ 255, 0, 0 }, .{ 0, 0, 255 } },
        .transparency = .{ .palette = &.{128} },
    };
    const bytes = try png.encode.allocWithScratch(allocator, allocator, input, .{
        .interlace = .adam7,
    });
    defer allocator.free(bytes);

    var image = try png.decode.rgbaAlloc(u8, allocator, bytes, .{});
    defer image.deinit(allocator);
    const red = [_]u8{ 255, 0, 0, 128 };
    const blue = [_]u8{ 0, 0, 255, 255 };
    const expected = red ++ blue ++ red ++ blue ++ red ++ blue;
    try std.testing.expectEqualSlices(u8, &expected, image.texels);
}
```

An indexed picture needs a `palette` of 1 to 256 RGB triples of bytes.
The bit depth must be able to address every entry, and every pixel must
refer to an existing entry. For example, two bits allow four entries.
If you supply only three, index 3 fails validation. Truecolor and RGBA
pictures can carry a suggested palette of up to 256 colors while keeping
their original samples. Grayscale pictures cannot have a palette.

Choose `transparency` from `png.Transparency`. The encoder stores this
information in a tRNS chunk when needed.

| Choice | Effect |
| --- | --- |
| `.none` (default) | No separate transparency record. Use this for layouts with their own alpha channel. |
| `.{ .grayscale = 3 }` | Make every grayscale sample equal to 3 transparent. The value must fit the bit depth. |
| `.{ .truecolor = .{ 255, 0, 255 } }` | Make this exact RGB triple transparent. Use the original sample values at the picture's bit depth. |
| `.{ .palette = &.{ 128, 0 } }` | Set alpha for the first two palette entries. Remaining entries are opaque. An empty list omits the record. |

## Choose how to store the file

For an owned file, use one of these functions. Each returns an exact-sized
slice. Free it with the output allocator. Scratch space is temporary memory
for work such as filtering and compression.

| Function | When to use it |
| --- | --- |
| `encode.alloc(allocator, input, options)` | Start here when one allocator can supply both kinds of storage. |
| `encode.allocWithScratch(output, scratch, input, options)` | Choose separate allocators for the result and temporary work. The example above uses the same allocator for both roles. |
| `encode.allocWithRetention(output, scratch, input, options, retention)` | Supply a temporary byte slice to keep compressed pixels while the encoder measures the file. |

Measuring first lets the encoder request exactly the output space it
needs. If the compressed pixel stream fits in temporary storage, the
encoder can copy it into the result. Otherwise it compresses the pixels
again. `allocWithScratch` keeps up to 4 KiB. `allocWithRetention` uses
your slice instead. Its full length counts toward the scratch limit.
Keep it separate from all inputs and allocations. Its contents may change
even on failure.

`alloc` can also reserve a safe upper bound within the scratch budget,
write once and shrink the allocation. If shrinking fails, it releases that
reservation and writes again. To avoid a second compression pass when
you can reserve the upper bound yourself, use `into`.

## Reserve storage

`encode.requirements` checks the input and options without allocating
or compressing. The returned `encode.Requirements` tells you how much
storage to reserve. Use the same input and options for `encode.into`.

| Field | What it measures |
| --- | --- |
| `output_bytes` | Destination capacity for the entire file, including metadata and chunk framing. |
| `workspace_bytes` | Total temporary buffer size, including alignment padding and row storage. |
| `workspace_extra_bytes` | Row storage already included in that total. Pass this smaller number to either workspace initializer. |
| `filtered_bytes` | Uncompressed bytes sent to zlib, including one filter byte for each row in each nonempty pass. |

This example gives the encoder one byte too little, checks that it left
the destination untouched, then retries using the full capacity. Finally,
it sets the file size limit one byte below the successful result.

```zig
const std = @import("std");
const png = @import("wingman").png;

test "reserve enough space and keep only the written bytes" {
    const allocator = std.testing.allocator;
    const input = try png.ImageInput.rgba8(&.{ 1, 2, 3, 255 }, 1, 1);
    const options: png.encode.Options = .{ .filter = .{ .fixed = .none } };
    const plan = try png.encode.requirements(input, options);
    try std.testing.expectEqual(5, plan.filtered_bytes);

    const backing = try allocator.alloc(u8, plan.workspace_bytes);
    defer allocator.free(backing);
    const workspace = try png.encode.Workspace.initBuffer(backing, plan.workspace_extra_bytes);
    const output = try allocator.alloc(u8, plan.output_bytes);
    defer allocator.free(output);

    @memset(output, 0xaa);
    const short = output[0 .. output.len - 1];
    try std.testing.expectError(
        error.OutputTooSmall,
        png.encode.into(input, short, workspace, options),
    );
    try std.testing.expect(std.mem.allEqual(u8, output, 0xaa));

    const file = try png.encode.into(input, output, workspace, options);
    const source = try png.Source.open(file, .{});
    try std.testing.expectEqual(1, source.width);
    try std.testing.expect(std.mem.allEqual(u8, output[file.len..], 0xaa));

    // Keep the same buffer, but lower the permitted file size.
    var limited = options;
    limited.limits.maximum_output_bytes = file.len - 1;
    _ = try png.encode.requirements(input, limited);
    try std.testing.expectError(
        error.OutputBudgetExceeded,
        png.encode.into(input, output, workspace, limited),
    );
}
```

`into` allocates nothing. Save only the returned slice. It borrows the
beginning of `output` and remains valid until you overwrite or free that
storage. Keep inputs, workspace and destination separate. You can reuse
the workspace immediately after the call.

### Manage the workspace

`encode.Workspace.minimum_bytes` covers compression state and alignment.
`try png.encode.Workspace.byteCount(extra_bytes)` adds row storage to
that amount. Even small pictures need substantial compression state.
Prefer a reusable buffer or an allocation over a large local array.

- `initBuffer(backing, extra_bytes)` borrows your buffer at its current
  address. Keep it there and release it yourself as in the example.
- `initAlloc(allocator, extra_bytes)` allocates the entire buffer.
  Bind the result to a `var` and call `workspace.deinit(allocator)` once
  after the last use.

Leave `allocation` (the reserved bytes), `state` (the compressor) and
`extra` (row storage) unchanged. Copies share memory. Use one copy at a
time. Before reusing it for another picture, check the new requirements.

## Tune the encoder

`png.encode.Options` defaults to ordinary rows, adaptive filtering,
level 6 compression, empty [metadata](png-metadata.md#write-metadata)
and the standard [limits](#handle-errors-and-limits). These choices
preserve the samples.

### Row order and chunk size

`interlace` selects `png.Interlace`. With `.none`, rows arrive in order.
With `.adam7`, seven passes fill in more detail as data arrives. Supply
ordinary rows in both cases. The encoder gathers each pass itself.

`data_chunk_bytes` limits the compressed payload of each IDAT image
data chunk. It ranges from 1 to 2147483647 and defaults to the maximum.
Each additional chunk costs 12 bytes and one record. All share a single
zlib stream, so splitting the data does not restart compression.

### Filters and compression

A filter predicts the next byte from nearby bytes and saves the
difference. For a smooth gradient, many differences might be identical
and easy to compress. Decoding reverses the prediction exactly.

`filter` takes a `png.encode.Filter`. The default `.adaptive` tries all
five predictors on each row. It adds up the absolute values of the
differences interpreted as signed bytes and chooses the lowest score.
Ties favor the first entry in this table. To skip the search, choose a
`.fixed` predictor from `png.encode.Filter.Type`.

| Predictor | Value subtracted from the current byte |
| --- | --- |
| `.none` | Zero |
| `.sub` | The corresponding byte of the pixel to the left |
| `.up` | The corresponding byte in the previous row |
| `.average` | The average of left and up, rounded down |
| `.paeth` | The neighbor closest to left plus up minus upper left, trying left, up and upper left in that order |

Missing neighbors count as zero. Below eight bits the left neighbor
is the previous packed byte. Each Adam7 pass starts with a fresh row
history.

`compression` takes `png.encode.Compression`, the same type as
[zlib's compression settings](zlib-reference.md#encode-options-and-compression).
Level 0 stores data without compressing it. Higher levels through 9
generally spend more time looking for repeated data. PNG sets
`lazy_lookahead` to `.automatic`, which reduces the search at ordinary
level 6 and uses full lookahead elsewhere. Set `options.compression.level`
to keep that policy. Replacing the whole compression value defaults to
`.full` unless you specify otherwise.

## Handle errors and limits

The `ImageInput.Error` checks cover `InvalidImageExtent` for a zero or
oversized axis, `InvalidTexelCount` for a mismatched slice and
`SizeOverflow` for arithmetic that cannot fit. A manually described
picture is checked when you plan or encode it.

| Failure | What to check |
| --- | --- |
| `InvalidSampleDepth`, `InvalidRowStride`, `InvalidTexelCount` | Match the layout, units and amount of storage to the rows. |
| `InvalidPalette`, `InvalidPaletteIndex`, `InvalidTransparency` | Check the palette size, every index and the transparency choice for the color type. |
| `InvalidOptions`, `InvalidDataChunkSize` | Check the compression settings and IDAT size. |
| `WorkspaceTooSmall`, `OutputTooSmall` | Reserve the full capacities. These errors from short buffers occur before `into` writes. |
| `SizeOverflow`, `OutOfMemory` | A size calculation overflowed or an allocator could not supply the requested storage. |

`encode.Workspace.Error` covers short workspace storage, size overflow
and allocation failure. `png.encode.Error` also includes animation,
[metadata](png-metadata.md#handle-invalid-metadata) and
[compression errors](zlib-reference.md#error-names).

The encoder writes each chunk's data between its length and type at the
front and its checksum at the end. `IncompletePayload` means the writer
reached the checksum with fewer bytes than declared. `PayloadComplete`
means it tried to finish the same chunk twice. `WriteFailed` can occur
when buffered data will not fit. The encoder manages these steps internally.
Discard the partial file on failure. If either payload error occurs with
valid input and separate buffers, keep the input and options for a bug report.

Use `options.limits` (`png.Limits`) to bound each cost separately.

| Field | Default | Failure and what counts |
| --- | --- | --- |
| `maximum_pixels` | 67,108,864 | `PixelBudgetExceeded` counts width times height. |
| `maximum_output_bytes` | 512 MiB | `OutputBudgetExceeded` checks the finished PNG, including every chunk. |
| `maximum_scratch_bytes` | 192 MiB | `ScratchBudgetExceeded` covers temporary storage, including any supplied retention buffer. |
| `maximum_work_units` | 1,073,741,824 | `WorkBudgetExceeded` covers estimated row preparation, filtering, palette checks and metadata. Compression settings control the search for repeated data separately. |
| `maximum_records` | 1,048,576 | `MetadataLimitExceeded` counts chunks, including each IDAT, and checked ICC and Exif records. |
| `maximum_metadata_bytes` | 1 MiB | `MetadataLimitExceeded` covers the 13-byte image header payload, palette, transparency and selected metadata. |

The destination capacity can exceed the permitted file size. A successful
plan still leaves the final byte and record counts to be checked when
writing. If `into` fails after writing has begun, discard the contents.
Only a successful return identifies a complete PNG.
