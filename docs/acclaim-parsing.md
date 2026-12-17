# Reading ASF and AMC files

Start with the [two-frame wrist example](acclaim.md#follow-a-wrist-through-two-frames)
to see a skeleton and recording together. This guide explains what `wingman.acclaim`
keeps from each file and what to check when a pair fails to load.

## Read the skeleton once

Pass the ASF bytes to `Skeleton.parseAlloc(allocator, bytes, diagnostic, options)`.
The resulting `Skeleton` keeps the entire file in `source`, including comments. Its `name`
and `documentation` refer to that copy. Use `skeleton.view()` to share the geometry with
each clip and keep the owner alive [until the clips are released](acclaim.md#keep-the-skeleton-alive).

| ASF section | What to look for |
| --- | --- |
| `:version` | Use `1.10`. The reader also accepts `1.1`. |
| `:units` | Declare `angle`. Optional `mass` and `length` appear in `Skeleton.Units` as numbers or `null`. Extra unit labels stay in the source. |
| `:root` | `order` lists the root channels. `position` gives the starting location. `orientation` gives the three angles stored in `axis`, and `axis` in the file gives their `axis_order`. |
| `:bonedata` | Each `begin` and `end` pair describes one bone, including its positive `id`, unique `name`, `direction`, `length` and `axis`. |
| `:hierarchy` | Each line inside the block names a parent and its children. Every bone must connect to the root through exactly one path. |

`Skeleton.ParseOptions.unknown_sections` takes a `Skeleton.ParseOptions.UnknownSectionPolicy`.
The default `.preserve` leaves unfamiliar top-level sections in `source` without interpreting
them. Choose `.reject` to report them. Both policies reject unsupported fields inside root and
bone records. Names may resemble keywords, but an integer such as `42` or `-7` would be
ambiguous with a frame marker and is refused.

### Match each number to its meaning

For each `Skeleton.Bone`, `channelOrder()` lists the numbers to expect after the name on an
AMC row. The root uses `order` and other bones use `dof`. The public `acclaim.Channel` is
`Skeleton.Bone.Channel`.

| Channel | Meaning |
| --- | --- |
| `.tx`, `.ty`, `.tz` | Movement along X, Y or Z in file length units |
| `.rx`, `.ry`, `.rz` | Rotation around X, Y or Z in the clip's angle unit |
| `.l` | A recorded length |

A channel's matching slot in `limits` is either `null` or a `Skeleton.Bone.Limit` with
`lower` and `upper` editing bounds. The bounds may extend to infinity. Rotation bounds use
the skeleton's angle unit even if the recording uses another. The pose evaluator supports
rotations and root translations. You can still read all other channels through `boneValues`.

The three `axis` angles describe how the bone's rotation axes are oriented before animation.
`Skeleton.Bone.AxisOrder` gives the order to apply those angles, one of `.xyz`, `.xzy`, `.yxz`,
`.yzx`, `.zxy` or `.zyx`. This order is separate from the order of the animated channels.
Wingman uses `direction` as supplied without making it a unit vector.

## Load each recording

Call `Motion.parseAlloc(allocator, bytes, skeleton.view(), diagnostic, limits)`. The motion
keeps a borrowed `skeleton` view and copies the `header` preceding the first frame. Put
directives on their own lines before that frame.

- `:DEGREES` or `:RADIANS` selects `angle_unit` for all frames. Otherwise the motion inherits
  `skeleton.units.angle`. The type `acclaim.AngleUnit` is `Skeleton.Units.AngleUnit` and its
  choices are `.degrees` and `.radians`. Raw values stay in their original units.
- `:FULLY-SPECIFIED` sets `fully_specified` and requires a row for every animated bone in
  every frame. Without it, only the first frame has to be complete. Later omissions repeat
  the previous values for the entire bone.

Start each frame with a positive integer on a line by itself. Numbers must increase.
`frame_numbers` keeps those numbers in order. Bone rows can come in any order within a frame.
Supply each bone at most once with exactly its declared number of values. A row with too few
numbers fails even when you could omit the whole row.

## Budget for the expanded clip

A small file with many omitted rows can still fill a large array. Multiply the number of stored
frames by the skeleton's `channel_count` to budget for `values`. The wrist example needs eight
`f64` numbers, or 64 bytes, plus frame numbers, header and working memory.

Set `acclaim.ParseLimits` through `Skeleton.ParseOptions.limits` for ASF or pass it directly
to `Motion.parseAlloc` for AMC. Each limit is independent. Raising a limit allows a larger
input but does not reserve memory.

| Field | Default | What counts |
| --- | ---: | --- |
| `input_bytes` | 134,217,728 | Entire file in bytes |
| `line_bytes` | 65,536 | Bytes in one physical line |
| `token_bytes` | 256 | Bytes in one token, such as a bone name |
| `bones` | 4,096 | Bone records including the root |
| `depth` | 128 | Bones on one path, starting at one for the root |
| `frames` | 1,000,000 | Stored frames, regardless of numbering gaps |
| `values` | 67,108,864 | Individual numbers across all expanded frames |

## Locate a bad row

Pass a separate `acclaim.Diagnostic` to either parser for a zero-based byte `offset`, a
one-based `line` and a `reason` from `acclaim.ParseError`. Here the skeleton knows only
`root`, so the second line names a bone it cannot find.

```zig
const std = @import("std");
const acclaim = @import("wingman").acclaim;

test "locate an unknown bone and check the expanded value budget" {
    const allocator = std.testing.allocator;
    const asf =
        \\:version 1.10
        \\:units
        \\ angle deg
        \\:root
        \\ order RZ
        \\ axis XYZ
        \\ position 0 0 0
        \\ orientation 0 0 0
        \\:bonedata
        \\:hierarchy
        \\begin
        \\end
    ;
    var skeleton = try acclaim.Skeleton.parseAlloc(allocator, asf, null, .{});
    defer skeleton.deinit(allocator);
    const view = skeleton.view();
    var diagnostic: acclaim.Diagnostic = undefined;
    try std.testing.expectError(
        error.UnknownBone,
        acclaim.Motion.parseAlloc(allocator, "1\narm 90\n", view, &diagnostic, .{}),
    );
    try std.testing.expectEqual(error.UnknownBone, diagnostic.reason);
    try std.testing.expectEqual(2, diagnostic.line);
    try std.testing.expectEqual(2, diagnostic.offset);

    const sparse = "1\nroot 90\n5\n";
    try std.testing.expectError(
        error.LimitExceeded,
        acclaim.Motion.parseAlloc(allocator, sparse, view, null, .{ .values = 1 }),
    );
    try std.testing.expectError(
        error.MissingChannels,
        acclaim.Motion.parseAlloc(allocator, ":FULLY-SPECIFIED\n" ++ sparse, view, null, .{}),
    );
}
```

Success, `OutOfMemory` and `OverlappingStorage` leave the diagnostic unchanged. Read it only
after other parse failures. `OutOfMemory` comes from the allocator. Both parsers release
partial allocations on failure.

| `ParseError` | What to check |
| --- | --- |
| `InvalidText` | Check names, NUL bytes and lone carriage returns. Both LF and CRLF work. A `#` starts a comment. |
| `InvalidNumber` | Check numeric spelling, range, geometry and reversed bounds. Geometry and recorded values must be finite. |
| `UnexpectedEnd`, `UnexpectedToken` | Look for missing or misplaced words, numbers or delimiters. |
| `UnsupportedVersion`, `UnsupportedField` | Check the ASF version, section policy and fields inside known records. |
| `UnsupportedDirective` | Check AMC directive spelling and placement before frame one. |
| `MissingField`, `DuplicateField` | Check required ASF sections and fields. Repeated header settings can also fail. |
| `DuplicateBone`, `UnknownBone` | Check IDs and names, including the root. Confirm the clip belongs to this skeleton. |
| `InvalidHierarchy`, `CyclicHierarchy` | Follow parent links to the root. Look for missing or extra parents and loops. |
| `InvalidFrame` | Check for a malformed, zero, repeated or decreasing frame number. |
| `MissingChannels` | Check for an empty clip or a missing required row, including in the last frame. |
| `DuplicateChannels`, `ChannelCount` | Check repeated channels, repeated rows and the number of values per row. |
| `LimitExceeded` | Check the configured limits and whether the storage size fits the target. |
| `OverlappingStorage` | Keep the diagnostic outside the input buffer. |
