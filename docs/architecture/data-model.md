# Data Model

The engine shares the following SystemVerilog packages. Subsystem-specific types live alongside their consumers.

| Package | Responsibility |
| --- | --- |
| [chess_defs](../../hardware/rtl/engine/chess_defs.sv) | Pieces, coordinates, moves, board state, Zobrist types and score ranges. |
| [chess_helpers](../../hardware/rtl/engine/chess_helpers.sv) | Board geometry, move classification, Zobrist feature encoding and score arithmetic. |
| [engine_types](../../hardware/rtl/engine/engine_types.sv) | Thread and ply indices, time and node counters. |
| [engine_defs](../../hardware/rtl/engine/engine_defs.sv) | Command state, search requests, results and termination reasons. |
| [engine_protocol_defs](../../hardware/rtl/engine/engine_protocol_defs.sv) | Host opcodes, response identifiers, errors and debug addresses. |

Unless otherwise stated, multi-bit scalar values are unsigned. Numeric enum values are assigned in declaration order starting at zero.

## Primitive Chess Types

### `Color`

| Value | Name    | Meaning |
| ----- | ------- | ------- |
| `0`   | `WHITE` | White piece or white side to move. |
| `1`   | `BLACK` | Black piece or black side to move. |
| `x`   | `UNKNOWN_COLOR` | Unknown or don't-care color used for empty tiles. |

### `PieceType`

`PieceType` is 3 bits wide.

| Value | Name          | Meaning |
| ----- | ------------- | ------- |
| `0`   | `NULL_PIECE`  | Empty tile. |
| `1`   | `PAWN`        | Pawn. |
| `2`   | `KNIGHT`      | Knight. |
| `3`   | `BISHOP`      | Bishop. |
| `4`   | `ROOK`        | Rook. |
| `5`   | `QUEEN`       | Queen. |
| `6`   | `KING`        | King. |
| `7`   | `SPARE_PIECE` | Reserved. Do not emit in normal board states. |

### `PromoType`

`PromoType` is 2 bits wide.

| Value | Name           | Promotion Piece |
| ----- | -------------- | --------------- |
| `0`   | `PROMO_QUEEN`  | Queen. |
| `1`   | `PROMO_KNIGHT` | Knight. |
| `2`   | `PROMO_ROOK`   | Rook. |
| `3`   | `PROMO_BISHOP` | Bishop. |

## Board Positioning

### `Position`

`Position` is 6 bits wide and indexes a square from `0` to `63`.

The indexing convention is:

| Square | Position |
| ------ | -------- |
| `a1` | `0` |
| `b1` | `1` |
| `h1` | `7` |
| `a2` | `8` |
| `h8` | `63` |

In general:

```text
position = 8 * rank + file
file: a=0, b=1, ..., h=7
rank: rank 1=0, rank 2=1, ..., rank 8=7
```

### `BoardRank` and `BoardFile`

Both are 3 bits wide.

| Type | Meaning |
| ---- | ------- |
| `BoardRank` | Rank index from `0` for rank 1 through `7` for rank 8. |
| `BoardFile` | File index from `0` for file a through `7` for file h. |

The helper functions `get_rank`, `get_file`, and `get_position` follow the same convention.

`KingPositions` contains two `Position` values indexed by `Color`. `king_positions[WHITE]` and `king_positions[BLACK]` are maintained with the tiles for every complete legal position.

## Packed Structs

### `Tile`

`Tile` is a 4-bit packed struct.

| Bits | Field | Meaning |
| ---- | ----- | ------- |
| `3` | `piece_color` | `0` for white, `1` for black. Ignored for `NULL_PIECE`. |
| `2:0` | `piece_type` | Piece type using the `PieceType` encoding. |

Common tile constants:

| Name | Encoding | Meaning |
| ---- | -------- | ------- |
| `EMPTY_TILE` | `{UNKNOWN_COLOR, NULL_PIECE}` | Empty square. |
| `WHITE_PAWN` through `WHITE_KING` | `{WHITE, piece}` | White pieces. |
| `BLACK_PAWN` through `BLACK_KING` | `{BLACK, piece}` | Black pieces. |

### `Move`

`Move` is a 14-bit packed struct.

| Bits   | Field         | Meaning                                                     |
| ------ | ------------- | ----------------------------------------------------------- |
| `13:8` | `from_pos`    | Origin square.                                              |
| `7:2`  | `to_pos`      | Destination square.                                         |
| `1:0`  | `promo_piece` | Promotion piece if the move promotes. Otherwise don't-care. |

`NULL_MOVE` is encoded as `{from_pos=0, to_pos=0, promo_piece=x}`.

### `CastlingRights`

`CastlingRights` is a 4-bit packed struct.

| Bit | Field | Meaning |
| --- | ----- | ------- |
| `3` | `white_kingside` | White can castle king-side. |
| `2` | `white_queenside` | White can castle queen-side. |
| `1` | `black_kingside` | Black can castle king-side. |
| `0` | `black_queenside` | Black can castle queen-side. |

### En Passant State

The canonical internal representation is two fields:

| Field | Width | Meaning |
| ----- | ----- | ------- |
| `has_ep` | 1 bit | Current position has an en passant target file with an adjacent pawn able to make the pseudo-legal capture. |
| `ep_file` | 3 bits | Target file if `has_ep` is asserted. |

