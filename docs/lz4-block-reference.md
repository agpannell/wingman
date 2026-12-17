# Raw LZ4 block API reference

Names on this page are relative to `@import("wingman").lz4`. A raw block uses the encoded
boundary supplied by its caller. The [LZ4 guide](lz4.md) shows complete and fragmented
round trips. For standard frame headers and checksums, see the [frame reference](lz4-frame-reference.md).

## Complete-buffer operations

| API | Contract |
| --- | --- |
| `block.maximum_distance` | 65,535 bytes, the largest backward reference in a block. |
| `block.encode.max_input_bytes` | `0x7e00_0000` bytes, the encoder's input limit for one raw block. |
| `block.encode.bound(input_bytes)` | Returns enough output capacity in bytes for greedy or HC encoding. The bound includes an empty block. Returns `InputTooLarge` for excessive input or `SizeOverflow` for unrepresentable capacity. |
| `block.encode.into(source, output, workspace, options)` | Writes a greedy block and returns its used prefix in `output`. Supply the full `bound(source.len)` capacity. |
| `block.decode.into(source, output, options)` | Parses one complete encoded block and returns `block.decode.Result`. Use the exact encoded slice. Recovery uses the destination and any borrowed history directly. |
| `block.decode.Result` | `consumed` equals the full input slice length after success. `produced` is the restored prefix length. Both are `usize` byte counts. The unused destination suffix stays intact on success. |

Keep source and destination disjoint. Encoding also requires a separate workspace. Only the
reachable suffix of a dictionary or history must be disjoint from the destination and, for
encoding, the workspace. The immutable source and history can overlap. Complete calls accept
unaligned slices of the required sizes. Keep an output allocation alive while using its returned
prefix. Failure can change private output. Advance or publish only after success and any
enclosing format's integrity check.

### Options and storage

`block.encode.Options.dictionary` defaults to an empty slice. Encoding borrows its reachable
suffix until return. The greedy `block.encode.Workspace` holds `positions`, codec-managed match
table cells. Reserve one typed workspace or obtain it with `create(allocator)`. Release a created
workspace using `destroy(allocator)` with the same allocator. Encoding initializes scratch
before it uses those cells.

| Field of `block.decode.Options` | Default and effect |
| --- | --- |
| `history` | Empty `block.decode.History`. Supply `older` and `newer` as immutable byte slices in chronological order. Use `newer` for a standalone dictionary. The decoder keeps at most 65,535 bytes, trimming `older` first. |
| `output_size` | `OutputSize.exact` requires the restored length to equal the entire destination. `.bounded` accepts spare capacity and returns the actual length. Both modes validate the full raw input. |
| `limits` | `block.decode.Limits`, applied to this block. |

