// By Emet Behrendt

import chess_defs::*;
import engine_types::*;
import board_update_pipeline_defs::*;
import engine_defs::*;
import search_defs::*;
import move_generator_defs::*;
import nnue_defs::*;
import tt_defs::*;

module search #(
    parameter int CLOCK_FREQ = 100_000_000,
    parameter int TT_TAG_BITS = TT_DEFAULT_TAG_BITS,
    parameter int TT_ENTRY_COUNT = 2 * (TT_EXTERNAL_WORD_COUNT
        / (TT_WAYS*((TT_TAG_BITS+TT_ENTRY_PAYLOAD_BITS+TT_WORD_BITS-1)/TT_WORD_BITS)) / 2),
    // Queue storage is selected by the device profile.
    parameter int TT_CACHE_INDEX_BITS = 10,
    parameter int TT_STORE_FIFO_DEPTH = 256,
    parameter int TT_OUTSTANDING_DEPTH = 8,
    parameter int TT_RESPONSE_FIFO_DEPTH = 64,
    parameter int TT_WRITEBACK_FIFO_DEPTH = 8,
    parameter int ACTIVE_REPETITION_DEPTH = 100,
    parameter int SEARCH_THREAD_COUNT = THREAD_COUNT,
    parameter int SEARCH_STACK_DEPTH = MAX_PLY_COUNT,
    parameter int unsigned LMR_A_Q8 = 192,
    parameter int unsigned LMR_B_Q8 = 614,
    parameter int ASPIRATION_STARTING_DELTA = 15,
    parameter int unsigned ASPIRATION_DELTA_MULTIPLIER_Q3 = 12,
    parameter int LMR_MINIMUM_DEPTH = 3,
    parameter int LMR_MINIMUM_MOVE_NUMBER = 3,
    parameter int NULL_MINIMUM_DEPTH = 3,
    parameter int NULL_DEEP_DEPTH_THRESHOLD = 7,
    parameter int NULL_SHALLOW_REDUCTION = 2,
    parameter int NULL_DEEP_REDUCTION = 3,
    parameter int RFP_BASE_MARGIN = 64,
    parameter int RFP_MARGIN_PER_DEPTH = 128,
    parameter int RFP_MAXIMUM_DEPTH = 5,
    // Scores use 1/128-pawn units, so 192 is a 150-centipawn margin.
    parameter int FUTILITY_BASE_MARGIN = 192,
    parameter int FUTILITY_MARGIN_PER_DEPTH = 192,
    parameter int FUTILITY_MAXIMUM_DEPTH = 3,
    // Scores use 1/128-pawn units, so 384 is a 300-centipawn margin.
    parameter int QDELTA_MARGIN = 384,
    parameter int MOVES_TO_GO_BUFFER = 2,
    parameter int DEFAULT_MOVES_DIVISOR = 20,
    parameter int INCREMENT_NUMERATOR = 4,
    parameter int INCREMENT_DENOMINATOR = 5,
    parameter int HARD_BASE_MULTIPLIER = 4,
    parameter int HARD_TIME_NUMERATOR = 4,
    parameter int HARD_TIME_DENOMINATOR = 5,
    parameter int SOFT_FACTOR_DEFAULT = 4,
    parameter int SOFT_FACTOR_MINIMUM = 2,
    parameter int SOFT_FACTOR_MAXIMUM = 8,
    parameter int STABLE_DEPTH_THRESHOLD = 3,
    // Scores use 1/128-pawn units, so 64 is a 50-centipawn drop.
    parameter int SCORE_DROP_THRESHOLD = 64,
    parameter int NEXT_DEPTH_NUMERATOR = 3,
    parameter int NEXT_DEPTH_DENOMINATOR = 5,
    parameter int SINGLE_LEGAL_MOVE_MS = 10,
    parameter int MOVE_MEMORY_ENTRIES = 2048,
    parameter int MOVE_BUCKET_0_RATIO = 64,
    parameter int MOVE_BUCKET_1_RATIO = 48,
    parameter int MOVE_BUCKET_2_RATIO = 16,
    parameter int MOVE_BUCKET_3_RATIO = 112,
    parameter int MOVE_BUCKET_4_RATIO = 112,
    parameter int MOVE_BUCKET_5_RATIO = 64,
    parameter int MOVE_BUCKET_6_RATIO = 64,
    parameter int MOVE_BUCKET_7_RATIO = 32,
    parameter int HISTORY_ENTRY_COUNT = 8192,
    parameter int HISTORY_ENTRY_BITS = 8,
    parameter int HISTORY_DEFAULT_SCORE = 0,
    parameter int HISTORY_REWARD_PER_DEPTH = 2,
    parameter int HISTORY_MAXIMUM_REWARD = 31,
    parameter int HISTORY_MALUS_DIVISOR = 2,
    parameter int QUIET_THRESHOLD_1 = 0,
    parameter int QUIET_THRESHOLD_2 = 16,
    parameter int QUIET_THRESHOLD_3 = 64,
    parameter int CASTLING_HISTORY_BONUS = 8,
    parameter int TT_VALIDATE_MINIMUM_DEPTH = 8,
    parameter int TT_VALIDATE_BYPASS_HALFMOVES = 4,
    parameter int TT_STALE_DEPTH_TOLERANCE = 4,
    parameter bit ENABLE_SEARCH_STATS = 1'b0
) (
    input logic clk,
    input logic tt_memory_clk,
    input logic tt_memory_rst_n,
    input logic rst_n,
    input logic req_valid,
    output logic req_ready,
    input EngineControllerRequest req,
    output logic resp_valid,
    input logic resp_ready,
    output EngineControllerResponse resp,
    input logic [7:0] debug_stat_address,
    output logic [39:0] debug_stat_value,
    input logic tt_memory_ready,
    input logic tt_memory_error,
    output logic tt_mem_req_valid,
    input logic tt_mem_req_ready,
    output logic tt_mem_req_write,
    output TTWordAddress tt_mem_req_address,
    output TTBurstLength tt_mem_req_length,
    output logic tt_mem_write_valid,
    input logic tt_mem_write_ready,
    output logic [15:0] tt_mem_write_data,
    output logic tt_mem_write_last,
    input logic tt_mem_read_valid,
    output logic tt_mem_read_ready,
    input logic [15:0] tt_mem_read_data,
    input logic tt_mem_read_last,
    input logic tt_mem_done_valid,
    output logic tt_mem_done_ready,
    input logic tt_mem_done_error
);

    localparam int THREAD_COUNT_BITS = (SEARCH_THREAD_COUNT <= 1) ? 1 : $clog2(SEARCH_THREAD_COUNT + 1);
    localparam int MAX_ASPIRATION_THREAD_OFFSET = (SEARCH_THREAD_COUNT < 8)
        ? SEARCH_THREAD_COUNT - 1 : 7;

