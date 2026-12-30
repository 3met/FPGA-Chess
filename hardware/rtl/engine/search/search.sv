// By Emet Behrendt

import chess_defs::*;
import engine_types::*;
import board_defs::*;
import engine_defs::*;
import search_defs::*;
import thread_defs::*;
import move_generation_defs::*;
import nnue_defs::*;
import tt_defs::*;

module search #(
    parameter int CLOCK_FREQ = 100_000_000
) (
    input logic clk,
    input logic rst_n,

    // Controller request
    input logic req_valid,
    output logic req_ready,
    input EngineControllerRequest req,

    // Controller response
    output logic resp_valid,
    input logic resp_ready,
    output EngineControllerResponse resp,

    // Debug statistics
    input logic [7:0] debug_stat_address,
    output logic [39:0] debug_stat_value,

    // TT memory clock, reset and status
    input logic tt_memory_clk,
    input logic tt_memory_rst_n,
    input logic tt_memory_ready,
    input logic tt_memory_error,

    // TT memory request
    output logic tt_mem_req_valid,
    input logic tt_mem_req_ready,
    output logic tt_mem_req_write,
    output TTWordAddress tt_mem_req_address,
    output TTBurstLength tt_mem_req_length,

    // TT write data
    output logic tt_mem_write_valid,
    input logic tt_mem_write_ready,
    output logic [15:0] tt_mem_write_data,
    output logic tt_mem_write_last,

    // TT read data
    input logic tt_mem_read_valid,
    output logic tt_mem_read_ready,
    input logic [15:0] tt_mem_read_data,
    input logic tt_mem_read_last,

    // TT completion
    input logic tt_mem_done_valid,
    output logic tt_mem_done_ready,
    input logic tt_mem_done_error
);

    import engine_config::THREAD_COUNT;
    import engine_config::STACK_DEPTH;

`ifndef SYNTHESIS
    initial begin
        if (BOARD_UPDATE_PIPELINE_STAGE_CNT != 3)
            $fatal(1, "board policy and parent read require three board stages");
        if (search_config::FUTILITY_MAXIMUM_DEPTH >= STACK_DEPTH)
            $fatal(1, "futility depth must fit the instantiated search stack");
    end
`endif

    typedef logic [$clog2(THREAD_COUNT + 1)-1:0] ThreadCount;
    typedef logic [THREAD_COUNT-1:0] SearchThreadMask;
    // Controller-level request, response, and active-position state.
    SearchControllerState state;
    EngineControllerRequest active_req;

    FullBoard active_board;
    logic active_board_in_check;
    ZobristKey active_zobrist_key;
    PstEvalPair active_pst_eval;
    PieceCount active_piece_count;
    logic [6:0] new_setup_index;

    // Live registers feed the scheduler directly. Board and stack views are wiring only.
    ThreadSearchState thread_ctrl[THREAD_COUNT];
    ThreadWorkingData thread_data[THREAD_COUNT];
    HistoryUpdate thread_history[THREAD_COUNT];

