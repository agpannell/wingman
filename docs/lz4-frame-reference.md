# LZ4 frame API reference

Names on this page are relative to `@import("wingman").lz4`. The [LZ4 guide](lz4.md) shows
complete frames, flush and finish, and dictionary lookup during streamed decoding. For
the raw codec and HC search policy, see the [raw block reference](lz4-block-reference.md).

## Frame descriptors

Wingman reads standard version-1 and skippable frames. An ordinary frame header carries a
*descriptor*, which describes how to interpret the blocks and any footer. Both decoder paths
check the descriptor checksum. The streaming decoder exposes those checked fields as a
read-only `frame.Descriptor`.

| Field | Meaning |
| --- | --- |
| `block_size` | A `frame.BlockSize` setting. `.k64`, `.k256`, `.m1`, and `.m4` correspond to 64 KiB, 256 KiB, 1 MiB, and 4 MiB. `bytes()` returns the setting as a `usize` byte count. |
| `independent` | Each block starts from the initial dictionary when true. When false, blocks can reference reachable bytes from earlier blocks of that frame. |
| `block_checksum` | Each block is followed by an XXH32 checksum of its encoded or stored bytes. |
| `content_checksum` | The footer contains an XXH32 checksum of all restored bytes in this frame. |
| `content_size` | Optional `u64` count of original bytes. Null omits the field. A present zero declares empty content. |
| `dictionary_id` | Optional `u32` identifier chosen by the application. Null omits the ID. Zero is a valid identifier. |