### `FullBoard`

`FullBoard` is the complete board state needed by stateless board-processing pipelines.

| Field | Width | Meaning |
| ----- | ----- | ------- |
| `tiles` | `64 * 4` | Board tiles indexed by `Position`. |
| `king_positions` | 12 | Cached White and Black king squares indexed by `Color`. |
| `turn` | 1 | Side to move. |
| `castling_rights` | 4 | Available castling rights. |
| `has_ep` | 1 | Whether canonical en passant state is available. |
| `ep_file` | 3 | En passant file if available. |
| `halfmove_clock` | 7 | Halfmove clock for the 50-move rule. |

`FullBoard` does not include the fullmove number, Zobrist key, PST score, total piece count, search history, or repetition history. Those values are tracked separately when needed. King squares are derived while a position is loaded and are not separate NNUE inputs or features.

## Search, Evaluation, and Metric Types

### Search Depth

`PlyIndex` identifies a search ply. The generated `engine_config` package supplies the stack capacity selected by the engine profile. `engine_types` derives the index width from that capacity.

### Evaluation Scores

`EvalScore` is a signed 13-bit search value in units of 1/128 pawn. `PstEvalScore` holds reversible material/PST totals; its width is generated from both phase tables, allowing all original pieces and eight promotions per side. `NnueCorrection` is independently sized from the activation, output-weight, bias, and input-count bounds. Both currently require 15 bits; individual material and material/PST piece values use `EvalScore`. `PstEvalPair` carries two White-relative intermediate sums, which the evaluator blends before side-to-move conversion and NNUE addition. Final evaluation saturates only after those wide components are combined.

`PstScore` is the signed 10-bit ROM-entry type used by the generated piece-square tables.

| Value | Meaning |
| --- | --- |
| `-4096` | Unused: cannot be negated. |
| `-4095`, `4095` | Negative and positive search infinity. |
| Magnitude `3840` through `4094` | Mate distances 255 through one ply. |
| `-3839` through `3839` | Finite evaluation, saturated at ±29.9921875 pawns. |

`MAX_EVAL_SCORE` and `MIN_EVAL_SCORE` are the negatable infinity endpoints. `DRAW_EVAL_SCORE` is zero. `MATE_THRESHOLD` is one above the finite ceiling `MAX_NON_MATE_EVAL_SCORE`. `MATE_SCORE` denotes mate in one. A mate at positive distance `d` has magnitude `MATE_SCORE - d + 1`. Score increments and aspiration windows saturate at infinity. TT conversions saturate within the mate band.

`PieceCount` is a six-bit side-state value covering zero through the standard-chess maximum of 32. Board update maintains it incrementally and the NNUE output layer uses it for phase-head selection.

Material values are available in two forms:

| Array | Unit | Values by piece type |
| ----- | ---- | -------------------- |
| `PIECE_VALS_128` | 1/128 pawn | Generated canonical material values indexed by piece type. |

### Time, Nodes, Hashes, and Threads

| Type | Meaning |
| ---- | ------- |
| `TimeType` | Unsigned time in milliseconds; wire width is defined in [binary-encoding.md](../protocols/binary-encoding.md). |
| `SearchTimeBase` | Internal time budget with two extra bits for the clock share and increment before scaling. |
| `NodeCountType` | Unsigned search or perft node count. |
| `ZobristKey` | Full 64-bit position key. |
| `ZobristFeature` | A piece and square concatenated as `{tile, pos}` for the generated hash function. |
| `ThreadID` | Search-thread routing identity. |

The generated `engine_config::THREAD_COUNT` and `engine_config::STACK_DEPTH` set the capacities for each [engine profile](../development/build-test-synthesis.md#select-engine-settings). `engine_types` derives `ThreadID` and `PlyIndex` from those capacities, with a minimum width of one bit. TT depth uses the ply width. An instance can override `THREAD_COUNT` or `STACK_DEPTH` to allocate smaller arrays while keeping the shared types. An occupancy counter must also represent the full number of entries.

## Directions

### `Direction`

`Direction` is 3 bits wide.

| Value | Name | Position Delta |
| ----- | ---- | -------------- |
| `0` | `NORTH` | `+8` |
| `1` | `NORTH_EAST` | `+9` |
| `2` | `EAST` | `+1` |
| `3` | `SOUTH_EAST` | `-7` |
| `4` | `SOUTH` | `-8` |
| `5` | `SOUTH_WEST` | `-9` |
| `6` | `WEST` | `-1` |
| `7` | `NORTH_WEST` | `+7` |

`DIST_SHIFT` gives the position delta for each direction and distances from `0` through `7`, where distance `0` is always zero.

### `KnightDirection`

`KnightDirection` is 3 bits wide.

| Value | Name | Position Delta |
| ----- | ---- | -------------- |
| `0` | `NNE` | `+17` |
| `1` | `NEE` | `+10` |
| `2` | `SEE` | `-6` |
| `3` | `SSE` | `-15` |
| `4` | `SSW` | `-17` |
| `5` | `SWW` | `-10` |
| `6` | `NWW` | `+6` |
| `7` | `NNW` | `+15` |
