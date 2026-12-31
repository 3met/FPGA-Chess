# Search controller

`search.sv` connects the master FSM, per-thread state, scheduler, stack, and shared pipelines. The master owns the active game position and the command lifecycle. Once it starts traversal, each thread advances its own search independently. [search.sv](../../../../hardware/rtl/engine/search/search.sv) · [Search algorithm](../../../architecture/search-design.md)

| Source directory | Where to start |
| --- | --- |
| `master/` | [search_master_fsm.sv](../../../../hardware/rtl/engine/search/master/search_master_fsm.sv) handles startup, commands, stopping, and response publication. [search_iteration_controller.sv](../../../../hardware/rtl/engine/search/master/search_iteration_controller.sv) handles completed iterations and aspiration retries. [search_result_tracker.sv](../../../../hardware/rtl/engine/search/master/search_result_tracker.sv) tracks completed and partial root results. |
| `master/time_management/` | The [timer and allocator](time-management.md) measure elapsed time and compute search budgets. |
| `thread/` | [thread_defs.sv](../../../../hardware/rtl/engine/search/thread/thread_defs.sv) defines the register banks and result types. [search_thread.sv](../../../../hardware/rtl/engine/search/thread/search_thread.sv) connects the banks and matches shared completions to their owner. |
| `scheduling/` | [search_scheduler.sv](../../../../hardware/rtl/engine/search/scheduling/search_scheduler.sv) selects owners, handles bypasses, and supplies pipeline operands. [search_arbiter.sv](../../../../hardware/rtl/engine/search/scheduling/search_arbiter.sv) holds a grant across backpressure. |
| `stack/` | [search_stack.sv](../../../../hardware/rtl/engine/search/stack/search_stack.sv) stores frozen parent nodes in shared RAM indexed by thread and ply. |
| `../pipelines/` | The [shared pipelines](../pipelines/README.md) perform board, move, evaluation, policy, repetition, and TT operations. |

## Live thread context

| Register bank | Contents | Writer |
| --- | --- | --- |
| `ThreadSearchState` (`thread_ctrl[t]`) | Traversal FSM, ply, halfmove clock, node control, pending and in-flight flags | [search_thread_next_state.sv](../../../../hardware/rtl/engine/search/thread/search_thread_next_state.sv) computes the next values. The thread registers them. |
| `ThreadWorkingData` (`thread_data[t]`) | Board payload, evaluation operands, move candidates, scores, buffered TT response, NNUE plan and saved return | [search_thread_writeback.sv](../../../../hardware/rtl/engine/search/thread/search_thread_writeback.sv) writes the affected fields on each clock edge. |

[search_thread_actions.sv](../../../../hardware/rtl/engine/search/thread/search_thread_actions.sv) reads the control bank, the master's search enable and the completed root move. The scheduler reads both banks to supply operands. The board and stack views recombine fields from both banks without extra registers. Iteration bounds and pending history updates are separate records.

`search.sv` groups the shared pipeline signals into one result per independently completing operation. Each thread checks the owner tags and produces local `ThreadEvents` for both banks. Several events can update different fields on the same edge. For example, repetition and NNUE update results can arrive together.

## Follow a request

Each thread resets to `SEARCH_STATE_READY`. The master initializes every root before enabling dispatch with `search_running`. A finished root stays in `SEARCH_STATE_DONE` until the iteration controller handles its result.

For a TT lookup, start at `actions[t].lookup` in the thread decoder. The scheduler checks resource availability and picks a thread. On acceptance, `accepts[t].lookup` moves that thread into its TT wait state. The tagged probe result moves the thread to `TT_CONSUME` and writes `thread_data[t].tt_response`. The decoder then requests `consume_tt`. Its acceptance applies the TT policy to the retained response, even if another probe returns on that cycle.

The FSM records which foreground operation owns the thread. Background move generation can still overlap a child probe, and TT transport tracks canceled probes until they drain.

| State | What the thread is waiting for |
| --- | --- |
| `MOVE_WAIT` | Direct move validation. An accepted hint can enter `BOARD_WAIT` immediately. |
| `BOARD_ISSUE` | Acceptance of a retained candidate or re-search. |
| `REVERSE_WAIT` | Completion of outstanding generation and acceptance of a reversal. |
| `BOARD_WAIT` | Completion of an accepted board operation. |
| `FOLD` | Acceptance of a child result after restoring the parent and its accumulator. |
| `TT_WAIT` | A tagged response to an accepted lookup. |
| `TT_CONSUME` | Acceptance of the buffered response, including after successful history validation. |

Independent lanes can accept different threads in the same cycle. The shared arbiters favor the primary thread and rotate among eligible helpers. NNUE update plans rotate across all threads. A stalled grant retains its owner and payload until acceptance or cancellation. Each thread remains in `READY` while waiting for a generated candidate. Board arbitration consumes the held candidate on issue and the thread saves the move and bucket for later stages and re-search. A successful direct validation can bypass to board issue.

The scheduler uses registered tags to select operands needed after issue. Each board stage reads its own thread's context, so a bypassed move and bucket are available after the thread saves them. Node policy receives independent contexts for TT issue, arrival and consumption, evaluation return, and terminal scoring.

## Follow a node

- The thread keeps its live board, ply, and node in registers. A legal descent saves the parent in the shared stack. A reverse reads that parent while the board pipeline undoes the move.
- [Move validation](../pipelines/move-generation.md#ordering-move-validation) checks a supplied ordering move. Separate arbiters dispatch validation, noisy generation and quiet generation. Board update tests king safety before a candidate becomes a legal child. Repetition and NNUE updates can overlap, and the child can run once both are resolved.
- On return, board policy compares the child score with the frozen parent. The thread applies the decision once and starts any needed re-search.

## Follow a stop

Thread zero controls iterative deepening and supplies the root statistics for adaptive timing. The master counts nodes across all threads. The result tracker compares completed iterations across threads and can retain resolved partial candidates for eligible stops. A timeout waits for a completed result from any thread. [Result selection rules](../../../architecture/search-design.md#search-algorithm)

Kill stops traversal and discards outstanding board and NNUE work. The master waits for the result tracker to finish selecting a candidate. The game position, repetition history, TT and move history persist across searches. A canceled TT probe retains transport ownership until its response returns and is discarded. The master publishes a completion through ready/valid and holds it until the command layer accepts it.