For a `frame.Dictionary`, `bytes` supplies external history and `id` defaults to null.
Only the final 65,535 bytes can be referenced. Complete decoding borrows the suffix for the
call. Encoder setup and streaming decoder setup or dictionary attachment copy it. The
ID selects bytes from the caller's registry. Use the same bytes when encoding and decoding.
[Frame format](https://github.com/lz4/lz4/blob/v1.10.0/doc/lz4_Frame_format.md).

## Workspaces

| API | Contract |
| --- | --- |
| `frame.encode.Workspace.create(allocator, block_size)` | Allocates an owner, a block-sized `input` buffer, and an `encoded` buffer sized with `block.encode.bound(block_size.bytes())`. Construction cleans up any partial allocation on failure. |
| `frame.encode.Workspace.destroy(allocator)` | Releases the owner and its original full buffers with the same allocator after the last use. |
| `frame.decode.Workspace.create(allocator)`, `destroy(allocator)` | Allocate and release 128 KiB of streaming scratch. Use the construction allocator and end the worker's borrow first. Complete decoding uses the destination for history. |

A caller-constructed encoding workspace can point its `input` and `encoded` slices at
separate buffers of at least those sizes. Keep them at stable addresses and let the codec use
their initialized prefixes. The other fields are codec-managed. `history` is the reachable
linked suffix, `dictionary` holds copied initial bytes, and `codec` supplies the greedy table.

`frame.encode.Storage.workspace` points to the required workspace. `Storage.hc_workspace`
defaults to null and must point to separate HC scratch when `.hc` is selected. Fast encoding
ignores an optional HC workspace. The decoder's streaming workspace has a `history` ring and
a separate `dictionary` buffer. Both can start undefined.

Keep each used reservation disjoint from the others and from an active worker and its
fragments. A complete call's borrow ends on return. Streaming borrows end on successful reset
or the end of use. A decoder may move between calls if the old copy retires and its workspace
stays in place. Keep the encoder itself at a stable address because it can hold a view into
its own header, block fields, or footer.

## Complete-buffer operations

| API | Contract |
| --- | --- |
| `frame.encode.bound(input_bytes, options)` | Returns enough bytes for one complete frame with the selected block size and checksum settings, including space for an uncompressed fallback. Returns `SizeOverflow` if the capacity cannot fit in `usize`. Explicit streaming flushes can add more blocks. |
| `frame.encode.into(source, output, storage, options)` | Writes one frame using the entire source. Supply the bound and selected storage. Returns the used prefix of output. Keep the full original reservation for cleanup. |
| `frame.decode.into(source, output, options)` | Recovers the selected frames into caller output. A successful result verifies framing, advertised sizes, and any enabled checksums. The unused output suffix stays intact. |
| `frame.decode.Result` | `consumed` and `produced` are `usize` byte counts for the verified input and restored output prefixes. `frames` counts all selected frames and `skippable_frames` counts just the skippable ones. Both frame counts are `u64`. |

The source and output must be disjoint. Keep the reachable dictionary suffix separate
from mutable storage used by the call. The dictionary may overlap immutable source.
Byte slices can be unaligned. On error, output or scratch may change before the call
returns. Use the output only after success.

### Encoder options

Pass `frame.encode.Options` to complete encoding or a streaming encoder's reset.

| Field | Default and effect |
| --- | --- |
| `block_size` | `.k64`. Use a workspace with sufficient input and encoded capacity for the selected maximum. |
| `independent` | true. Start each block from the initial dictionary. Use false to retain reachable history across blocks. |
| `block_checksum` | false. Write a checksum after each encoded or stored block when enabled. |
| `content_checksum` | true. Write a checksum covering the decoded content in the footer. |
| `content_size` | null. Provide the expected number of original bytes to put it in the header and enforce it at finish. |
| `dictionary` | null. A present `frame.Dictionary` supplies initial history and its optional ID. |
| `limits` | `frame.encode.Limits` for this frame. |
| `compression` | `frame.encode.Compression.fast` uses greedy search. `.{ .hc = policy }` uses an explicit `block.encode.hc.Policy` and selected HC scratch. Dictionary bytes still come from the frame's `dictionary` field. |

Both modes can store a block verbatim if compression fails to save bytes. The HC work allowance
covers all its blocks, including dictionary priming and searches that result in a stored block.
[HC policy and units](lz4-block-reference.md#high-compression).

### Decoder options

| Field of `frame.decode.Options` | Default and effect |
| --- | --- |
| `frames` (`frame.decode.Selection`) | `.single` stops after the first ordinary or skippable frame. `.concatenate` verifies each frame through the end of the supplied slice and joins the restored output. |
| `dictionary` | null. Supply a `frame.Dictionary` when the frame uses external history. If the descriptor has an ID, a missing dictionary returns `NeedDictionary` and a nonmatching ID returns `WrongDictionary`. A frame without an ID can use an out-of-band dictionary. |
| `output_size` (`lz4.OutputSize`) | `.bounded` permits spare capacity. `.exact` requires the restored extent across the selected frames to match the full destination length. |
| `trailing_data` (`frame.decode.TrailingData`) | `.allow` leaves following bytes unread after a single frame. `.reject` requires full input consumption. Concatenation requires full consumption under either policy. |
| `limits` | `frame.decode.Limits` across the selected frames. |

Complete recovery checks a block checksum before restoring that block. The content checksum
and declared size are checked at the frame level. At least one frame is required.

## Skippable frames

| API | Contract |
| --- | --- |
| `frame.encode.skippable.header(payload_size, tag)` | Returns an eight-byte `[8]u8` header. The `u4` tag selects one of 16 standard skippable markers. Emit exactly `payload_size` bytes after the header. |
| `frame.encode.skippable.into(payload, output, tag)` | Writes that header and copies the payload. Provide disjoint storage for `payload.len + 8` bytes. The payload length must fit `u32`. Returns the used prefix and leaves spare capacity intact. |

Ordinary frame decoders count the frame and skip its payload. The payload contributes to
input and work limits and produces zero decoded bytes.

## Limits and accounting

`frame.encode.Limits` and `frame.decode.Limits` have `input_bytes`, `output_bytes`,
`work_units`, and `frames`. These `u64` fields default to the largest `u64`.

| Field | Encoding | Decoding |
| --- | --- | --- |
| `input_bytes` | Admitted original bytes. | Admitted encoded bytes, including frame fields and skippable payload. |
| `output_bytes` | Admitted wire bytes, including frame fields. | Restored bytes across the selected frames. |
| `work_units` | Input plus wire output. | Encoded input plus restored output. |
| `frames` | Starts at one admitted header on a successful reset. Zero refuses setup. | Counts ordinary and skippable headers across the selection. |

The decoder's `block_bytes` field defaults to 4 MiB. It bounds the maximum block size
advertised in every ordinary descriptor, even if the actual blocks are smaller.

Byte work excludes initial dictionary copying. The HC policy separately limits search and
parse work. The caller supplies output capacity and selected storage independently of the
limits.

## Streaming encoding

`frame.encode.StreamEncoder` borrows the same `Storage` and accepts the same `Options` as a
complete encode. Set up the worker at its final address.

| Method | Contract |
| --- | --- |
| `reset(storage, options)` | Starts one frame, clears its accounting, and copies the reachable dictionary suffix. A refused setup preserves the active worker and its reservations. A successful reset can abandon a previous frame. |
| `step(input, output, action)` | Accepts original bytes and emits available wire bytes. Advance by the returned `Progress.consumed` and `produced` (`usize` byte counts), and follow its `status`. |
| `counts()` | Returns copied `Counts` as `u64` fields. `input_bytes`, `output_bytes`, `work_units`, and `frames` report admitted framing work. `hc_work_units` includes successfully encoded blocks, including stored fallbacks. The HC workspace's `stats` can still report partial effort in a failing block. |

| `StreamEncoder.Action` | Operation |
| --- | --- |
| `.process` | Accept input, emit full blocks, and keep a short block staged. |
| `.flush` | Emit a pending short block while keeping the frame open. |
| `.finish` | Accept the final input, enforce any declared content size, and emit the ending marker and optional content checksum. |

| `StreamEncoder.Status` | Continue by |
| --- | --- |
| `.need_input` | Supplying more source or requesting flush or finish. |
| `.need_output` | Supplying new output space, the same action, and the unconsumed suffix. |
| `.flushed` | Starting a new action. The requested flush has been emitted. |
| `.complete` | Ending use or resetting for another frame. |

Finish becomes pending once all input offered with it is accepted. Drain with empty input
after that point. Repeated empty calls after completion return zero counts. On a failed
step, reset before continuing. The output and scratch can change before failure, and copied
counts can include already admitted work. Use progress from successful calls to advance slices.

The worker owns its `options`, `counter`, `linked_hash`, `content_hash`, `hc_work`, and
`finish_requested`. `workspace` and `hc_workspace` point to borrowed scratch.
`input_used`, `dictionary_size`, and `history_size` track initialized prefixes.
`pending`, `small`, `prefix`, `suffix`, and `body` stage wire bytes. `phase` and
`after_pending` track `pending`, `prefix`, `body`, `suffix`, `input`, `footer`, `done`,
and `failed` states.

## Streaming decoding

`frame.decode.StreamDecoder.Options` has `frames` (default `.single`),
`dictionary` (default null), and `limits` (default `frame.decode.Limits`).

| `StreamDecoder.Selection` | Verified stopping point |
| --- | --- |
| `.single` | `.complete` after the first ordinary or skippable frame. The next byte remains available. |
| `.iterate` | `.frame_end` at the end of each frame. Call `nextFrame` to resume. A step at end of input then returns `.complete`. |
| `.concatenate` | `.complete` when all frames have verified and the input ends. |

| Method or field | Contract |
| --- | --- |
| `reset(workspace, options)` | Starts a stream with a 128 KiB workspace and copies any initial dictionary suffix. A refused setup preserves the active state and workspace. |
| `step(input, output)` | Takes an `lz4.InputFragment`. Returns `Progress` with `consumed` and `produced` as per-call `usize` byte counts and a `status`. |
| `descriptor` | Read-only `?frame.Descriptor`. An admitted ordinary descriptor is available at a dictionary request or a frame boundary. A skippable frame leaves it null. Copy the value if you need it after advancing to the next frame. |
| `setDictionary(id, bytes)` | At a dictionary request, supplies the matching identifier and copies the reachable suffix. Keep the suffix disjoint from the worker and workspace. A wrong identifier leaves the request available to retry. |
| `nextFrame()` | Releases an explicit `.frame_end` during iteration. The next step reads the following frame or completes at final EOF. |
| `counts()` | Returns `Counts` with cumulative `u64` fields `input_bytes`, `output_bytes`, `work_units`, `frames`, and `skippable_frames`. The first four count admitted work, including a header before its frame verifies. `skippable_frames` counts consumed skippable frames. |

`InputFragment.bytes` supplies the current input. Preserve its `final` flag on any unconsumed
suffix. Use true on input that reaches the end of the source, or on an empty slice after all
input has been offered. If another input byte is needed at that point, decoding returns
`Truncated`. Single-frame completion and iteration boundaries can occur before source EOF.

| `StreamDecoder.Status` | Continue by |
| --- | --- |
| `.need_input` | Supplying more bytes, starting with any unconsumed suffix. |
| `.need_output` | Supplying more output space and the same unconsumed input. |
| `.need_dictionary` | Reading `descriptor.dictionary_id` and calling `setDictionary` with the matching ID and bytes before stepping again. |
| `.frame_end` | Publishing the verified frame's bytes and calling `nextFrame` when ready to continue. |
| `.complete` | Ending use or resetting for a new stream. The selected frames have verified. |

The worker holds the dictionary it copied at reset or most recently attached. It can reuse
those bytes for another frame with the same ID, or for a frame without an ID under the
application's out-of-band agreement. Each frame starts from its own initial history.

A streaming call can produce bytes before block checksums, the content checksum, or a declared
size verify. Keep those bytes provisional until the chosen boundary succeeds.
Reset after a failed step. `counts()` includes admitted fields and successful raw progress
up to a failure. A failing raw step's private charges are absent from these framing totals.

The worker manages its `workspace`, `raw`, `policy`, `maximum_block_bytes`, and `counter`.
`phase` tracks `magic`, `descriptor_prefix`, `descriptor`, `dictionary`, `block_size`, `block`,
`block_checksum`, `content_checksum`, `skip_size`, `skip`, `frame_end`, `done`, and `failed`.
`field_bytes`, `field_used`, `field_needed`, `remaining`, and `raw_block` track partial fields
and blocks. `dictionary_size`, `dictionary_id`, and `dictionary_supplied` track the copied
dictionary. `block_produced`, `frame_produced`, `block_hash`, `content_hash`, `skipped`, and
`final_input` track verification, accounting and the final input boundary.

## Error names

`frame.encode.Error` combines the HC block failures with `CounterOverflow`,
`InvalidOptions`, and `ContentSizeMismatch`. `frame.encode.skippable.Error` has
`InputTooLarge`, `SizeOverflow`, `OverlappingStorage`, and `OutputTooSmall`. Allocating workspaces
can return `OutOfMemory`.

`frame.encode.StreamEncoder.StepError` has `OverlappingStorage`, `SizeOverflow`, `LimitExceeded`,
`CounterOverflow`, `ContentSizeMismatch`, `InvalidState`, and `NeedReset`. Its aggregate
`Error` adds `InvalidOptions` and `OutputTooSmall`. Reset returns those two setup errors
or `OverlappingStorage`, `SizeOverflow`, or `LimitExceeded`.

`frame.decode.Error` adds `CounterOverflow`, `InvalidFrame`, `ChecksumMismatch`,
`ContentSizeMismatch`, `NeedDictionary`, and `WrongDictionary` to the raw complete
`block.decode.Error`. `frame.decode.StreamDecoder.Error` adds `InvalidFrame`,
`ChecksumMismatch`, `ContentSizeMismatch`, and `WrongDictionary` to the raw streaming
decoder's error set. Streaming reports missing dictionaries and output capacity as statuses.
[Raw error names](lz4-block-reference.md#error-names).

Decoder reset returns `OverlappingStorage` or `SizeOverflow`. `nextFrame` may return `NeedReset`
or `InvalidState`. `setDictionary` can also return `WrongDictionary`, `OverlappingStorage`,
or `SizeOverflow`.

| Frame error | Meaning and response |
| --- | --- |
| `InvalidOptions` | Supply the HC workspace requested by the encoding policy. |
| `InvalidFrame` | An unsupported or malformed frame, a block exceeding its advertised size, or following bytes refused by trailing-data policy. |
| `ChecksumMismatch` | The descriptor, block, or content checksum disagrees with the available bytes. |
| `ContentSizeMismatch` | The input count at encode or restored count at decode disagrees with the declared size. |
| `NeedDictionary` | Complete decoding requires the dictionary named by the frame. Supply it and retry. |
| `WrongDictionary` | The supplied ID fails the descriptor's exact comparison. Match the requested ID and use its associated bytes. |
| `LimitExceeded` | A byte, frame, advertised block, or work allowance prevented progress. |
| `OutputTooSmall` | Supply the required output capacity or a larger encoder workspace at setup. Streaming steps report a full destination as `.need_output`. |