`ifndef SYNTHESIS
    initial begin
        if (SEARCH_BOARD_TAG_PIPE_LEN != 3)
            $fatal(1, "board policy and parent read require three board stages");
        if (SEARCH_THREAD_COUNT < 1 || SEARCH_THREAD_COUNT > THREAD_COUNT)
            $fatal(1, "SEARCH_THREAD_COUNT must fit the global ThreadID width");
        if (SEARCH_STACK_DEPTH < 1 || SEARCH_STACK_DEPTH > MAX_PLY_COUNT)
            $fatal(1, "SEARCH_STACK_DEPTH must fit the global PlyIndex width");
        if (ASPIRATION_STARTING_DELTA < 1
                || ASPIRATION_STARTING_DELTA > int'(MAX_EVAL_SCORE) - MAX_ASPIRATION_THREAD_OFFSET)
            $fatal(1, "ASPIRATION_STARTING_DELTA plus the thread offset must fit the positive score range");
        if (ASPIRATION_DELTA_MULTIPLIER_Q3 <= 8 || ASPIRATION_DELTA_MULTIPLIER_Q3 > 64)
            $fatal(1, "ASPIRATION_DELTA_MULTIPLIER_Q3 must represent a value in (1, 8]");
        if (LMR_MINIMUM_DEPTH < 1 || LMR_MINIMUM_MOVE_NUMBER < 1)
            $fatal(1, "LMR eligibility values must be positive");
        if (NULL_MINIMUM_DEPTH < 1 || NULL_DEEP_DEPTH_THRESHOLD < NULL_MINIMUM_DEPTH)
            $fatal(1, "null-move depth thresholds are inconsistent");
        if (NULL_SHALLOW_REDUCTION >= NULL_MINIMUM_DEPTH
                || NULL_DEEP_REDUCTION >= NULL_DEEP_DEPTH_THRESHOLD)
            $fatal(1, "null-move reductions must leave a nonnegative child depth");
        if (RFP_BASE_MARGIN < 0 || RFP_BASE_MARGIN > int'(MAX_EVAL_SCORE)
                || RFP_MARGIN_PER_DEPTH < 0 || RFP_MARGIN_PER_DEPTH > int'(MAX_EVAL_SCORE)
                || RFP_MAXIMUM_DEPTH < 1 || RFP_MAXIMUM_DEPTH > MAX_PLY_COUNT)
            $fatal(1, "RFP parameters must fit the score range at a positive supported depth");
        if (FUTILITY_BASE_MARGIN < 0 || FUTILITY_BASE_MARGIN > int'(MAX_EVAL_SCORE)
                || FUTILITY_MARGIN_PER_DEPTH < 0
                || FUTILITY_MARGIN_PER_DEPTH > int'(MAX_EVAL_SCORE)
                || FUTILITY_MAXIMUM_DEPTH < 1
                || FUTILITY_MAXIMUM_DEPTH >= SEARCH_STACK_DEPTH)
            $fatal(1, "futility parameters must fit the score range and supported child depth");
        if (QDELTA_MARGIN < 0 || QDELTA_MARGIN > int'(MAX_EVAL_SCORE))
            $fatal(1, "QDELTA_MARGIN must fit the positive score range");
    end
`endif

    typedef logic [THREAD_COUNT_BITS-1:0] ThreadCount;
    typedef logic [SEARCH_THREAD_COUNT-1:0] SearchThreadMask;
    // Controller-level request, response, and active-position state.
    SearchControllerState state;
    EngineControllerRequest active_req;

    FullBoard active_board;
    logic active_board_in_check;
    ZobristKey active_zobrist_key;
    PstEvalPair active_pst_eval;
    PieceCount active_piece_count;
    logic [6:0] new_setup_index;

    // Perft borrows search context zero and tracks whether each ply starts a node.

    // Per-thread search context and shared-pipeline bookkeeping.
    (* maxfan = 12, max_fanout = 12 *) Move search_best_move[0:SEARCH_THREAD_COUNT-1];
    Move search_ponder_move[0:SEARCH_THREAD_COUNT-1];
    EvalScore search_root_best_score[0:SEARCH_THREAD_COUNT-1];
    // A completed root child provides a legal fallback if the first iteration
    // is interrupted before it can produce an atomic completed result.
    logic search_root_has_completed_move[0:SEARCH_THREAD_COUNT-1];
    // Root candidates are folded only after PVS/LMR recovery, so one bit is
    // enough to retain whether the current best lies strictly inside the
    // iteration's aspiration window rather than being only a score bound.
    logic search_root_best_exact[0:SEARCH_THREAD_COUNT-1];
    NodeCountType search_nodes;
    NodeCountType search_thread_nodes[0:SEARCH_THREAD_COUNT-1];
    logic search_board_inflight[0:SEARCH_THREAD_COUNT-1];
    logic search_move_inflight[0:SEARCH_THREAD_COUNT-1];
    // Generation owns parent storage until its final tops have been published.
    // Reads and speculative child preparation can proceed independently.
    logic search_generation_inflight[0:SEARCH_THREAD_COUNT-1];
    PlyIndex search_generation_ply[0:SEARCH_THREAD_COUNT-1];
    logic search_tt_lookup_inflight[0:SEARCH_THREAD_COUNT-1];
    logic search_tt_response_pending[0:SEARCH_THREAD_COUNT-1];
    logic search_repetition_pending[0:SEARCH_THREAD_COUNT-1];
    logic search_repetition_done[0:SEARCH_THREAD_COUNT-1];
    logic search_repetition_draw[0:SEARCH_THREAD_COUNT-1];
    // A node probes TT once before descending, so its history flag needs no
    // stack copy when a child temporarily replaces the thread's live state.
    logic search_repetition_seen_before[0:SEARCH_THREAD_COUNT-1];
    logic search_tt_validation_pending[0:SEARCH_THREAD_COUNT-1];
    logic search_tt_validation_passed[0:SEARCH_THREAD_COUNT-1];
    logic search_tt_validation_forced[0:SEARCH_THREAD_COUNT-1];
    logic search_tt_history_required[0:SEARCH_THREAD_COUNT-1];
    TTLookupResponse search_tt_response[0:SEARCH_THREAD_COUNT-1];

    logic search_board_tag_valid_pipe[0:SEARCH_BOARD_TAG_PIPE_LEN-1];

`ifndef SYNTHESIS
    ThreadID search_board_result_thread_id;
    ThreadID search_move_result_thread_id;
    ThreadID search_eval_result_thread_id;
    logic search_board_result_valid;
    logic search_move_result_valid;
    logic search_eval_result_valid;
`endif

    // Position and stack state owned by each search context.
    Move search_pending_move[0:SEARCH_THREAD_COUNT-1];
    // Preserve ordering evidence when a popped move waits for board issue.
    MoveBucketIndex search_pending_move_bucket[0:SEARCH_THREAD_COUNT-1];
    FullBoard search_board[0:SEARCH_THREAD_COUNT-1];
    // Cache the side-to-move check status with each board so move dispatch does
    // not put the round-robin board mux in front of the full attack scan.
    logic search_board_in_check[0:SEARCH_THREAD_COUNT-1];
    ZobristKey search_zobrist_key[0:SEARCH_THREAD_COUNT-1];
    PstEvalPair search_pst_eval[0:SEARCH_THREAD_COUNT-1];
    PieceCount search_piece_count[0:SEARCH_THREAD_COUNT-1];
    SearchStackEntry search_stack_top[0:SEARCH_THREAD_COUNT-1];

    Move search_return_move[0:SEARCH_THREAD_COUNT-1];
    Move search_return_ponder_move[0:SEARCH_THREAD_COUNT-1];
    PlyIndex search_ply[0:SEARCH_THREAD_COUNT-1];
    SearchDepth search_thread_target_depth[0:SEARCH_THREAD_COUNT-1];
    SearchDepth search_max_depth;
    SearchDepth search_completed_depth;
    Move search_completed_best_move;
    Move search_root_fallback_move;
    Move search_completed_ponder_move;
    EvalScore search_completed_score;
    EvalScore search_thread_root_alpha[0:SEARCH_THREAD_COUNT-1];
    EvalScore search_thread_root_beta[0:SEARCH_THREAD_COUNT-1];
    AspirationDelta search_thread_aspiration_delta[0:SEARCH_THREAD_COUNT-1];
    logic search_thread_aspiration_active[0:SEARCH_THREAD_COUNT-1];
    Move search_thread_iteration_best_move[0:SEARCH_THREAD_COUNT-1];
    Move search_thread_iteration_ponder_move[0:SEARCH_THREAD_COUNT-1];
    EvalScore search_thread_iteration_score[0:SEARCH_THREAD_COUNT-1];

    logic [7:0] search_thread_completed_depth[0:SEARCH_THREAD_COUNT-1];
    Move search_thread_completed_best_move[0:SEARCH_THREAD_COUNT-1];

    SearchThreadMask search_terminal_no_move_mask;
    SearchThreadPhase search_thread_phase[0:SEARCH_THREAD_COUNT-1];
    ThreadCount search_active_thread_count;
    EvalScore search_return_score[0:SEARCH_THREAD_COUNT-1];
    logic search_return_valid[0:SEARCH_THREAD_COUNT-1];
    logic search_return_was_scout[0:SEARCH_THREAD_COUNT-1];
    logic search_return_was_reduced[0:SEARCH_THREAD_COUNT-1];
    logic search_return_was_null[0:SEARCH_THREAD_COUNT-1];
    logic search_pvs_research[0:SEARCH_THREAD_COUNT-1];

    logic search_eval_is_stand_pat[0:SEARCH_THREAD_COUNT-1];
    logic search_eval_is_rfp[0:SEARCH_THREAD_COUNT-1];
    logic search_eval_is_futility[0:SEARCH_THREAD_COUNT-1];
    logic search_futility_eval_pending[0:SEARCH_THREAD_COUNT-1];
    logic terminal_result_valid_pipe;
    ThreadID terminal_result_thread_pipe;
    EvalScore terminal_result_score_pipe;

