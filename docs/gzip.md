# gzip members

Use `@import("wingman").gzip` to compress bytes for a `.gz` file or restore bytes in that
format. A *member* is one compressed payload with its own header and trailer. The header can
carry a name, comment, timestamp, or extra bytes. The trailer records a CRC-32 checksum of the
restored bytes and the original size modulo 2³². Gzip can store several members back to back,
each with independent compression history. [Gzip format](https://www.rfc-editor.org/rfc/rfc1952.html#section-2.3).

The payload uses DEFLATE. Use the corresponding Wingman library when your format specifically
asks for raw DEFLATE or for zlib framing. [Raw DEFLATE guide](deflate.md) · [Zlib guide](zlib.md).

Use the [named Wingman dependency](../README.md#use-it-in-a-project) with Zig 0.17.0 to copy and
run the tests below. From the checkout, run `zig build gzip-example` or pass your own text with
`zig build gzip-example -- "your text"`. [Runnable example](../examples/gzip.zig).

| When you have | Use |
| --- | --- |
| The whole payload or encoded member | `encode.into` or `decode.into`. |
| A header you want to inspect before restoring bytes | `Header.parse`. |
| Several complete members and a need to keep them separate | `Member.Iterator`. |
| Input or output in pieces | `encode.StreamEncoder` or `decode.StreamDecoder`. |

## Complete members

A workspace is reusable scratch memory. Create separate workspaces for encoding and decoding
and release them through their original allocator. Codec calls use the storage you supply and
release their scratch borrows on return. [Workspace reference](deflate-reference.md#workspaces).

This test adds a name and an optional header checksum, reads back that name, and verifies that
the restored bytes and length match the original.

```zig
const std = @import("std");
const gzip = @import("wingman").gzip;

test "write, inspect, and verify a gzip member" {
    const allocator = std.testing.allocator;
    const source = "A short note. A short note. A short note.";
    const encoder = try gzip.encode.Workspace.create(allocator);
    defer encoder.destroy(allocator);
    defer encoder.clear();
    const decoder = try gzip.decode.Workspace.create(allocator);
    defer decoder.destroy(allocator);

    const options: gzip.encode.Options = .{ .name = "note.txt", .header_crc = true };
    const storage = try allocator.alloc(u8, try gzip.encode.bound(source.len, options));
    defer allocator.free(storage);
    const wire = try gzip.encode.into(source, storage, encoder, options);
    const parsed = try gzip.Header.parse(wire, .{});
    try std.testing.expectEqualStrings("note.txt", parsed.header.name.?);

    var restored: [source.len]u8 = undefined;
    const result = try gzip.decode.into(wire, &restored, .{ .workspace = decoder }, .{
        .output_size = .exact,
        .trailing_data = .reject,
    });
    try std.testing.expectEqual(1, result.members);
    try std.testing.expectEqual(wire.len, result.consumed);
    try std.testing.expectEqualStrings(source, restored[0..result.produced]);
}
```

The encoded slice borrows the used prefix of `storage`. The parsed name borrows that same
memory. `Header.parse` checks the starting bytes and optional header checksum and returns the
offset of the compressed payload. Use `decode.into` when you need to verify the payload and
trailer. The name and comment are byte slices for the application to interpret.
[Header fields and limits](gzip-reference.md#headers).

The default decode accepts the first member that fits the output. Continue at
`wire[result.consumed..]` when later bytes belong to another member or record. Choose
`.output_size = .exact` when the destination length is the expected size and
`.trailing_data = .reject` when the supplied input should end with the selected member.
Use decoded bytes only after success. [Complete-buffer contracts](gzip-reference.md#complete-buffer-operations).

## Concatenated members

Use `.members = .concatenate` with `decode.into` to restore all members into one output.
This requires the entire input to consist of members. To keep each member's output and metadata
separate, initialize `Member.Iterator` with the encoded slice. Each successful `next` verifies
one member, returns its own counts and header, and advances the position. It returns null at
the end of the slice.

```zig
const std = @import("std");
const gzip = @import("wingman").gzip;

test "read two complete gzip members together or separately" {
    const allocator = std.testing.allocator;
    const encoder = try gzip.encode.Workspace.create(allocator);
    defer encoder.destroy(allocator);
    defer encoder.clear();
    const decoder = try gzip.decode.Workspace.create(allocator);
    defer decoder.destroy(allocator);

    var wire: [128]u8 = undefined;
    const first = try gzip.encode.into("north", &wire, encoder, .{ .name = "first" });
    const second = try gzip.encode.into("south", wire[first.len..], encoder, .{ .name = "second" });
    const joined = wire[0 .. first.len + second.len];
    var all: [10]u8 = undefined;
    const combined = try gzip.decode.into(joined, &all, .{ .workspace = decoder }, .{
        .members = .concatenate,
        .output_size = .exact,
    });
    try std.testing.expectEqual(2, combined.members);
    try std.testing.expectEqualStrings("northsouth", all[0..combined.produced]);

    var iterator: gzip.Member.Iterator = .{ .source = joined };
    var one: [5]u8 = undefined;
    for ([_][]const u8{ "first", "second" }, [_][]const u8{ "north", "south" }) |name, payload| {
        const member = (try iterator.next(&one, decoder)).?;
        try std.testing.expectEqualStrings(name, member.header.name.?);
        try std.testing.expectEqualStrings(payload, one[0..member.result.produced]);
    }
    try std.testing.expectEqual(null, try iterator.next(&one, decoder));
}
```

Copy any restored bytes you want to keep before reusing the output buffer. An iterator's
header views still borrow the encoded input. A failed `next` leaves the position at the
member that failed, so you can retry there with a larger output buffer.
[Complete-buffer iteration](gzip-reference.md#member-iteration).

## Write fragments

Reset an encoder with an exclusive workspace. Call `step` with `.process` when more source
will follow and `.finish` for the last part. Each call reports how many input bytes it accepted
and how many output bytes it wrote. On `.need_output`, provide new output space with the same
action and any unconsumed input. Keep draining with empty input once the action's input is used.
A member is finished at `.complete`, after the trailer has been written.

Use `.flush` to make the output so far readable while keeping the member open. Use
`.full_flush` to also clear earlier bytes from the encoder's match history. Repeat either
flush until `.flushed`. After `.complete`, `nextMember` starts an independent member with
fresh settings and keeps the aggregate counts. [Streaming encoder](gzip-reference.md#streaming-encoding).

```zig
const std = @import("std");
const gzip = @import("wingman").gzip;

test "finish two gzip members with small output slices" {
    const allocator = std.testing.allocator;
    const workspace = try gzip.encode.Workspace.create(allocator);
    defer workspace.destroy(allocator);
    defer workspace.clear();
    var encoder: gzip.encode.StreamEncoder = undefined;

    var wire: [128]u8 = undefined;
    var written: usize = 0;
    for ([_][]const u8{ "north", "south" }, 0..) |input, member_index| {
        if (member_index == 0) {
            try encoder.reset(workspace, .{});
        } else {
            try encoder.nextMember(.{});
        }
        var accepted: usize = 0;
        while (true) {
            const room = @min(4, wire.len - written);
            if (room == 0) return error.OutputTooSmall;
            const progress = try encoder.step(input[accepted..], wire[written..][0..room], .finish);
            accepted += progress.consumed;
            written += progress.produced;
            if (progress.status == .need_output) continue;
            try std.testing.expectEqual(.complete, progress.status);
            try std.testing.expectEqual(input.len, accepted);
            break;
        }
    }
    try std.testing.expectEqual(2, encoder.members());
    try std.testing.expectEqual(written, encoder.counts().output_bytes);

    const decoder = try gzip.decode.Workspace.create(allocator);
    defer decoder.destroy(allocator);
    var restored: [10]u8 = undefined;
    const result = try gzip.decode.into(wire[0..written], &restored, .{ .workspace = decoder }, .{
        .members = .concatenate,
        .output_size = .exact,
    });
    try std.testing.expectEqualStrings("northsouth", restored[0..result.produced]);
}
```

## Read fragments

A streaming decoder also needs a separate 32 KiB history buffer for references to previously
restored bytes. It records these bytes in its own history, so you can copy or use each
produced prefix before reusing that output buffer. Keep the unconsumed input suffix for the
next step. Set `.final = true` on the last offered input and keep that flag with its suffix.

| Member selection | Successful boundary |
| --- | --- |
| `.single` (default) | `.complete` after one verified trailer, with following input left unread. |
| `.iterate` | `.member_end` after each verified trailer. Read that member's header before calling `nextMember`. Continue to another member or `.complete` at end of input. |
| `.concatenate` | `.complete` after all supplied members verify and the decoder reaches end of input. |

The following test limits both input and output per call. It collects the restored bytes and
holds them until `.member_end`. It also captures the optional name in caller storage and
checks that an explicit continuation finishes at end of input.

```zig
const std = @import("std");
const gzip = @import("wingman").gzip;

test "verify one fragmented member and capture its name" {
    const allocator = std.testing.allocator;
    const source = "a note in fragments";
    const encoder = try gzip.encode.Workspace.create(allocator);
    defer encoder.destroy(allocator);
    defer encoder.clear();
    var encoded: [128]u8 = undefined;
    const wire = try gzip.encode.into(source, &encoded, encoder, .{
        .name = "note.txt",
        .header_crc = true,
    });

    const workspace = try gzip.decode.Workspace.create(allocator);
    defer workspace.destroy(allocator);
    var history: [32 * 1024]u8 = undefined;
    var name: [8]u8 = undefined;
    var decoder: gzip.decode.StreamDecoder = undefined;
    try decoder.reset(.{
        .workspace = workspace,
        .history = &history,
        .capture = .{ .name = &name },
    }, .{ .members = .iterate });

    var available: usize = 3;
    var read: usize = 0;
    var written: usize = 0;
    var restored: [source.len]u8 = undefined;
    while (true) {
        const progress = try decoder.step(
            .{ .bytes = wire[read..available], .final = available == wire.len },
            restored[written..][0..@min(2, restored.len - written)],
        );
        read += progress.consumed;
        written += progress.produced;
        switch (progress.status) {
            .need_input => available += @min(3, wire.len - available),
            .need_output => {},
            .member_end => break,
            .complete => return error.ExpectedMemberEnd,
        }
    }
    try std.testing.expectEqual(wire.len, read);
    try std.testing.expectEqualStrings(source, restored[0..written]);
    try std.testing.expectEqualStrings("note.txt", decoder.header().?.name.?);
    try std.testing.expectEqual(1, decoder.counts().members);

    try decoder.nextMember();
    const done = try decoder.step(.{ .bytes = &.{}, .final = true }, &.{});
    try std.testing.expectEqual(.complete, done.status);
}
```

To publish a member only after verification, keep its decoded bytes private until the chosen
boundary succeeds. Supplying capture buffers limits and copies *all* present optional fields.
If another member can overwrite those buffers, copy any views you need beforehand. With
`capture = null`, you can still read the field lengths and flags once the header is ready.
[Streaming decoder and capture contracts](gzip-reference.md#streaming-decoding).

The [API reference](gzip-reference.md) gives the full storage, metadata, compression, limits,
progress, and error contracts.