`ifndef SYNTHESIS
    ThreadID search_board_result_thread_id;
    ThreadID search_eval_result_thread_id;
    logic search_board_result_valid;
    logic search_eval_result_valid;
`endif

    FullBoard search_board[0:THREAD_COUNT-1];
    SearchStackEntry search_stack_top[0:THREAD_COUNT-1];

    // Iteration and statistics observe individual fields across threads.
    SearchDepth search_thread_target_depth[0:THREAD_COUNT-1];
    SearchDepth search_max_depth;
    Move search_completed_best_move;
    EvalScore search_thread_root_alpha[0:THREAD_COUNT-1];
    EvalScore search_thread_root_beta[0:THREAD_COUNT-1];
    AspirationDelta search_thread_aspiration_delta[0:THREAD_COUNT-1];
    logic search_thread_aspiration_active[0:THREAD_COUNT-1];
    SearchThreadState search_thread_state[0:THREAD_COUNT-1];
    ThreadCount search_active_thread_count;
    EvalScore search_return_score[0:THREAD_COUNT-1];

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

    // Selected operands for the independent policy events and board stages.
    TTPolicyContext tt_issue_ctx, tt_arrival_ctx, tt_consume_ctx;
    logic tt_consume_valid;
    ThreadID tt_consume_tid;
    TTLookupResponse tt_consume_resp;
    EvalPolicyContext eval_ctx;
    logic terminal_no_move;
    ThreadID terminal_req_tid;
    TerminalPolicyContext terminal_req_ctx;
    logic terminal_resp_valid;
    ThreadID terminal_resp_tid;
    EvalScore terminal_resp_score;

    ThreadID search_board_tag_pipe[0:BOARD_UPDATE_PIPELINE_STAGE_CNT-1];
    BoardDepthContext depth_ctx;
    BoardWindowContext window_ctx;
    BoardCommitContext commit_ctx;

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
    // Evaluate a completed board once, then retain its check status with the
    // board context that accepts it instead of scanning during move dispatch.
    logic board_update_side_in_check;

    // Ordering move validation can run alongside either generator.
    logic move_flush;
    logic validation_req_valid, validation_req_ready;
    ThreadID validation_req_tid;
    PlyIndex validation_req_ply;
    FullBoard validation_req_board;
    Move validation_req_move;
    logic validation_resp_valid, validation_resp_pseudo_legal;
    ThreadID validation_resp_tid;
    PlyIndex validation_resp_ply;
    Move validation_resp_move;

    // Shared variable-latency move-generation and bucket-store interfaces.
    logic move_noisy_cmd_valid;
    logic move_noisy_cmd_ready;
    ThreadID move_noisy_cmd_thread;
    PlyIndex move_noisy_cmd_ply;
    FullBoard move_noisy_cmd_board;
    logic move_noisy_cmd_in_check;
    logic move_noisy_cmd_suppress_valid;
    Move move_noisy_cmd_suppress_move;
    logic move_noisy_resp_valid;
    ThreadID move_noisy_resp_thread;
    PlyIndex move_noisy_resp_ply;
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
    logic move_pop_resp_valid;
    ThreadID move_pop_resp_thread;
    logic move_pop_resp_found;
    Move move_pop_resp_move;
    MoveBucketIndex move_pop_resp_bucket;
    logic move_pop_valid_vec[THREAD_COUNT], move_pop_ready_vec[THREAD_COUNT];
    logic move_node_init_valid[THREAD_COUNT];
    logic move_node_init_ready[THREAD_COUNT];
    PlyIndex move_node_init_ply[THREAD_COUNT];
    PlyIndex move_pop_ply_vec[THREAD_COUNT];
    logic move_pop_resp_valid_vec[THREAD_COUNT], move_pop_resp_ready_vec[THREAD_COUNT];
    logic move_pop_resp_found_vec[THREAD_COUNT];
    logic move_pop_resp_pending_vec[THREAD_COUNT];
    Move move_pop_resp_move_vec[THREAD_COUNT];
    MoveBucketIndex move_pop_resp_bucket_vec[THREAD_COUNT];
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

    logic nnue_update_req_valid, nnue_update_req_ready;
    ThreadID nnue_update_req_tid;
    SearchNnuePlan nnue_update_req;
    logic nnue_update_resp_valid;
    ThreadID nnue_update_resp_tid;

    logic nnue_eval_req_valid, nnue_eval_req_ready;
    NnueEvalRequest nnue_eval_req;
    logic nnue_eval_resp_valid;
    ThreadID nnue_eval_resp_tid;
    EvalScore nnue_eval_resp_score;

    // Declare reset and cancellation before the first clocked process.
    // Shared transposition-table frontend request and result signals.
    logic tt_clear_start;
    logic tt_clear_busy;
    logic tt_store_bank_valid, tt_store_bank;
    logic tt_lookup_req_valid;
    logic tt_lookup_req_ready;
    TTLookupRequest tt_lookup_req;
    logic tt_lookup_resp_valid;
    TTLookupResponse tt_lookup_resp;
    logic tt_cache_access;
    logic tt_cache_hit;
    logic tt_store_req_valid;
    logic tt_store_req_ready;
    TTStoreRequest tt_store_req;
    TTAge tt_age;

    // Operation timer and scheduler-selected pipeline issues.
    logic soft_limit_reached;
    logic time_management_done;
    logic search_board_issue_valid;
    logic search_board_issue_is_null;

    // Repetition history, search line and tagged lookups.
    logic repetition_history_reset;
    logic repetition_history_append;
    ZobristKey repetition_history_key;
    logic repetition_init_start;
    logic repetition_init_done;

    // Speculative validation probes the same child without writing the line.
    logic repetition_line_write_valid, repetition_req_valid;
    ThreadID repetition_tid;
    PlyIndex repetition_ply;
    PlyIndex repetition_req_start_ply;
    logic [REPETITION_EPOCH_BITS-1:0] repetition_epoch;
    ZobristKey repetition_key;

    logic repetition_resp_valid;
    ThreadID repetition_resp_tid;
    logic [REPETITION_EPOCH_BITS-1:0] repetition_resp_epoch;
    logic [1:0] repetition_resp_previous_count;
    logic repetition_resp_is_draw;

    BoardPolicyResult board_result;
    ReturnPolicy return_decision;
    NodePolicyResult tt_policy, eval_policy;
    ThreadID return_tid;
    logic search_running;
    logic root_setup_complete;
    logic primary_root_improved;
    logic initialize_search;
    logic tt_rfp_eligible, tt_null_eligible, tt_history_required;
    IterationResult iteration;
    ThreadActions actions[THREAD_COUNT];
    ThreadAccepts accepts[THREAD_COUNT];
    logic interrupt_search, allow_partial;
    logic result_busy, result_valid;
    SearchResultEntry result;
    logic root_improved, partial_valid;
    SearchThreadMask invalidate_partial;
    SearchResultEntry partial_entry, completed_entry;
    logic board_complete;

    // Frozen parent readback and committed stack writes.
    SearchStackEntry stack_parent;
    logic stack_write_valid;
    PlyIndex stack_write_parent_ply;
    SearchStackEntry stack_write_entry;

    logic [THREAD_COUNT-1:0] done_mask;

    search_statistics #(
        .ENABLE_SEARCH_STATS(engine_config::ENABLE_SEARCH_STATS)
    ) statistics (
        .state, .active_pst_eval, .search_thread_state,
        .move_overflow_sticky, .move_stat_noisy_count, .move_stat_quiet_count,
        .move_stat_destination_count, .move_stat_candidate_count, .move_stat_history_lookup_count,
        .move_stat_generation_cycles, .move_stat_bucket_count, .move_stat_bucket_high_water,
        .tt_lookup_resp_valid, .tt_lookup_resp, .tt_cache_access, .tt_cache_hit, .core_rst_n(rst_n), .clk,
        .search_request(state == CTRL_IDLE && req_valid && search_helpers::is_search_operation(req.operation)),
        .debug_stat_address, .debug_stat_value
    );

    // One enable governs traversal. Only publication can proceed on the stop edge.
    assign search_running = rst_n && state == CTRL_SEARCH_RUN && !interrupt_search;

    // Snoop the accepted root fold before thread writeback.
    assign root_improved = search_running && accepts[return_tid].fold
        && thread_ctrl[return_tid].ply == 0 && !thread_ctrl[return_tid].return_was_null
        && !thread_data[return_tid].saved_return.research && thread_data[return_tid].saved_return.better;
    assign partial_valid = root_improved && thread_data[return_tid].saved_return.exact;
    assign partial_entry = '{
        best_move: thread_data[return_tid].return_move,
        ponder_move: thread_data[return_tid].return_ponder_move,
        score: thread_data[return_tid].saved_return.score,
        depth: search_thread_target_depth[return_tid]
    };

    // A finished thread holds its live root until publication. The return score
    // also covers terminal nodes and cutoffs that bypass a TT store.
    assign completed_entry = '{
        best_move: search_stack_top[iteration.tid].best_move,
        ponder_move: thread_data[iteration.tid].ponder_move,
        score: search_return_score[iteration.tid],
        depth: search_thread_target_depth[iteration.tid]
    };

    // An improved bound supersedes the old candidate even though it cannot be published.
    // Another thread can restart on the same edge.
    always_comb begin
        invalidate_partial = '0;
        if (root_improved && !thread_data[return_tid].saved_return.exact)
            invalidate_partial[return_tid] = 1'b1;
        if (iteration.restart || (interrupt_search && search_thread_state[0] == SEARCH_STATE_DONE))
            invalidate_partial[iteration.tid] = 1'b1;
    end

    search_result_tracker results (
        .clk, .rst_n, .search_start(initialize_search),
        .partial_valid, .partial_tid(return_tid), .partial_entry,
        .completed_valid(iteration.publish), .completed_tid(iteration.tid), .completed_entry,
        .invalidate_partial,
        .allow_partial, .result_busy, .result_valid, .result
    );

    // Start the synchronous parent read alongside the board reversal.
    search_stack stack (
        .clk,
        .read_valid(board_update_op == BOARD_REVERSE_MOVE_OP),
        .read_tid(board_update_thread_id),
        .read_child_ply(board_update_ply),
        .read_entry(stack_parent),

        .write_valid(stack_write_valid),
        .write_tid(board_result.tid),
        .write_parent_ply(stack_write_parent_ply),
        .write_entry(stack_write_entry)
    );

    search_iteration_controller iterations (
        .active_req, .search_thread_target_depth, .search_max_depth,
        .search_thread_root_alpha, .search_thread_root_beta, .search_thread_aspiration_delta,
        .search_thread_aspiration_active, .search_return_score,
        .search_thread_state, .soft_limit_reached,
        .time_management_done,
        .search_live(search_running), .interrupt_search,
        .iteration, .core_rst_n(rst_n), .done_mask, .clk
    );

    // Only a resolved, improving primary root move updates the adaptive node share.
    assign primary_root_improved = accepts[0].fold && thread_ctrl[0].ply == 0
        && thread_data[0].saved_return.better && !thread_data[0].saved_return.research && !thread_ctrl[0].return_was_null;

    search_master_fsm #(
        .CLOCK_FREQ(CLOCK_FREQ)
    ) master (
        .clk, .rst_n,
        .req_valid, .req_ready, .req, .resp_valid, .resp_ready, .resp,
        .state, .active_req, .initialize_search,
        .interrupt_search,
        .active_board, .active_board_in_check, .active_zobrist_key, .active_pst_eval,
        .active_piece_count, .new_setup_index, .board_update_out, .board_update_zobrist_out,
        .board_update_pst_out, .board_update_piece_count_out,
        .board_update_side_in_check, .board_complete, .board_result,
        .primary_pvs_research(thread_ctrl[0].pvs_research), .primary_root_improved,
        .primary_single_legal_move(search_stack_top[0].legal_move_count == 8'd1),
        .iteration, .completed_entry, .search_max_depth,
        .search_completed_best_move, .soft_limit_reached, .time_management_done,
        .allow_partial, .result_busy, .result_valid, .result,
        .move_init_busy, .tt_clear_start, .tt_clear_busy, .tt_age,
        .root_setup_complete,
        .repetition_epoch, .repetition_init_start, .repetition_init_done, .repetition_history_reset,
        .repetition_history_append, .repetition_history_key
    );

    nnue_pipeline nnue_pipeline (
        .clk, .core_rst_n(rst_n), .state, .search_running,
        .active_board, .root_setup_complete,
        .update_req_valid(nnue_update_req_valid),
        .update_req_tid(nnue_update_req_tid),
        .update_req(nnue_update_req),
        .update_req_ready(nnue_update_req_ready),
        .update_resp_valid(nnue_update_resp_valid),
        .update_resp_tid(nnue_update_resp_tid),
        .eval_req_valid(nnue_eval_req_valid),
        .eval_req_ready(nnue_eval_req_ready),
        .eval_req(nnue_eval_req),
        .eval_resp_valid(nnue_eval_resp_valid),
        .eval_resp_tid(nnue_eval_resp_tid),
        .eval_resp_score(nnue_eval_resp_score)
    );

    node_policy_pipeline node_policy_pipeline (
        .clk, .core_rst_n(rst_n), .search_running,

        .tt_issue_ctx, .tt_rfp_eligible, .tt_null_eligible, .tt_history_required,
        .tt_lookup_resp_valid, .tt_lookup_resp, .tt_arrival_ctx,
        .tt_consume_valid, .tt_consume_tid, .tt_consume_resp, .tt_consume_ctx, .tt_policy,

        .eval_resp_score(nnue_eval_resp_score), .eval_ctx, .eval_policy,

        .terminal_req_valid(terminal_no_move), .terminal_req_tid, .terminal_req_ctx,
        .terminal_resp_valid, .terminal_resp_tid, .terminal_resp_score
    );

    board_pipeline board_pipeline (
        .clk, .core_rst_n(rst_n), .state, .search_running,

        .req_op(board_update_op),
        .req_tid(board_update_thread_id),
        .req_ply(board_update_ply),
        .req_board(board_update_in),
        .req_zobrist(board_update_zobrist_in),
        .req_pst(board_update_pst_in),
        .req_piece_count(board_update_piece_count_in),
        .req_move(board_update_move),
        .req_set_data(board_update_set_data),

        .search_req_valid(search_board_issue_valid),
        .stage_tid(search_board_tag_pipe),

        .depth_ctx, .window_ctx, .commit_ctx, .stack_parent,

        .resp_board(board_update_out),
        .resp_zobrist(board_update_zobrist_out),
        .resp_pst(board_update_pst_out),
        .resp_piece_count(board_update_piece_count_out),
        .resp_side_in_check(board_update_side_in_check),

        .search_resp_valid(board_complete),
        .policy_result(board_result),
        .return_decision,
        .stack_write_valid,

        .repetition_req_valid, .repetition_line_write_valid,
        .repetition_tid,
        .repetition_ply,
        .repetition_req_start_ply,
        .repetition_key
    );

    search_scheduler scheduler (
        .clk, .core_rst_n(rst_n), .state, .search_running,

        .active_req, .active_board, .active_zobrist_key, .active_pst_eval, .active_piece_count,
        .new_setup_index,

        .actions, .thread_ctrl, .thread_data, .thread_history, .search_stack_top, .search_board,
        .accepts, .return_tid,

        .search_board_issue_valid, .search_board_issue_is_null,
        .board_update_op, .board_update_thread_id, .board_update_ply, .board_update_in,
        .board_update_zobrist_in, .board_update_pst_in, .board_update_piece_count_in,
        .board_update_move, .board_update_set_data,

        .search_board_tag_pipe, .depth_ctx,
        .window_ctx, .commit_ctx,
        .stack_write_parent_ply, .stack_write_entry,

        .validation_req_valid, .validation_req_ready, .validation_req_tid, .validation_req_ply,
        .validation_req_board, .validation_req_move,
        .validation_resp_valid, .validation_resp_tid, .validation_resp_pseudo_legal, .validation_resp_move,

        .move_noisy_cmd_valid, .move_noisy_cmd_ready, .move_noisy_cmd_thread, .move_noisy_cmd_ply,
        .move_noisy_cmd_board, .move_noisy_cmd_in_check, .move_noisy_cmd_suppress_valid,
        .move_noisy_cmd_suppress_move,

        .move_quiet_cmd_valid, .move_quiet_cmd_ready, .move_quiet_cmd_thread, .move_quiet_cmd_ply,
        .move_quiet_cmd_board, .move_quiet_cmd_in_check, .move_quiet_cmd_suppress_valid,
        .move_quiet_cmd_suppress_move,

        .move_node_init_valid, .move_node_init_ply,
        .move_pop_valid_vec, .move_pop_ready_vec, .move_pop_ply_vec,
        .move_pop_resp_pending_vec, .move_pop_resp_valid_vec, .move_pop_resp_ready_vec,
        .move_pop_resp_found_vec, .move_pop_resp_move_vec,
        .move_pop_resp_bucket_vec,

        .move_pop_resp_valid, .move_pop_resp_thread, .move_pop_resp_found, .move_pop_resp_move,
        .move_pop_resp_bucket,

        .move_history_update_valid, .move_history_update_thread, .move_history_update_color,
        .move_history_update_from, .move_history_update_to, .move_history_update_depth,
        .move_history_update_failed0, .move_history_update_failed1, .move_history_update_failed2,
        .move_history_update_failed_count,

        .board_complete,
        .board_refresh(board_result.refresh), .board_result_tid(board_result.tid),
        .nnue_update_req_valid, .nnue_update_req_tid, .nnue_update_req, .nnue_update_req_ready,

        .nnue_eval_req_valid, .nnue_eval_req_ready, .nnue_eval_req,

        .tt_age, .tt_store_bank_valid, .tt_store_bank,
        .tt_lookup_req_valid, .tt_lookup_req_ready, .tt_lookup_req, .tt_lookup_resp_valid,
        .tt_lookup_resp, .tt_store_req_valid, .tt_store_req_ready, .tt_store_req,

        .tt_consume_valid,
        .tt_consume_tid, .tt_consume_resp, .tt_issue_ctx, .tt_arrival_ctx,
        .tt_consume_ctx,

        .nnue_eval_resp_tid,
        .eval_ctx, .terminal_req_tid, .terminal_no_move, .terminal_req_ctx
    );

    // Pack each independent completion once at the shared pipeline boundary.
    ThreadPosition root_position;
    ThreadIssue issue;
    BoardPipelineResult board_completion;
    MoveValidationResult validation_completion;
    MoveGenerationResult noisy_completion, quiet_completion;
    MovePopResult pop_completion;
    TTProbeResult probe_completion;
    RepetitionResult repetition_completion;
    NnueUpdateResult update_completion;
    EvaluationResult eval_completion;
    TerminalResult terminal_completion;

    assign root_position = '{board: active_board, zobrist_key: active_zobrist_key,
        pst_eval: active_pst_eval, piece_count: active_piece_count};
    // Explicit fields avoid Quartus resolving pattern keys as same-named signals.
    assign issue.order_move = validation_req_move;
    assign issue.null_move = search_board_issue_is_null;
    assign issue.terminal_no_move = terminal_no_move;
    assign issue.rfp_eligible = tt_rfp_eligible;
    assign issue.null_eligible = tt_null_eligible;
    assign issue.history_required = tt_history_required;
    assign issue.tt_policy = tt_policy;
    assign board_completion = '{valid: board_complete, policy: board_result, return_policy: return_decision,
        position: '{board: board_update_out, zobrist_key: board_update_zobrist_out,
            pst_eval: board_update_pst_out, piece_count: board_update_piece_count_out}};
    assign validation_completion = '{valid: validation_resp_valid, tid: validation_resp_tid,
        ply: validation_resp_ply, pseudo_legal: validation_resp_pseudo_legal, move: validation_resp_move};
    assign noisy_completion = '{valid: move_noisy_resp_valid, tid: move_noisy_resp_thread, ply: move_noisy_resp_ply};
    assign quiet_completion = '{valid: move_quiet_resp_valid, tid: move_quiet_resp_thread, ply: move_quiet_resp_ply};
    assign pop_completion = '{valid: move_pop_resp_valid, tid: move_pop_resp_thread, found: move_pop_resp_found,
        move: move_pop_resp_move, bucket: move_pop_resp_bucket};
    assign probe_completion = '{valid: tt_lookup_resp_valid, response: tt_lookup_resp};
    assign repetition_completion = '{valid: repetition_resp_valid, tid: repetition_resp_tid,
        epoch: repetition_resp_epoch, previous_count: repetition_resp_previous_count, is_draw: repetition_resp_is_draw};
    assign update_completion = '{valid: nnue_update_resp_valid, tid: nnue_update_resp_tid};
    assign eval_completion = '{valid: nnue_eval_resp_valid, tid: nnue_eval_resp_tid, policy: eval_policy};
    assign terminal_completion = '{valid: terminal_resp_valid, tid: terminal_resp_tid, score: terminal_resp_score};

    // Each context decodes its own work. Only the scheduler grants shared resources.
    genvar t;
    generate
    for (t = 0; t < THREAD_COUNT; t++) begin : threads
        ThreadWindow window;

        search_thread #(.THREAD_ID(t)) context_regs (
            .clk, .core_rst_n(rst_n), .state, .search_running, .initialize_search, .req_valid, .req,
            .root(root_position), .root_in_check(active_board_in_check),
            .completed_best_move(search_completed_best_move), .iteration, .window,
            .actions(actions[t]), .accepts(accepts[t]), .issue,
            .node_ready(move_node_init_valid[t] && move_node_init_ready[t]),
            .update_accepted(nnue_update_req_valid && nnue_update_req_ready && nnue_update_req_tid == ThreadID'(t)),
            .history_accepted(move_history_update_valid && move_history_update_ready
                && move_history_update_thread == ThreadID'(t)),
            .history(thread_history[t]), .board(board_completion), .validation(validation_completion),
            .noisy(noisy_completion), .quiet(quiet_completion),
            .pop(pop_completion), .probe(probe_completion), .repetition(repetition_completion), .repetition_epoch,
            .update(update_completion), .evaluation(eval_completion), .terminal(terminal_completion),
            .ctrl(thread_ctrl[t]), .data(thread_data[t])
        );

        // Restore the common board and stack formats without additional registers.
        assign search_thread_state[t] = thread_ctrl[t].state;

        assign search_board[t] = full_board(thread_data[t].board, thread_ctrl[t].halfmove_clock);
        assign search_return_score[t] = thread_data[t].return_score;
        assign search_stack_top[t] = stack_entry(thread_ctrl[t].node, thread_data[t].node);

        assign search_thread_target_depth[t] = window.target_depth;
        assign search_thread_root_alpha[t] = window.root_alpha;
        assign search_thread_root_beta[t] = window.root_beta;
        assign search_thread_aspiration_delta[t] = window.aspiration_delta;
        assign search_thread_aspiration_active[t] = window.aspiration_active;

        assign done_mask[t] = search_thread_state[t] == SEARCH_STATE_DONE
            || search_thread_state[t] == SEARCH_STATE_TIME_CHECK;
    end
    endgenerate

    repetition_pipeline #(
        .EPOCH_BITS(REPETITION_EPOCH_BITS)
    ) repetition_pipeline (
        .clk, .rst_n, .flush(state == CTRL_FLUSH_RESPOND),

        .history_reset(repetition_history_reset),
        .history_append(repetition_history_append),
        .history_key(repetition_history_key),
        .init_start(repetition_init_start),
        .init_done(repetition_init_done),

        .line_write_valid(repetition_line_write_valid),
        .line_write_tid(repetition_tid),
        .line_write_ply(repetition_ply),
        .line_write_key(repetition_key),

        .req_valid(repetition_req_valid),
        .req_tid(repetition_tid),
        .req_ply(repetition_ply),
        .req_start_ply(repetition_req_start_ply),
        .req_epoch(repetition_epoch),
        .req_key(repetition_key),

        .resp_valid(repetition_resp_valid),
        .resp_tid(repetition_resp_tid),
        .resp_epoch(repetition_resp_epoch),
        .resp_previous_count(repetition_resp_previous_count),
        .resp_is_draw(repetition_resp_is_draw)
    );

    // A kill or new game discards outstanding ordering moves and bucket work.
    assign move_flush = (req_valid && req.operation == ENGINE_CTRL_KILL && state != CTRL_IDLE)
        || state == CTRL_NEW_CLEAR_START || state == CTRL_FLUSH_RESPOND;

    move_validation_pipeline move_validation_pipeline (
        .clk, .rst_n, .flush(move_flush),
        .req_valid(validation_req_valid), .req_ready(validation_req_ready),
        .req_tid(validation_req_tid), .req_ply(validation_req_ply),
        .req_board(validation_req_board), .req_move(validation_req_move),
        .resp_valid(validation_resp_valid), .resp_tid(validation_resp_tid),
        .resp_ply(validation_resp_ply), .resp_pseudo_legal(validation_resp_pseudo_legal),
        .resp_move(validation_resp_move)
    );

    move_generation_pipeline #(
        .EXCLUSIVE_THREAD_ISSUE(1'b1),
        .ENABLE_STATS(engine_config::ENABLE_SEARCH_STATS)
    ) move_generation_pipeline (
        .clk, .rst_n, .clear_start(state == CTRL_NEW_CLEAR_START),
        .flush(move_flush), .init_busy(move_init_busy),

        .noisy_req_valid(move_noisy_cmd_valid), .noisy_req_ready(move_noisy_cmd_ready),
        .noisy_req_tid(move_noisy_cmd_thread), .noisy_req_ply(move_noisy_cmd_ply), .noisy_req_board(move_noisy_cmd_board),
        .noisy_req_in_check(move_noisy_cmd_in_check), .noisy_req_suppress_valid(move_noisy_cmd_suppress_valid),
        .noisy_req_suppress_move(move_noisy_cmd_suppress_move),

        .noisy_resp_valid(move_noisy_resp_valid), .noisy_resp_tid(move_noisy_resp_thread),
        .noisy_resp_ply(move_noisy_resp_ply),

        .quiet_req_valid(move_quiet_cmd_valid), .quiet_req_ready(move_quiet_cmd_ready),
        .quiet_req_tid(move_quiet_cmd_thread), .quiet_req_ply(move_quiet_cmd_ply),
        .quiet_req_board(move_quiet_cmd_board), .quiet_req_in_check(move_quiet_cmd_in_check),
        .quiet_req_suppress_valid(move_quiet_cmd_suppress_valid),
        .quiet_req_suppress_move(move_quiet_cmd_suppress_move),

        .quiet_resp_valid(move_quiet_resp_valid), .quiet_resp_tid(move_quiet_resp_thread),
        .quiet_resp_ply(move_quiet_resp_ply),

        .node_init_valid(move_node_init_valid), .node_init_ready(move_node_init_ready),
        .node_init_ply(move_node_init_ply),

        .pop_req_valid(move_pop_valid_vec), .pop_req_ready(move_pop_ready_vec),
        .pop_req_ply(move_pop_ply_vec),

        .pop_resp_pending(move_pop_resp_pending_vec), .pop_resp_valid(move_pop_resp_valid_vec),
        .pop_resp_ready(move_pop_resp_ready_vec),
        .pop_resp_found(move_pop_resp_found_vec), .pop_resp_move(move_pop_resp_move_vec),
        .pop_resp_bucket(move_pop_resp_bucket_vec),

        .history_update_valid(move_history_update_valid), .history_update_ready(move_history_update_ready),
        .history_update_tid(move_history_update_thread), .history_update_color(move_history_update_color),
        .history_update_from(move_history_update_from), .history_update_to(move_history_update_to),
        .history_update_depth(move_history_update_depth),
        .history_update_failed0(move_history_update_failed0),
        .history_update_failed1(move_history_update_failed1),
        .history_update_failed2(move_history_update_failed2),
        .history_update_failed_count(move_history_update_failed_count),

        .overflow_sticky(move_overflow_sticky),

        .stat_noisy_count(move_stat_noisy_count), .stat_quiet_count(move_stat_quiet_count),
        .stat_destination_count(move_stat_destination_count),
        .stat_candidate_count(move_stat_candidate_count),
        .stat_history_lookup_count(move_stat_history_lookup_count),
        .stat_generation_cycles(move_stat_generation_cycles), .stat_bucket_count(move_stat_bucket_count),
        .stat_bucket_high_water(move_stat_bucket_high_water)
    );

    // TT transport resets with its external memory domain.
    tt_pipeline tt_pipeline (
        .clk, .rst_n, .clear_start(tt_clear_start), .clear_busy(tt_clear_busy),

        .lookup_req_valid(tt_lookup_req_valid),
        .lookup_req_ready(tt_lookup_req_ready),
        .lookup_req(tt_lookup_req),
        .lookup_resp_valid(tt_lookup_resp_valid),
        .lookup_resp(tt_lookup_resp),

        .store_req_valid(tt_store_req_valid),
        .store_req_ready(tt_store_req_ready),
        .store_req(tt_store_req),

        .store_bank_hint_valid(tt_store_bank_valid), .store_bank_hint(tt_store_bank),

        .cache_lookup_access(tt_cache_access),
        .cache_lookup_hit(tt_cache_hit),

        .mem_clk(tt_memory_clk),
        .mem_rst_n(tt_memory_rst_n),
        .mem_ready(tt_memory_ready),
        .mem_error(tt_memory_error),

        .mem_req_valid(tt_mem_req_valid),
        .mem_req_ready(tt_mem_req_ready),
        .mem_req_write(tt_mem_req_write),
        .mem_req_address(tt_mem_req_address),
        .mem_req_length(tt_mem_req_length),

        .mem_write_valid(tt_mem_write_valid),
        .mem_write_ready(tt_mem_write_ready),
        .mem_write_data(tt_mem_write_data),
        .mem_write_last(tt_mem_write_last),

        .mem_read_valid(tt_mem_read_valid),
        .mem_read_ready(tt_mem_read_ready),
        .mem_read_data(tt_mem_read_data),
        .mem_read_last(tt_mem_read_last),

        .mem_done_valid(tt_mem_done_valid),
        .mem_done_ready(tt_mem_done_ready),
        .mem_done_error(tt_mem_done_error)
    );

