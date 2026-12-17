# Gzip API reference

Names are relative to `@import("wingman").gzip`. The [gzip guide](gzip.md) walks through a
complete round trip, concatenated members, and fragmented encoding and decoding.

## Workspaces

`encode.Workspace` and `decode.Workspace` are the corresponding DEFLATE types. Their
`create(allocator)` and `destroy(allocator)` methods reserve and release scratch through the
same allocator. The encoder's `clear()` erases retained scratch after use. The decoder's
`allocation_bytes` reports its total allocation size. For typed caller storage, use the
workspace type's size and alignment. [Workspace fields and allocation](deflate-reference.md#workspaces).

Workspaces can start undefined. Complete calls borrow them until return, including on failure.
An active streaming worker borrows its reservations exclusively until a successful reset or the
end of use. It can move between calls if the old copy retires and its reservations stay at
their original addresses. Keep a worker, its reservations, and each step's input and output
disjoint.

## Complete-buffer operations

| API | Contract |
| --- | --- |
| `encode.bound(source_bytes, options)` | Returns the output capacity for one member, including its metadata and trailer. Use the same options for sizing and encoding. Explicit flushes can require more space. Returns `HeaderTooLong`, `CounterOverflow`, or `InvalidOptions` for metadata or sizing failures. Compression and byte limits are checked when encoding. |
| `encode.into(source, output, workspace, options)` | Encodes one member into caller output and returns its used prefix. Keep source, output, and scratch disjoint. Name, comment, or extra bytes can overlap the source. Keep them separate from output and scratch. The result borrows output. |
| `decode.into(source, output, storage, options)` | Verifies the selected members' framing, payload, checksum, and size and returns a `decode.Result`. Keep source, output, and scratch disjoint. The unused output suffix stays unchanged on success. |
| `decode.Storage.workspace` | Supplies the exclusive decoding workspace. Complete decoding uses the supplied output as history. |
| `decode.Result` | `consumed` is the number of encoded bytes through the selected verified members. `produced` is the restored prefix length. `members` counts verified members and defaults to 1 in an initialized record. All three fields are `usize` values. |

A failed complete call can change destination bytes or scratch before reporting an error,
including a trailer failure. Keep the backing memory alive while using a returned slice.

### Encoder options

Pass `encode.Options` to `encode.bound`, `encode.into`, or a streaming encoder's `reset`
or `nextMember`. Setup starts with empty history and copies any supplied metadata.

