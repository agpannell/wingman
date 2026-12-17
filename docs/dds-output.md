# Generate a DDS file in place

A program that draws a texture can put each sample directly
where it belongs in the finished file. `dds.TextureOutput` plans
the file before you draw. You provide the memory and write the
samples. Wingman writes the header when you finish.

If you already have the pixels or compressed blocks in another
buffer, [write them with TextureInput](dds-writing.md).

## Plan the file

Call `dds.TextureOutput.init(texture, options)` with a
[`dds.TextureInfo`](dds-inspection.md#identify-the-shape) and
[`dds.WriteOptions`](dds-writing.md#choose-a-header-and-row-alignment).
It checks the description and limits, then prepares the header
and a [`dds.Layout`](dds-layout.md). It can return
[`dds.Error`](dds.md#supported-declarations-and-failures).
It allocates nothing and retains no reference to your buffer.

Keep `layout` and `internal` unchanged. The header stored in the
plan must agree with the layout. Reserve `layout.file_size` bytes
for each file. You can reuse the plan as long as the description
and options stay the same.

## Draw into the full buffer

Take the [two-level luminance texture](dds.md#open-a-complete-file).
Each sample is one byte. Rounding each row up to four bytes gives
a 128-byte header followed by twelve bytes of **payload**, the
part of the file containing samples and padding.

| Row | Start in file | Start in payload | Sample bytes | Padding bytes |
| --- | --- | --- | --- | --- |
| First row | 128 | 0 | 3 | 1 |
| Second row | 132 | 4 | 3 | 1 |
| Thumbnail | 136 | 8 | 1 | 3 |

`output.payload(storage)` gives you a writable slice after the
header. It leaves the existing bytes alone. This example clears
the slice once so all five padding bytes are initialized. It
then writes the samples using offsets from the start of `storage`.

```zig
const std = @import("std");
const dds = @import("wingman").dds;

fn produceL8(storage: []u8, samples: [7]u8) ![]u8 {
    const output = try dds.TextureOutput.init(
        .{ .width = 3, .height = 2, .mip_count = 2, .format = .l8 },
        .{ .row_alignment = .dword },
    );
    @memset(try output.payload(storage), 0);
    const base = output.layout.slice(.{}).?;
    const tail = output.layout.slice(.{ .mip = 1 }).?;
    @memcpy(storage[base.offset..][0..3], samples[0..3]);
    @memcpy(storage[base.offset + base.row_pitch ..][0..3], samples[3..6]);
    storage[tail.offset] = samples[6];
    return output.finish(storage);
}

test "initialize both levels and all five padding bytes" {
    var storage: [144]u8 = @splat(255);
    const file = try produceL8(&storage, .{ 20, 60, 110, 132, 173, 220, 119 });
    try std.testing.expectEqual(140, file.len);
    try std.testing.expectEqual(255, storage[file.len]);
    const texture = try dds.Container.open(file, .{});
    const base = texture.slice(.{}).?;
    try std.testing.expectEqualSlices(u8, &.{ 20, 60, 110, 0, 132, 173, 220, 0 }, base.data);
    const tail = texture.slice(.{ .mip = 1 }).?;
    try std.testing.expectEqualSlices(u8, &.{ 119, 0, 0, 0 }, tail.data);
}
```

The two selections are known to exist because the helper requests
two levels. For a selection supplied by a user, handle `null` if
the requested plane is missing.

Pass the full buffer to `output.finish(storage)`. It writes only
the header and returns the slice containing the complete file.
Save that slice. In this example the last four bytes of `storage`
remain outside the file. You own the storage and can keep using
the file after the plan goes out of scope.

## Draw within the payload and reuse the plan

If your drawing routine sees only the payload, subtract
`layout.header_size` from each span's `offset` before indexing.
For example, the thumbnail above starts at `136 - 128 = 8`.

Here a single plan generates two different files. Each has a
two-texel base level and a one-texel thumbnail. The loop visits
both levels and fills every byte with the chosen brightness.
The default tight rows need no padding.

```zig
const std = @import("std");
const dds = @import("wingman").dds;

fn drawSolid(output: *const dds.TextureOutput, storage: []u8, value: u8) ![]u8 {
    const payload = try output.payload(storage);
    var levels = output.layout.mips();
    while (levels.next()) |entry| {
        const start = entry.span.offset - output.layout.header_size;
        @memset(payload[start..][0..entry.span.byte_count], value);
    }
    return output.finish(storage);
}

test "draw two files using one layout" {
    const output = try dds.TextureOutput.init(
        .{ .width = 2, .mip_count = 2, .format = .l8 },
        .{},
    );
    var dark: [131]u8 = undefined;
    var light: [131]u8 = undefined;
    try std.testing.expectEqual(dark.len, output.layout.file_size);
    const first = try drawSolid(&output, &dark, 20);
    const second = try drawSolid(&output, &light, 220);
    const header = output.layout.header_size;
    try std.testing.expectEqualSlices(u8, first[0..header], second[0..header]);
    try std.testing.expectEqualSlices(u8, &.{ 20, 20, 20 }, first[header..]);
    try std.testing.expectEqualSlices(u8, &.{ 220, 220, 220 }, second[header..]);
}
```

The two results remain independent because they use separate
buffers. Reusing the same storage overwrites the previous file.

The plan reports the requested row alignment. If tight and padded
rows occupy exactly the same bytes, a reader using automatic
[detection](dds-layout.md#resolve-row-padding) reports tight
alignment. The offsets still agree.

## Handle an interrupted write

Both `payload` and `finish` check the full buffer and can return
`dds.OutputStorageError`. `DestinationTooSmall` means the buffer
has fewer than `layout.file_size` bytes. `OverlappingStorage`
means the file would overwrite part of the plan. Neither method
changes the buffer on failure.

If your drawing routine fails halfway through, its writes remain
in the buffer. Discard the incomplete result or fill the payload
again. Call `finish` only after initializing all samples, blocks
and padding. It cannot check which bytes you wrote or whether
you passed the same buffer back.

The [package consumer](../examples/consumer/src/main.zig) also
prepares a one-dimensional array and selects one of its mips.

[Back to DDS](dds.md) · [TextureOutput source](../src/dds/TextureOutput.zig)
