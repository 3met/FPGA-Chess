# Search Controller (`search`)

The search controller owns the active position, search threads and stacks, repetition state, shared-pipeline scheduling, and result selection. The search algorithm is specified in [search-design.md](../architecture/search-design.md); this document defines the controller boundary and orchestration responsibilities.

## RTL Organization

Start at [search.sv](../../hardware/rtl/engine/search/search.sv) for the wiring and [master/search_master_fsm.sv](../../hardware/rtl/engine/search/master/search_master_fsm.sv) for the master search FSM. The master stays in `CTRL_SEARCH_RUN` while threads traverse nodes and start new iterations. [search_defs.sv](../../hardware/rtl/engine/search/search_defs.sv) defines master states, thread phases, stack entries, actions, and accepts. [search_helpers.sv](../../hardware/rtl/engine/search/search_helpers.sv) supplies new-game setup, evaluation and search policy functions.

| Directory | Responsibility |
| --- | --- |
| `master/` | The master FSM owns commands, position, stop and drain. `search_iteration_controller` handles aspiration and time decisions. [`search_result_tracker`](../../hardware/rtl/engine/search/master/search_result_tracker.sv) selects the deepest result across threads. |
| `master/time_management/` | `timer` counts elapsed milliseconds. `search_time_allocator` shares one iterative divider across budget requests. |
| `thread/` | `search_thread` holds one live context. `search_thread_actions` decodes its requested operations. `search_thread_next_state` resolves phase changes from accepts and tagged completions. |
| `scheduling/` | `search_scheduler` qualifies requests with resource availability, selects operands, forwards moves, and routes accepts. Each stalled lane uses a `search_arbiter` to retain its grant. |
| `stack/` | One `search_stack` stores frozen parents for all threads. |

## Shared pipelines

[Search](../../hardware/rtl/engine/search/) selects work and tracks thread state. Each directory under [pipelines](../../hardware/rtl/engine/pipelines/) contains the implementation of one shared resource, including any search-specific sequencing. The entry file, module and search instance all use `<directory>_pipeline`. Supporting modules use `<directory>_<function>`. Standalone benches follow the same layout under [hardware/tb/pipelines](../../hardware/tb/pipelines/).

| Pipeline | Entry module | Responsibility |
| --- | --- | --- |
| Board | [board_pipeline](../../hardware/rtl/engine/pipelines/board/board_pipeline.sv) | Runs board updates alongside descent and return policy. |
| Move generation | [move_generation_pipeline](../../hardware/rtl/engine/pipelines/move_generation/move_generation_pipeline.sv) | Generates and orders candidates. |
| NNUE | [nnue_pipeline](../../hardware/rtl/engine/pipelines/nnue/nnue_pipeline.sv) | Sequences accumulator updates and routes evaluation results. |
| Node policy | [node_policy_pipeline](../../hardware/rtl/engine/pipelines/node_policy/node_policy_pipeline.sv) | Classifies node-entry results and pruning decisions. |
| Repetition | [repetition_pipeline](../../hardware/rtl/engine/pipelines/repetition/repetition_pipeline.sv) | Checks position history. |
| Transposition table | [tt_pipeline](../../hardware/rtl/engine/pipelines/tt/tt_pipeline.sv) | Handles lookups, stores and external memory traffic. |

To trace a TT lookup, follow `actions[t].lookup` from [the thread decoder](../../hardware/rtl/engine/search/thread/search_thread_actions.sv) through [the scheduler](../../hardware/rtl/engine/search/scheduling/search_scheduler.sv). A pending transport response can block issue. When the TT accepts the request, `accepts[t].lookup` advances [the thread phase](../../hardware/rtl/engine/search/thread/search_thread_next_state.sv) to `SEARCH_PHASE_TT_WAIT` and [the thread registers](../../hardware/rtl/engine/search/thread/search_thread.sv) record the outstanding probe.

`search_statistics.sv` implements optional performance counters. The cycle profiler observes tagged events separately.

## Operations

| Operation | Behavior |
| --------- | -------- |
| Board Update | Apply position setup or a game move to the active position. |
| New Game | Cancel active work, clear game-dependent state, physically invalidate the TT, and restore the starting position. |
| Search Depth | Search to a fixed depth. |
| Search Fixed Time | Search until a fixed-time budget expires. |
| Search on Clock | Derive and enforce a budget from clock and increment values. |
| Search Nodes | Search until the node budget is reached. |
| Perft | Count legal leaves through the production move and board paths without changing the active position. |
| Kill | Cancel active search or perft work and invalidate or drain outstanding responses. |

Reset automatically runs the same serial starting-position setup as New Game, waits for memory initialization, and establishes repetition history before accepting requests, including Kill. Startup produces no unsolicited completion. New Game also restores shared arbitration priority so a fresh game does not inherit scheduling state.

Requests and responses use ready/valid handshakes. Each accepted operation produces one completion, held stable until `resp_ready`; new requests wait until that completion is accepted.