`ifdef FPGA_CHESS_PROFILE
    // One-cycle semantic event used only by the external simulation profiler.
    logic profile_terminal_event;
    logic [1:0] profile_terminal_kind;
    logic profile_rfp_cutoff_event;
    logic profile_futility_prune_event;
    logic profile_qdelta_prune_event;
    logic profile_beta_cutoff_event;
    ThreadID profile_beta_cutoff_thread;
    PlyIndex profile_beta_cutoff_ply;
    logic [7:0] profile_beta_cutoff_rank;
    Move profile_beta_cutoff_move;
`endif

    // Shared board-update pipeline request and result signals.
    BoardOp board_update_op;
    FullBoard board_update_in;
    ZobristKey board_update_zobrist_in;
    PstEvalPair board_update_pst_in;
    PieceCount board_update_piece_count_in;
    Move board_update_move;
    logic [6:0] board_update_set_data;
    ThreadID board_update_thread_id;
    PlyIndex board_update_ply;
    FullBoard board_update_out;
    ZobristKey board_update_zobrist_out;
    PstEvalPair board_update_pst_out;
    PieceCount board_update_piece_count_out;
    logic board_update_mover_in_check;
    // Evaluate a completed board once, then retain its check status with the
    // board context that accepts it instead of scanning during move dispatch.
    logic board_update_side_in_check;

    // Shared variable-latency move-generation and bucket-store interfaces.
    logic move_cmd_valid;
    logic move_cmd_ready;
    MoveGenCommand move_cmd;
    ThreadID move_cmd_thread;
    PlyIndex move_cmd_ply;
    FullBoard move_cmd_board;
    logic move_cmd_in_check;
    logic move_cmd_suppress_valid;
    Move move_cmd_suppress_move;
    logic move_cmd_resp_valid;
    ThreadID move_cmd_resp_thread;
    PlyIndex move_cmd_resp_ply;
    logic move_cmd_resp_direct_valid;
    Move move_cmd_resp_direct_move;
    logic move_quiet_cmd_valid;
    logic move_quiet_cmd_ready;
    ThreadID move_quiet_cmd_thread;
    PlyIndex move_quiet_cmd_ply;
    FullBoard move_quiet_cmd_board;
    logic move_quiet_cmd_in_check;
    logic move_quiet_cmd_suppress_valid;
    Move move_quiet_cmd_suppress_move;
    logic move_quiet_resp_valid;
    ThreadID move_quiet_resp_thread;
    PlyIndex move_quiet_resp_ply;
    logic move_pop_valid;
    logic move_pop_ready;
    logic move_pop_resp_valid;
    ThreadID move_pop_resp_thread;
    logic move_pop_resp_found;
    Move move_pop_resp_move;
    MoveBucketIndex move_pop_resp_bucket;
    logic move_pop_valid_vec[SEARCH_THREAD_COUNT], move_pop_ready_vec[SEARCH_THREAD_COUNT];
    logic move_node_init_valid[SEARCH_THREAD_COUNT];
    logic move_node_init_ready[SEARCH_THREAD_COUNT];
    PlyIndex move_node_init_ply[SEARCH_THREAD_COUNT];
    logic search_node_init_pending[SEARCH_THREAD_COUNT];
    logic search_node_init_done[SEARCH_THREAD_COUNT];
    logic move_bad_noisy_enable[SEARCH_THREAD_COUNT];
    PlyIndex move_pop_ply_vec[SEARCH_THREAD_COUNT], move_pop_resp_ply_vec[SEARCH_THREAD_COUNT];
    logic move_pop_resp_valid_vec[SEARCH_THREAD_COUNT], move_pop_resp_ready_vec[SEARCH_THREAD_COUNT];
    logic move_pop_resp_found_vec[SEARCH_THREAD_COUNT];
    logic move_pop_resp_pending_vec[SEARCH_THREAD_COUNT];
    Move move_pop_resp_move_vec[SEARCH_THREAD_COUNT];
    MoveBucketIndex move_pop_resp_bucket_vec[SEARCH_THREAD_COUNT];
    logic move_history_update_valid;
    logic move_history_update_ready;
    ThreadID move_history_update_thread;
    Color move_history_update_color;
    Position move_history_update_from;
    Position move_history_update_to;
    PlyIndex move_history_update_depth;
    logic [11:0] move_history_update_failed0;
    logic [11:0] move_history_update_failed1;
    logic [11:0] move_history_update_failed2;
    logic [1:0] move_history_update_failed_count;
    logic move_init_busy;
    logic move_overflow_sticky;
    logic [39:0] move_stat_noisy_count;
    logic [39:0] move_stat_quiet_count;
    logic [39:0] move_stat_destination_count;
    logic [39:0] move_stat_candidate_count;
    logic [39:0] move_stat_history_lookup_count;
    logic [39:0] move_stat_generation_cycles;
    logic [39:0] move_stat_bucket_count[MOVE_BUCKET_COUNT];
    MoveBucketTop move_stat_bucket_high_water[MOVE_BUCKET_COUNT];
    logic history_update_pending[0:SEARCH_THREAD_COUNT-1];
    Color history_update_pending_color[0:SEARCH_THREAD_COUNT-1];
    Position history_update_pending_from[0:SEARCH_THREAD_COUNT-1];
    Position history_update_pending_to[0:SEARCH_THREAD_COUNT-1];
    PlyIndex history_update_pending_depth[0:SEARCH_THREAD_COUNT-1];
    logic [11:0] history_update_pending_failed0[0:SEARCH_THREAD_COUNT-1];
    logic [11:0] history_update_pending_failed1[0:SEARCH_THREAD_COUNT-1];
    logic [11:0] history_update_pending_failed2[0:SEARCH_THREAD_COUNT-1];
    logic [1:0] history_update_pending_failed_count[0:SEARCH_THREAD_COUNT-1];

    logic nnue_build_busy;
    logic nnue_roots_initialized, nnue_setup_copy_pending;
    ThreadID nnue_root_init_thread;
    Position nnue_root_init_pos;
    logic nnue_update_ready;
    logic nnue_delta_update_valid;
    NnueUpdateRequest nnue_delta_update_req;
    logic nnue_update_done_valid;
    ThreadID nnue_update_done_thread;
    PlyIndex nnue_update_done_ply;
    logic nnue_result_valid;
    NnueCorrection nnue_result;
    PstEvalScore nnue_result_pst;
    logic nnue_state_valid[0:SEARCH_THREAD_COUNT-1];
    logic nnue_plan_pending[0:SEARCH_THREAD_COUNT-1];
    logic nnue_plan_inflight[0:SEARCH_THREAD_COUNT-1];
    SearchNnuePlan nnue_plan[0:SEARCH_THREAD_COUNT-1];
    logic nnue_delta_busy;
    ThreadID nnue_delta_thread;

    // Declare reset and cancellation before the first clocked process.
    logic kill_pending;
    // Shared transposition-table frontend request and result signals.
    logic tt_clear;
    logic tt_clear_busy;
    logic tt_store_bank_valid, tt_store_bank;
    logic tt_lookup_req_valid;
    logic tt_lookup_req_ready;
    TTLookupRequest tt_lookup_req;
    logic tt_lookup_resp_valid;
    TTLookupResponse tt_lookup_resp;
    logic tt_cache_access;
    logic tt_cache_hit;
    logic tt_cache_store_access, tt_cache_store_hit;
    logic tt_store_req_valid;
    logic tt_store_req_ready;
    TTStoreRequest tt_store_req;
    TTAge tt_age;

    // Operation timer and scheduler-selected pipeline issues.
    logic timer_rst;
    logic timer_run;
    TimeType elapsed_ms;
    SearchTimeBase search_base_ms;
    TimeType search_next_depth_ms;
    TimeType search_hard_ms;
    logic time_management_cancel;
    logic time_setup_start;
    logic time_adaptive_start;
    logic time_management_done;
    SearchTimeBase allocated_base_ms;
    TimeType allocated_next_depth_ms;
    TimeType allocated_hard_ms;
    logic [3:0] pending_soft_factor;
    logic pending_single_legal_move;
    Move previous_depth_best_move;
    logic [7:0] best_move_stable_depths;
    EvalScore previous_depth_score;
    NodeCountType total_root_nodes;
    NodeCountType current_best_move_root_nodes;
    logic search_board_issue_valid;
    logic search_eval_issue_valid;
    logic search_tt_consume_valid;
    logic search_board_issue_is_null;
    ThreadID search_board_issue_thread;
    ThreadID search_eval_issue_thread;
    ThreadID search_tt_lookup_issue_thread;
    ThreadID search_tt_consume_thread;
    TTLookupResponse search_tt_consume_response;

    // Repetition checker request, response, and epoch state.
    logic [REPETITION_EPOCH_BITS-1:0] repetition_epoch;
    logic repetition_init_start;
    logic repetition_init_done;
    logic repetition_history_reset;
    logic repetition_history_write;
    ZobristKey repetition_history_key;
    logic repetition_line_write_valid;
    logic repetition_req_valid;
    ThreadID repetition_line_write_thread;
    ThreadID repetition_req_thread;
    PlyIndex repetition_line_write_ply;
    PlyIndex repetition_req_ply;
    PlyIndex repetition_req_start_ply;
    ZobristKey repetition_line_write_key;
    ZobristKey repetition_req_key;
    logic repetition_resp_valid;
    logic repetition_resp_is_draw;
    ThreadID repetition_resp_thread;
    logic [REPETITION_EPOCH_BITS-1:0] repetition_resp_epoch;
    logic [1:0] repetition_resp_count;

    // One saturating counter per thread; slot selection reuses the existing ply.
    NnueSlot nnue_cached_reverses[SEARCH_THREAD_COUNT];
    NnueSetupStep nnue_setup_step;
    Tile nnue_setup_new_tile;
    logic nnue_quiescent, nnue_draining;

    BoardPolicyResult board_result;
    ReturnPolicy return_decision;
    ReturnPolicy saved_return[SEARCH_THREAD_COUNT];
    NodePolicyResult tt_policy, eval_policy;
    ThreadID eval_tid, return_tid, terminal_tid;
    logic terminal_no_move;
    logic search_live, search_running;
    logic root_setup_advance, root_setup_complete;
    logic perft_push, perft_reverse;
    logic initialize_search;
    logic tt_rfp_eligible, tt_null_eligible, tt_history_required;
    IterationResult iteration;
    ThreadActions actions[SEARCH_THREAD_COUNT];
    ThreadAccepts accepts[SEARCH_THREAD_COUNT];
    EngineControllerResponse stopped_result;
    logic [7:0] stop_reason;
    logic allow_partial;
    logic reset_requested, core_rst_n;
    SearchStackEntry stack_parent;
    logic board_complete;
    logic stack_write;
    ThreadID stack_tid;
    PlyIndex stack_ply;
    SearchStackEntry stack_data;
    logic [SEARCH_THREAD_COUNT-1:0] done_mask;

    search_statistics #(
        .SEARCH_THREAD_COUNT(SEARCH_THREAD_COUNT),
        .ENABLE_SEARCH_STATS(ENABLE_SEARCH_STATS)
    ) statistics (
        .state, .active_pst_eval, .search_tt_lookup_inflight, .search_thread_phase,
        .move_overflow_sticky, .move_stat_noisy_count, .move_stat_quiet_count,
        .move_stat_destination_count, .move_stat_candidate_count, .move_stat_history_lookup_count,
        .move_stat_generation_cycles, .move_stat_bucket_count, .move_stat_bucket_high_water,
        .tt_lookup_resp_valid, .tt_lookup_resp, .tt_cache_access, .tt_cache_hit, .core_rst_n, .clk,
        .req_valid, .req, .debug_stat_address, .debug_stat_value
    );

    search_result_selector #(
        .SEARCH_THREAD_COUNT(SEARCH_THREAD_COUNT)
    ) result_selector (
        .active_req, .search_best_move, .search_ponder_move, .search_root_best_score,
        .search_root_has_completed_move, .search_root_best_exact, .search_nodes,
        .search_thread_target_depth, .search_completed_depth, .search_completed_best_move,
        .search_root_fallback_move, .search_completed_ponder_move, .search_completed_score,
        .search_thread_root_alpha, .search_thread_root_beta, .search_thread_aspiration_active,
        .search_thread_iteration_best_move, .search_thread_iteration_ponder_move,
        .search_thread_iteration_score, .search_thread_phase, .stopped_result, .stop_reason,
        .allow_partial
    );

    search_stack #(
        .SEARCH_THREAD_COUNT(SEARCH_THREAD_COUNT),
        .SEARCH_STACK_DEPTH(SEARCH_STACK_DEPTH)
    ) stack (
        .board_update_op, .board_update_thread_id, .board_update_ply, .stack_parent, .stack_write,
        .stack_tid, .stack_ply, .stack_data, .clk
    );

    search_iteration_controller #(
        .SEARCH_THREAD_COUNT(SEARCH_THREAD_COUNT),
        .ASPIRATION_STARTING_DELTA(ASPIRATION_STARTING_DELTA),
        .ASPIRATION_DELTA_MULTIPLIER_Q3(ASPIRATION_DELTA_MULTIPLIER_Q3),
        .SOFT_FACTOR_DEFAULT(SOFT_FACTOR_DEFAULT),
        .SOFT_FACTOR_MINIMUM(SOFT_FACTOR_MINIMUM),
        .SOFT_FACTOR_MAXIMUM(SOFT_FACTOR_MAXIMUM),
        .STABLE_DEPTH_THRESHOLD(STABLE_DEPTH_THRESHOLD),
        .SCORE_DROP_THRESHOLD(SCORE_DROP_THRESHOLD)
    ) iterations (
        .active_req, .search_thread_target_depth, .search_max_depth, .search_completed_depth,
        .search_thread_root_alpha, .search_thread_root_beta, .search_thread_aspiration_delta,
        .search_thread_aspiration_active, .search_thread_iteration_best_move,
        .search_thread_iteration_score, .search_thread_phase, .elapsed_ms, .search_next_depth_ms,
        .time_management_done, .previous_depth_best_move, .best_move_stable_depths,
        .previous_depth_score, .total_root_nodes, .current_best_move_root_nodes, .search_live,
        .iteration, .core_rst_n, .done_mask, .clk
    );

    search_master_fsm #(
        .SEARCH_THREAD_COUNT(SEARCH_THREAD_COUNT),
        .SEARCH_STACK_DEPTH(SEARCH_STACK_DEPTH),
        .SOFT_FACTOR_DEFAULT(SOFT_FACTOR_DEFAULT)
    ) master (
        .state, .active_req, .active_board, .active_board_in_check,
        .active_zobrist_key, .active_pst_eval, .active_piece_count, .new_setup_index,
        .search_nodes, .search_pending_move,
        .search_stack_top, .search_ply, .search_thread_target_depth, .search_max_depth,
        .search_completed_depth, .search_completed_best_move, .search_root_fallback_move,
        .search_completed_ponder_move, .search_completed_score, .search_thread_iteration_best_move,
        .search_thread_iteration_ponder_move, .search_thread_iteration_score, .search_thread_phase,
        .search_return_was_null, .search_pvs_research, .board_update_out,
        .board_update_zobrist_out, .board_update_pst_out, .board_update_piece_count_out,
        .board_update_mover_in_check, .board_update_side_in_check, .move_cmd_valid,
        .move_cmd_ready, .move_cmd_resp_valid, .move_cmd_resp_thread, .move_quiet_cmd_valid,
        .move_quiet_cmd_ready, .move_quiet_resp_valid, .move_quiet_resp_thread, .move_pop_valid,
        .move_pop_ready, .move_pop_resp_valid, .move_pop_resp_thread, .move_pop_resp_found,
        .move_init_busy, .nnue_roots_initialized, .kill_pending, .tt_clear, .tt_clear_busy,
        .tt_age, .timer_rst, .timer_run, .elapsed_ms, .search_base_ms, .search_next_depth_ms,
        .search_hard_ms, .time_management_cancel, .time_setup_start, .time_adaptive_start,
        .time_management_done, .allocated_base_ms, .allocated_next_depth_ms, .allocated_hard_ms,
        .pending_soft_factor, .pending_single_legal_move, .previous_depth_best_move,
        .best_move_stable_depths, .previous_depth_score, .total_root_nodes,
        .current_best_move_root_nodes, .repetition_epoch,
        .repetition_init_start, .repetition_init_done, .repetition_history_reset,
        .repetition_history_write, .repetition_history_key, .nnue_quiescent, .nnue_draining, .board_result, .saved_return, .search_live,
        .search_running, .root_setup_complete, .perft_push, .perft_reverse,
        .initialize_search, .iteration, .accepts, .stopped_result, .stop_reason, .allow_partial,
        .reset_requested, .core_rst_n, .board_complete, .clk, .rst_n, .req_valid, .req_ready, .req,
        .resp_valid, .resp_ready, .resp
    );

    search_nnue_controller #(
        .SEARCH_THREAD_COUNT(SEARCH_THREAD_COUNT)
    ) nnue_control (
        .state, .active_board, .search_board_tag_valid_pipe, .search_board, .search_pst_eval,
        .search_piece_count, .search_ply, .nnue_build_busy, .nnue_roots_initialized, .nnue_setup_copy_pending, .nnue_root_init_thread,
        .nnue_root_init_pos, .nnue_update_ready,
        .nnue_delta_update_valid, .nnue_delta_update_req,
        .nnue_update_done_valid, .nnue_update_done_thread, .nnue_update_done_ply, .nnue_result_valid, .nnue_result, .nnue_result_pst, .nnue_plan_pending, .nnue_plan_inflight, .nnue_plan, .nnue_delta_busy,
        .nnue_delta_thread, .kill_pending, .search_eval_issue_valid, .search_eval_issue_thread,
        .nnue_setup_step, .nnue_setup_new_tile, .nnue_quiescent, .nnue_draining, .board_result, .eval_tid, .search_running,
        .root_setup_advance, .root_setup_complete, .initialize_search, .reset_requested,
        .core_rst_n, .board_complete, .clk, .req_valid, .req
    );

    search_node_policy_pipeline #(
        .SEARCH_THREAD_COUNT(SEARCH_THREAD_COUNT),
        .NULL_MINIMUM_DEPTH(NULL_MINIMUM_DEPTH),
        .NULL_DEEP_DEPTH_THRESHOLD(NULL_DEEP_DEPTH_THRESHOLD),
        .NULL_SHALLOW_REDUCTION(NULL_SHALLOW_REDUCTION),
        .NULL_DEEP_REDUCTION(NULL_DEEP_REDUCTION),
        .RFP_BASE_MARGIN(RFP_BASE_MARGIN),
        .RFP_MARGIN_PER_DEPTH(RFP_MARGIN_PER_DEPTH),
        .RFP_MAXIMUM_DEPTH(RFP_MAXIMUM_DEPTH),
        .TT_VALIDATE_MINIMUM_DEPTH(TT_VALIDATE_MINIMUM_DEPTH),
        .TT_VALIDATE_BYPASS_HALFMOVES(TT_VALIDATE_BYPASS_HALFMOVES)
    ) node_policy (
        .search_repetition_seen_before, .search_tt_validation_passed, .search_tt_validation_forced,
        .search_tt_history_required, .search_board, .search_board_in_check, .search_stack_top,
        .search_ply, .search_terminal_no_move_mask, .search_eval_is_stand_pat, .search_eval_is_rfp,
        .search_eval_is_futility, .terminal_result_valid_pipe, .terminal_result_thread_pipe,
        .terminal_result_score_pipe, .nnue_result, .nnue_result_pst,
        .search_tt_consume_valid, .search_tt_lookup_issue_thread, .search_tt_consume_thread,
        .search_tt_consume_response, .tt_policy, .eval_policy, .eval_tid, .terminal_tid,
        .search_running, .tt_rfp_eligible, .tt_null_eligible, .tt_history_required, .core_rst_n,
        .clk
    );

    search_board_pipeline #(
        .SEARCH_THREAD_COUNT(SEARCH_THREAD_COUNT),
        .SEARCH_STACK_DEPTH(SEARCH_STACK_DEPTH),
        .LMR_A_Q8(LMR_A_Q8),
        .LMR_B_Q8(LMR_B_Q8),
        .LMR_MINIMUM_DEPTH(LMR_MINIMUM_DEPTH),
        .LMR_MINIMUM_MOVE_NUMBER(LMR_MINIMUM_MOVE_NUMBER),
        .NULL_MINIMUM_DEPTH(NULL_MINIMUM_DEPTH),
        .NULL_DEEP_DEPTH_THRESHOLD(NULL_DEEP_DEPTH_THRESHOLD),
        .NULL_SHALLOW_REDUCTION(NULL_SHALLOW_REDUCTION),
        .NULL_DEEP_REDUCTION(NULL_DEEP_REDUCTION),
        .FUTILITY_BASE_MARGIN(FUTILITY_BASE_MARGIN),
        .FUTILITY_MARGIN_PER_DEPTH(FUTILITY_MARGIN_PER_DEPTH),
        .FUTILITY_MAXIMUM_DEPTH(FUTILITY_MAXIMUM_DEPTH),
        .QDELTA_MARGIN(QDELTA_MARGIN)
    ) board_lane (
        .state, .active_req, .search_tt_validation_pending, .search_board_tag_valid_pipe,
        .search_pending_move, .search_pending_move_bucket, .search_board, .search_board_in_check,
        .search_stack_top, .search_ply, .search_return_score, .search_pvs_research,
        .board_update_op, .board_update_in, .board_update_zobrist_in, .board_update_pst_in,
        .board_update_piece_count_in, .board_update_move, .board_update_set_data,
        .board_update_thread_id, .board_update_ply, .board_update_out, .board_update_zobrist_out,
        .board_update_pst_out, .board_update_piece_count_out, .board_update_mover_in_check,
        .board_update_side_in_check, .search_board_issue_valid, .search_board_issue_thread,
        .repetition_line_write_valid, .repetition_req_valid, .repetition_line_write_thread,
        .repetition_req_thread, .repetition_line_write_ply, .repetition_req_ply,
        .repetition_req_start_ply, .repetition_line_write_key, .repetition_req_key,
        .nnue_cached_reverses, .board_result, .return_decision, .search_running, .perft_push,
        .perft_reverse, .core_rst_n, .stack_parent, .board_complete, .stack_write, .stack_tid,
        .stack_ply, .stack_data, .clk
    );

    search_scheduler #(
        .SEARCH_THREAD_COUNT(SEARCH_THREAD_COUNT)
    ) scheduler (
        .state, .active_req, .active_board, .active_zobrist_key, .active_pst_eval,
        .active_piece_count, .new_setup_index, .actions,
        .search_tt_response, .search_pending_move, .search_board, .search_board_in_check,
        .search_zobrist_key, .search_pst_eval, .search_piece_count, .search_stack_top, .search_ply,
        .search_terminal_no_move_mask, .search_thread_phase, .search_return_score,
        .board_update_op, .board_update_in,
        .board_update_zobrist_in, .board_update_pst_in, .board_update_piece_count_in,
        .board_update_move, .board_update_set_data, .board_update_thread_id, .board_update_ply,
        .move_cmd_valid, .move_cmd_ready, .move_cmd, .move_cmd_thread, .move_cmd_ply,
        .move_cmd_board, .move_cmd_in_check, .move_cmd_suppress_valid, .move_cmd_suppress_move,
        .move_cmd_resp_valid, .move_cmd_resp_thread, .move_cmd_resp_direct_valid,
        .move_cmd_resp_direct_move, .move_quiet_cmd_valid, .move_quiet_cmd_ready,
        .move_quiet_cmd_thread, .move_quiet_cmd_ply, .move_quiet_cmd_board,
        .move_quiet_cmd_in_check, .move_quiet_cmd_suppress_valid, .move_quiet_cmd_suppress_move,
        .move_pop_valid, .move_pop_ready, .move_pop_resp_valid,
        .move_pop_resp_thread, .move_pop_resp_found, .move_pop_resp_move,
        .move_pop_resp_bucket, .move_pop_valid_vec, .move_pop_ready_vec, .move_node_init_valid,
        .move_node_init_ply, .search_node_init_pending, .move_bad_noisy_enable,
        .move_pop_ply_vec, .move_pop_resp_ply_vec, .move_pop_resp_valid_vec,
        .move_pop_resp_ready_vec, .move_pop_resp_found_vec, .move_pop_resp_pending_vec,
        .move_pop_resp_move_vec, .move_pop_resp_bucket_vec,
        .move_history_update_valid, .move_history_update_thread, .move_history_update_color,
        .move_history_update_from, .move_history_update_to, .move_history_update_depth,
        .move_history_update_failed0, .move_history_update_failed1, .move_history_update_failed2,
        .move_history_update_failed_count, .history_update_pending, .history_update_pending_color,
        .history_update_pending_from, .history_update_pending_to, .history_update_pending_depth,
        .history_update_pending_failed0, .history_update_pending_failed1,
        .history_update_pending_failed2, .history_update_pending_failed_count, .nnue_build_busy,
        .nnue_state_valid, .tt_store_bank_valid, .tt_store_bank, .tt_lookup_req_valid, .tt_lookup_req_ready, .tt_lookup_req, .tt_lookup_resp_valid,
        .tt_lookup_resp, .tt_store_req_valid, .tt_store_req_ready, .tt_store_req, .tt_age,
        .search_board_issue_valid, .search_eval_issue_valid, .search_tt_consume_valid, .search_board_issue_is_null, .search_board_issue_thread, .search_eval_issue_thread, .search_tt_lookup_issue_thread, .search_tt_consume_thread, .search_tt_consume_response, .return_tid, .terminal_tid, .terminal_no_move, .search_live, .search_running, .accepts,
        .core_rst_n, .clk, .req_valid, .req
    );

    genvar t;
    generate
    for (t = 0; t < SEARCH_THREAD_COUNT; t++) begin : gen_thread
        // Decode requested work from registered state before shared arbitration.
        search_thread_actions #(
            .THREAD_ID(t), .SEARCH_STACK_DEPTH(SEARCH_STACK_DEPTH)
        ) decode (
            .phase(search_thread_phase[t]), .node(search_stack_top[t]), .ply(search_ply[t]),
            .halfmove_clock(search_board[t].halfmove_clock), .in_check(search_board_in_check[t]),
            .completed_best_move(search_completed_best_move),
            .board_inflight(search_board_inflight[t]), .move_inflight(search_move_inflight[t]),
            .generation_inflight(search_generation_inflight[t]), .generation_ply(search_generation_ply[t]),
            .tt_lookup_inflight(search_tt_lookup_inflight[t]),
            .tt_response_pending(search_tt_response_pending[t]),
            .tt_validation_pending(search_tt_validation_pending[t]),
            .return_valid(search_return_valid[t]), .futility_eval_pending(search_futility_eval_pending[t]),
            .node_init_done(search_node_init_done[t]), .actions(actions[t])
        );

        search_thread #(
            .ASPIRATION_STARTING_DELTA(ASPIRATION_STARTING_DELTA),
            .THREAD_ID(t)
        ) context_regs (
            .state, .active_req, .active_board, .active_board_in_check, .active_zobrist_key,
            .active_pst_eval, .active_piece_count, .search_best_move(search_best_move[t]),
            .search_ponder_move(search_ponder_move[t]),
            .search_root_best_score(search_root_best_score[t]),
            .search_root_has_completed_move(search_root_has_completed_move[t]),
            .search_root_best_exact(search_root_best_exact[t]),
            .search_thread_nodes(search_thread_nodes[t]),
            .search_board_inflight(search_board_inflight[t]),
            .search_move_inflight(search_move_inflight[t]),
            .search_generation_inflight(search_generation_inflight[t]),
            .search_generation_ply(search_generation_ply[t]),
            .search_tt_lookup_inflight(search_tt_lookup_inflight[t]),
            .search_tt_response_pending(search_tt_response_pending[t]),
            .search_repetition_pending(search_repetition_pending[t]),
            .search_repetition_done(search_repetition_done[t]),
            .search_repetition_draw(search_repetition_draw[t]),
            .search_repetition_seen_before(search_repetition_seen_before[t]),
            .search_tt_validation_pending(search_tt_validation_pending[t]),
            .search_tt_validation_passed(search_tt_validation_passed[t]),
            .search_tt_validation_forced(search_tt_validation_forced[t]),
            .search_tt_history_required(search_tt_history_required[t]),
            .search_tt_response(search_tt_response[t]), .search_pending_move(search_pending_move[t]),
            .search_pending_move_bucket(search_pending_move_bucket[t]), .search_board(search_board[t]),
            .search_board_in_check(search_board_in_check[t]),
            .search_zobrist_key(search_zobrist_key[t]), .search_pst_eval(search_pst_eval[t]),
            .search_piece_count(search_piece_count[t]), .search_stack_top(search_stack_top[t]),
            .search_return_move(search_return_move[t]),
            .search_return_ponder_move(search_return_ponder_move[t]), .search_ply(search_ply[t]),
            .search_thread_target_depth(search_thread_target_depth[t]),
            .search_thread_root_alpha(search_thread_root_alpha[t]),
            .search_thread_root_beta(search_thread_root_beta[t]),
            .search_thread_aspiration_delta(search_thread_aspiration_delta[t]),
            .search_thread_aspiration_active(search_thread_aspiration_active[t]),
            .search_thread_iteration_best_move(search_thread_iteration_best_move[t]),
            .search_thread_iteration_ponder_move(search_thread_iteration_ponder_move[t]),
            .search_thread_iteration_score(search_thread_iteration_score[t]),
            .search_thread_completed_depth(search_thread_completed_depth[t]),
            .search_thread_completed_best_move(search_thread_completed_best_move[t]),
            .search_thread_phase(search_thread_phase[t]), .search_return_score(search_return_score[t]),
            .search_return_valid(search_return_valid[t]),
            .search_return_was_scout(search_return_was_scout[t]),
            .search_return_was_reduced(search_return_was_reduced[t]),
            .search_return_was_null(search_return_was_null[t]),
            .search_pvs_research(search_pvs_research[t]),
            .search_eval_is_stand_pat(search_eval_is_stand_pat[t]),
            .search_eval_is_rfp(search_eval_is_rfp[t]),
            .search_eval_is_futility(search_eval_is_futility[t]),
            .search_futility_eval_pending(search_futility_eval_pending[t]),
            .terminal_result_valid_pipe, .terminal_result_thread_pipe, .terminal_result_score_pipe,
            .board_update_out, .board_update_zobrist_out, .board_update_pst_out,
            .board_update_piece_count_out, .board_update_side_in_check, .move_cmd,
            .move_cmd_suppress_move, .move_cmd_resp_valid, .move_cmd_resp_thread, .move_cmd_resp_ply,
            .move_cmd_resp_direct_valid, .move_cmd_resp_direct_move, .move_quiet_resp_valid,
            .move_quiet_resp_thread, .move_quiet_resp_ply, .move_pop_resp_valid, .move_pop_resp_thread,
            .move_pop_resp_found, .move_pop_resp_move, .move_pop_resp_bucket,
            .move_node_init_valid(move_node_init_valid[t]),
            .move_node_init_ready(move_node_init_ready[t]),
            .search_node_init_request(actions[t].init_node),
            .search_node_init_pending(search_node_init_pending[t]),
            .search_node_init_done(search_node_init_done[t]), .move_history_update_valid,
            .move_history_update_ready, .move_history_update_thread,
            .history_update_pending(history_update_pending[t]),
            .history_update_pending_color(history_update_pending_color[t]),
            .history_update_pending_from(history_update_pending_from[t]),
            .history_update_pending_to(history_update_pending_to[t]),
            .history_update_pending_depth(history_update_pending_depth[t]),
            .history_update_pending_failed0(history_update_pending_failed0[t]),
            .history_update_pending_failed1(history_update_pending_failed1[t]),
            .history_update_pending_failed2(history_update_pending_failed2[t]),
            .history_update_pending_failed_count(history_update_pending_failed_count[t]),
            .nnue_roots_initialized, .nnue_setup_copy_pending, .nnue_root_init_thread,
            .nnue_root_init_pos, .nnue_update_ready, .nnue_delta_update_valid, .nnue_delta_update_req,
            .nnue_update_done_valid, .nnue_update_done_thread, .nnue_update_done_ply,
            .nnue_result_valid, .nnue_state_valid(nnue_state_valid[t]),
            .nnue_plan_pending(nnue_plan_pending[t]), .nnue_plan_inflight(nnue_plan_inflight[t]),
            .nnue_plan(nnue_plan[t]), .nnue_delta_busy, .nnue_delta_thread, .kill_pending,
            .tt_lookup_resp_valid, .tt_lookup_resp, .search_board_issue_is_null, .repetition_epoch,
            .repetition_resp_valid, .repetition_resp_is_draw, .repetition_resp_thread,
            .repetition_resp_epoch, .repetition_resp_count,
            .nnue_cached_reverses(nnue_cached_reverses[t]), .nnue_setup_step, .nnue_setup_new_tile,
            .nnue_quiescent, .board_result, .return_decision, .saved_return(saved_return[t]),
            .tt_policy, .eval_policy, .eval_tid, .terminal_no_move, .search_live, .search_running,
            .root_setup_advance, .perft_push, .perft_reverse, .initialize_search, .tt_rfp_eligible,
            .tt_null_eligible, .tt_history_required, .iteration, .accepts(accepts[t]),
            .reset_requested, .core_rst_n, .board_complete, .clk, .req_valid, .req_ready, .req
        );
        assign done_mask[t] = search_thread_phase[t] == SEARCH_PHASE_DONE
            || search_thread_phase[t] == SEARCH_PHASE_TIME_CHECK;
    end
    endgenerate

    repetition_checker #(
        .SEARCH_THREAD_COUNT(SEARCH_THREAD_COUNT), .SEARCH_STACK_DEPTH(SEARCH_STACK_DEPTH),
        .ACTIVE_HISTORY_DEPTH(ACTIVE_REPETITION_DEPTH), .EPOCH_BITS(REPETITION_EPOCH_BITS)
    ) repetition_checker_inst (
        .clk(clk), .rst_n(core_rst_n), .flush(state == CTRL_FLUSH_RESPOND),
        .active_history_reset(repetition_history_reset), .active_history_write(repetition_history_write),
        .active_history_key(repetition_history_key), .init_start(repetition_init_start),
        .init_done(repetition_init_done),
        .line_write_valid(repetition_line_write_valid), .line_write_thread(repetition_line_write_thread),
        .line_write_ply(repetition_line_write_ply), .line_write_key(repetition_line_write_key),
        .req_valid(repetition_req_valid), .req_thread(repetition_req_thread), .req_ply(repetition_req_ply),
        .req_start_ply(repetition_req_start_ply), .req_epoch(repetition_epoch), .req_key(repetition_req_key),
        .resp_valid(repetition_resp_valid), .resp_thread(repetition_resp_thread),
        .resp_epoch(repetition_resp_epoch),
        .resp_previous_count(repetition_resp_count),
        .resp_is_draw(repetition_resp_is_draw)
    );

    move_generator #(
        .THREAD_COUNT(SEARCH_THREAD_COUNT),
        .SEARCH_STACK_DEPTH(SEARCH_STACK_DEPTH),
        .MOVE_MEMORY_ENTRIES(MOVE_MEMORY_ENTRIES),
        .MOVE_BUCKET_0_RATIO(MOVE_BUCKET_0_RATIO),
        .MOVE_BUCKET_1_RATIO(MOVE_BUCKET_1_RATIO),
        .MOVE_BUCKET_2_RATIO(MOVE_BUCKET_2_RATIO),
        .MOVE_BUCKET_3_RATIO(MOVE_BUCKET_3_RATIO),
        .MOVE_BUCKET_4_RATIO(MOVE_BUCKET_4_RATIO),
        .MOVE_BUCKET_5_RATIO(MOVE_BUCKET_5_RATIO),
        .MOVE_BUCKET_6_RATIO(MOVE_BUCKET_6_RATIO),
        .MOVE_BUCKET_7_RATIO(MOVE_BUCKET_7_RATIO),
        .HISTORY_ENTRY_COUNT(HISTORY_ENTRY_COUNT),
        .HISTORY_ENTRY_BITS(HISTORY_ENTRY_BITS),
        .HISTORY_DEFAULT_SCORE(HISTORY_DEFAULT_SCORE),
        .HISTORY_REWARD_PER_DEPTH(HISTORY_REWARD_PER_DEPTH),
        .HISTORY_MAXIMUM_REWARD(HISTORY_MAXIMUM_REWARD),
        .HISTORY_MALUS_DIVISOR(HISTORY_MALUS_DIVISOR),
        .QUIET_THRESHOLD_1(QUIET_THRESHOLD_1),
        .QUIET_THRESHOLD_2(QUIET_THRESHOLD_2),
        .QUIET_THRESHOLD_3(QUIET_THRESHOLD_3),
        .CASTLING_HISTORY_BONUS(CASTLING_HISTORY_BONUS),
        .EXCLUSIVE_THREAD_ISSUE(1'b1),
        .ENABLE_STATS(ENABLE_SEARCH_STATS)
    ) move_generator (
        .clk(clk),
        .rst_n(core_rst_n),
        .clear(state == CTRL_NEW_CLEAR_START),
        .flush((req_valid && req.operation == ENGINE_CTRL_KILL && state != CTRL_IDLE)
            || state == CTRL_NEW_CLEAR_START || state == CTRL_FLUSH_RESPOND),
        .init_busy(move_init_busy),
        .noisy_cmd_valid(move_cmd_valid), .noisy_cmd_ready(move_cmd_ready),
        .noisy_cmd(move_cmd),
        .noisy_cmd_thread(move_cmd_thread), .noisy_cmd_ply(move_cmd_ply),
        .noisy_cmd_board(move_cmd_board),
        .noisy_cmd_in_check(move_cmd_in_check),
        .noisy_cmd_suppress_valid(move_cmd_suppress_valid),
        .noisy_cmd_suppress_move(move_cmd_suppress_move),
        .noisy_resp_valid(move_cmd_resp_valid), .noisy_resp_thread(move_cmd_resp_thread),
        .noisy_resp_ply(move_cmd_resp_ply),
        .noisy_resp_direct_valid(move_cmd_resp_direct_valid),
        .noisy_resp_direct_move(move_cmd_resp_direct_move),
        .quiet_cmd_valid(move_quiet_cmd_valid), .quiet_cmd_ready(move_quiet_cmd_ready),
        .quiet_cmd_thread(move_quiet_cmd_thread), .quiet_cmd_ply(move_quiet_cmd_ply),
        .quiet_cmd_board(move_quiet_cmd_board),
        .quiet_cmd_in_check(move_quiet_cmd_in_check),
        .quiet_cmd_suppress_valid(move_quiet_cmd_suppress_valid),
        .quiet_cmd_suppress_move(move_quiet_cmd_suppress_move),
        .quiet_resp_valid(move_quiet_resp_valid),
        .quiet_resp_thread(move_quiet_resp_thread), .quiet_resp_ply(move_quiet_resp_ply),
        .pop_valid(move_pop_valid_vec), .pop_ready(move_pop_ready_vec),
        .pop_ply(move_pop_ply_vec),
        .node_init_valid(move_node_init_valid), .node_init_ready(move_node_init_ready),
        .node_init_ply(move_node_init_ply),
        .bad_noisy_enable(move_bad_noisy_enable),
        .pop_resp_pending(move_pop_resp_pending_vec),
        .pop_resp_valid(move_pop_resp_valid_vec), .pop_resp_ready(move_pop_resp_ready_vec),
        .pop_resp_ply(move_pop_resp_ply_vec), .pop_resp_found(move_pop_resp_found_vec),
        .pop_resp_move(move_pop_resp_move_vec), .pop_resp_bucket(move_pop_resp_bucket_vec),
        .history_update_valid(move_history_update_valid), .history_update_ready(move_history_update_ready),
        .history_update_thread(move_history_update_thread),
        .history_update_color(move_history_update_color), .history_update_from(move_history_update_from),
        .history_update_to(move_history_update_to), .history_update_depth(move_history_update_depth),
        .history_update_failed0(move_history_update_failed0),
        .history_update_failed1(move_history_update_failed1),
        .history_update_failed2(move_history_update_failed2),
        .history_update_failed_count(move_history_update_failed_count),
        .overflow_sticky(move_overflow_sticky),
        .stat_noisy_count(move_stat_noisy_count), .stat_quiet_count(move_stat_quiet_count),
        .stat_destination_count(move_stat_destination_count), .stat_candidate_count(move_stat_candidate_count),
        .stat_history_lookup_count(move_stat_history_lookup_count),
        .stat_generation_cycles(move_stat_generation_cycles),
        .stat_bucket_count(move_stat_bucket_count), .stat_bucket_high_water(move_stat_bucket_high_water)
    );

    // TT transport resets with its external memory domain; NNUE draining
    // delays only controller ownership and position-dependent pipelines.
    tt_external_load_store #(
        .CACHE_INDEX_BITS(TT_CACHE_INDEX_BITS),
        .STORE_FIFO_DEPTH(TT_STORE_FIFO_DEPTH),
        .OUTSTANDING_DEPTH(TT_OUTSTANDING_DEPTH),
        .RESPONSE_FIFO_DEPTH(TT_RESPONSE_FIFO_DEPTH),
        .WRITEBACK_FIFO_DEPTH(TT_WRITEBACK_FIFO_DEPTH),
        .ENTRY_COUNT(TT_ENTRY_COUNT),
        .TAG_BITS(TT_TAG_BITS),
        .STALE_DEPTH_TOLERANCE(TT_STALE_DEPTH_TOLERANCE)
    ) tt_frontend (
        .clk(clk), .rst_n(rst_n), .memory_clk(tt_memory_clk), .memory_rst_n(tt_memory_rst_n), .memory_ready(tt_memory_ready), .memory_error(tt_memory_error),
        .clear(tt_clear), .clear_busy(tt_clear_busy),
        .store_bank_valid(tt_store_bank_valid), .store_bank(tt_store_bank),
        .lookup_req_valid(tt_lookup_req_valid), .lookup_req_ready(tt_lookup_req_ready),
        .lookup_req(tt_lookup_req), .lookup_resp_valid(tt_lookup_resp_valid), .lookup_resp(tt_lookup_resp),
        .cache_access(tt_cache_access), .cache_hit(tt_cache_hit),
        .cache_store_access(tt_cache_store_access), .cache_store_hit(tt_cache_store_hit),
        .store_req_valid(tt_store_req_valid), .store_req_ready(tt_store_req_ready), .store_req(tt_store_req),
        .mem_req_valid(tt_mem_req_valid), .mem_req_ready(tt_mem_req_ready),
        .mem_req_write(tt_mem_req_write),
        .mem_req_address(tt_mem_req_address),
        .mem_req_length(tt_mem_req_length),
        .mem_write_valid(tt_mem_write_valid), .mem_write_ready(tt_mem_write_ready),
        .mem_write_data(tt_mem_write_data), .mem_write_last(tt_mem_write_last),
        .mem_read_valid(tt_mem_read_valid), .mem_read_ready(tt_mem_read_ready),
        .mem_read_data(tt_mem_read_data), .mem_read_last(tt_mem_read_last),
        .mem_done_valid(tt_mem_done_valid),
        .mem_done_ready(tt_mem_done_ready),
        .mem_done_error(tt_mem_done_error)
    );

    // Elapsed time can continue advancing while budget arithmetic runs or is canceled.
    timer #(
        .CLOCK_FREQ(CLOCK_FREQ)
    ) elapsed_timer (
        .clk(clk),
        .rst(timer_rst),
        .run(timer_run),
        .time_ms(elapsed_ms)
    );

    // The master sequences all budget requests and samples the results on done.
    search_time_allocator #(
        .MOVES_TO_GO_BUFFER(MOVES_TO_GO_BUFFER),
        .DEFAULT_MOVES_DIVISOR(DEFAULT_MOVES_DIVISOR),
        .INCREMENT_NUMERATOR(INCREMENT_NUMERATOR),
        .INCREMENT_DENOMINATOR(INCREMENT_DENOMINATOR),
        .HARD_BASE_MULTIPLIER(HARD_BASE_MULTIPLIER),
        .HARD_TIME_NUMERATOR(HARD_TIME_NUMERATOR),
        .HARD_TIME_DENOMINATOR(HARD_TIME_DENOMINATOR),
        .SOFT_FACTOR_DEFAULT(SOFT_FACTOR_DEFAULT),
        .NEXT_DEPTH_NUMERATOR(NEXT_DEPTH_NUMERATOR),
        .NEXT_DEPTH_DENOMINATOR(NEXT_DEPTH_DENOMINATOR),
        .SINGLE_LEGAL_MOVE_MS(SINGLE_LEGAL_MOVE_MS)
    ) time_allocator (
        .clk(clk),
        .rst_n(core_rst_n),
        .cancel(time_management_cancel),
        .setup_start(time_setup_start),
        .setup_fixed_time(active_req.operation == ENGINE_CTRL_SEARCH_FIXED_TIME),
        .setup_clock_time(active_req.operation == ENGINE_CTRL_SEARCH_ON_CLOCK),
        .time_limit(active_req.time_limit),
        .move_overhead(active_req.move_overhead),
        .remaining_time(active_req.remaining_time),
        .clock_increment(active_req.increment),
        .moves_to_go(active_req.moves_to_go),
        .adaptive_start(time_adaptive_start),
        .adaptive_base_ms(search_base_ms),
        .adaptive_hard_ms(search_hard_ms),
        .adaptive_factor(pending_soft_factor),
        .adaptive_single_legal_move(pending_single_legal_move),
        .done(time_management_done),
        .base_ms(allocated_base_ms),
        .next_depth_ms(allocated_next_depth_ms),
        .hard_ms(allocated_hard_ms)
    );