| Field | Default and effect |
| --- | --- |
| `compression` | `encode.Compression` at level 6. The type is shared with DEFLATE, including `validate()`, `Strategy`, `LazyLookahead`, `OfflinePricing`, and `OfflineRefinement`. Level 0 stores raw bytes. [Compression settings](deflate-reference.md#compression-settings). |
| `window_bytes` | 32,768. Choose a power of two from 256 through 32,768 to cap backward match distances. |
| `limits` | `encode.Limits`. The allowances apply to one member, including its output framing. |
| `modification_time` | 0. An explicit Unix timestamp in seconds as a `u32`. Zero represents an unspecified timestamp. Encoding takes its value from the options. |
| `operating_system` | 255. A caller-supplied format identifier byte, with 255 representing an unspecified system. |
| `text` | false. Sets the FTEXT bit as a hint when true. The payload is treated as bytes. |
| `extra` | null. Provide up to 65,535 opaque bytes. A present empty slice writes an extra field of length zero. |
| `name`, `comment` | null. A present field holds bytes without embedded NUL. The encoder writes a terminating zero byte, including for an empty field. |
| `header_crc` | false. When true, FHCRC holds the low 16 bits of the preceding header's CRC-32. The payload checksum and size trailer are always written. |

The serialized header must fit the encoder's 65,663-byte staging reservation. This count
includes the ten fixed bytes, the optional extra length and data, text terminators, and the
optional two-byte checksum. The output limit also needs to admit the eight-byte trailer.

### Decoder options

| Field of `decode.Options` | Default and effect |
| --- | --- |
| `members` | `.single` verifies one member. `.concatenate` verifies successive members, joins their restored bytes, and requires the whole input to consist of members. |
| `output_size` (`decode.OutputSize`) | `.bounded` accepts any restored extent that fits. `.exact` requires the whole destination to be filled by the selected members. |
| `trailing_data` (`decode.TrailingData`) | `.allow` leaves following bytes after a single member available. `.reject` requires the selected members to consume the full slice. Concatenation always requires full consumption. |
| `header_limits` | `Header.Limits` with both fields set to the largest `usize` by default for complete decoding. Set smaller values to cap each member header separately. |
| `limits` | `decode.Limits`, cumulative across the selected members and their framing. |

An exact-size mismatch can produce `InvalidStream` before trailer verification if the raw
payload ends early. Use `OutputTooSmall` to identify a destination that fills while more
bytes need restoring, subject to configured limits.

## Headers

`Header.parse(source, limits)` reads the leading header, checking the signature, compression
method, flags, optional fields and header checksum when present. It returns `Header.Result`.
Its `consumed` field is the byte offset where the compressed payload begins. Its `header` field
is a `Header` with views into the supplied source. This operation verifies the header only.
Malformed or short headers return `InvalidStream`. Exceeding a bound returns `HeaderTooLong`.

| Field of `Header` | Meaning |
| --- | --- |
| `flags` | File flag byte. FTEXT is bit 0, FHCRC bit 1, FEXTRA bit 2, FNAME bit 3, and FCOMMENT bit 4. The other three bits are reserved and must be zero. |
| `modification_time` | Unix timestamp in seconds, with zero representing an unspecified time. |
| `extra_flags` | Compressor's hint byte (XFL). The default compression strategy writes 4 at level 1 and 2 at level 9. Other settings write 0. |
| `operating_system` | File's operating-system identifier byte, with 255 representing an unspecified system. |
| `extra` | Extra bytes as a slice. An absent or uncaptured field has an empty view. Use the FEXTRA flag to distinguish absence from encoded length zero. |
| `name`, `comment` | Optional byte slices without the terminating zero. Absent or uncaptured fields have null views. Present empty captured fields have empty slices. Interpret these bytes in the application. |
| `extra_length`, `name_length`, `comment_length` | Full byte lengths, excluding terminators, available even when a stream skips copying the bytes. Absent fields have length zero. |

`Header.Limits.field_bytes` defaults to 65,535 per field, excluding name and comment
terminators. `Header.Limits.header_bytes` defaults to 262,144 including the fixed header,
optional length, terminators, and header checksum. These defaults apply to `Header.parse`
when called with `.{}`, to `Member.Iterator`, and to streaming decoding.

## Member iteration

| API | Contract |
| --- | --- |
| `Member.Iterator` | Set `source` to the complete input. `position` defaults to 0 and tracks the next member's byte offset. `header_limits` defaults to `Header.Limits` and applies separately to each header. |
| `Member.Iterator.next(output, workspace)` | Keep the iterator separate from the source, workspace, and output. The workspace and output must be disjoint from each other and from the unconsumed source. Success restores and verifies one member, advances `position`, and returns a `Member`. Null marks the exact input end. On error, `position` stays at the failed member and output or scratch can change. |
| `Member` | `header` borrows the encoded input. `result` is the shared DEFLATE result with `consumed` for the whole member, including framing, and `produced` for the restored prefix. Both counts are in bytes. [Result fields](deflate-reference.md#complete-buffer-operations). |

The iterator uses default payload allowances. For finite aggregate input, output, or work
limits, use `decode.into` or `decode.StreamDecoder`. Trailing garbage returns `InvalidStream`.
Keep previously borrowed metadata bytes intact while using their views. `Member.Selection`
is the streaming decoder's policy type, with `.single`, `.iterate`, and `.concatenate`.
[Streaming member selection](#streaming-decoding).

## Limits and accounting

`encode.Limits` and `decode.Limits` share the DEFLATE fields `input_bytes`, `output_bytes`,
and `work_units`. All are `u64` values that default to the largest `u64`. A destination slice's
capacity and these limits are separate checks.

- Encoding counts accepted source and emitted gzip bytes. Each member gets its own limits
  through `reset` or `nextMember`. Work measures selected DEFLATE search and coding operations.
  Header and trailer bytes count against the output limit. Header size has its own bound.
- Decoding counts accepted gzip bytes and restored bytes. Their sum measures work, including
  the headers and trailers. Limits apply to all selected members together. Header field and
  total limits apply afresh to each member. Bytes after the selected member stay outside the
  successful operation's counts.

The encoder's `encode.Stats` includes `input_bytes`, `output_bytes`, `work_units`,
`match_probes`, `parse_edges`, `blocks`, `stored_blocks`, `fixed_blocks`, and
`dynamic_blocks`. The block counts describe DEFLATE blocks. The gzip header and trailer add
to `output_bytes`. [Shared counter definitions](deflate-reference.md#limits-and-accounting).

## Streaming encoding

| API of `encode.StreamEncoder` | Contract |
| --- | --- |
| `reset(workspace, options)` | Starts a fresh member and zeroes published counts. Borrow the workspace exclusively. Keep metadata slices separate from the worker and scratch while setup copies them. A setup refusal leaves the old state intact. |
| `step(input, output, action)` | Emits header, compressed payload, and trailer as output space allows. Keep input, output, worker, and scratch separate. Advance by `encode.Progress.consumed` and `produced` from successful steps. The `status` is an `encode.Status`. |
| `nextMember(options)` | Call after `.complete`. It sets new options, copies the header, and starts independent history and per-member limits. Published stats and the completed member count carry over. |
| `counts()` | Copies the last checked `encode.Stats` across all members and the in-progress member, through the last successful step. |
| `members()` | Returns the `u64` count of trailers fully returned to the caller since reset. |

`encode.Action` and `encode.Status` share the DEFLATE protocol. Use `.process` for ordinary
input, `.flush` to emit a readable boundary, or `.full_flush` to clear the match history at
that boundary. `.finish` closes the member. For `.need_input`, offer more source. For
`.need_output`, retry with the same action, fresh output, and any unconsumed suffix. Drain a
pending flush or finish with empty input after its fragment has been accepted. `.flushed` ends
a flush. `.complete` includes the whole gzip trailer. Repeating an empty `.finish` after
completion returns zero progress and leaves the member count as it was.

Failure from `step` or `nextMember` requires a successful reset and leaves the last published
encoder counts and member total intact. Output and scratch can change before the error.
Internally `raw` owns body state. `workspace` supplies the reused scratch, and `header` is
a staged view into it. `checksum`, `size`, and `trailer` track member integrity. `phase`
(`.header`, `.body`, `.trailer`, `.complete`), `position`, and `framing_bytes` track emission.
`prior`, `last`, `completed_members`, and `failed` track accounting and lifecycle.

## Streaming decoding

`decode.StreamDecoder.Storage` holds a `workspace` and a separate `history` pointer to
`[32768]u8`. Neither needs initialization. Its optional `capture` field defaults to null.
A present `Header.CaptureBuffers` supplies `extra`, `name`, and `comment` slices,
each defaulting to zero capacity. Every present field's bytes must fit its slice when
capture is enabled. Text capacities exclude the terminating byte. Keep all nonempty slices
disjoint and exclusively borrowed until reset or the end of use. Short capacity returns
`HeaderTooLong`. With null capture the fixed fields, flags, and lengths still describe the header.

`decode.StreamDecoder.Options` supplies `members` (default `.single`), `header_limits`
(default `Header.Limits`), and `limits` (default `decode.Limits`). All member policies require
at least one member.

| API of `decode.StreamDecoder` | Contract |
| --- | --- |
| `reset(storage, options)` | Begins a fresh stream with independent history. Overlapping reservations return `OverlappingStorage` before setup and preserve the previous state. |
| `step(input, output)` | Reads fragments, restoring a prefix of output. Empty output can still allow header or trailer progress. Follow the returned counts and status. |
| `header()` | Returns copied header facts with any captured byte views borrowed from caller buffers. Returns null until an entire header is admitted, or after failure. Copy any needed view before a new member starts or reset. Even after admission the member's payload still needs trailer verification. |
| `nextMember()` | Call at an `.iterate` member boundary and resubmit any unconsumed input to `step`. An empty continuation at EOF completes the stream. Outside this boundary the method returns `InvalidState` and requires reset. |
| `counts()` | Copies a `Counts` record. Its `u64` fields are `input_bytes`, `output_bytes`, and `members`. The byte counts include already accepted or restored bytes, and `members` counts verified trailers. A step can verify a trailer before a later failure. Use successful per-call progress to advance slices. |

`decode.StreamDecoder.Input.bytes` supplies the current input. `final` defaults to false.
Set it on the last fragment and keep it on any unconsumed suffix. Once the last bytes are
accepted, end-of-input stays in effect while output or a member boundary drains. If another
input byte is needed before completion, the result is `Truncated`.

`decode.StreamDecoder.Progress` has per-call `usize` counts `consumed` and `produced`, and a
`status` of type `decode.StreamDecoder.Status`. Retire the consumed input prefix and use or
copy the produced prefix. Wait for the verification boundary before publishing restored bytes.

| Status | Continue by |
| --- | --- |
| `.need_input` | Offering more bytes, starting with any unconsumed suffix. |
| `.need_output` | Giving the worker new output space and the same unconsumed input. |
| `.member_end` | In `.iterate`, the member's trailer is verified. Inspect or copy its metadata, then call `nextMember` to continue. |
| `.complete` | In `.single`, the first trailer verified and following input remains. In `.iterate` or `.concatenate`, the worker reached EOF after verifying its members. |

Use `.iterate` when you need an explicit boundary for every member. In `.concatenate`, a
single step can move through multiple headers or trailers. A failed step or continuation
requires reset. The worker manages its `raw`, `options`, and `storage`. The `phase` tracks
`fixed_header`, `extra_size`, `extra`, `name`, `comment`, `header_crc`, `body`, `footer`,
`member_end`, `between`, and `complete`. It uses `field`, `field_bytes`, `header_bytes`,
`metadata`, `header_ready`, and `extra_done` while assembling metadata and the trailer.
`header_checksum` and `checksum` cover the header and payload respectively. `failed`,
`eof`, `work_left`, `input_bytes`, `output_bytes`, and `members` track lifecycle and
accounting. Use the methods to inspect or advance the worker.

## Error names

`encode.Error` includes `HeaderTooLong`, `InvalidOptions`, `OverlappingStorage`,
`LimitExceeded`, `OutputTooSmall`, and `CounterOverflow`. The streaming encoder's
`ResetError` covers `HeaderTooLong`, `InvalidOptions`, `OverlappingStorage`, `LimitExceeded`,
and `CounterOverflow`. Its `StepError` covers `OverlappingStorage`, `LimitExceeded`,
`CounterOverflow`, `InvalidState`, and `NeedReset`. Its `Error` combines both sets for
`nextMember`.

`Header.Error` contains `InvalidStream` and `HeaderTooLong`. `decode.Error` and
`Member.Iterator.Error` add `OverlappingStorage`, `LimitExceeded`, and `OutputTooSmall`.
`decode.StreamDecoder.Error` includes `InvalidStream`, `HeaderTooLong`, `OverlappingStorage`,
`LimitExceeded`, `Truncated`, `InvalidState`, `NeedReset`, and `CounterOverflow`.
Its `reset` returns only `OverlappingStorage`. Its `nextMember` returns `InvalidState` or
`NeedReset`. Workspace creation can return `OutOfMemory`.

| Error | Meaning and response |
| --- | --- |
| `InvalidOptions` | Correct the encoder's window, compression policy, or metadata with an embedded zero. |
| `InvalidStream` | Malformed framing or raw payload, a failed header or trailer check, or a refused exact size or member boundary. A short complete input can also produce this error. |
| `HeaderTooLong` | A field, total header, or streaming capture exceeds its capacity or configured limit. Check both parser limits and capture capacities. |
| `OverlappingStorage` | Separate the slices, worker, and reservations required by the call. |
| `OutputTooSmall` | Increase complete-call output capacity within its configured limits. Streaming signals `.need_output` to request room. |
| `LimitExceeded` | An input, output, or work allowance prevents progress. Encoder setup can also fail when framing exceeds its output allowance. |
| `Truncated` | Streaming final input ended before the required header, payload, or trailer was complete. |
| `InvalidState` | An action, member transition, or additional input after the end of input is invalid at the current boundary. Reset a failed worker before further work. |
| `NeedReset` | The streaming worker previously failed. Reset it before progressing. |
| `CounterOverflow` | A computed size or cumulative count cannot fit its integer type. |
| `OutOfMemory` | The workspace allocator could not reserve the requested storage. |