## Ports

| Direction | Port | Description |
| --------- | ---- | ----------- |
| Input | `clk`, `rst_n` | Controller clock and synchronous active-low reset. |
| Input | `req_valid`, `req` | Typed operation request from the command layer. |
| Output | `req_ready` | Request acceptance. |
| Output | `resp_valid`, `resp` | Operation completion and result. |
| Input | `resp_ready` | Accepts the pending operation completion. |
| Input | `tt_memory_clk`, `tt_memory_rst_n` | External-memory interface clock and local reset. |
| Input | `tt_memory_ready`, `tt_memory_error` | External-memory backend status synchronized to the engine clock. |
| Request/response | `tt_mem_*` | Vendor-neutral TT memory channels described in [tt-memory.md](tt-memory.md). |

## State Ownership

The active board is canonical controller state between commands. Board operations use [board_update](board-update-pipeline.md) to update it and its incremental state. New Game restores the starting position and clears repetition context.

Each thread keeps its live board, top node, phase, pending work, and root ponder reply in registers. The master counts nodes across threads and publishes the selected result.

Reset drains accepted board and NNUE work before clearing ownership and valid bits. Existing per-thread boards and plies survive with the selected accumulator snapshots so serial setup can replace their features without reloading biases. Stack and response payloads initialize when their work is admitted; invalid pipeline tags and unused RAM contents need no clearing.

A single synchronous simple dual-port RAM stores parent records at `thread_id * STACK_DEPTH + ply`. A legal descent or null push freezes the parent, including the original alpha used for TT bounds. Rejected moves, validation probes, and prunes leave the stack untouched. Reverse issue reads the parent while the board pipeline undoes the move. A read can overlap a write for another thread. Perft borrows thread zero.

Each thread independently completes iterative-deepening passes. The shared iteration controller selects a completed pass, prioritizes the primary, and returns a retry, restart, timing request, or finish decision. Helpers park at the depth limit. The primary controls when search finishes.

## Result tracking

A finished thread holds its live root until iteration writeback. Publication takes the best move from the root node, the reply from `search_ponder_move`, and the score from `search_return_score`. A root cutoff updates the move and reply together before publication. A terminal root with no legal moves retains the null move and reply and returns the terminal score, even when the TT store is skipped.

Each thread has two RAM slots addressed by thread ID and a low bit that selects partial or completed. An exact root improvement writes the partial slot. An improved bound invalidates the earlier candidate without writing the bound. A successful iteration writes the completed slot and invalidates its partial result. A retry discards the partial result. Completed writes win collisions, so a simultaneous partial improvement is dropped without stalling search. A new search clears the validity bitmap and leaves the RAM contents untouched.

Each write or effective invalidation triggers a scan. The reader publishes at the end of every pass and skips reads that collide with a write to the same address. Changes to memory or selection policy during a pass request one more scan. Published results are provisional while the reader is busy. The reader pairs each thread’s completed and partial slots, then selects the greatest completed depth. Descending thread order lets a lower thread ID replace the winner on a tie. A partial move uses its own thread’s completed depth, or zero if no iteration finished. The master retains immediate access to the completed primary move, score and depth for move ordering and time management.

At a stop, the iteration controller checks any newly finished primary pass against its aspiration window before draining. The master records the stop reason and node count, then waits for both a clean scan and board/NNUE quiescence. An empty scan can complete without a valid result. The master supplies the legal fallback on a time stop if needed.

The master requests initial budgets from the [time allocator](time-management.md) before root initialization. During adaptive allocation after a completed primary iteration, the elapsed timer continues to run and the master still enforces the hard deadline.

## Shared-Pipeline Scheduling

The controller schedules work across these subsystems.

- [board update](board-update-pipeline.md)
- [move generation](move-generator.md)
- [NNUE evaluation](nnue-evaluator.md)
- [transposition-table lookup and store](transposition-table.md)
- [repetition checking](repetition-checker.md)
- [time management](time-management.md)

A thread has at most one in-flight request in each subsystem, with generation and move reads tracked independently. Requests carry thread, ply, and operation metadata so completions can be routed independently of the controller's current dispatch choice. Work that unblocks an existing node takes priority over best-effort TT publication and history maintenance.

TT store bounds and promotion filtering are decoded independently for each instantiated search thread before arbitration selects the request payload. Promotion filtering reads pawn flags only from the two penultimate ranks; accepted store completion uses the selected request handshake directly.

A stalled ready/valid request keeps its owner and payload until acceptance or cancellation. Each lane favors the primary and rotates among eligible helpers on accepted helper requests. Independent lanes may accept different threads in the same cycle.

Board payloads select the active position, perft context, or search context from the held command independently of operation admission. Live response and valid decoding controls only the operation and move, keeping it off the wide board-data mux without adding a dispatch cycle.

