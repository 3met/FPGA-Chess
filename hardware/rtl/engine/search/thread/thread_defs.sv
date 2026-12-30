// Live thread registers and the transactions exchanged with shared pipelines.
package thread_defs;
    import chess_defs::*;
    import engine_types::*;
    import search_defs::*;
    import move_generation_defs::*;
    import tt_defs::*;

    // Facts used by dispatch and traversal.
    typedef struct packed {
        SearchDepth remaining_depth;
        MoveOrderState move_order_state;
        Move tt_move;
        logic has_tt_move;
        logic has_legal;
        logic tt_checked;
        logic stand_pat_done;
        logic in_check;
        logic unit_window;
        logic null_attempted;
        logic rfp_checked;
        logic rfp_eligible;
        logic null_eligible;
        logic entered_by_null;
    } NodeControl;

    // Search operands saved with a frozen parent.
    typedef struct packed {
        Move move;
        Move best_move;
        EvalScore best_score;
        EvalScore static_eval;
        EvalScore alpha;
        EvalScore initial_alpha;
        EvalScore beta;
        PlyIndex repetition_start;
        logic [7:0] legal_move_count;
        logic direct_attempted;
        logic static_eval_valid;
        logic scout_search;
        logic zero_window_node;
        logic count_move_on_return;
        SearchNnueUndo nnue_undo;
        logic [11:0] failed_quiet0;
        logic [11:0] failed_quiet1;
        logic [11:0] failed_quiet2;
        logic [1:0] failed_quiet_count;
    } NodeData;

    // The halfmove clock participates in dispatch. Keep the remaining position in the datapath.
    typedef struct packed {
        Tile [63:0] tiles;
        KingPositions king_positions;
        Color turn;
        CastlingRights castling_rights;
        logic has_ep;
        BoardFile ep_file;
    } BoardData;

    // Control registers shared by action decode and the next-state logic.
    typedef struct packed {
        SearchThreadState state;
        PlyIndex ply;
        NodeControl node;
        HalfmoveClock halfmove_clock;
        logic generation_inflight;
        PlyIndex generation_ply;
        logic node_init_pending, node_init_done;
        logic tt_validation_pending, tt_validation_passed, tt_validation_forced, tt_history_required;
        logic repetition_pending, repetition_done, repetition_draw, repetition_seen_before;
        logic nnue_state_valid, nnue_plan_pending, nnue_plan_inflight;
        logic eval_is_stand_pat, eval_is_rfp, eval_is_futility, futility_eval_pending;
        logic return_was_null, pvs_research;
    } ThreadSearchState;

    // Independent write enables allow multiple lanes to complete on the same edge.
    typedef struct packed {
        BoardData board;
        ZobristKey zobrist_key;
        PstEvalPair pst_eval;
        PieceCount piece_count;
        NodeData node;
        Move pending_move;
        MoveBucketIndex pending_move_bucket;
        TTLookupResponse tt_response;
        SearchNnuePlan nnue_plan;
        nnue_defs::NnueSlot nnue_cached_reverses;
        ReturnPolicy saved_return;
        EvalScore return_score;
        Move return_move, return_ponder_move, ponder_move;
        NodeCountType nodes;
    } ThreadWorkingData;

    // Iteration and history interfaces have lifetimes independent of the live node.
    typedef struct packed {
        SearchDepth target_depth;
        EvalScore root_alpha, root_beta;
        AspirationDelta aspiration_delta;
        logic aspiration_active;
    } ThreadWindow;

    typedef struct packed {
        logic pending;
        Color color;
        Position from_pos, to_pos;
        PlyIndex depth;
        logic [11:0] failed0, failed1, failed2;
        logic [1:0] failed_count;
    } HistoryUpdate;

    // Position payload shared by root initialization and committed board operations.
    typedef struct packed {
        FullBoard board;
        ZobristKey zobrist_key;
        PstEvalPair pst_eval;
        PieceCount piece_count;
    } ThreadPosition;

    typedef struct packed {
        logic valid;
        BoardPolicyResult policy;
        ThreadPosition position;
        ReturnPolicy return_policy;
    } BoardPipelineResult;

    // Direct validation and noisy generation share a response lane.
    typedef struct packed {
        logic valid;
        ThreadID tid;
        PlyIndex ply;
        logic direct_valid;
        Move direct_move;
    } MoveCommandResult;

    typedef struct packed {
        logic valid;
        ThreadID tid;
        PlyIndex ply;
    } QuietGenerationResult;

    typedef struct packed {
        logic valid;
        ThreadID tid;
        logic found;
        Move move;
        MoveBucketIndex bucket;
    } MovePopResult;

    typedef struct packed {
        logic valid;
        ThreadID tid;
        logic [REPETITION_EPOCH_BITS-1:0] epoch;
        logic [1:0] previous_count;
        logic is_draw;
    } RepetitionResult;

    typedef struct packed {
        logic valid;
        ThreadID tid;
    } NnueUpdateResult;

    typedef struct packed {
        logic valid;
        ThreadID tid;
        NodePolicyResult policy;
    } EvaluationResult;

    typedef struct packed {
        logic valid;
        ThreadID tid;
        EvalScore score;
    } TerminalResult;

    typedef struct packed {
        logic valid;
        TTLookupResponse response;
    } TTProbeResult;

    // Metadata accompanying accepted requests, separate from pipeline completions.
    typedef struct packed {
        MoveGenCommand move_cmd;
        Move suppress_move;
        logic null_move, terminal_no_move;
        logic rfp_eligible, null_eligible, history_required;
        NodePolicyResult tt_policy;
    } ThreadIssue;

    // Locally qualified enables are shared by both register banks.
    typedef struct packed {
        logic clear, running, finish, root_start, restart;
        logic board, direct, pop, generation_done, repetition, update, eval, terminal, tt;
        logic node_request, node_ready, update_accepted, history_accepted;
    } ThreadEvents;

    // Extract the node control from the shared stack format.
    function automatic NodeControl node_control(input SearchStackEntry entry);
        node_control.remaining_depth = entry.remaining_depth;
        node_control.move_order_state = entry.move_order_state;
        node_control.tt_move = entry.tt_move;
        node_control.has_tt_move = entry.has_tt_move;
        node_control.has_legal = entry.has_legal;
        node_control.tt_checked = entry.tt_checked;
        node_control.stand_pat_done = entry.stand_pat_done;
        node_control.in_check = entry.node_in_check;
        node_control.unit_window = entry.unit_window;
        node_control.null_attempted = entry.null_attempted;
        node_control.rfp_checked = entry.rfp_checked;
        node_control.rfp_eligible = entry.rfp_eligible;
        node_control.null_eligible = entry.null_eligible;
        node_control.entered_by_null = entry.entered_by_null;
    endfunction

    // Extract the node data from the shared stack format.
    function automatic NodeData node_data(input SearchStackEntry entry);
        node_data.move = entry.move;
        node_data.best_move = entry.best_move;
        node_data.best_score = entry.best_score;
        node_data.static_eval = entry.static_eval;
        node_data.alpha = entry.alpha;
        node_data.initial_alpha = entry.initial_alpha;
        node_data.beta = entry.beta;
        node_data.repetition_start = entry.repetition_start;
        node_data.legal_move_count = entry.legal_move_count;
        node_data.direct_attempted = entry.direct_attempted;
        node_data.static_eval_valid = entry.static_eval_valid;
        node_data.scout_search = entry.scout_search;
        node_data.zero_window_node = entry.zero_window_node;
        node_data.count_move_on_return = entry.count_move_on_return;
        node_data.nnue_undo = entry.nnue_undo;
        node_data.failed_quiet0 = entry.failed_quiet0;
        node_data.failed_quiet1 = entry.failed_quiet1;
        node_data.failed_quiet2 = entry.failed_quiet2;
        node_data.failed_quiet_count = entry.failed_quiet_count;
    endfunction

    // Recombine the live registers for the shared stack and policy pipelines.
    function automatic SearchStackEntry stack_entry(input NodeControl ctrl, input NodeData data);
        stack_entry.move = data.move;
        stack_entry.best_move = data.best_move;
        stack_entry.best_score = data.best_score;
        stack_entry.static_eval = data.static_eval;
        stack_entry.alpha = data.alpha;
        stack_entry.initial_alpha = data.initial_alpha;
        stack_entry.beta = data.beta;
        stack_entry.tt_move = ctrl.tt_move;
        stack_entry.repetition_start = data.repetition_start;
        stack_entry.remaining_depth = ctrl.remaining_depth;
        stack_entry.legal_move_count = data.legal_move_count;
        stack_entry.move_order_state = ctrl.move_order_state;
        stack_entry.direct_attempted = data.direct_attempted;
        stack_entry.has_legal = ctrl.has_legal;
        stack_entry.tt_checked = ctrl.tt_checked;
        stack_entry.has_tt_move = ctrl.has_tt_move;
        stack_entry.stand_pat_done = ctrl.stand_pat_done;
        stack_entry.static_eval_valid = data.static_eval_valid;
        stack_entry.node_in_check = ctrl.in_check;
        stack_entry.scout_search = data.scout_search;
        stack_entry.zero_window_node = data.zero_window_node;
        stack_entry.unit_window = ctrl.unit_window;
        stack_entry.count_move_on_return = data.count_move_on_return;
        stack_entry.null_attempted = ctrl.null_attempted;
        stack_entry.entered_by_null = ctrl.entered_by_null;
        stack_entry.rfp_checked = ctrl.rfp_checked;
        stack_entry.rfp_eligible = ctrl.rfp_eligible;
        stack_entry.null_eligible = ctrl.null_eligible;
        stack_entry.nnue_undo = data.nnue_undo;
        stack_entry.failed_quiet0 = data.failed_quiet0;
        stack_entry.failed_quiet1 = data.failed_quiet1;
        stack_entry.failed_quiet2 = data.failed_quiet2;
        stack_entry.failed_quiet_count = data.failed_quiet_count;
    endfunction

    // Keep the halfmove clock in the control bank.
    function automatic BoardData board_data(input FullBoard board);
        board_data.tiles = board.tiles;
        board_data.king_positions = board.king_positions;
        board_data.turn = board.turn;
        board_data.castling_rights = board.castling_rights;
        board_data.has_ep = board.has_ep;
        board_data.ep_file = board.ep_file;
    endfunction

    // Restore the position format consumed by shared pipelines.
    function automatic FullBoard full_board(input BoardData board, input HalfmoveClock halfmove_clock);
        full_board.tiles = board.tiles;
        full_board.king_positions = board.king_positions;
        full_board.turn = board.turn;
        full_board.castling_rights = board.castling_rights;
        full_board.has_ep = board.has_ep;
        full_board.ep_file = board.ep_file;
        full_board.halfmove_clock = halfmove_clock;
    endfunction
endpackage : thread_defs
