# Move generation pipeline

`move_generation_pipeline` accepts tagged commands through independent noisy and quiet ready/valid channels. The noisy lane generates captures and promotions. The quiet lane generates ordinary non-captures and castling. Different threads can use the lanes concurrently. [move_generation_pipeline.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_pipeline.sv)

## Ordering move validation

[move_validation_pipeline.sv](../../../../hardware/rtl/engine/pipelines/move_validation/move_validation_pipeline.sv) checks a move from the previous root iteration or the transposition table. It can accept a request every cycle while another thread generates moves. A request accepted on one rising edge produces a registered response on the next. Both acceptance and rejection return the original thread, ply and move with `resp_valid` asserted. The `resp_pseudo_legal` bit gives the verdict. A flush cancels pending work.

Search initializes the node's bucket pointers before trying an ordering move so a child can inherit the correct storage boundary. Validation itself never accesses the buckets. Search can forward a pseudo-legal move to the [board pipeline](board.md) and suppress it during later generation. A rejected hint leaves the generated move set intact.

Quiet generation and validation share the [castling checks](../../../../hardware/rtl/engine/chess_helpers.sv) for the king's starting, transit and destination squares. Board update checks king safety for every candidate.

## Ordering and storage

| Order | Buckets |
| --- | --- |
| First | Favorable captures and promotions |
| Next | Regular quiet moves, ordered by history score |
| Then | Unfavorable captures |
| Last | Lowest-scoring quiet moves |

Candidates within each bucket are read in generation order. The reader can return moves while generation is active. If the highest eligible bucket is empty and can still receive moves, the reader waits before advancing to a lower bucket.

Each thread has separate move storage and a stack of per-ply bucket pointers. A child starts at its parent's write tails, preserving unread parent moves. When search returns, the reader restores the parent's pointers and later siblings can reuse descendant storage. A pop consumes the candidate even if the board pipeline later rejects it.

## Supporting RTL

| Module | Responsibility |
| --- | --- |
| [move_generation_lane.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_lane.sv) | Shares the traversal FSM across noisy and quiet instances. Each lane prefetches destinations, expands sources and registers bucket writes. |
| [move_generation_helpers.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_helpers.sv) | Selects destinations and sources, scans rays, checks eligibility and assigns buckets. |
| [move_generation_see.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_see.sv) | Estimates capture quality in the noisy lane using the cheapest visible recapture and one possible friendly reply. |
| [move_generation_bucket_store.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_bucket_store.sv) | Stores candidates in per-thread move RAM. |
| [move_generation_reader.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_reader.sv) | Owns per-ply pointers, services pops, and advances bucket order. |
| [move_generation_quiet_history.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_quiet_history.sv) | Coordinates quiet-history scoring and maintenance. |

History rewards quiet cutoffs and penalizes earlier quiet moves that failed to cut off. Generating moves takes priority over history maintenance. Running out of bucket space sets a sticky overflow flag. Reset and New Game clear the flag and restore history priors. Kill cancels active generation and pending reads.
