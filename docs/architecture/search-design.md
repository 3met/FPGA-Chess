# Search Design

## Search Model

Each hardware search thread runs an independent iterative-deepening alpha/beta search. Threads use Lazy SMP and cooperate through the transposition table; they do not synchronize at iteration boundaries. The primary thread controls when search ends. The engine selects the thread with the greatest completed depth, breaking ties in favor of the lowest thread ID.

Thread count, stack depth, search policy, and optional instrumentation are build parameters selected through layered per-FPGA engine and reusable search profiles. Search uses side-to-move point-of-view scores internally. The NNUE evaluator blends the two White-relative material/PST sums by total piece count, negates the blend for Black to move, adds the NNUE correction and returns the final static score.

## Search Algorithm

Search combines iterative deepening, aspiration windows, principal variation search (PVS), reverse and ordinary futility pruning, null-move pruning, late-move reductions (LMR), transposition-table cutoffs, and quiescence search.

Each depth after the first starts with an aspiration window around the previous completed score. Fail-low and fail-high results widen the window and retry.

If a budget expires during an incomplete pass, the active root child is discarded because its score is not complete. A hard time limit returns the deepest completed iteration across threads; if none exists, hardware returns the first root move proved legal, with no searched score or ponder reply. An exhausted initial budget permits only enough work to prove a legal root move or establish a terminal root. Node limits and explicit kills may publish an exact resolved root candidate from the selected thread’s partial pass; bounds, aborted losing-mate results, and candidates that weaken a completed mate roll back to the preceding completed move, score, and principal-variation prefix. A legal root move with an exact score from a partial first iteration may be used for those non-time stops when no completed result exists. Completed results may include the second principal-variation move for UCI pondering.

PVS searches the first legal move with the full window and later moves with a scout window, repeating a scout at full window when needed. LMR may first search eligible later moves at reduced depth; an alpha-raising reduced result is verified at full depth before it can affect the parent. The base reduction curve uses depth and legal move number. Before clamping the reduction to the available child depth, favorable noisy buckets and the highest-score quiet bucket receive one ply less reduction; all other buckets retain the base reduction. Low-history quiet moves remain last in move ordering, but a negative history score does not add a further reduction. Bucket adjustments do not change eligibility or full-depth verification. Ordinary futility uses the resulting predicted child depth.

Ordinary futility pruning may skip late quiet moves at shallow, non-root nodes outside check when static evaluation plus a depth-scaled margin cannot raise alpha. Promotions, checking moves, and the direct ordering move are exempt. At least one legal move must complete before pruning applies.

RFP evaluates eligible non-checking main-search nodes after the TT probe and before null-move pruning. At a shallow zero-window node with a finite non-mate beta bound, it returns the fail-soft static evaluation when the configured depth-scaled margin proves a beta cutoff.

Null-move pruning may search a reduced synthetic child at eligible non-root, zero-window nodes that are not in check and have a finite non-mate beta bound. Null children change only turn-dependent state, cannot follow another null move, and do not count as legal moves, update move ordering, enter repetition history, or become best moves. Descendant repetition checks begin after the synthetic ply, excluding both pre-null history and the unwritten null slot.

Quiescence search considers captures and promotions in the good-noisy buckets. A checked quiescence node has no stand-pat option and searches all legal evasions, including quiet and bad-noisy moves. Outside check, delta pruning skips captures that cannot raise alpha under the configured material margin; checking moves, promotions, and immediate recaptures are exempt. Quiescence does not apply PVS, LMR, or null-move pruning to its own moves.

Search nodes are counted when a speculative real move passes king-safety validation and becomes a legal child. The root, null children, and rejected pseudo-legal candidates are not counted. A legal child still counts when repetition, terminal scoring, or a TT cutoff avoids deeper evaluation.

## Thread State and Scheduling

