# Data Model

The engine shares the following SystemVerilog packages. Subsystem-specific types live alongside their consumers.

| Package | Responsibility |
| --- | --- |
| [chess_defs](../../hardware/rtl/engine/chess_defs.sv) | Pieces, coordinates, moves, board state, Zobrist types and score ranges. |
| [chess_helpers](../../hardware/rtl/engine/chess_helpers.sv) | Board geometry, move classification, Zobrist feature encoding and score arithmetic. |
| [engine_types](../../hardware/rtl/engine/engine_types.sv) | Thread and ply indices, time and node counters. |
| [engine_defs](../../hardware/rtl/engine/engine_defs.sv) | Command state, search requests, results and termination reasons. |
| [engine_protocol_defs](../../hardware/rtl/engine/engine_protocol_defs.sv) | Host opcodes, packet lengths, payload validation, response encoding, errors and debug addresses. |

## Board state

`Position` indexes the board as `8 * rank + file`, with zero-based ranks and files. So `a1` is 0, `a2` is 8, and `h8` is 63. A `Tile` represents a colored piece or an empty square. A `Move` carries its origin, destination, and promotion.

`FullBoard` contains the tiles, cached king squares, side to move, castling rights, canonical en passant state, and halfmove clock. The board pipeline carries the position key, material/PST sums, and piece count separately and updates them alongside the board. The search stack, move storage, and repetition history each have their own state. [Board pipeline](../rtl/engine/pipelines/board.md)

## Search and evaluation

| Type | Meaning |
| --- | --- |
| `ThreadID`, `PlyIndex` | Search context and depth into the active line. Their widths come from the configured thread count and stack depth. |
| `EvalScore` | A side-to-move search value in units of 1/128 pawn. Finite scores, mate distances, and search infinity occupy separate ranges. |
| `PstEvalPair` | The two White-relative material/PST sums carried with the board. The evaluator blends them by piece count before adding the NNUE correction. |
| `ZobristKey` | Full position key shared by repetition tracking and TT indexing. |
| `TimeType`, `SearchTimeBase` | Elapsed time and deadlines in milliseconds, with a wider intermediate type for budget arithmetic. |
| `NodeCountType` | Search node count. |

The host byte protocol has its own encoding for positions, moves, scores, and metrics. [Binary encoding](../protocols/binary-encoding.md) · [Mate and draw scoring](search-design.md#mate-and-draw-scores)
