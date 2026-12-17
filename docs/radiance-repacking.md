# Change Radiance compression without changing the pixels

Use **repacking** when you want a different way to store an existing
picture. Wingman reads each row or column as four-byte pixels and
writes new packets. It copies the original header byte for byte,
including comments, record order, line endings and the resolution
line. The picture keeps its color basis, dimensions and scan order.

This matters even for black. A pixel with exponent zero decodes to
black regardless of its first three bytes. Converting it to floating
point and writing it again would turn `5, 6, 7, 0` into `0, 0, 0, 0`.
Repacking keeps all four bytes.

## Repack a complete file

This picture contains eight identical pixels in one row. Flat storage
takes 32 bytes for the row. Component run-length encoding (RLE)
records the repeated bytes separately for each of the four components.
Here it takes 12 bytes, including the scanline marker.

```zig
const std = @import("std");
const radiance = @import("wingman").radiance;
const encode = radiance.encode;

test "compress a row and recover the exact original file" {
    const header = "#?RADIANCE\r\n# Example\r\nFORMAT=32-bit_rle_rgbe\r\n\r\n-Y 1 +X 8\r\n";
    const row: [8][4]u8 = @splat(.{ 5, 6, 7, 0 });
    const original = header ++ std.mem.asBytes(&row);
    const source = try radiance.Source.open(original, .{});
    const allocator = std.testing.allocator;
    const compressed = try encode.repackAlloc(allocator, source, .{ .packets = .component_rle });
    defer allocator.free(compressed);
    try std.testing.expectEqualSlices(u8, header, compressed[0..header.len]);
    try std.testing.expectEqual(header.len + 12, compressed.len);

    const packed_source = try radiance.Source.open(compressed, .{});
    const options: encode.RepackOptions = .{ .packets = .flat };
    const layout = packed_source.header.layout;
    const needed = try encode.scratchBytes(layout, options.packets, options.limits);
    const scratch = try allocator.alloc(u8, needed);
    defer allocator.free(scratch);
    const size = try encode.repackedSize(packed_source, scratch, options);
    const output = try allocator.alloc(u8, size);
    defer allocator.free(output);
    const restored = try encode.repackInto(packed_source, output, scratch, options);
    try std.testing.expectEqualSlices(u8, original, restored);
}
```

The original file used flat storage, so returning to flat storage
reproduces the entire file. Two encoders can split compressed runs
differently. For compressed files, compare the header and
[reconstructed scanlines](radiance-inspection.md#read-stored-scanlines)
when checking for preservation.

`encode.RepackOptions.packets` selects the
[packet mode](radiance-writing.md#choose-how-to-store-the-bytes).
The example asks for `.component_rle` explicitly because the default
`.automatic` chooses flat storage for a scanline of eight pixels.
Compression can also make a picture larger. Use `repackedSize` to
compare choices when size matters.

## Choose who supplies the buffers

[Open the original file](radiance-inspection.md#read-the-header-and-original-records)
and keep its bytes unchanged throughout each call. `Source.open`
checks the header. All three repacking functions also check the
pixel packets and the end of the file before reporting success.

| Function | What you supply | What you get |
| --- | --- | --- |
| `repackAlloc` | Allocator, source and options | An independent file. Free the returned slice with the same allocator. |
| `repackedSize` | Source, scratch and options | Exact file size in bytes, including the header. |
| `repackInto` | Source, destination, scratch and options | The written prefix of the destination. Spare bytes stay untouched. |

For caller buffers, use `encode.scratchBytes` with the source layout
and the **output** packet mode and limits. Keep the entire source,
scratch and destination slices separate. Scratch can change on
failure. Every error leaves the destination unchanged.

## When a pixel looks like a packet

In flat or legacy storage, three leading bytes of `1, 1, 1` tell a
reader to repeat the previous pixel. Certain first pixels starting
with `2, 2` can also look like a component RLE header. Wingman reports
`ReservedPacketMarker` if a reader would mistake a pixel for one of
these instructions.

The following component packet repeats the value 1 eight times for
each of the first three components and 0 eight times for the exponent.
Each reconstructed pixel is `1, 1, 1, 0`. The default mode would
write this short row flat, so the test retries with component RLE.

```zig
const std = @import("std");
const radiance = @import("wingman").radiance;
const encode = radiance.encode;

test "keep a pixel that would look like a repeat count" {
    const header = "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 8\n";
    const packet = [_]u8{ 2, 2, 0, 8, 136, 1, 136, 1, 136, 1, 136, 0 };
    const source = try radiance.Source.open(header ++ packet, .{});
    var scratch: [96]u8 = undefined;
    var output: [128]u8 = @splat(0xaa);
    try std.testing.expectError(
        error.ReservedPacketMarker,
        encode.repackInto(source, &output, &scratch, .{}),
    );
    for (output) |byte| try std.testing.expectEqual(0xaa, byte);
    const options: encode.RepackOptions = .{ .packets = .component_rle };
    const result = try encode.repackInto(source, &output, &scratch, options);
    const reopened = try radiance.Source.open(result, .{});
    var raw: [8][4]u8 = undefined;
    var lines = try reopened.scanlines(&raw);
    const line = (try lines.next()) orelse return error.MissingRow;
    for (line.pixels) |pixel| try std.testing.expectEqual([4]u8{ 1, 1, 1, 0 }, pixel);
    try std.testing.expect((try lines.next()) == null);
}
```

Component RLE supports scanline lengths from 8 through 32,767.
If the required output mode cannot represent a stored pixel, keep
the original file or decide whether you can accept a change to the
pixel bytes. [Writing a new picture](radiance-writing.md) lets you
change the layout or values.

## Check limits and errors

The source keeps its [read limits](radiance-inspection.md#check-inspection-limits-and-errors).
`RepackOptions.limits` applies to the new picture, including the
copied header. Raising an output limit cannot relax a source limit.

Each output pass counts the source packet bytes and one visit per
source pixel in addition to the [usual writing work](radiance-writing.md#check-limits-and-errors).
`repackAlloc` and `repackedSize` budget one pass each. `repackInto`
budgets two to verify the source and capacity before writing.

- `encode.RepackError` covers [source packet failures](radiance-inspection.md#read-stored-scanlines),
  packet markers, output planning, header and resource limits, short
  scratch and overlapping storage.
- `encode.RepackIntoError` adds `DestinationTooSmall`. Check the size
  again if the source or packet mode changed.
- `encode.RepackAllocError` adds `OutOfMemory`.

[Back to Radiance HDR](radiance.md) · [Encoder source](../src/radiance/encode.zig)