A successful pop or direct validation can forward its move to the board lane immediately. The thread also saves the move and bucket. A pop wins a simultaneous bypass, and the other thread retries from its registers. The accepted board tag starts shared depth, window, and pruning calculations alongside the board update.

Before search, serial setup brings each thread's existing board and accumulator to the active position by replacing only differing squares. Legal child preparation completes NNUE and repetition work before the child becomes runnable. Incremental requests combine the complete move into one transformer transaction and stream its result directly from the parent slot into the child slot.

Each thread retains only a saturating count of cached parents. A push increments it up to `nnue_cache_entries - 1`; a cached reverse decrements it and selects the parent through the existing ply, with no NNUE request or transformer work. Once that count reaches zero, reversal applies inverse deltas from the child into the parent's circular slot. Slots are the low `log2(nnue_cache_entries)` bits of ply, so overwriting an old slot needs no tags or validity table. Null pushes copy the parent with zero delta; their reversals follow the same counter rule. Cached snapshots become usable only after the corresponding update completes.

All producers honor update backpressure and tagged completion. Accepted legal moves derive en-passant victims and promotion results directly from chess rules and move metadata instead of reading extra board tiles.

Reset, New Game, Kill, and search restart prevent outstanding responses from changing a later operation. Each thread retains TT transport ownership until its accepted probe returns, even after search cancellation. A new probe for that thread waits for the old response to drain; canceled responses are discarded.

## Node Lifecycle

The controller applies the search policy described in [search-design.md](../architecture/search-design.md). RFP and null-move eligibility are cached at TT issue and restored with the node. A real child becomes runnable after both repetition and NNUE complete in either order, including on the same edge. During reversal the board policy compares the returned score with the frozen parent and classifies quiet moves from undo metadata. The thread holds the decision through any NNUE restore and folds it once, including any required PVS or LMR re-search.

Move generation produces pseudo-legal candidates. The controller applies each candidate speculatively and rejects it if the moving side remains in check. Accepted children update repetition and NNUE state; returning from a child restores the parent position and folds the child score into its result.

Generation and move reads can overlap. Generation and direct-validation commands share lane arbitration; each thread accepts bucket pops through its own ready/valid channel independently of command selection. The controller initializes a node's move storage before descent and waits for parent generation to complete before a child can allocate move storage, descend, or reverse the parent. Generation payloads are preselected independently of request-valid decoding, and each pop uses its thread’s locally owned ply, keeping shared command selection out of the reader address path. Cancellation covers both generation and reads. Bucket ordering and storage ownership are defined in [move-generator.md](move-generator.md).

TT moves pass through the same legality checks as generated moves. When a response arrives, the node policy pipeline records whether its depth, ply, repetition history, and fifty-move horizon permit score reuse. Arbitration then selects this bit alongside the response. Bound checks and the current validation status still gate cutoffs. Retained TT responses complete child validation before entry-time pruning or evaluation can run, preserving the probed node's board, depth, and history context until the response is resolved. The controller enforces the root and repetition-sensitive cutoff restrictions described in [transposition-table.md](transposition-table.md).

Perft uses the same generation, legality, and reversal paths but counts fixed-depth leaves instead of evaluating positions. During root setup, Kill lets the current scan finish and suppresses traversal, including when it arrives on the final square. Once traversal starts, cancellation restores thread zero's board and ply to the root matching its unchanged accumulator.

## Stops and Results

Depth, node, and time limits are checked at safe search boundaries. Hard time limits return the deepest completed iteration across threads, or a hardware-validated legal root move if no iteration finished. An exhausted initial budget waits only for root legality or a terminal result, without requiring child evaluation. Node limits and explicit kills may use a fully resolved root candidate from the interrupted iteration when it satisfies the result-selection rules in [search-design.md](../architecture/search-design.md); otherwise they return the completed result. A partial result does not advance the reported completed depth.

Completed iterations retain the best root move and its searched child reply as a two-move principal-variation prefix for UCI pondering. Repetition and 50-move draw shortcuts apply below the root; a completed root search with legal moves still selects one. A kill before root legality is established may have no result to publish. For pondering canceled before a ponderhit, the host accepts this empty completion for the client to discard; played searches retain strict move validation.

Kill stops new work and completes only after outstanding responses can no longer change the active operation. On the Kill acceptance cycle, board-operation suppression also suppresses its pipeline tag and thread-state admission, so drain never interprets an idle board result as a move. Accepted board results retain their aligned pruning classifications through drain, including after a time or node limit. A killed search selects and snapshots its result before completing.

Node-limited search can commit at most one additional node beyond its requested count.

## Configuration and Instrumentation

Synthesis parameters cover engine structure, search policy, time allocation, move ordering, TT configuration, and optional statistics. Engine profiles select structural values and reference reusable search-policy profiles.

Optional statistics report pipeline activity, search phases, TT/cache behavior, move-generation work, and overflow state without affecting search semantics.