Each thread keeps its current board, incremental state, live node, root ponder reply, phase, and in-flight flags. The thread holds the root node and return score stable until the iteration controller consumes them. The board pipeline shares one RAM for frozen parents across threads. Shared board and node policy logic computes tagged decisions, while each thread applies its own accepted requests and completions. A shared iteration controller handles window retries and depth changes.

The controller schedules thread work across board update, move generation, NNUE evaluation, repetition checking, and TT lookup/store. Requests and responses carry routing metadata, allowing completions from different threads and subsystems to overlap safely. The orchestration contract is defined in [search-controller.md](../modules/search-controller.md).

## Move Generation and Legality

The move generator produces ordered pseudo-legal candidates and rejects castling paths that are invalid before the final board can be examined. Search supplies its cached check status to both generation lanes, which skip destinations outside the king’s rank, file, and diagonals while checked; noisy generation also retains all captures of enemy knights and en passant targets. Ordinary legality is checked after speculative board update by testing whether the moving side left its king in check. An illegal candidate is discarded without changing the accepted thread state.

Host-supplied positions and moves are assumed legal because the host validates UCI input before encoding FPGA commands. Search-generated moves always pass through hardware legality filtering.

## Transposition Table and Repetition

The TT shares results between Lazy SMP threads and provides move-ordering hints. Root hits do not terminate a search from a cached score; the cached move is ordered first and the legal root children are compared normally. Lookup, score, and replacement rules are defined in [transposition-table.md](../modules/transposition-table.md); physical storage is defined in [tt-memory.md](../modules/tt-memory.md).

Repetition history is not part of the Zobrist key, so a stored score may be unsafe after the reversible history changes. A position already seen in the current reversible history, or whose halfmove clock plus remaining depth reaches the fifty-move boundary, cannot use a TT score cutoff; its TT move remains an ordering hint. Other history-sensitive cutoffs retain the existing selective child validation. Speculative TT move validation does not consume the move if the cached bound cannot cut off. Repetition storage and lookup behavior are defined in [repetition-checker.md](../modules/repetition-checker.md).

## Mate and Draw Scores

Finite evaluations are clamped below the mate-score range. Mate scores encode distance in plies, and search infinity lies outside that range. [chess_defs](../../hardware/rtl/engine/chess_defs.sv) defines the score limits and mate band. [tt_defs](../../hardware/rtl/engine/pipelines/tt/tt_defs.sv) converts between root-relative and node-relative mate distances.

For positive root-relative ply `ply`, winning mate is `MATE_SCORE - ply + 1` and losing mate is `-MATE_SCORE + ply - 1`. TT stores normalize mate scores relative to the stored node and restore them relative to the current root, saturating distance at the mate-band endpoints. A node already in checkmate has zero remaining plies, so its score is not cached in the TT. An already-checkmated root uses the closest losing-mate code; the host recognizes that terminal board and reports UCI `mate 0`.

Draw scores are zero. The controller detects checkmate, stalemate, the 50-move rule, and threefold repetition. It does not detect insufficient material, avoiding a separate full-board material scan. The halfmove clock is part of `FullBoard`; repetition uses a separate history of full 64-bit Zobrist keys.

The root always compares legal moves, even when its history or halfmove clock permits a draw claim. Repetition and 50-move shortcuts apply only below the root. Root pawn moves and captures can reset the clock, and other continuations can leave a repeated position; their outcomes are searched normally. The complete pre-root repetition history remains available to descendants. Completed searches return a legal root move whenever one exists; checkmate and stalemate return no move. A depth-zero request still selects a root move, using quiescence for its continuations.

Checkmate takes precedence over the 50-move rule. At the draw threshold, an unchecked non-root node returns zero immediately; a checked non-root node bypasses TT scores and evaluation and tests evasions until one legal move establishes a draw or exhaustion establishes checkmate. The legal evasion is only a proof that the current position is not mate; it is not played, even if it would reset the halfmove clock. Reversible moves saturate the halfmove clock at its maximum representable value so overflow cannot hide an expired draw clock; undo restores its saved value.
