# NNUE Evaluator (`nnue_evaluator`)

The evaluator keeps a circular set of two-perspective accumulator snapshots per search thread. Search orders each thread's updates and waits for completion before evaluating that thread. The evaluator returns a single side-to-move `EvalScore`. It converts the blended material/PST score to the perspective captured with the request, adds the NNUE correction at full precision, then clips the sum to the finite, non-mate range.

## Search interface

[nnue_pipeline](../../hardware/rtl/engine/pipelines/nnue/nnue_pipeline.sv) owns root setup, round-robin selection of pending update plans and evaluation response routing. It uses [nnue_update_encoder](../../hardware/rtl/engine/pipelines/nnue/nnue_update_encoder.sv) to turn each plan into feature requests for one shared [nnue_evaluator](../../hardware/rtl/engine/pipelines/nnue/nnue_evaluator.sv).

When the evaluator accepts the final feature, `nnue_plan_issued` marks the plan for `nnue_plan_thread` as in flight. The thread waits for `nnue_update_done_valid` with its thread ID before using the updated accumulator. During root setup, `nnue_setup_commit` records a completed copy or replacement. Only a replacement advances the square scan on commit. Unchanged squares advance without an update.

The search scheduler selects evaluation requests. The pipeline holds a pending request until the evaluator accepts it, then queues the thread ID to route the in-order score back to search.

## Model and Parameters

The selected evaluation model defines the accumulator node count per perspective, output bucket count, and piece-count mapping. `nnue_defs` exposes these generated constants alongside the vector multiplier width. The node count must be a multiple of the vector width. Training/export geometry must match the model, and build preparation rejects unsupported geometry.

Accumulator values and biases are signed six-bit integers, transformer weights signed two-bit integers, activations unsigned four-bit integers, and output weights signed four-bit integers. Accumulator arithmetic wraps modulo 64 without saturation; add/remove updates therefore remain exact inverses. Training penalizes overflow. Activation is `min(15, floor(max(0, accumulator)^2 / 8))`. Output bias remains unsigned six-bit, and the complete dot product retains sufficient signed width until the evaluator clips the combined score.

Each perspective has 768 direct piece-square features: six friendly and six opposing piece types over 64 squares. The Black perspective flips ranks. Kings are ordinary features, and there are no king buckets or horizontal mirroring. The side-to-move perspective is first in the output layer. The datapath reads White then Black accumulator rows and permutes weight-row addresses to implement that ordering.

## Accumulator Storage and Updates

The accumulator is a simple-dual-port BRAM with a registered read output and enabled write port. Each word contains one multiplier vector's worth of accumulator values. The read output directly feeds the activation registers and update adders. Forward-pass reads always take priority; a waiting transformer row holds until the port becomes available. The caller must prevent an evaluation from reading an address being updated.

The engine configuration selects a power-of-two `nnue_cache_entries`. Cache index occupies the low address bits; vector row and thread select the higher bits. Each update reads its source snapshot and writes the result directly into its destination snapshot. A zero-delta copy supports null moves and setup. No separate parent copy is needed for a normal move. Increasing cache depth uses the spare depth of the existing BRAM banks until their capacity is exhausted.

At FPGA configuration, all snapshot rows initialize to accumulator biases; there are no reserved bias rows or runtime bias reload path. Search retains the existing thread board and its selected ply alongside RAM across a warm reset. Setup serially removes each old square feature and adds its replacement, committing that board tile only after completion. A selected snapshot outside slot zero is first copied to slot zero. Reset and cancellation drain accepted board and NNUE work before clearing ownership, preserving the board/accumulator correspondence.

The transformer uses two BRAM banks with two registered read ports each. The bank is `square[1] ^ relative_color`. Opposing pieces on the same file select different banks, separating the arriving piece and victim for ordinary captures, capture promotions and en passant. Both standard castles touch two files per bank. Undo uses the same addresses.

The row address omits the bank-select bit and skips the unreachable pawn end ranks. Each bank holds 24 pawn rows and 32 rows per other piece type for each relative color. Unused ports and unreachable pawn features select a dedicated zero row that model data cannot overwrite.

An elastic input register separates search feature encoding from bank decoding and holds the next request during writeback. The NNUE pipeline emits move deltas with `combine` set. The evaluator collects their feature addresses and signs into bank slots until the final `complete` request. It then processes both perspectives as one ordered update. Setup combines at most one removed and one added feature per square. A completion marker performs no write and returns its thread ID after preceding transactions finish.

`update_ready` means the evaluator can accept a request this cycle. `update_pipeline_empty` means no accepted update remains queued, partially collected or in progress. Between features of a capture the evaluator can be ready while the update pipeline is still occupied. Search checks this signal alongside outstanding evaluation and board work before resetting the pipeline through `rst_n`.

The four ROM outputs are sign-adjusted, summed into a signed four-bit delta, and registered. Standard moves add/remove at most four signed two-bit features; opposite signs bound the total to four bits. On that same clock, the accumulator read port captures the old row. The registered sum and old accumulator drive the modular update adder and RAM write port. Transformer reads, sum/accumulator reads, and writes overlap across rows; without forward-pass contention, one row advances per cycle. Pending update transactions are processed one at a time.

## Forward Pipeline

Each request streams all accumulator rows through registered memory output, registered activation, registered sums of eight multiplier products, and one registered vector sum. Grouping the products balances adder depth across the existing stages without changing latency. The next request starts reading immediately after the previous request's last row, while older products and sums drain. Per-row validity, first/last markers, bias, and PST data preserve request ordering without resetting the datapath between evaluations.

With `R = 2 * nodes_per_side / vector_width`, the minimum initiation interval is `R` clocks and the result latency is `R + 3` clocks from acceptance. A sustained request stream has no idle multiplier cycles. The registered partial sums accumulate across rows, and output bias is added once at the end.

In parallel, material/PST scores interpolate from the two-king endgame value to the full-board first-phase value, using signed truncation. Reciprocal division runs through the same pipeline and remains aligned with its NNUE result.

## Multiplier Vector

`nnue_multiplier_vector` accepts one vector of unsigned activations and signed weights per clock and registers one signed sum per eight lanes. The evaluator reduces these sums to one vector sum. The generic implementation infers a multiplier per lane, zero-extending each activation before signed multiplication.

The Cyclone V implementation groups two independent unsigned 18×18 multipliers into one DSP. Each multiplier computes `(a0 + 256*a1) * (abs(w0) + 256*abs(w1))`. Bits 7:0 and 23:16 hold the two magnitude products; each weight's sign is restored separately. The largest cross term is `2*15*8 = 240`, below 256, so it cannot carry into the high product. This gives four NNUE products per DSP.

## Model Data

The complete quantized evaluation is stored in a tracked `.nnue.json` file under `hardware/data/evaluation/`, selected by `evaluation_file` in the FPGA engine configuration. Standalone tests select a model in their type configuration. Build preparation validates the file and generates the following private ROM images in the build directory. Model contents participate in synthesis, simulation, and profiling fingerprints. See the [evaluation file format](../architecture/evaluation-file.md).

| File | Contents |
| ---- | -------- |
| `feature_transformer.hex` | Signed two-bit transformer weights, one complete node vector per feature. Unreachable pawn rows are zero. |
| `accumulator_bias.hex` | Signed six-bit two's-complement bias per node, loaded into accumulator BRAM initialization. |
| `output_weights.hex` | Signed four-bit weights, one vector per row, grouped by bucket and perspective. |
| `output_bias.hex` | Unsigned output bias per bucket. |

Training and export use the same arithmetic; see [evaluation tuning](../development/evaluation-tuning.md).
