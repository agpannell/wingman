# Zlib API reference

`@import("wingman").zlib` exposes `encode`, `decode` and `Reader`. Names below start from that
namespace. The [zlib guide](zlib.md) starts with a round trip and explains which API to use.
Shared options and workspaces come from the [raw DEFLATE library](deflate.md).

## Workspaces and lifetimes

| API | Use |
| --- | --- |
| `encode.Workspace.create(allocator)`, `encode.Workspace.destroy(allocator)` | Reserve general encoder scratch and release it through the original allocator. Keep its address fixed. |
| `encode.Workspace.clear()` | Erase retained input, history and parsing data after ending use and before reuse or destruction. |
| `encode.four_byte_runs.Workspace` | Smaller scratch for the stored or four-byte-run streaming encoder. Its `create`, `clear` and `destroy` follow the same lifecycle. |
| `decode.Workspace.create(allocator)`, `decode.Workspace.destroy(allocator)` | Reserve reusable decoding tables and release them through the original allocator. Reuse them after a complete call succeeds or fails. |
| `decode.Workspace.allocation_bytes` | The size requested by `create`, including allocation bookkeeping and alignment space. Caller-owned typed storage needs the type's size and alignment. |

The codec initializes scratch as needed. You can supply an address-stable typed reservation or
create one through the matching allocator. Use `@sizeOf` and `@alignOf` for caller-owned
storage on the selected build, and use `destroy` only for a reservation created by `create`.
An allocation failure returns `OutOfMemory`. Encoding workspace size is substantial, so
allocate it outside the stack of a function that repeatedly compresses input.

A complete call borrows scratch only for that call. A streaming worker borrows its reservation
exclusively until a successful reset or the end of use. Keep one live state per active reservation.
A stream encoder or decoder can move between calls if you retire the old copy and leave its
reservations in place. The pull `Reader` instead stays at its final address.

The workspaces' fields are managed by the codec. In the general encoder, `data` and `search`
hold input, history and match state. `matches`, `costs`, `choices`, `tokens`, `best` and
`segments` support parsing. `wire`, `huffman`, `header` and `header_trial` support block
output and table construction. The compact encoder uses `data` and `wire`. The decoder uses
`literal`, `distance`, `precode` and `lengths` for decoding tables and their setup.

## Complete buffer operations

| API | Contract |
| --- | --- |
| `encode.bound(source_bytes, options)` | Returns sufficient destination capacity in bytes for a whole input or `.process` calls followed by `.finish`. Explicit flush boundaries can require additional space. The bound includes six framing bytes and four extra bytes if `options.dictionary` is present. Validate options through setup or the encode itself. Unrepresentable capacity returns `CounterOverflow`. |
| `encode.into(source, output, workspace, options)` | Writes one complete stream and returns the used output slice. Keep output and workspace separate from each other and from source and dictionary. The two read-only inputs may overlap. On failure, output and scratch may change and the call returns no slice. The error set is `encode.Error`. |
| `decode.into(source, output, storage, options)` | Decodes one complete stream into the supplied slice. Success verifies the header, window and Adler-32 and leaves the unused output suffix intact. Keep input, output and the reservations used by the decode disjoint. Failure can modify destination and scratch. The error set is `decode.Error`. |
| `decode.Result` | `consumed` is the number of bytes through the verified trailer. `produced` is the number of restored bytes at the start of output. Both are `usize` and relative to that call. |
| `decode.validateDictionaryFreeHeader(header)` | Checks exactly two bytes. Requires DEFLATE method 8, a declared window of 256 to 32,768 bytes, a valid `FCHECK` and a clear dictionary flag. An invalid or dictionary-bearing header returns `InvalidStream`. Use a decode to check the compressed payload and trailer. |

`FCHECK` makes the two header bytes, read as one big-endian number, divisible by 31.

### Decode storage and options

`decode.Storage.workspace` is a pointer to decoding tables. `decode.Storage.history` defaults
to null. If `decode.Options.dictionary` is present, supply a separate `*[32768]u8` history
buffer even when the stream turns out to be dictionary-free.

| Field of `decode.Options` | Default and effect |
| --- | --- |
| `window_bytes` | 32,768. Accepts 1 through 32,768 and caps the maximum match distance in bytes. The header can impose a smaller window. |
| `dictionary` | null. Supply the complete matching bytes for a dictionary-bearing stream. Dictionary data is read during the call. |
| `output_size` | `decode.OutputSize.bounded` accepts any restored length that fits. `.exact` also requires the produced length to equal the entire destination length. |
| `trailing_data` | `decode.TrailingData.allow` leaves following input unconsumed. `.reject` requires the verified trailer to end the supplied slice. |
| `limits` | The cumulative `decode.Limits` described below. |