`ifndef SYNTHESIS
    // Simulation monitors sample the previous cycle's accepted outputs.
    always_ff @(posedge clk) begin
        search_board_result_valid <= board_complete;
        search_board_result_thread_id <= board_result.tid;
        search_move_result_valid <= search_running && (move_pop_resp_valid
            || (move_cmd_resp_valid && !search_generation_inflight[move_cmd_resp_thread]));
        search_move_result_thread_id <= move_pop_resp_valid ? move_pop_resp_thread : move_cmd_resp_thread;
        search_eval_result_valid <= search_running && nnue_result_valid;
        search_eval_result_thread_id <= eval_tid;
    end

    always_comb begin
        search_active_thread_count = '0;
        for (int i = 0; i < SEARCH_THREAD_COUNT; i++) begin
            if (search_thread_phase[i] != SEARCH_PHASE_DONE)
                search_active_thread_count += ThreadCount'(1);
        end
    end
`endif

`ifdef FPGA_CHESS_PROFILE
    // Semantic events for the external cycle profiler.
    always_ff @(posedge clk) begin
        profile_terminal_event <= search_running && terminal_no_move;
        profile_terminal_kind <= actions[terminal_tid].qsearch ? 2'd1
            : search_stack_top[terminal_tid].has_legal ? 2'd0
            : search_board_in_check[terminal_tid] ? 2'd2 : 2'd3;
        profile_rfp_cutoff_event <= search_running && nnue_result_valid
            && search_eval_is_rfp[eval_tid] && eval_policy.cutoff;
        profile_futility_prune_event <= board_complete && board_result.action == BOARD_PRUNE;
        profile_qdelta_prune_event <= board_complete && board_result.action == BOARD_QDELTA;
        profile_beta_cutoff_event <= search_running && accepts[return_tid].fold
            && !search_return_was_null[return_tid] && !saved_return[return_tid].research
            && saved_return[return_tid].cutoff;
        profile_beta_cutoff_thread <= return_tid;
        profile_beta_cutoff_ply <= search_ply[return_tid];
        profile_beta_cutoff_rank <= search_stack_top[return_tid].legal_move_count;
        profile_beta_cutoff_move <= search_return_move[return_tid];
    end
`endif
endmodule : search
