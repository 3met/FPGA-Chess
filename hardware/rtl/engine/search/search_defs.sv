// Search implementation types shared by the controller, helpers, and monitors.
package search_defs;
    import chess_defs::*;
    import engine_types::*;

    // Share the configured ply width across independently compiled modules.
    typedef PlyIndex SearchDepth;
    typedef logic [$bits(EvalScore)-2:0] AspirationDelta;
    localparam int REPETITION_EPOCH_BITS = 4;

    // Preserve explicit state widths and ordering for instrumentation.
    typedef enum logic [4:0] {
        CTRL_IDLE,
        CTRL_BOARD_ISSUE,
        CTRL_BOARD_WAIT,
        CTRL_DIRECT_DONE,
        CTRL_NEW_CLEAR_START,
        CTRL_NEW_CLEAR_WAIT,
        CTRL_PERFT_GEN_ISSUE,
        CTRL_PERFT_GEN_WAIT,
        CTRL_PERFT_PUSH_WAIT = 5'd9,
        CTRL_PERFT_REVERSE_ISSUE,
        CTRL_PERFT_REVERSE_WAIT,
        CTRL_SEARCH_TIME_SETUP,
        CTRL_SEARCH_TIME_WAIT,
        CTRL_REPETITION_INIT,
        CTRL_SEARCH_ITER_START,
        CTRL_SEARCH_ROOT_INIT,
        CTRL_SEARCH_RUN,
        CTRL_RESPOND,
        CTRL_FLUSH_RESPOND,
        CTRL_SEARCH_RESULT
    } SearchControllerState;

    typedef enum logic [3:0] {
        SEARCH_PHASE_IDLE,
        SEARCH_PHASE_READY,
        SEARCH_PHASE_TT_WAIT,
        SEARCH_PHASE_EVAL_WAIT,
        SEARCH_PHASE_MOVE_WAIT,
        SEARCH_PHASE_BOARD_WAIT,
        SEARCH_PHASE_REVERSE_WAIT,
        SEARCH_PHASE_REPETITION_WAIT,
        SEARCH_PHASE_STORE_PUBLISH,
        SEARCH_PHASE_TERMINAL_WAIT,
        SEARCH_PHASE_DONE,
        SEARCH_PHASE_TIME_SCALE,
        SEARCH_PHASE_TIME_SCALE_WAIT,
        SEARCH_PHASE_TIME_CHECK
    } SearchThreadPhase;

    // Metadata travels together while pending and in-flight ownership stays separate.
    typedef struct packed {
        PlyIndex child_ply;
        Position from_pos;
        Position to_pos;
        Position capture_pos;
        Tile mover;
        Tile placed;
        Tile capture;
        logic capture_valid;
        logic real_move;
        logic reverse;
        logic copy;
    } SearchNnuePlan;

    // Standard chess never captures a king; the spare piece code marks en
    // passant so the capture square and pawn feature need no separate storage.
    localparam PieceType NNUE_CAPTURE_EP = SPARE_PIECE;
    typedef struct packed {
        PieceType mover;
        PieceType capture_kind;
    } SearchNnueUndo;

    // Expand the per-ply undo metadata using the entering move and restored
    // parent's turn. This feeds the existing plan register without extra reads.
    function automatic SearchNnuePlan nnue_undo_plan(
        input Move move,
        input SearchNnueUndo undo,
        input Color mover_color,
        input PlyIndex parent_ply
    );
        SearchNnuePlan plan;
        plan = '0;
        plan.child_ply = parent_ply;
        plan.from_pos = move.from_pos;
        plan.to_pos = move.to_pos;
        plan.mover = Tile'({mover_color, undo.mover});
        plan.placed = plan.mover;
        if (undo.mover == PAWN
                && (move.to_pos[5:3] == BoardRank'(0)
                    || move.to_pos[5:3] == BoardRank'(7))) begin
            unique case (move.promo_piece)
                PROMO_QUEEN: plan.placed.piece_type = QUEEN;
                PROMO_KNIGHT: plan.placed.piece_type = KNIGHT;
                PROMO_ROOK: plan.placed.piece_type = ROOK;
                PROMO_BISHOP: plan.placed.piece_type = BISHOP;
            endcase
        end
        plan.capture_pos = undo.capture_kind == NNUE_CAPTURE_EP
            ? Position'({move.from_pos[5:3], move.to_pos[2:0]}) : move.to_pos;
        plan.capture_valid = undo.capture_kind != NULL_PIECE;
        plan.capture = Tile'({Color'(~mover_color),
            undo.capture_kind == NNUE_CAPTURE_EP ? PAWN : undo.capture_kind});
        plan.reverse = 1'b1;
        return plan;
    endfunction : nnue_undo_plan

    // Per-ply search state
    typedef struct packed {
        Move move;
        Move best_move;
        EvalScore best_score;
        // Preserve stand pat after best_score changes so qsearch delta pruning
        // always uses the node's static evaluation.
        EvalScore static_eval;
        EvalScore alpha;
        EvalScore initial_alpha;
        EvalScore beta;
        Move tt_move;
        PlyIndex repetition_start;
        SearchDepth remaining_depth;
        logic [7:0] legal_move_count;
        move_generation_defs::MoveOrderState move_order_state;
        logic direct_attempted;
        logic has_legal;
        logic tt_checked;
        logic has_tt_move;
        logic stand_pat_done;
        logic static_eval_valid;
        logic node_in_check;
        logic scout_search;
        // Preserve the node's entry window independently of later alpha raises.
        logic zero_window_node;
        // Cache beta == alpha + 1 so null eligibility does not add on dispatch.
        logic unit_window;
        logic count_move_on_return;
        logic null_attempted;
        logic entered_by_null;
        logic rfp_checked;
        // Cache fixed entry-time policy tests before shared pipeline arbitration.
        logic rfp_eligible;
        // Position, depth, and mate-bound eligibility belong to the saved node.
        logic null_eligible;
        // The entering move supplies squares and promotion choice; turn and
        // null-move state reconstruct the rest of the reversible NNUE delta.
        SearchNnueUndo nnue_undo;
        logic [11:0] failed_quiet0;
        logic [11:0] failed_quiet1;
        logic [11:0] failed_quiet2;
        logic [1:0] failed_quiet_count;
    } SearchStackEntry;

    // Pending evaluation operands come from the registered request owner.
    typedef struct packed {
        ThreadID thread_id;
        nnue_defs::NnueSlot slot;
        Color turn;
        PieceCount piece_count;
        PstEvalPair pst;
    } NnueEvalRequest;

    // Each board stage reads its own tagged thread without registering wide data.
    typedef struct packed {
        SearchDepth depth;
        logic [7:0] legal_move_count;
        PlyIndex ply;
        logic research;
        move_generation_defs::MoveBucketIndex bucket;
    } BoardDepthContext;

    typedef struct packed {
        SearchStackEntry node;
        FullBoard board;
        Move candidate;
        PlyIndex ply;
        logic in_check, research;
        EvalScore return_score;
    } BoardWindowContext;

    typedef struct packed {
        SearchStackEntry node;
        FullBoard board;
        Move candidate;
        logic research, validation_pending;
        nnue_defs::NnueSlot cached_reverses;
    } BoardCommitContext;

    // Probe issue, response arrival and consumption can each have a different owner.
    typedef struct packed {
        SearchDepth depth;
        PlyIndex ply;
        HalfmoveClock halfmove_clock;
        EvalScore alpha, beta;
        logic zero_window, entered_by_null, in_check, seen_before;
        logic validation_forced, history_required, validation_passed;
    } TTPolicyContext;

    typedef struct packed {
        SearchDepth depth;
        EvalScore alpha, beta;
        logic stand_pat, rfp, futility;
    } EvalPolicyContext;

    typedef struct packed {
        PlyIndex ply;
        EvalScore best_score;
        logic has_legal, qsearch, in_check;
    } TerminalPolicyContext;

    // Round-robin arbitration cursors
    typedef struct packed {
        ThreadID main;
        ThreadID board;
        ThreadID move;
        ThreadID quiet;
        ThreadID eval;
        ThreadID tt_lookup;
        ThreadID tt_store;
        ThreadID return_result;
        ThreadID tt_response;
    } SearchDispatchCursors;

    // Thread requests precede arbitration. An action can wait for a shared resource.
    typedef struct packed {
        logic board, move_cmd, quiet, pop, lookup, store, evaluate, rfp;
        logic terminal, terminal_no_move, consume_tt, fold, null_move, init_node;
        logic direct, qsearch;
        Move order_move;
    } ThreadActions;

    // Local acceptance events are independent across resources.
    typedef struct packed {
        logic board, move_cmd, quiet, pop, lookup, store, evaluate, rfp;
        logic terminal, consume_tt, fold;
    } ThreadAccepts;

    // Resolve exactly one action for each speculative board result.
    typedef enum logic [3:0] {
        BOARD_IGNORE, BOARD_ENTER, BOARD_NULL, BOARD_RESTORE, BOARD_DRAW_PROOF,
        BOARD_VALIDATE, BOARD_REPLAY, BOARD_FUTILITY_EVAL, BOARD_PRUNE, BOARD_QDELTA
    } BoardAction;

    typedef struct packed {
        BoardAction action;
        ThreadID tid;
        PlyIndex ply;
        SearchStackEntry node;
        SearchNnuePlan plan;
        PlyIndex repetition_start;
        logic reduced;
        logic refresh;
    } BoardPolicyResult;

    // An uncached reverse can wait for NNUE without repeating the comparisons.
    typedef struct packed {
        EvalScore score;
        logic research, better, raises, unit_window, cutoff, exact, quiet;
    } ReturnPolicy;

    typedef struct packed {
        EvalScore score;
        logic cutoff, validate, raises, unit_window;
    } NodePolicyResult;

    // Only exact scores enter result memory. Only completed passes advance reported depth.
    typedef struct packed {
        Move best_move, ponder_move;
        EvalScore score;
        SearchDepth depth;
    } SearchResultEntry;

    typedef struct packed {
        ThreadID tid;
        logic completed;
        SearchResultEntry entry;
    } SearchResultWrite;

    // Iteration control decisions
    typedef struct packed {
        ThreadID tid;
        SearchDepth depth;
        EvalScore alpha, beta;
        AspirationDelta delta;
        logic unit_window;
        logic publish, restart, finish, scale, timeout, start_timer, timer_done;
    } IterationResult;

endpackage : search_defs