`OutputSize` is shared with frame decoding. Both complete operations use the destination length
as the expected aggregate extent when exact output is selected.
[Frame decode options](lz4-frame-reference.md#decoder-options).

## Limits and accounting

`block.decode.Limits` has three independent `u64` fields, each defaulting to the largest `u64`.

| Field | Charge |
| --- | --- |
| `input_bytes` | Accepted encoded bytes. A complete call admits the full input. |
| `output_bytes` | Restored bytes. An exact complete call also checks the requested destination length against its allowance. |
| `work_units` | Accepted encoded bytes plus restored bytes. History or dictionary setup and container bytes outside the block are separate. |

An exact complete call checks that the whole destination fits the output and remaining work
limits before recovery. In bounded mode the decoder can report a short successful result.
If it reaches a configured limit while more bytes are needed, the result is `LimitExceeded`.

## High compression

`block.encode.hc.into(source, output, workspace, options)` uses the same output bound and
disjointness rules as greedy encoding. It produces an ordinary raw block. `block.encode.hc.Options`
contains a borrowed `dictionary` (empty by default) and a dictionary-free `policy`. The same
`block.encode.hc.Policy` can be used with frame encoding.

| `Policy` field | Default and choices |
| --- | --- |
| `profile` (`Policy.Profile`) | `.offline` checks up to 4,096 eligible chain candidates per position. `.balanced` checks up to 128. The profiles also choose different early shortcuts for long matches. |
| `decoder_cost` (`Policy.DecoderCost`) | `.size` prices serialized bytes. `.throughput` also penalizes starting matches and short overlapping copies, which take extra work during recovery. |
| `limits` (`Policy.Limits`) | `work_units` defaults to the largest `u64`. This is the allowance for one raw call or, when used by `frame.encode`, all blocks in the frame. |

HC prices literals and matches in a 2 KiB window of possible parsing decisions. The throughput
price is a heuristic for choosing sequences. Each attempted insertion, eligible chain probe,
additional word or byte comparison, and parser edge costs one admitted unit. A probe includes
its initial four-byte prefix check. A comparison that finds a mismatch still costs a unit.
Dictionary priming is charged. Hashing, table clearing, path reconstruction and writing the
wire are outside this work model.

`block.encode.hc.Workspace` uses types and storage separate from the greedy table. Its
`create(allocator)` and `destroy(allocator)` use the same allocator. `clear()` erases
the scratch and counts after use. The codec manages `heads` (latest hash entries),
`chains` (prior candidates), `nodes` (parser choices), and `path` (the chosen sequence walk).

Read its `stats` for `block.encode.hc.Stats`. The `u64` fields start at zero for each admitted
call. `work_units` counts charged search and parse work, `probes` counts eligible chain
candidates examined, and `sequences` counts emitted matches before the final literals.
A failure after admission can leave partial effort in `stats`. A call refused before scratch
admission leaves the earlier stats available.

## Streaming decoding

`block.decode.StreamDecoder` borrows one address-stable `*[65536]u8` history ring exclusively.
The ring can start undefined. The worker can move between calls if the old copy retires and
the ring stays in place. Keep the worker, ring, input, and output disjoint. A successful reset
can replace the borrowed ring.

| Method | Contract |
| --- | --- |
| `reset(history, options)` | Starts an independent block and copies the reachable suffix of an optional dictionary. `StreamDecoder.Options` has `dictionary` (default empty) and `limits` (default `block.decode.Limits`). A refused setup preserves the previous state and ring. |
| `step(input, output)` | Advances one block using an `InputFragment`. Retire the consumed input prefix and use or copy the produced output prefix. The ring keeps the needed prior output. A failed step requires reset and may change the output or ring. |
| `counts()` | Returns a copied `StreamDecoder.Counts` with `input_bytes`, `output_bytes`, and `work_units` as `u64`. The totals can include work admitted before a failing step. Use successful step progress to advance fragments. |
| `setDictionary(dictionary)` | Before accepting block input, replace the history by copying the dictionary suffix. Keep that suffix separate from the worker and ring. The source can retire on return. |
| `nextBlock(options)` | Start another block after completion or before accepting any block input. `BlockOptions.retain_history` chooses linked history (true) or clears it (false). `BlockOptions.limits` defaults to null, which reuses the previous ceilings. Per-block counts restart. |
| `appendHistory(bytes)` | Before block input or after completion, add previously restored or stored bytes to the ring. Keep the bytes separate from the ring and worker. The container owns their resource accounting. |

A refused `setDictionary`, `nextBlock`, or `appendHistory` leaves the state available at the
same boundary. After a failed `step`, reset before advancing.

`InputFragment.bytes` borrows the input for the current step. Set `final` (default false)
when those bytes reach the actual encoded block end. Preserve the flag on any unconsumed
suffix. A final empty slice can signal the boundary after earlier bytes have been accepted.
The worker remembers the boundary after consuming all final input. `Truncated` means it
needed more bytes after that point.

`StreamDecoder.Progress` contains `consumed` and `produced` byte counts of type `usize`, and a
`status` of type `StreamDecoder.Status`.

| Status | Continue by |
| --- | --- |
| `.need_input` | Offering more encoded bytes, starting with the unconsumed suffix. |
| `.need_output` | Offering new output space and the same unconsumed input. |
| `.complete` | Ending use or calling `nextBlock` to continue. Additional empty steps return zero progress. |

The worker manages `history`, `write_position`, and `available` for the ring, and `limits`,
`input_bytes`, `output_bytes`, and `work_units` for accounting. `phase` can hold `token`,
`literal_length`, `literals`, `after_literals`, `offset_high`, `match_length`, `match`, `done`,
or `failed`. `token`, `remaining`, `literals`, `distance`, `last_match`, and `final_input`
hold partial sequence and boundary state. Use the methods to change or observe this state.

## Error names

`block.encode.Error` contains `OutputTooSmall`, `InputTooLarge`, `SizeOverflow`, and
`OverlappingStorage`. `block.encode.hc.Error` adds `LimitExceeded`. Workspace creation can return
`OutOfMemory`.

`block.decode.Error` contains `Truncated`, `OutputTooSmall`, `OutputSizeMismatch`,
`InvalidOffset`, `InvalidTermination`, `SizeOverflow`, `OverlappingStorage`, and `LimitExceeded`.
`StreamDecoder.Error` omits the two complete output sizing errors and adds `NeedReset`,
`InvalidState`, and `CounterOverflow`. `reset` can fail with `OverlappingStorage` or `SizeOverflow`.
`nextBlock` can fail with `NeedReset` or `InvalidState`. The two history methods can
return any of those four failures.

| Error | Meaning and response |
| --- | --- |
| `OutputTooSmall` | Increase complete-call capacity within the admitted limits. For encoding, use the bound. For streaming decoding, supply space in response to `.need_output`. |
| `OutputSizeMismatch` | Exact decoding ended at a different output extent. Check the declared length or the encoded block. |
| `InputTooLarge` | Split the source into blocks within the encoder's input limit. |
| `SizeOverflow` | A size, wire length, or address-range calculation cannot fit. |
| `OverlappingStorage` | Separate the storage spans required by the operation. |
| `Truncated` | The block ends during an encoded field, literal sequence, or match. |
| `InvalidOffset` | A backward distance is zero or reaches outside available history. Check the encoded block and dictionary agreement. |
| `InvalidTermination` | The last match or literal run violates the format's end-of-block requirements. |
| `LimitExceeded` | Encoded byte, restored byte, or work admission prevented progress. Review the limits and reset after a streaming step failure. |
| `InvalidState` | The operation requires a different block boundary, or input was supplied after the final fragment. |
| `NeedReset` | A previous step failed. Reset successfully before continuing. |
| `CounterOverflow` | A cumulative byte or work count cannot fit. |
| `OutOfMemory` | The allocator could not reserve scratch. |
