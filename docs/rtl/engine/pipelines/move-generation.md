# Move generation pipeline

`move_generation_pipeline` accepts tagged commands through independent noisy/direct and quiet ready/valid channels. The noisy lane generates captures and promotions or validates a supplied ordering move. The quiet lane generates ordinary non-captures and castling. Different threads can use the lanes concurrently. [move_generation_pipeline.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_pipeline.sv)

Generated moves are pseudo-legal. Castling checks include attacks on the king's starting and transit squares. The board pipeline checks the final position for king safety. A supplied ordering move is suppressed from later generation only after successful direct validation. [Board pipeline](board.md)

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
| [move_generation_lane.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_lane.sv) | Computes candidates or handles direct validation. |
| [move_generation_bucket_store.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_bucket_store.sv) | Stores candidates in per-thread move RAM. |
| [move_generation_reader.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_reader.sv) | Owns per-ply pointers, services pops, and advances bucket order. |
| [move_generation_quiet_history.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_quiet_history.sv) | Coordinates quiet-history scoring and maintenance. |

History rewards quiet cutoffs and penalizes earlier quiet moves that failed to cut off. Generating moves takes priority over history maintenance. Running out of bucket space sets a sticky overflow flag. Reset and New Game clear the flag and restore history priors. Kill cancels active generation and pending reads.