`ifndef SYNTHESIS
    // Simulation monitors sample the previous cycle's accepted outputs.
    always_ff @(posedge clk) begin
        search_board_result_valid <= board_complete;
        search_board_result_thread_id <= board_result.tid;
        search_eval_result_valid <= search_running && nnue_eval_resp_valid;
        search_eval_result_thread_id <= nnue_eval_resp_tid;
    end

    always_comb begin
        search_active_thread_count = '0;
        for (int i = 0; i < THREAD_COUNT; i++) begin
            if (search_thread_state[i] != SEARCH_STATE_DONE)
                search_active_thread_count += ThreadCount'(1);
        end
    end
`endif

`ifdef FPGA_CHESS_PROFILE
    // Semantic events for the external cycle profiler.
    always_ff @(posedge clk) begin
        profile_terminal_event <= search_running && terminal_no_move;
        profile_terminal_kind <= actions[terminal_req_tid].qsearch ? 2'd1
            : search_stack_top[terminal_req_tid].has_legal ? 2'd0
            : thread_ctrl[terminal_req_tid].node.in_check ? 2'd2 : 2'd3;
        profile_rfp_cutoff_event <= search_running && nnue_eval_resp_valid
            && thread_ctrl[nnue_eval_resp_tid].eval_is_rfp && eval_policy.cutoff;
        profile_futility_prune_event <= board_complete && board_result.action == BOARD_PRUNE;
        profile_qdelta_prune_event <= board_complete && board_result.action == BOARD_QDELTA;
        profile_beta_cutoff_event <= search_running && accepts[return_tid].fold
            && !thread_ctrl[return_tid].return_was_null && !thread_data[return_tid].saved_return.research
            && thread_data[return_tid].saved_return.cutoff;
        profile_beta_cutoff_thread <= return_tid;
        profile_beta_cutoff_ply <= thread_ctrl[return_tid].ply;
        profile_beta_cutoff_rank <= search_stack_top[return_tid].legal_move_count;
        profile_beta_cutoff_move <= thread_data[return_tid].return_move;
    end
`endif
endmodule : search
