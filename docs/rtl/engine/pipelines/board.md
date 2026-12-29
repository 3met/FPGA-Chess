# Board pipeline

`board_pipeline` aligns board updates with the policy decisions for descending to a child or returning to a parent. The search thread owns the live board. It decides whether to adopt the returned state after checking legality and policy. [board_pipeline.sv](../../../../hardware/rtl/engine/pipelines/board/board_pipeline.sv)

- `board_update` transforms the supplied board, hash, material/PST sums, and piece count. It returns the updated state and king-safety flags. The datapath accepts one operation per cycle and returns the result after three stages. [board_update.sv](../../../../hardware/rtl/engine/pipelines/board/board_update.sv)
- `board_policy` computes child depth and window, move-based pruning, and how a returned score affects the parent. [board_policy.sv](../../../../hardware/rtl/engine/pipelines/board/board_policy.sv) · [Search policy](../../../architecture/search-design.md)

The shared `req_*` and `resp_*` ports carry position updates for both setup and search. `req_tid` selects the move history used by the datapath. During search, a valid request carries that same thread ID through each stage so the scheduler can supply the matching policy context. `search_resp_valid` marks the final tagged result.

## Operations

A search push applies a candidate and saves enough move history to reverse it. If the candidate leaves the mover in check, the thread keeps its old board and can overwrite the rejected candidate's history slot. A null push changes turn-dependent state without moving a piece. The separate search stack stores parent **node** state such as bounds and depth. [Search state ownership](../search/README.md#follow-a-node)

A committed game move updates the active position without consuming a search history slot. Position setup changes individual tiles and then sets castling rights, turn, en passant, and the halfmove clock. Setting the turn first lets the datapath canonicalize en passant for the correct side to move.

## Incremental state

The datapath updates the Zobrist key and both material/PST sums on setup, move, and reversal. It retains an en passant file only when an adjacent pawn could make the pseudo-legal capture. The halfmove clock resets on captures and pawn moves, saturates on increments, and restores its saved value when reversing. [Board representation](../../../architecture/data-model.md) · [Static evaluation](../../../architecture/evaluation-design.md)
