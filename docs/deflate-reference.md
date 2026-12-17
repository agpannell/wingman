# Raw DEFLATE API reference

The names on this page are relative to `@import("wingman").deflate`. Start with the
[DEFLATE guide](deflate.md) for complete calls, flush and finish, and a decoder fragment loop.

## Workspaces

| API | Contract |
| --- | --- |
| `encode.Workspace.create(allocator)`, `destroy(allocator)` | Allocate general encoder scratch and release it through the same allocator after the last borrow. |
| `encode.Workspace.clear()` | Zero the reservation, including retained input and search scratch. Use after ending its borrow. |
| `encode.four_byte_runs.Workspace` | Smaller encoder scratch for run or stored streaming. Its `create`, `clear`, and `destroy` follow the same lifecycle. |
| `decode.Workspace.create(allocator)`, `destroy(allocator)` | Allocate reusable decoding tables and free them through the same allocator. The workspace is reusable after success or failure. |
| `decode.Workspace.allocation_bytes` | Bytes requested by `create`, including its private allocation header and alignment padding. A caller-owned value only needs its type size and alignment. |

Keep a workspace at its reserved address. Use `@sizeOf` and `@alignOf` for typed reservations
on the selected build. Scratch can start undefined. `create` returns `OutOfMemory` on allocation
failure. Use `destroy` for a reservation created by its `create`. A complete call's scratch
borrow ends on return. A streaming worker borrows it exclusively until a successful reset
or the end of use.

The workspace fields are codec-managed. In the general encoder, `data` holds copied history and
active input. `search` and `matches` support match finding. `costs`, `choices`, `tokens`, `best`,
and `segments` support parsing and splitting. `wire` stages encoded bytes. `huffman`, `header`,
and `header_trial` build codebooks and headers. The compact workspace uses `data` and `wire`.

The decoder's `literal`, `distance`, `precode`, and `lengths` hold tables and table-building
scratch. The active interpretation of `literal` is codec-managed and can change between blocks.

## Complete-buffer operations

| API | Contract |
| --- | --- |
| `encode.bound(source_bytes)` | Calculates a sufficient output capacity in bytes for one complete call or a sequence of `.process` calls followed by `.finish`. Includes final padding and room for a final empty block after a full block. Explicit flushes can require more capacity. Returns `CounterOverflow` if the capacity cannot fit in `usize`. |
| `encode.into(source, output, workspace, options)` | Encodes one stream and returns the borrowed prefix of `output`. Keep the workspace, source, and output separate. A dictionary can overlap the source. Keep it separate from the output and workspace. A failed call can modify output or scratch. The error set is `encode.Error`. |
| `decode.into(source, output, storage, options)` | Decodes one raw stream and returns `decode.Result`. Success leaves the unused output suffix unchanged. Keep source, output and the used reservations disjoint. A failed call can modify output or scratch. The error set is `decode.Error`. |
| `decode.Result` | Both fields are `usize`. `consumed` counts source bytes used by the stream, through the final block and its last byte. `produced` counts restored bytes at the start of the supplied output. |

Complete operations accept unaligned slices and need no extra bytes beyond the required output
capacity. The caller retains the backing memory for any derived slice. Workspaces can be reused
after complete calls return, including after failure.

### Complete encode options