The output and trailing-data options are independent. A record with a known restored size can combine
`.exact` output with `.allow` trailing data to leave the next record available. An exact-size
mismatch can fail before trailer verification on the dictionary-free path.

### Encode options and compression

| Field of `encode.Options` | Default and effect |
| --- | --- |
| `dictionary` | null omits a dictionary ID. A non-null slice, including an empty slice, is hashed in full. Reset copies the reachable history, after which the caller can release the dictionary. A complete call borrows the dictionary for the call. |
| `compression` | A default `encode.Compression` selects level 6 and the ordinary strategy. |
| `window_bytes` | 32,768. Select a power of two from 256 to 32,768 bytes. The encoder advertises the selected distance in the header. |
| `limits` | The cumulative `encode.Limits` described below. Output includes the zlib framing. |

`encode.Compression.validate()` checks the level and its strategy and effort settings without
preparing an encoder. It returns `InvalidOptions` for unsupported combinations.

| Field of `encode.Compression` | Choices |
| --- | --- |
| `level` | Zero stores input bytes. Ordinary levels 1–3 take matches as they find them, 4–6 look ahead before choosing a match, and 7–9 price alternative matches over a block of input. The default is 6. Size and time depend on the data. |
| `strategy` (`encode.Compression.Strategy`) | `.default` uses the chosen level's search. `.huffman_only` codes literal bytes or stores them. `.four_byte_runs` searches only repeated four-byte patterns at levels 1–9. Level zero stores data for every strategy. |
| `lazy_lookahead` (`encode.Compression.LazyLookahead`) | `.full` is the default. `.reduced` spends less effort on the next position and is available with ordinary matching at levels 4–6. `.automatic` selects reduced effort for ordinary level 6 and full effort elsewhere. |
| `offline_pricing` (`encode.Compression.OfflinePricing`) | `.full` considers every retained match that can supply a length, preferring the nearer distance on a cost tie. `.reduced` uses the first retained match that can supply each length. `.maximum_lengths` prices only each match's longest length. The latter two require ordinary matching at levels 7–9. |
| `offline_refinement` (`encode.Compression.OfflineRefinement`) | `.standard` keeps refining while the dynamic block cost improves, through at most eight passes. `.early` can stop after the second pass when the cost improved by one percent or less. Early stopping requires ordinary matching at levels 7–9. |

The zlib header's `FLEVEL` records a hint about encoding effort. The selected strategy and level
affect the compressed payload, while checksum calculation stays the same.

### Limits and accounting

Both `encode.Limits` and `decode.Limits` have `input_bytes`, `output_bytes` and `work_units`.
All three default to the largest `u64`. They cap bytes and work for one operation or across all
steps since a reset.

