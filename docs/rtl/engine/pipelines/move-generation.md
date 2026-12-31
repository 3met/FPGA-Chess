# Move generation pipeline

`move_generation_pipeline` accepts tagged commands through independent noisy and quiet ready/valid channels. The noisy lane generates captures and promotions. The quiet lane generates ordinary non-captures and castling. Different threads can use the lanes concurrently. [move_generation_pipeline.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_pipeline.sv)

## Ordering move validation

[move_validation_pipeline.sv](../../../../hardware/rtl/engine/pipelines/move_validation/move_validation_pipeline.sv) checks a move from the previous root iteration or the transposition table. It can accept a request every cycle while another thread generates moves. A request accepted on one rising edge produces a registered response on the next. Both acceptance and rejection return the original thread, ply and move with `resp_valid` asserted. The `resp_pseudo_legal` bit gives the verdict. A flush cancels pending work.

Search initializes an empty move frame before trying a direct ordering move or a null move. Validation itself never accesses move storage. Search can forward a pseudo-legal move to the [board pipeline](board.md) and suppress it during later generation. A rejected hint leaves the generated move set intact.

Quiet generation and validation share the [castling checks](../../../../hardware/rtl/engine/chess_helpers.sv) for the king's starting, transit and destination squares. Board update checks king safety for every candidate.

## Ordering and storage

| Order | Buckets |
| --- | --- |
| First | Favorable captures and promotions |
| Next | Regular quiet moves, ordered by history score |
| Then | Unfavorable captures |
| Last | Lowest-scoring quiet moves |

Each lane alternates between two single-port sorting buffers. Generation visits the full move set and appends candidates to four fixed bucket partitions in traversal order. A highest-priority candidate can go directly to an empty thread output if its bucket has no older buffered move. That candidate never occupies a stack entry.

Generation completion reserves a contiguous span for the buffered moves and releases the generator. Each buffer drains independently in search order, starting at the new stack top and writing towards older entries. All four buffers can drain together to different threads. A thread owns at most one generation or drain at a time. If neither buffer is free, that lane waits.

## Thread interface and restoration

Each thread has one move RAM with a noisy stack growing from low addresses and a quiet stack growing from high addresses. The reader holds the next move and bucket until board acceptance asserts `pop`. It forwards an incoming drain word when it matches the requested top. Popping a stored candidate reclaims its word immediately, including when board update later rejects the move.

| Head status | Search action |
| --- | --- |
| `MOVE_WAITING` | Wait for generation, writeback, restoration or prefetch. Other threads can issue independently. |
| `MOVE_AVAILABLE` | Request board issue with the held move. |
| `MOVE_NEED_QUIET` | Finish unchecked quiescence or request quiet generation. |
| `MOVE_EXHAUSTED` | Finish the node. |

Parent generation and writeback can overlap child preparation, TT lookup and evaluation. Before the child first uses move storage, the reader waits for the parent drain and saves its remaining bucket counts and quiet phase in shared RAM indexed by thread and ply. On board reversal it subtracts the child's unconsumed totals from the two live stack pointers and restores the parent frame. A child that never allocated storage leaves its parent's frame live.

## Supporting RTL

| Module | Responsibility |
| --- | --- |
| [move_generation_lane.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_lane.sv) | Shares the traversal FSM across noisy and quiet instances. Each lane prefetches destinations, expands sources and registers bucket writes. |
| [move_generation_helpers.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_helpers.sv) | Selects destinations and sources, scans rays, checks eligibility and assigns buckets. |
| [move_generation_see.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_see.sv) | Estimates capture quality in the noisy lane using the cheapest visible recapture and one possible friendly reply. |
| [move_generation_buffer.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_buffer.sv) | Sorts a single job and drains its buckets independently. |
| [move_generation_stack.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_stack.sv) | Owns one thread’s RAM, live counts, prefetch and forwarding. |
| [move_generation_reader.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_reader.sv) | Routes buffer ownership, reserves stack space and saves or restores frozen frames. |
| [move_generation_quiet_history.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_quiet_history.sv) | Coordinates quiet-history scoring and maintenance. |

History rewards quiet cutoffs and penalizes earlier quiet moves that failed to cut off. Generating moves takes priority over history maintenance. Filling a sorting partition beyond its capacity or overlapping the two stacks sets a sticky overflow flag. Reset and New Game clear the flag and restore history priors. Kill cancels generation, drains, pending reads and held outputs.