| Field of `encode.Options` | Default and effect |
| --- | --- |
| `compression` | `encode.Compression` at default level 6. See [Compression settings](#compression-settings). |
| `window_bytes` | 32,768. Choose a power of two from 256 through 32,768. It limits the distance in bytes of a backward reference. |
| `dictionary` | null. A present slice supplies initial history. The encoder copies the reachable suffix during setup. Keep the slice readable during the call. |
| `limits` | `encode.Limits`. Counts apply to input, emitted raw bytes, and charged work. |

### Complete decode storage and options

`decode.Storage.workspace` points to the decoding tables. `decode.Storage.history` defaults
to null. When `decode.Options.dictionary` is present, provide an independent `*[32768]u8`
history buffer, including for a zero-length dictionary. Keep the dictionary disjoint from the
history and tables. It may overlap the input or destination because the decoder copies its
reachable suffix before reading the raw stream or writing output.

| Field of `decode.Options` | Default and effect |
| --- | --- |
| `window_bytes` | 32,768. Choose any byte distance from 1 through 32,768 to cap backward matches. |
| `dictionary` | null. Supply matching preset history for a stream using a dictionary. |
| `output_size` | `decode.OutputSize.bounded` accepts any restored length that fits the destination. `.exact` also requires the restored size to equal its full length. |
| `trailing_data` | `decode.TrailingData.allow` leaves input following the raw stream unconsumed. `.reject` requires the stream to occupy the entire source slice. |
| `limits` | `decode.Limits`. Counts apply to encoded input accepted, bytes restored, and their sum. |

Exact decoding checks the whole destination length against the output and work allowances,
including when the stream ends before that length. The extent check does not charge the
requested size as additional work. If the admitted stream ends short, the result is
`OutputSizeMismatch` before trailing-data acceptance. If the destination fills and more data
needs to be restored, the result is `OutputTooSmall` unless a configured limit is reached first.
An incomplete direct-buffer decode can return `InvalidStream`. A dictionary decode can return
`Truncated` when final input ends before completion.

## Compression settings

`encode.Compression.validate()` checks the level and the supported combinations of search and
pricing controls. It returns `InvalidOptions` for unsupported combinations without preparing an
encoder. These controls apply to ordinary encoding and are also used by the zlib and gzip APIs.

| Field of `encode.Compression` | Default and effect |
| --- | --- |
| `level` | 6. Level 0 writes stored blocks. With ordinary search, levels 1–3 choose matches as they are found, 4–6 look ahead before committing a match, and 7–9 compare estimated costs across a block. Valid levels are 0 through 9. |
| `strategy` (`encode.Compression.Strategy`) | `.default` uses the level's match search. `.huffman_only` skips match search and chooses stored or Huffman-coded literals. `.four_byte_runs` checks repetitions at distance four and uses prebuilt dynamic codebooks or stored blocks. Level zero stores for every strategy. |
| `lazy_lookahead` (`encode.Compression.LazyLookahead`) | `.full` uses ordinary search effort. `.reduced` spends less work checking the next position and requires ordinary matching at levels 4–6. `.automatic` selects reduced for ordinary level 6 and full for other valid combinations. |
| `offline_pricing` (`encode.Compression.OfflinePricing`) | `.full` considers every retained candidate at each supported length and selects the least costly, with the nearer distance on ties. `.reduced` chooses the first retained match supporting each length. `.maximum_lengths` considers only the longest length per retained match and keeps the earlier candidate on price ties. Reduced and maximum-length pricing require ordinary matching at levels 7–9. |
| `offline_refinement` (`encode.Compression.OfflineRefinement`) | `.standard` refines the dynamic block cost while it improves, for up to eight passes. `.early` can stop after the second pass if its cost improved by at most one percent. It requires ordinary matching at levels 7–9. |

Search and pricing changes affect the output, work used, and whether a finite limit is reached.
Measure using the data and goals that matter to your program. The early-stopping threshold
measures pricing improvement during refinement. The final compressed size depends on the
selected blocks. Four-byte runs use the same policy across levels 1–9 and can match across
fragment and image-row boundaries. Choose any image filtering separately.

## Limits and accounting

`encode.Limits` and `decode.Limits` both expose `input_bytes`, `output_bytes`, and
`work_units` as `u64`, defaulting to the largest `u64`. A complete operation uses its own limits.
A worker uses cumulative limits across all steps and flushes since reset.

- Encoding counts accepted source and emitted encoded bytes. Work units charge selected search,
  parse, codebook and header operations. Some bounded setup and scans are outside those
  counts. Use byte limits to bound source and output, and account separately for dictionary
  preparation, metadata, and repeated flushes when they matter.
  [EncodeLimits definition](../src/deflate/EncodeLimits.zig).
- Decoding counts accepted raw bytes plus restored bytes as work units. Preset dictionary bytes
  and trailing bytes beyond the raw stream are outside the counts. Limits describe work and
  byte admission. The caller supplies the actual destination and reservations.

`encode.Stats` is returned by value from `counts()`. Its fields start at zero and use `u64`.

| Fields | Meaning |
| --- | --- |
| `input_bytes`, `output_bytes` | Accepted source bytes and copied encoded bytes. |
| `work_units` | Charged algorithmic work, including attempted parsing and splitting. |
| `match_probes` | Prior candidates examined. For four-byte runs this also counts sampling and grouped-literal probes. |
| `parse_edges` | Charged logical match-length choices, including lengths skipped by maximum-length pricing. |
| `blocks`, `stored_blocks`, `fixed_blocks`, `dynamic_blocks` | Serialized block count and counts by kind. The total includes synchronization blocks. Failure can leave these counts at different stages of block construction. |

A failed encoding step can admit work or bytes before failure. These counters describe the
encoder's accounting. Use only progress returned by a successful call to advance your buffers.

## Streaming encoding

The same streaming methods exist on `encode.StreamEncoder` and
`encode.four_byte_runs.StreamEncoder`. Use the workspace and options for the chosen type.

| Method | Contract |
| --- | --- |
| `reset(workspace, options)` | Begins a fresh stream with fresh counts and abandons pending output. An optional dictionary is copied during reset. Invalid options or an overlap refusal leave the previous state intact. |
| `setDictionary(dictionary)` | Copies the reachable suffix to replace current history. Use after reset and before the first step or input commit, with the framing loan released. Keep the dictionary separate from the state and workspace. |
| `step(input, output, action)` | Advances the stream. Keep both slices disjoint from each other, the state and the workspace. The worker can accept input with an empty output slice. A completed stream accepts repeated empty `.finish` calls, returning zero progress and `.complete`. |
| `counts()` | Copies the current `encode.Stats`, including admitted work that may have preceded a failed step. |

`encode.Progress` reports `consumed` bytes accepted, `produced` bytes initialized, and a
`status`. The byte counts are `usize` values relative to the supplied slices.

| `encode.Action` | Operation |
| --- | --- |
| `.process` | Append input and accumulate bytes for a block. |
| `.flush` | Finish the current block and emit a byte-aligned synchronization boundary. Future matches can use retained history. |
| `.full_flush` | Emit the same boundary and clear history for matches after that boundary. |
| `.finish` | Mark the final block and emit all remaining bits through the last byte. |

| `encode.Status` | Continue by |
| --- | --- |
| `.need_input` | Offering more source bytes. |
| `.need_output` | Offering more output space, the same action, and the unconsumed input suffix. |
| `.flushed` | Starting a new action. The requested flush has been emitted. |
| `.complete` | Ending the stream or resetting for a new one. |

Flush and finish become pending after the whole offered fragment is accepted. Drain that action
with empty input and the same action until the reported boundary. After returning
`.flushed`, the encoder has emitted the synchronization marker. It can continue with more
source or a later `.finish`. A worker can move between calls when the old copy retires and
the borrowed workspace stays at its address.

Both worker types expose named error sets. `ResetError` covers options and storage admission.
`StateError` covers framing loans and worker state. `DictionaryError` also covers storage
overlap. `StepError` includes those state and overlap errors, `LimitExceeded`, and
`CounterOverflow`. `Error` combines reset and step errors. After a failed operation other than
a refused reset, reset successfully before use.

### Encoder buffer loans

| API | Contract |
| --- | --- |
| `inputBuffer()` | Lends a slice of workspace storage for new source bytes. A null result means staged input is currently unavailable, including while output is pending or the input limit has been reached. |
| `commitInput(length, output)` | Accepts the initialized prefix of the borrowed buffer, processes it with `.process` semantics and returns `encode.Progress`. Keep the output separate from the worker and workspace. Failure requires reset. |
| `framing_output_capacity` | Maximum size in bytes of the initial header staging area on the chosen encoder type. |
| `borrowFramingOutput()` | Lends wire scratch for an enclosing format's initial header, after reset and before input processing starts. The loan is exclusive. |
| `releaseFramingOutput()` | Ends the header loan. Drain or copy your staged header before calling it. The encoder can immediately reuse the area. |

For direct producer input, fill a prefix of the returned slice and immediately commit its
initialized length. The loan ends at the commit and the encoder can overwrite those bytes.
Handle the commit's produced prefix and status before continuing. Use a new loan only after
pending output drains.

While framing scratch is on loan, release it before stepping or attaching a dictionary.
Producer input is unavailable during that loan. The framing bytes are the enclosing format's
responsibility and do not affect the raw encoder's counts. Successful reset also ends the loan.
Framing-loan actions that fail require reset. The gzip writer uses the header loan. The
zlib encoder adds the staged producer input to its checksum before committing those bytes.
[Gzip streaming writer](../src/gzip/StreamEncoder.zig) ·
[Zlib streaming encoder](../src/zlib/encode.zig).

The streaming encoder fields are managed by the worker. `workspace` holds the reservation,
`options` the admitted policy, and `stats` the live counts. `history` and `buffered` track
retained source, `pending` and `sent` track encoded bytes, and `bits` and `bit_count` hold a
partial encoded byte. `boundary`, `finished`, `failed`, `started`, and
`framing_output_borrowed` track the current lifecycle and loans.

## Streaming decoding

`decode.StreamDecoder.Storage` has a `workspace` and a disjoint `history` pointer to a
`[32768]u8` array. Keep both address-stable and exclusive. `decode.StreamDecoder.Options`
holds `window_bytes` (default 32,768, valid 1 through 32,768), the optional `dictionary`
(default null), and cumulative `limits` (default `decode.Limits`).

| API | Contract |
| --- | --- |
| `decode.StreamDecoder.reset(storage, options)` | Starts an independent stream and copies any optional dictionary. Returns `InvalidOptions` for a bad window or `OverlappingStorage` for an overlap, before changing state or reservations. History needs no initialization. |
| `decode.StreamDecoder.setDictionary(dictionary)` | Replaces initial history with the reachable suffix. Use after reset and before the first step. Keep the bytes separate from the worker and reservations. Returns `NeedReset`, `InvalidState`, or `OverlappingStorage` on failure. |
| `decode.StreamDecoder.step(input, output)` | Decodes until it needs input or output, or reaches the final raw block. Keep the two slices separate from each other, from the worker, and from its two reservations. |
| `decode.StreamDecoder.limitWork(remaining_units)` | Tightens the remaining combined input/output work allowance between steps. Pass the remaining allowance, including after accounting for a wrapper's costs. A larger value leaves the current allowance in place. Reset is needed after a failed step. |
| `decode.StreamDecoder.counts()`, `Counts` | Copy cumulative `input_bytes` and `output_bytes` as `u64`. Preset dictionary bytes are outside the counts. |

`decode.StreamDecoder.Input.bytes` is the input available for the current call. Its `final`
field defaults to false. Keep it set on the unconsumed suffix of the last offered fragment.
After all its bytes are accepted, the end-of-input state remains set. Pending output can still
drain. If the decoder needs another input byte before the final block ends, it returns
`Truncated`.

`decode.StreamDecoder.Progress` copies `consumed` and `produced` as per-call `usize` counts and
`status` as a `decode.StreamDecoder.Status`.

| Status | Continue by |
| --- | --- |
| `.need_input` | Supplying more bytes, keeping any unconsumed suffix. |
| `.need_output` | Supplying more destination space and the same unconsumed input. |
| `.complete` | Stopping at the raw stream boundary. Following bytes, including a wrapper trailer, are left unread. |

A worker can move between calls if its reservations stay in place and the old copy retires.
A failed step or dictionary attachment requires a successful reset. A refused reset preserves
the prior state. `decode.StreamDecoder.StepError` includes the state and overlap errors
from `setDictionary`, plus `InvalidStream`, `Truncated`, `LimitExceeded`, and `CounterOverflow`.
`decode.StreamDecoder.Error` also includes `InvalidOptions` from setup. Treat output as
provisional until the raw stream and any wrapper validation finish.

The worker manages its `workspace`, `history`, `window_bytes`, and `limits`. It stores parser
state in `phase`, `buffered_bits`, `buffered_bit_count`, `last`, and `fixed_codes`, and tracks
lifecycle with `eof`, `failed`, and `started`. The ring uses `history_position` and
`history_length`. The parser uses `literal_count`, `distance_count`, `precode_count`, `index`,
`pending`, `distance_value`, `extra`, and `symbol` for partial parsing and match copies.
`input_bytes`, `output_bytes`, and `work_left` track admission. Use the methods to advance
or observe the worker.

## Compact encoders

`encode.four_byte_runs.Options` uses the compact `Workspace`. Its `mode` is an `Options.Mode`.
`.runs` is the default and searches at distance four. `.stored` writes uncompressed
blocks. `window_bytes`, `dictionary`, and `limits` follow the general encoding rules.
Run encoding can reach only the last four dictionary bytes. Its `StreamEncoder` supplies
the same methods, loan protocol, and error sets described in [Streaming encoding](#streaming-encoding).

`encode.four_byte_runs.short.into(source, output)` writes a complete stream and returns the
used prefix of output. `short.max_input_bytes` is 2,048. Provide `short.output_capacity`
bytes (2,176) even for shorter inputs and keep the two slices separate. The reservation
includes temporary wide-store space after the stream. The method takes no workspace,
dictionary, or limits. It can select a stored block or code distance-four runs. Its
`short.Error` contains `LimitExceeded`, `OutputTooSmall`, and `OverlappingStorage`. These
errors leave the output unchanged.

## Error names

For whole-buffer calls, `encode.Error` and `decode.Error` share `InvalidOptions`,
`OverlappingStorage`, `LimitExceeded`, `OutputTooSmall`, and `CounterOverflow`.
`decode.Error` also includes `InvalidStream`, `Truncated`, and `OutputSizeMismatch`.
The streaming and compact sections list their own error sets.

| Error | Meaning and response |
| --- | --- |
| `InvalidOptions` | Correct the compression settings, window size, or required dictionary history reservation. |
| `OverlappingStorage` | Separate the buffers and reservations required by the operation. |
| `LimitExceeded` | An input, output, or work limit prevented admission, or a short encoder's input is too long. Review the limit and use a fresh streaming worker state after failure. |
| `OutputTooSmall` | The supplied destination cannot hold the result. Increase capacity within its limits or use a streaming operation. |
| `InvalidStream` | Malformed raw data, a match outside the available history, or trailing bytes rejected by policy. Direct complete decoding may also use this for incomplete data. |
| `Truncated` | Final input ended before the decoder completed the raw stream. |
| `OutputSizeMismatch` | A valid raw ending occurred before an exact-size destination was filled, after work admission and before accepting trailing data. |
| `InvalidState` | The requested step, action, dictionary attachment, or loan is invalid at this point in the stream. Reset the failed worker before a new stream. |
| `NeedReset` | A previous operation failed. Reset successfully before advancing. |
| `CounterOverflow` | A computed capacity or accumulated count cannot fit its integer type. |
| `OutOfMemory` | A workspace allocation failed. No workspace was created. |