- Encoding counts accepted source bytes and emitted zlib bytes, including header, optional
  dictionary ID and trailer. Work units measure algorithmic steps such as match probes,
  comparisons and parsing. Set the byte limits as well for a size-bounded operation.
  The [DEFLATE accounting reference](deflate-reference.md#limits-and-accounting) explains the
  shared work policy.
- Decoding counts accepted zlib bytes through the trailer and restored bytes. The sum of those
  two counts is the decoding work measure. Dictionary bytes, and bytes following a completed
  stream, are outside those counts.

## Streaming encoding

Use `encode.StreamEncoder.reset(workspace, options)` to begin a stream. It copies the dictionary
history, records its full identifier if supplied, and prepares the header. Keep the workspace
exclusively reserved for this encoder. A succeeding reset starts a fresh stream with fresh
counts and abandons pending encoded bytes from the prior session. A failed reset leaves
the existing encoder state intact.

Call `encode.StreamEncoder.step(input, output, action)` with separate input and output slices,
away from the worker and its workspace. `encode.Progress.consumed` and `produced` count bytes
accepted and initialized in those two slices. `status` is an `encode.Status`.

| `encode.Action` | When to use it |
| --- | --- |
| `.process` | Supply ordinary input and allow the encoder to accumulate enough bytes for a block. |
| `.flush` | Produce a byte-aligned point where a decoder can use the output so far. Future matches can refer to earlier input. The zlib trailer still comes at finish. |
| `.full_flush` | Produce the same boundary and clear matching history for later input. The running zlib checksum continues across the boundary. |
| `.finish` | Supply the end of the source, close the final block and emit the zlib checksum. |

| `encode.Status` | How to continue |
| --- | --- |
| `.need_input` | Supply more source bytes. |
| `.need_output` | Provide output space and repeat the same action with the unconsumed input suffix. |
| `.flushed` | The requested flush is fully emitted. Start another action. |
| `.complete` | The full stream including the trailer has been emitted. Reset for a new stream. |

A flush or finish becomes pending when the encoder has accepted the entire offered fragment.
Drain it with empty input and the same action until `.flushed` or `.complete`.

For a producer that writes directly into the workspace, drain the zlib header through `step`,
then call `encode.StreamEncoder.inputBuffer()`. A null result means the encoder cannot accept
direct input in its present state. Fill a prefix of the returned slice and immediately call
`encode.StreamEncoder.commitInput(length, output)` with the number of initialized bytes. This
ends the loan and processes those bytes as ordinary input. The encoder may already have reused
the slice when the call returns.

`encode.StreamEncoder.counts()` returns a copy of `encode.Stats`. `input_bytes` counts accepted
source, `output_bytes` counts emitted bytes including zlib framing, and `work_units` counts
charged work. `match_probes` and `parse_edges` describe search attempts and candidate parse
choices. `blocks` counts blocks, and `stored_blocks`, `fixed_blocks` and `dynamic_blocks`
report choices by kind. A failed step returns no progress. Counts can still include admitted
bytes or work, and the block counts can advance separately during a failure.

`encode.StreamEncoder.ResetError` covers setup. `encode.StreamEncoder.StepError` covers
`step` and `commitInput`. `encode.StreamEncoder.Error` combines those sets. Reset successfully
before reusing a worker after a failed step or commit. Discard the failed call's output
because there is no returned length for it.

The worker's fields store `workspace` and `raw` state, the `checksum`, staged `header` and
`trailer`, `header_bytes` and `position` within framing, `phase`, `framing_bytes`, and
`failed` state. The encoder manages these fields. Use its methods to advance it or read counts.

## Streaming decoding

`decode.StreamDecoder.Storage` holds a `workspace` for decoding tables and a separate
`history` pointer to a 32 KiB array. `decode.StreamDecoder.Options` holds `window_bytes` and
`limits`, with the same defaults and meanings as those fields on complete decode. The decoder
borrows both reservations exclusively. Initializing their scratch contents is the decoder's job.

| API | Contract |
| --- | --- |
| `decode.StreamDecoder.reset(storage, options)` | Starts a fresh stream. Returns `InvalidOptions` for an invalid window or `OverlappingStorage` if the decoder, workspace or history overlap. Advance only after reset succeeds. |
| `decode.StreamDecoder.step(input, output)` | Advances through the offered bytes into the offered output slice. Read its progress before releasing input, and keep the unconsumed suffix. Keep the slices separate from each other and from the worker and reservations. |
| `decode.StreamDecoder.Input` | `bytes` is the current encoded slice. `final` defaults to false. Mark the offered slice final at the end of available input. Empty slices can announce that end or drain pending output. |
| `decode.StreamDecoder.Progress` | `consumed` counts accepted input bytes and `produced` counts restored bytes in the output prefix. `status` tells you which resource is needed or whether the trailer is verified. |
| `decode.StreamDecoder.dictionaryId()` | Returns the expected Adler-32 as a `?u32`. It is present during a pending dictionary request on a usable decoder. |
| `decode.StreamDecoder.setDictionary(bytes)` | Checks the complete dictionary's checksum and copies the reachable suffix. Use only after `.need_dictionary`. Keep dictionary input disjoint from the worker and mutable reservations. |
| `decode.StreamDecoder.counts()`, `decode.StreamDecoder.Counts` | Copies cumulative `input_bytes` and `output_bytes` since reset as `u64` values. These values include zlib framing in input and exclude dictionary bytes. |

`decode.StreamDecoder.Status` has `.need_input`, `.need_output`, `.need_dictionary` and
`.complete`. Follow the [fragment loop](zlib.md#fragmented-streams-and-readers) for the
corresponding actions. `complete` is the verification boundary, including when it is returned
with zero produced bytes. Releasing a consumed input prefix does not prove the output is valid.

`decode.StreamDecoder.StepError` covers step failures. `decode.StreamDecoder.Error` also
includes invalid setup and a wrong dictionary. Individual methods return their applicable
errors. A failed step or dictionary attachment requires a successful reset before work resumes.
Treat the output of the failed call as unusable.

The decoder manages `raw`, `storage` and `phase`. `field` and `field_bytes` collect split
framing fields. The decoder tracks `id`, `checksum`, `eof`, `failed`, `limits`,
`window_bytes`, `work_left`, `input_bytes` and `output_bytes`. Read dictionary and progress
information through the methods and returned records.

## Reader APIs

| API | Contract |
| --- | --- |
| `decode.StreamDecoder.readInto(reader, output)` | Drives an initialized decoder using a caller-owned `std.Io.Reader`. Returns after an output, dictionary or completion boundary. Resume with the same reader, including any buffered lookahead. `ReadFailed` reports a reader failure separately from codec errors. Reset the decoder after failure. |
| `Reader.init(input, history)` | Binds a compressed-input reader and at least `Reader.history_bytes` (32,768) bytes of caller history. Keep the adapter at its initialized address, and keep the compressed reader, history and adapter mutually disjoint and live. The method takes no allocator. |
| `Reader.reader` | Use this field as the `std.Io.Reader` of decoded bytes. Drain through `EndOfStream` to verify the trailer. Malformed streams, dictionary requests and input failures surface as `ReadFailed`. Reinitialize the adapter for another stream or after failure. |
| `decode.consumeStoredReader(reader, output)` | Tries one dictionary-free stream whose DEFLATE blocks store raw bytes. Uses caller output and small local scratch, with no workspace. Returns a verified `decode.Result` on success and leaves trailing input and unused output alone. |

`Reader.input`, `workspace`, `decoder`, `buffer` and `complete` are adapter-managed fields.
The inline workspace and buffer are addressed from its reader, which is why the adapter must
stay in place. Both reader-based decoders leave following bytes on the compressed reader after
success. They use the caller's I/O backend. Keep the restored output separate from the
compressed reader's backing storage and the decoder's reservations.

`consumeStoredReader` returns null on a fixed or dynamic Huffman block. By then it may have read
input and copied a prefix to the destination. Rewind or recreate the compressed reader and
treat any output prefix as provisional when falling back. Its errors distinguish malformed or
truncated input (`InvalidStream`), insufficient output (`OutputTooSmall`), and I/O failure
(`ReadFailed`).

## Compact encoders

| API | Input and capacity |
| --- | --- |
| `encode.short_stored.into` | A complete uncompressed zlib stream. `max_input_bytes` is 75. Supply `source.len + 11` bytes, or reserve `output_capacity` (86) for any admitted input. |
| `encode.four_byte_runs.short.into` | A complete stream using the four-byte-run strategy. `max_input_bytes` is 2,048 and the required `output_capacity` is 2,182 even for shorter inputs. Temporary stores can change bytes in that reservation after the returned prefix. |
| `encode.four_byte_runs.StreamEncoder` | Same methods, progress and error types as the general streaming encoder, with its own smaller `Workspace` and `Options`. |

Both short calls use a 32 KiB window with no dictionary or work option. Keep the input separate
from the [entire output slice](buffers.md#when-the-entire-slice-counts), including unused
capacity. Use the returned prefix as the compressed stream. Both calls check input length
(`LimitExceeded`), then capacity (`OutputTooSmall`), then overlap (`OverlappingStorage`).
Each namespace's `Error` contains those three errors. All three leave output unchanged.

`encode.four_byte_runs.Options.mode` is `Options.Mode.runs` by default. It searches for
repetitions at a distance of four bytes. Select `.stored` to store bytes uncompressed.
Its `window_bytes`, `dictionary` and `limits` fields follow the general encoder rules.
The published type `encode.four_byte_runs.StreamEncoder` provides `reset`, `step`, `counts`,
`inputBuffer` and `commitInput`, and the same `ResetError`, `StepError` and `Error` groups
described under [Streaming encoding](#streaming-encoding).

## Error names

| Error | Meaning and response |
| --- | --- |
| `InvalidOptions` | Correct the window, compression settings or required decoder storage. |
| `OverlappingStorage` | Provide separate memory for the slices or reservations the operation requires. |
| `LimitExceeded` | The input, output, or work limit was reached, or a short encoder's input is too long. Check the selected policy and source size. |
| `OutputTooSmall` | Increase destination capacity within the applicable limits, or choose a streaming API. |
| `InvalidStream` | Header, payload, trailer, dictionary policy, or requested exact extent or trailing-data policy failed. Discard unpublished output. |
| `Truncated` | A decoder reached final input before completing the stream. Complete dictionary decoding can also return this error. |
| `WrongDictionary` | The supplied bytes' Adler-32 differs from the requested identifier. Reset the failed worker before trying the correct dictionary. |
| `InvalidState` | The call does not fit the current stream state. Check the order of input, dictionary attachment, draining, and finish. |
| `NeedReset` | The worker has failed. Start a fresh stream with a successful reset. |
| `CounterOverflow` | A capacity or byte/work count cannot fit the API's integer representation. |
| `ReadFailed` | The reader operation failed. `zlib.Reader` also maps decoding failures and dictionary requests to this error. |

[Zlib stream format](https://www.rfc-editor.org/rfc/rfc1950.html).
