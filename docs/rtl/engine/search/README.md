# Search controller

`search.sv` connects the master FSM, per-thread state, scheduler, stack, and shared pipelines. The master owns the active game position and the command lifecycle. Once it starts traversal, each thread advances its own search independently. [search.sv](../../../../hardware/rtl/engine/search/search.sv) · [Search algorithm](../../../architecture/search-design.md)

| Source directory | Where to start |
| --- | --- |
| `master/` | [search_master_fsm.sv](../../../../hardware/rtl/engine/search/master/search_master_fsm.sv) handles startup, commands, stopping, and response publication. [search_iteration_controller.sv](../../../../hardware/rtl/engine/search/master/search_iteration_controller.sv) handles completed iterations and aspiration retries. [search_result_tracker.sv](../../../../hardware/rtl/engine/search/master/search_result_tracker.sv) tracks completed and partial root results. |
| `master/time_management/` | The [timer and allocator](time-management.md) measure elapsed time and compute search budgets. |
| `thread/` | [search_thread.sv](../../../../hardware/rtl/engine/search/thread/search_thread.sv) holds live state. [search_thread_actions.sv](../../../../hardware/rtl/engine/search/thread/search_thread_actions.sv) decodes work requests. [search_thread_next_state.sv](../../../../hardware/rtl/engine/search/thread/search_thread_next_state.sv) advances the phase after accepts and completions. |
| `scheduling/` | [search_scheduler.sv](../../../../hardware/rtl/engine/search/scheduling/search_scheduler.sv) selects owners, handles bypasses, and supplies pipeline operands. [search_arbiter.sv](../../../../hardware/rtl/engine/search/scheduling/search_arbiter.sv) holds a grant across backpressure. |
| `stack/` | [search_stack.sv](../../../../hardware/rtl/engine/search/stack/search_stack.sv) stores frozen parent nodes in shared RAM indexed by thread and ply. |
| `../pipelines/` | The [shared pipelines](../pipelines/README.md) perform board, move, evaluation, policy, repetition, and TT operations. |

## Follow a request

For a TT lookup, start at `actions[t].lookup` in the thread decoder. The scheduler checks resource availability and picks a thread. On acceptance, `accepts[t].lookup` moves that thread into its TT wait phase. The tagged result routes back to the requesting thread even if other threads have issued work since then.

Independent lanes can accept different threads in the same cycle. The shared arbiters favor the primary thread and rotate among eligible helpers. NNUE update plans rotate across all threads. A stalled grant retains its owner and payload until acceptance or cancellation. A returned move can bypass directly to board issue, and the saved copy lets the thread retry if the bypass loses arbitration.

The scheduler uses registered tags to select operands needed after issue. Each board stage reads its own thread's context, so a bypassed move and bucket are available after the thread saves them. Node policy receives independent contexts for TT issue, arrival and consumption, evaluation return, and terminal scoring.

## Follow a node

- The thread keeps its live board, ply, and node in registers. A legal descent saves the parent in the shared stack. A reverse reads that parent while the board pipeline undoes the move.
- Move generation produces candidates. Board update tests king safety before a candidate becomes a legal child. Repetition and NNUE updates can overlap, and the child can run once both are resolved.
- On return, board policy compares the child score with the frozen parent. The thread applies the decision once and starts any needed re-search.
- Perft borrows thread zero. The scheduler reports move requests and responses to the master and forwards a successful pop directly to the board pipeline in the response cycle.

## Follow a stop

Thread zero controls iterative deepening and supplies the root statistics for adaptive timing. The master counts nodes across all threads. The result tracker compares completed iterations across threads and can retain resolved partial candidates for eligible stops. A timeout waits for a completed result from any thread. [Result selection rules](../../../architecture/search-design.md#search-algorithm)

Kill stops traversal and discards outstanding board and NNUE work. The master waits for the result tracker to finish selecting a candidate. The game position, repetition history, TT and move history persist across searches. A canceled TT probe retains transport ownership until its response returns and is discarded. The master publishes a completion through ready/valid and holds it until the command layer accepts it.
