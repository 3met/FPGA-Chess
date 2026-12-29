// Select owners and format independent requests, including perft and fast move forwarding.
import chess_defs::*;
import engine_types::*;
import chess_helpers::*;
import board_defs::*;
import engine_defs::*;
import search_defs::*;
import move_generation_defs::*;
import nnue_defs::*;
import tt_defs::*;
import search_helpers::*;

module search_scheduler #(
    parameter int THREAD_COUNT = engine_config::THREAD_COUNT
) (
    // Control
    input logic clk,
    input logic core_rst_n,
    input SearchControllerState state,
    input logic search_running,

    // Active command and perft
    input EngineControllerRequest active_req,
    input FullBoard active_board,
    input ZobristKey active_zobrist_key,
    input PstEvalPair active_pst_eval,
    input PieceCount active_piece_count,
    input logic [6:0] new_setup_index,
    output logic perft_move_request_accepted,
    output logic perft_move_response_valid,
    output logic perft_move_found,

    // Thread requests and live positions
    input ThreadActions actions[THREAD_COUNT],
    input SearchThreadPhase search_thread_phase[0:THREAD_COUNT-1],
    input PlyIndex search_ply[0:THREAD_COUNT-1],
    input SearchStackEntry search_stack_top[0:THREAD_COUNT-1],
    input FullBoard search_board[0:THREAD_COUNT-1],
    input logic search_board_in_check[0:THREAD_COUNT-1],
    input ZobristKey search_zobrist_key[0:THREAD_COUNT-1],
    input PstEvalPair search_pst_eval[0:THREAD_COUNT-1],
    input PieceCount search_piece_count[0:THREAD_COUNT-1],
    input Move search_pending_move[0:THREAD_COUNT-1],
    input MoveBucketIndex search_pending_move_bucket[0:THREAD_COUNT-1],
    input logic search_pvs_research[0:THREAD_COUNT-1],
    input EvalScore search_return_score[0:THREAD_COUNT-1],
    output ThreadAccepts accepts[THREAD_COUNT],
    output ThreadID return_tid,

    // Board issue
    output logic search_board_issue_valid,
    output ThreadID search_board_issue_thread,
    output logic search_board_issue_is_null,
    output BoardOp board_update_op,
    output ThreadID board_update_thread_id,
    output PlyIndex board_update_ply,
    output FullBoard board_update_in,
    output ZobristKey board_update_zobrist_in,
    output PstEvalPair board_update_pst_in,
    output PieceCount board_update_piece_count_in,
    output Move board_update_move,
    output logic [6:0] board_update_set_data,

    // Board policy and stack write
    input ThreadID search_board_tag_pipe[0:BOARD_UPDATE_PIPELINE_STAGE_CNT-1],
    input logic search_tt_validation_pending[0:THREAD_COUNT-1],
    input NnueSlot nnue_cached_reverses[THREAD_COUNT],
    output BoardDepthContext depth_ctx,
    output BoardWindowContext window_ctx,
    output BoardCommitContext commit_ctx,
    input ThreadID stack_tid,
    output PlyIndex stack_ply,
    output SearchStackEntry stack_data,

    // Noisy generation and direct move bypass
    output logic move_cmd_valid,
    input logic move_cmd_ready,
    output MoveGenCommand move_cmd,
    output ThreadID move_cmd_thread,
    output PlyIndex move_cmd_ply,
    output FullBoard move_cmd_board,
    output logic move_cmd_in_check,
    output logic move_cmd_suppress_valid,
    output Move move_cmd_suppress_move,
    input logic move_cmd_resp_valid,
    input ThreadID move_cmd_resp_thread,
    input logic move_cmd_resp_direct_valid,
    input Move move_cmd_resp_direct_move,

    // Quiet generation
    output logic move_quiet_cmd_valid,
    input logic move_quiet_cmd_ready,
    output ThreadID move_quiet_cmd_thread,
    output PlyIndex move_quiet_cmd_ply,
    output FullBoard move_quiet_cmd_board,
    output logic move_quiet_cmd_in_check,
    output logic move_quiet_cmd_suppress_valid,
    output Move move_quiet_cmd_suppress_move,
    input logic move_quiet_resp_valid,
    input ThreadID move_quiet_resp_thread,

    // Per-thread move storage
    input logic search_node_init_pending[THREAD_COUNT],
    output logic move_node_init_valid[THREAD_COUNT],
    output PlyIndex move_node_init_ply[THREAD_COUNT],
    output logic move_bad_noisy_enable[THREAD_COUNT],
    output logic move_pop_valid_vec[THREAD_COUNT],
    input logic move_pop_ready_vec[THREAD_COUNT],
    output PlyIndex move_pop_ply_vec[THREAD_COUNT],
    input logic move_pop_resp_pending_vec[THREAD_COUNT],
    input logic move_pop_resp_valid_vec[THREAD_COUNT],
    output logic move_pop_resp_ready_vec[THREAD_COUNT],
    input PlyIndex move_pop_resp_ply_vec[THREAD_COUNT],
    input logic move_pop_resp_found_vec[THREAD_COUNT],
    input Move move_pop_resp_move_vec[THREAD_COUNT],
    input MoveBucketIndex move_pop_resp_bucket_vec[THREAD_COUNT],

    // Shared pop response and perft reader
    output logic move_pop_resp_valid,
    output ThreadID move_pop_resp_thread,
    output logic move_pop_resp_found,
    output Move move_pop_resp_move,
    output MoveBucketIndex move_pop_resp_bucket,
    output logic move_pop_valid,
    output logic move_pop_ready,

    // Pending history updates
    input logic history_update_pending[0:THREAD_COUNT-1],
    input Color history_update_pending_color[0:THREAD_COUNT-1],
    input Position history_update_pending_from[0:THREAD_COUNT-1],
    input Position history_update_pending_to[0:THREAD_COUNT-1],
    input PlyIndex history_update_pending_depth[0:THREAD_COUNT-1],
    input logic [11:0] history_update_pending_failed0[0:THREAD_COUNT-1],
    input logic [11:0] history_update_pending_failed1[0:THREAD_COUNT-1],
    input logic [11:0] history_update_pending_failed2[0:THREAD_COUNT-1],
    input logic [1:0] history_update_pending_failed_count[0:THREAD_COUNT-1],

    // Selected history update
    output logic move_history_update_valid,
    output ThreadID move_history_update_thread,
    output Color move_history_update_color,
    output Position move_history_update_from,
    output Position move_history_update_to,
    output PlyIndex move_history_update_depth,
    output logic [11:0] move_history_update_failed0,
    output logic [11:0] move_history_update_failed1,
    output logic [11:0] move_history_update_failed2,
    output logic [1:0] move_history_update_failed_count,

    // NNUE updates and board completion bypass
    input logic nnue_plan_pending[0:THREAD_COUNT-1],
    input logic nnue_plan_inflight[0:THREAD_COUNT-1],
    input SearchNnuePlan nnue_plan[0:THREAD_COUNT-1],
    input logic board_complete,
    input logic board_refresh,
    input ThreadID board_result_thread,
    output logic nnue_plan_valid,
    output ThreadID nnue_plan_thread,
    output SearchNnuePlan nnue_selected_plan,
    input logic nnue_plan_issued,

    // NNUE evaluation
    input logic nnue_state_valid[0:THREAD_COUNT-1],
    output logic search_eval_issue_valid,
    output ThreadID search_eval_issue_thread,
    output logic nnue_eval_req_valid,
    input logic nnue_eval_req_ready,
    output NnueEvalRequest nnue_eval_req,

    // TT lookup and store
    input TTAge tt_age,
    input logic tt_store_bank_valid,
    input logic tt_store_bank,
    output ThreadID search_tt_lookup_issue_thread,
    output logic tt_lookup_req_valid,
    input logic tt_lookup_req_ready,
    output TTLookupRequest tt_lookup_req,
    input logic tt_lookup_resp_valid,
    input TTLookupResponse tt_lookup_resp,
    output logic tt_store_req_valid,
    input logic tt_store_req_ready,
    output TTStoreRequest tt_store_req,

    // TT response consumption and policy
    input TTLookupResponse search_tt_response[0:THREAD_COUNT-1],
    input logic search_tt_validation_passed[0:THREAD_COUNT-1],
    input logic search_tt_validation_forced[0:THREAD_COUNT-1],
    input logic search_tt_history_required[0:THREAD_COUNT-1],
    input logic search_repetition_seen_before[0:THREAD_COUNT-1],
    output logic search_tt_consume_valid,
    output ThreadID search_tt_consume_thread,
    output TTLookupResponse search_tt_consume_response,
    output TTPolicyContext lookup_ctx,
    output TTPolicyContext response_ctx,
    output TTPolicyContext consume_ctx,

    // Evaluation and terminal policy
    input ThreadID eval_tid,
    input logic search_eval_is_stand_pat[0:THREAD_COUNT-1],
    input logic search_eval_is_rfp[0:THREAD_COUNT-1],
    input logic search_eval_is_futility[0:THREAD_COUNT-1],
    output EvalPolicyContext eval_ctx,
    output ThreadID terminal_tid,
    output logic terminal_no_move,
    output TerminalPolicyContext terminal_ctx
);
    logic [THREAD_COUNT-1:0] search_terminal_no_move_mask;
    logic [THREAD_COUNT-1:0] tt_transport_pending;
    SearchDispatchCursors search_dispatch;
    logic [THREAD_COUNT-1:0] search_store_mask;
    logic [THREAD_COUNT-1:0] search_board_mask;
    logic [THREAD_COUNT-1:0] search_move_mask;
    logic [THREAD_COUNT-1:0] search_quiet_mask;
    logic [THREAD_COUNT-1:0] search_eval_mask;
    logic [THREAD_COUNT-1:0] search_tt_lookup_mask;
    logic [THREAD_COUNT-1:0] search_return_mask;
    logic [THREAD_COUNT-1:0] search_tt_response_mask;
    logic [THREAD_COUNT-1:0] search_null_mask;
    logic [THREAD_COUNT-1:0] search_terminal_mask;
    ThreadID move_pop_thread;
    PlyIndex move_pop_resp_ply;
    logic move_pop_response_pending;
    logic [THREAD_COUNT-1:0] move_pop_response_mask;
    ThreadID move_pop_response_thread;
    ThreadID move_pop_response_rr;
    logic [THREAD_COUNT-1:0] tt_noncolliding_lookup_mask;
    EngineControllerRequest setup_req_comb;
    logic search_move_issue_valid;
    logic search_quiet_issue_valid;
    logic search_tt_lookup_issue_valid;
    logic search_tt_store_issue_valid;
    logic search_null_issue_valid;
    ThreadID search_board_work_thread;
    ThreadID search_null_issue_thread;
    ThreadID search_move_issue_thread;
    ThreadID search_quiet_issue_thread;
    ThreadID search_tt_store_issue_thread;
    logic move_board_bypass_valid;
    logic move_board_bypass_pending;
    ThreadID move_board_bypass_thread;
    Move move_board_bypass_move;
    typedef logic [THREAD_COUNT-1:0] SearchThreadMask;

    // Format the selected node depth for TT requests.
    function automatic TTDepth search_remaining_depth(input ThreadID thread);
        return TTDepth'(search_stack_top[thread].remaining_depth);
    endfunction : search_remaining_depth

    // Every frozen full window retains its entry bound, including across re-search.
    function automatic EvalScore search_original_alpha(input ThreadID thread);
        return search_stack_top[thread].initial_alpha;
    endfunction

    // Canceled searches still own their accepted TT probes until they return.
    // Prevent thread reuse from associating an old response with a new position.
    always_ff @(posedge clk) begin
        if (!core_rst_n) tt_transport_pending <= '0;
        else begin
            if (tt_lookup_resp_valid) tt_transport_pending[tt_lookup_resp.thread_id] <= 1'b0;
            if (tt_lookup_req_valid && tt_lookup_req_ready)
                tt_transport_pending[tt_lookup_req.thread_id] <= 1'b1;
        end
    end
    // Collapse independent reader responses in a separate combinational block
    // so scheduler logic sees the current response without relying on
    // procedural assignment order inside its larger control block.
    // Select response data from register occupancy, before reset/flush validity
    // qualification. Cancellation must not steer the board's wide move/board muxes.
    always_comb begin
        move_pop_response_mask = '0;
        move_pop_resp_valid = 1'b0;
        for (int tid = 0; tid < THREAD_COUNT; tid++) begin
            move_pop_response_mask[tid] = move_pop_resp_pending_vec[tid];
            move_pop_resp_valid |= move_pop_resp_valid_vec[tid];
        end
        move_pop_response_pending = |move_pop_response_mask;
    end

    // Only the granted reader drives the shared response.
    always_comb begin
        move_pop_resp_thread = move_pop_response_thread;
        move_pop_resp_ply = move_pop_resp_ply_vec[move_pop_response_thread];
        move_pop_resp_found = move_pop_resp_found_vec[move_pop_response_thread];
        move_pop_resp_move = move_pop_resp_move_vec[move_pop_response_thread];
        move_pop_resp_bucket = move_pop_resp_bucket_vec[move_pop_response_thread];
    end
    assign setup_req_comb = new_game_setup_request(new_setup_index);

    // Transpose local actions into lane requests. Account for shared transport
    // ownership here so it cannot change the action chosen by a thread.
    always_comb begin
        for (int idx = 0; idx < THREAD_COUNT; idx++) begin
            search_store_mask[idx] = actions[idx].store;
            search_board_mask[idx] = actions[idx].board;
            search_move_mask[idx] = actions[idx].move_cmd;
            search_quiet_mask[idx] = actions[idx].quiet;
            search_eval_mask[idx] = actions[idx].evaluate && nnue_state_valid[idx];
            search_tt_lookup_mask[idx] = actions[idx].lookup && !tt_transport_pending[idx];
            search_return_mask[idx] = actions[idx].fold;
            search_tt_response_mask[idx] = actions[idx].consume_tt;
            search_null_mask[idx] = actions[idx].null_move;
            search_terminal_mask[idx] = actions[idx].terminal;
            search_terminal_no_move_mask[idx] = actions[idx].terminal_no_move;
        end
    end

    // Ready never selects a new payload. Bypass candidates are retained in the
    // thread even when a simultaneous pop or cancellation prevents forwarding.
    always_comb begin
        // Always consume a registered response. Keeping backend response
        // routing separate from score/window decisions breaks the bypass path
        // through TT classification into the board and move schedulers.
        search_tt_consume_valid = search_running && |search_tt_response_mask;
        search_tt_consume_response = search_tt_response[search_tt_consume_thread];

        move_board_bypass_valid = search_running
            && ((move_pop_resp_valid && move_pop_resp_found)
                || (move_cmd_resp_valid && move_cmd_resp_direct_valid));
        // Payload selection uses only registered response ownership. The valid
        // signal above independently controls whether a board request is issued.
        move_board_bypass_pending = (move_pop_response_pending && move_pop_resp_found)
            || (move_cmd_resp_valid && move_cmd_resp_direct_valid);
        move_board_bypass_thread = move_pop_response_pending && move_pop_resp_found
            ? move_pop_resp_thread : move_cmd_resp_thread;
        move_board_bypass_move = move_pop_response_pending && move_pop_resp_found
            ? move_pop_resp_move : move_cmd_resp_direct_move;

        // Response continuations become ordinary ready work on the next cycle;
        // downstream admission never feeds the current response's state write.
        search_null_issue_valid = search_running
            && !move_board_bypass_valid
            && !(|search_board_mask)
            && |search_null_mask;
        search_board_issue_valid = search_running
            && (move_board_bypass_valid
                || |search_board_mask
                || search_null_issue_valid);
        search_move_issue_valid = search_running
            && |search_move_mask;
        search_quiet_issue_valid = search_running
            && |search_quiet_mask;
        search_eval_issue_valid = search_running
            && !nnue_eval_req_valid
            && |search_eval_mask;
        search_tt_lookup_issue_valid = search_running
            && |search_tt_lookup_mask;
        search_tt_store_issue_valid = search_running
            && |search_store_mask;
        // Keep null eligibility out of the normal move payload mux. A null
        // board operation ignores move_in, but allowing its thread choice to
        // select that payload creates an unnecessary depth-to-board path.
        search_board_issue_thread = move_board_bypass_pending
            ? move_board_bypass_thread
            : |search_board_mask
            ? search_board_work_thread : search_null_issue_thread;
        // Derive the operation kind from the selected source so this remains
        // correct if the null-request valid qualification is later refactored.
        search_board_issue_is_null = !move_board_bypass_valid
            && !(|search_board_mask)
            && search_null_issue_valid;
    end

    // Favor probes in a different bank from the independently selected store.
    always_comb begin
        // Request payloads are sampled only when their valid signal is set, so
        // keep validity out of these wide thread-selected data paths.
        // Prefer a ready probe in the bank not needed by the staged store.
        tt_noncolliding_lookup_mask = '0;
        for (int tid = 0; tid < THREAD_COUNT; tid++)
            tt_noncolliding_lookup_mask[tid] = search_tt_lookup_mask[tid]
                && search_zobrist_key[tid][$bits(ZobristKey)-1] != tt_store_bank;
    end

    SearchThreadMask probe_choices, terminal_choices;
    assign probe_choices = tt_store_bank_valid && |tt_noncolliding_lookup_mask
        ? tt_noncolliding_lookup_mask : search_tt_lookup_mask;
    assign terminal_no_move = |search_terminal_no_move_mask;
    assign terminal_choices = terminal_no_move ? search_terminal_no_move_mask : search_terminal_mask;

    // Normal and null pushes use the same rotation. Their selection stays
    // independent of the live move response on the bypass path.
    function automatic int search_wrap_thread_index(input int index);
        if (index >= THREAD_COUNT) begin
            return index - THREAD_COUNT;
        end
        return index;
    endfunction : search_wrap_thread_index

    // Wrap the rotation for non-power-of-two thread counts.
    function automatic ThreadID search_thread_after(input ThreadID thread);
        if (int'(thread) >= THREAD_COUNT - 1) begin
            return ThreadID'(0);
        end
        return ThreadID'(int'(thread) + 1);
    endfunction : search_thread_after

    // Board work favors the primary thread. NNUE updates rotate across all owners.
    function automatic ThreadID search_select_thread(
        input SearchThreadMask ready_mask,
        input ThreadID cursor,
        input logic primary_first
    );
        if (primary_first && ready_mask[0]) return ThreadID'(0);
        for (int offset = 0; offset < THREAD_COUNT; offset++) begin
            automatic int idx = search_wrap_thread_index(int'(cursor) + offset);
            if (ready_mask[idx]) return ThreadID'(idx);
        end
        return ThreadID'(0);
    endfunction : search_select_thread

    ThreadID board_cursor;
    assign search_dispatch.board = board_cursor;
    assign search_board_work_thread = search_select_thread(search_board_mask, search_dispatch.board, 1'b1);
    assign search_null_issue_thread = search_select_thread(search_null_mask, search_dispatch.board, 1'b1);
    always_ff @(posedge clk) begin
        if (!core_rst_n || !search_running) board_cursor <= '0;
        else if (search_board_issue_valid && search_board_issue_thread != 0)
            board_cursor <= search_thread_after(search_board_issue_thread);
    end

    search_arbiter #(.COUNT(THREAD_COUNT)) pop_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(move_pop_response_mask),
        .valid(move_pop_resp_valid), .ready(1'b1),
        .selected(move_pop_response_thread), .cursor(move_pop_response_rr)
    );

    search_arbiter #(.COUNT(THREAD_COUNT)) move_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(search_move_mask),
        .valid(search_move_issue_valid), .ready(move_cmd_ready),
        .selected(search_move_issue_thread), .cursor(search_dispatch.move)
    );

    search_arbiter #(.COUNT(THREAD_COUNT)) quiet_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(search_quiet_mask),
        .valid(search_quiet_issue_valid), .ready(move_quiet_cmd_ready),
        .selected(search_quiet_issue_thread), .cursor(search_dispatch.quiet)
    );

    search_arbiter #(.COUNT(THREAD_COUNT)) eval_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(search_eval_mask),
        .valid(search_eval_issue_valid), .ready(1'b1),
        .selected(search_eval_issue_thread), .cursor(search_dispatch.eval)
    );

    search_arbiter #(.COUNT(THREAD_COUNT)) lookup_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(probe_choices),
        .valid(search_tt_lookup_issue_valid), .ready(tt_lookup_req_ready),
        .selected(search_tt_lookup_issue_thread), .cursor(search_dispatch.tt_lookup)
    );

    search_arbiter #(.COUNT(THREAD_COUNT)) store_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(search_store_mask),
        .valid(search_tt_store_issue_valid), .ready(tt_store_req_ready),
        .selected(search_tt_store_issue_thread), .cursor(search_dispatch.tt_store)
    );

    search_arbiter #(.COUNT(THREAD_COUNT)) consume_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(search_tt_response_mask),
        .valid(search_tt_consume_valid), .ready(1'b1),
        .selected(search_tt_consume_thread), .cursor(search_dispatch.tt_response)
    );

    search_arbiter #(.COUNT(THREAD_COUNT)) fold_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(search_return_mask),
        .valid(|search_return_mask), .ready(1'b1),
        .selected(return_tid), .cursor(search_dispatch.return_result)
    );

    search_arbiter #(.COUNT(THREAD_COUNT)) terminal_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(terminal_choices),
        .valid(|terminal_choices), .ready(1'b1),
        .selected(terminal_tid), .cursor(search_dispatch.main)
    );

    // Register only the evaluation owner. The thread keeps its operands stable
    // in EVAL_WAIT until the tagged score returns.
    ThreadID nnue_eval_thread;
    always_ff @(posedge clk) begin
        if (!core_rst_n || !search_running)
            nnue_eval_req_valid <= 1'b0;
        else if (search_eval_issue_valid) begin
            nnue_eval_req_valid <= 1'b1;
            nnue_eval_thread <= search_eval_issue_thread;
        end else if (nnue_eval_req_ready)
            nnue_eval_req_valid <= 1'b0;
    end

    assign nnue_eval_req = '{
        thread_id: nnue_eval_thread,
        slot: NnueSlot'(search_ply[nnue_eval_thread]),
        turn: search_board[nnue_eval_thread].turn,
        piece_count: search_piece_count[nnue_eval_thread],
        pst: search_pst_eval[nnue_eval_thread]
    };

    // A plan owns the encoder through its final feature. Exclude that owner
    // before its in-flight flag is set so another plan can start immediately.
    SearchThreadMask plan_choices;
    ThreadID plan_cursor, plan_next_thread;
    logic plan_start;
    always_comb begin
        for (int tid = 0; tid < THREAD_COUNT; tid++)
            plan_choices[tid] = nnue_plan_pending[tid] && !nnue_plan_inflight[tid]
                && (!nnue_plan_valid || nnue_plan_thread != ThreadID'(tid));

        // A fresh board result may bypass only into an idle encoder. The
        // thread captures its plan on the same edge that we capture its ID.
        plan_next_thread = |plan_choices
            ? search_select_thread(plan_choices, plan_cursor, 1'b0) : board_result_thread;
        plan_start = nnue_plan_valid
            ? nnue_plan_issued && |plan_choices
            : !nnue_eval_req_valid && (|plan_choices || (board_complete && board_refresh));
    end

    // Advance on acquisition, including bypasses, and hold through stalls.
    always_ff @(posedge clk) begin
        if (!core_rst_n || !search_running) begin
            nnue_plan_valid <= 1'b0;
            nnue_plan_thread <= '0;
            plan_cursor <= '0;
        end else if (plan_start) begin
            nnue_plan_valid <= 1'b1;
            nnue_plan_thread <= plan_next_thread;
            plan_cursor <= search_thread_after(plan_next_thread);
        end else if (nnue_plan_issued)
            nnue_plan_valid <= 1'b0;
    end
    assign nnue_selected_plan = nnue_plan[nnue_plan_thread];

    // Read the live owner of each board stage after its tag register. This
    // includes the move and bucket saved on the edge of a bypassed push.
    always_comb begin
        automatic ThreadID depth_tid = search_board_tag_pipe[0];
        automatic ThreadID window_tid = search_board_tag_pipe[1];
        automatic ThreadID commit_tid = search_board_tag_pipe[2];
        depth_ctx = '{
            depth: search_stack_top[depth_tid].remaining_depth,
            legal_move_count: search_stack_top[depth_tid].legal_move_count,
            ply: search_ply[depth_tid],
            research: search_pvs_research[depth_tid],
            bucket: search_pending_move_bucket[depth_tid]
        };
        window_ctx = '{
            node: search_stack_top[window_tid],
            board: search_board[window_tid],
            candidate: search_pending_move[window_tid],
            ply: search_ply[window_tid],
            in_check: search_board_in_check[window_tid],
            research: search_pvs_research[window_tid],
            return_score: search_return_score[window_tid]
        };
        commit_ctx = '{
            node: search_stack_top[commit_tid],
            board: search_board[commit_tid],
            candidate: search_pending_move[commit_tid],
            research: search_pvs_research[commit_tid],
            validation_pending: search_tt_validation_pending[commit_tid],
            cached_reverses: nnue_cached_reverses[commit_tid]
        };
    end
    assign stack_ply = search_ply[stack_tid];
    assign stack_data = search_stack_top[stack_tid];

    // Assemble policy inputs directly from the live fields so updates are
    // visible even when successive events belong to the same thread.
    TTPolicyContext tt_context[THREAD_COUNT];
    always_comb begin
        for (int tid = 0; tid < THREAD_COUNT; tid++) begin
            tt_context[tid] = '{
                depth: search_stack_top[tid].remaining_depth,
                ply: search_ply[tid],
                halfmove_clock: search_board[tid].halfmove_clock,
                alpha: search_stack_top[tid].alpha,
                beta: search_stack_top[tid].beta,
                zero_window: search_stack_top[tid].zero_window_node,
                entered_by_null: search_stack_top[tid].entered_by_null,
                in_check: search_board_in_check[tid],
                seen_before: search_repetition_seen_before[tid],
                validation_forced: search_tt_validation_forced[tid],
                history_required: search_tt_history_required[tid],
                validation_passed: search_tt_validation_passed[tid]
            };
        end
    end

    // A returning score, incoming probe and buffered hit may all differ from
    // the thread selected for a new lookup or a terminal result.
    assign lookup_ctx = tt_context[search_tt_lookup_issue_thread];
    assign response_ctx = tt_context[tt_lookup_resp.thread_id];
    assign consume_ctx = tt_context[search_tt_consume_thread];
    assign eval_ctx = '{
        depth: search_stack_top[eval_tid].remaining_depth,
        alpha: search_stack_top[eval_tid].alpha,
        beta: search_stack_top[eval_tid].beta,
        stand_pat: search_eval_is_stand_pat[eval_tid],
        rfp: search_eval_is_rfp[eval_tid],
        futility: search_eval_is_futility[eval_tid]
    };
    assign terminal_ctx = '{
        ply: search_ply[terminal_tid],
        best_score: search_stack_top[terminal_tid].best_score,
        has_legal: search_stack_top[terminal_tid].has_legal,
        qsearch: actions[terminal_tid].qsearch,
        in_check: search_board_in_check[terminal_tid]
    };

    // Board operations use the selected context without reading pipeline readiness.
    always_comb begin
        board_update_op = BOARD_IDLE_OP;
        board_update_in = active_board;
        board_update_zobrist_in = active_zobrist_key;
        board_update_pst_in = active_pst_eval;
        board_update_piece_count_in = active_piece_count;
        board_update_move = active_req.move;
        board_update_set_data = active_req.board_wr_data;
        board_update_thread_id = is_search_operation(active_req.operation)
            ? search_board_issue_thread : ThreadID'(0);
        board_update_ply = PlyIndex'(0);

        // Command ownership is registered before the first operation. Select
        // wide payloads from that stable ownership, outside live admission and
        // perft response decoding; idle operations cannot publish the payload.
        if (is_search_operation(active_req.operation)) begin
            board_update_in = search_board[search_board_issue_thread];
            board_update_zobrist_in = search_zobrist_key[search_board_issue_thread];
            board_update_pst_in = search_pst_eval[search_board_issue_thread];
            board_update_piece_count_in = search_piece_count[search_board_issue_thread];
            board_update_ply = search_ply[search_board_issue_thread];
            board_update_move = move_board_bypass_pending
                ? move_board_bypass_move
                : |search_board_mask
                ? search_pending_move[search_board_work_thread] : NULL_MOVE;
        end else if (active_req.operation == ENGINE_CTRL_PERFT) begin
            // Perft borrows context zero without owning a duplicate position.
            board_update_in = search_board[0];
            board_update_zobrist_in = search_zobrist_key[0];
            board_update_pst_in = search_pst_eval[0];
            board_update_piece_count_in = search_piece_count[0];
            board_update_ply = search_ply[0];
            board_update_move = move_pop_response_pending && move_pop_resp_found
                ? move_pop_resp_move : search_pending_move[0];
        end else if (active_req.operation == ENGINE_CTRL_NEW_GAME) begin
            board_update_move = setup_req_comb.move;
            board_update_set_data = setup_req_comb.board_wr_data;
        end

        if (state == CTRL_BOARD_ISSUE) begin
            // New Game uses the same issue and writeback path as direct board updates.
            if (active_req.operation == ENGINE_CTRL_NEW_GAME) begin
                board_update_op = setup_req_comb.board_op;
            end else begin
                board_update_op = active_req.board_op;
            end
        end else if (state == CTRL_PERFT_GEN_WAIT && perft_move_found) begin
            board_update_op = BOARD_PUSH_MOVE_OP;
        end else if (state == CTRL_PERFT_REVERSE_ISSUE) begin
            board_update_op = BOARD_REVERSE_MOVE_OP;
        end else if (search_running) begin
            // Select wide context independently of admission. Only the narrow
            // operation needs validity; idle payloads cannot publish a result.
            board_update_op = !search_board_issue_valid ? BOARD_IDLE_OP
                : search_board_issue_is_null
                ? BOARD_PUSH_NULL_OP
                : !move_board_bypass_valid
                    && search_thread_phase[search_board_issue_thread] == SEARCH_PHASE_REVERSE_WAIT
                ? BOARD_REVERSE_MOVE_OP : BOARD_PUSH_MOVE_OP;
        end
    end

    // Perft uses thread zero and waits for one generation or pop response at a time.
    assign perft_move_request_accepted = (move_cmd_valid && move_cmd_ready)
        || (move_quiet_cmd_valid && move_quiet_cmd_ready)
        || (move_pop_valid && move_pop_ready);
    assign perft_move_response_valid = (move_cmd_resp_valid && move_cmd_resp_thread == ThreadID'(0))
        || (move_quiet_resp_valid && move_quiet_resp_thread == ThreadID'(0))
        || (move_pop_resp_valid && move_pop_resp_thread == ThreadID'(0));
    assign perft_move_found = move_pop_resp_valid && move_pop_resp_thread == ThreadID'(0)
        && move_pop_resp_found;

    // Move-generation commands and perft bucket pops.
    always_comb begin
        move_cmd_valid = 1'b0;
        move_cmd = MOVE_GEN_GENERATE_NOISY;
        // Preselect the entire context before valid decoding so command readiness
        // does not receive an extra valid-controlled thread, ply, or board mux.
        move_cmd_thread = search_move_issue_thread;
        move_cmd_ply = search_ply[search_move_issue_thread];
        move_cmd_board = search_board[search_move_issue_thread];
        move_cmd_in_check = search_board_in_check[search_move_issue_thread];
        move_cmd_suppress_valid = 1'b0;
        move_cmd_suppress_move = NULL_MOVE;
        move_quiet_cmd_valid = 1'b0;
        move_quiet_cmd_thread = search_quiet_issue_thread;
        move_quiet_cmd_ply = search_ply[search_quiet_issue_thread];
        move_quiet_cmd_board = search_board[search_quiet_issue_thread];
        move_quiet_cmd_in_check = search_board_in_check[search_quiet_issue_thread];
        move_quiet_cmd_suppress_valid = 1'b0;
        move_quiet_cmd_suppress_move = NULL_MOVE;
        move_pop_valid = 1'b0;
        // Shared pop continuations select only a thread; each reader uses its
        // locally owned ply without a command-selection mux.
        move_pop_thread = search_move_issue_thread;
        if (state == CTRL_PERFT_GEN_ISSUE) begin
            move_cmd_thread = ThreadID'(0);
            move_cmd_ply = search_ply[0];
            move_cmd_board = search_board[0];
            move_cmd_in_check = search_board_in_check[0];
            move_pop_thread = ThreadID'(0);
            // Move-order states have distinct encodings.
            unique case (search_stack_top[0].move_order_state)
                MOVE_ORDER_GENERATE_NOISY: begin
                    move_cmd = MOVE_GEN_GENERATE_NOISY;
                    move_cmd_valid = 1'b1;
                end
                MOVE_ORDER_GENERATE_QUIET: begin
                    move_quiet_cmd_valid = 1'b1;
                    move_quiet_cmd_thread = ThreadID'(0);
                    move_quiet_cmd_ply = search_ply[0];
                    move_quiet_cmd_board = search_board[0];
                    move_quiet_cmd_in_check = search_board_in_check[0];
                end
                MOVE_ORDER_GOOD_NOISY, MOVE_ORDER_QUIET,
                MOVE_ORDER_BAD_NOISY, MOVE_ORDER_LOW_QUIET: begin
                    move_pop_valid = 1'b1;
                end
                default: begin end
            endcase
        end else if (search_move_issue_valid) begin
            move_cmd_suppress_valid = search_stack_top[search_move_issue_thread].direct_attempted;
            move_cmd_suppress_move = search_stack_top[search_move_issue_thread].tt_move;
            move_cmd_valid = 1'b1;
            if (actions[search_move_issue_thread].direct) begin
                move_cmd = MOVE_GEN_VALIDATE_DIRECT;
                move_cmd_suppress_valid = 1'b1;
                move_cmd_suppress_move = actions[search_move_issue_thread].order_move;
            end else begin
                move_cmd = MOVE_GEN_GENERATE_NOISY;
            end
        end

        if (state == CTRL_SEARCH_RUN && search_quiet_issue_valid) begin
            move_quiet_cmd_valid = 1'b1;
            move_quiet_cmd_suppress_valid =
                search_stack_top[search_quiet_issue_thread].direct_attempted;
            move_quiet_cmd_suppress_move =
                search_stack_top[search_quiet_issue_thread].tt_move;
        end
    end

    // Publish one pending quiet-history update independently of pipeline dispatch.
    always_comb begin
        move_history_update_valid = 1'b0;
        move_history_update_thread = ThreadID'(0);
        move_history_update_color = WHITE;
        move_history_update_from = Position'(0);
        move_history_update_to = Position'(0);
        move_history_update_depth = PlyIndex'(0);
        move_history_update_failed0 = 12'd0;
        move_history_update_failed1 = 12'd0;
        move_history_update_failed2 = 12'd0;
        move_history_update_failed_count = 2'd0;
        for (int idx = 0; idx < THREAD_COUNT; idx++) begin
            if (!move_history_update_valid && history_update_pending[idx]) begin
                move_history_update_valid = 1'b1;
                move_history_update_thread = ThreadID'(idx);
                move_history_update_color = history_update_pending_color[idx];
                move_history_update_from = history_update_pending_from[idx];
                move_history_update_to = history_update_pending_to[idx];
                move_history_update_depth = history_update_pending_depth[idx];
                move_history_update_failed0 = history_update_pending_failed0[idx];
                move_history_update_failed1 = history_update_pending_failed1[idx];
                move_history_update_failed2 = history_update_pending_failed2[idx];
                move_history_update_failed_count = history_update_pending_failed_count[idx];
            end
        end
    end

    // TT probes use their selected lookup tag independently of store publication.
    always_comb begin
        tt_lookup_req_valid = search_tt_lookup_issue_valid;
        tt_lookup_req = TTLookupRequest'('0);
        tt_lookup_req.thread_id = (state == CTRL_SEARCH_RUN) ? search_tt_lookup_issue_thread : ThreadID'(0);
        tt_lookup_req.zobrist_key = search_zobrist_key[tt_lookup_req.thread_id];
        tt_lookup_req.depth = search_remaining_depth(tt_lookup_req.thread_id);
        tt_lookup_req.alpha = search_stack_top[tt_lookup_req.thread_id].alpha;
        tt_lookup_req.beta = search_stack_top[tt_lookup_req.thread_id].beta;
        tt_lookup_req.ply = search_ply[tt_lookup_req.thread_id];
    end

    // Decode each local store before arbitration selects its payload, keeping
    // scheduler selection out of bound comparison and promotion-tile lookup.
    always_comb begin
        TTStoreRequest local_stores[THREAD_COUNT];
        for (int tid = 0; tid < THREAD_COUNT; tid++) begin
            local_stores[tid] = TTStoreRequest'('0);
            local_stores[tid].zobrist_key = search_zobrist_key[tid];
            local_stores[tid].depth = search_remaining_depth(tid);
            local_stores[tid].score = search_return_score[tid];
            local_stores[tid].bound_type = tt_bound_for_score(
                search_return_score[tid], search_original_alpha(tid),
                search_stack_top[tid].beta);
            local_stores[tid].best_move = search_stack_top[tid].best_move;
            // Underpromotions cannot be represented by the external TT entry.
            if (is_promotion_move(search_board[tid], local_stores[tid].best_move)
                    && local_stores[tid].best_move.promo_piece != PROMO_QUEEN)
                local_stores[tid].best_move = NULL_MOVE;
            local_stores[tid].age = tt_age;
            local_stores[tid].ply = search_ply[tid];
        end
        tt_store_req_valid = search_tt_store_issue_valid;
        tt_store_req = local_stores[search_tt_store_issue_thread];
    end

    assign move_pop_ready = move_pop_ready_vec[move_pop_thread];

    // Independent bucket readers and move-storage initialization.
    always_comb begin
        // Each search thread can launch a bucket pop independently. The
        // shared controller consumes completed results one per cycle while
        // every reader retains its own result until selected here.
        for (int tid = 0; tid < THREAD_COUNT; tid++) begin
            move_bad_noisy_enable[tid] = 1'b0;
            move_node_init_valid[tid] = 1'b0;
            move_node_init_ply[tid] = PlyIndex'(0);
            if (search_running && search_node_init_pending[tid]) begin
                move_node_init_valid[tid] = 1'b1;
                move_node_init_ply[tid] = search_ply[tid];
            end
            move_pop_valid_vec[tid] = search_running && actions[tid].pop;
            // Every pop addresses its own thread's current ply, including shared
            // perft; keep command selection out of this payload.
            move_pop_ply_vec[tid] = search_ply[tid];
            if (move_pop_valid && move_pop_thread == ThreadID'(tid)) begin
                move_pop_valid_vec[tid] = 1'b1;
            end
            move_pop_resp_ready_vec[tid] = move_pop_resp_valid
                && move_pop_response_thread == ThreadID'(tid);
        end
    end

    // Only the accepted owner advances. Generation and bucket reads are independent.
    always_comb begin
        for (int i = 0; i < THREAD_COUNT; i++) begin
            accepts[i].board = search_board_issue_valid && search_board_issue_thread == ThreadID'(i);
            accepts[i].move_cmd = search_move_issue_valid && move_cmd_ready && search_move_issue_thread == ThreadID'(i);
            accepts[i].quiet = search_quiet_issue_valid && move_quiet_cmd_ready && search_quiet_issue_thread == ThreadID'(i);
            accepts[i].pop = move_pop_valid_vec[i] && move_pop_ready_vec[i];
            accepts[i].lookup = search_tt_lookup_issue_valid && tt_lookup_req_ready && search_tt_lookup_issue_thread == ThreadID'(i);
            accepts[i].store = search_tt_store_issue_valid && tt_store_req_ready && search_tt_store_issue_thread == ThreadID'(i);
            accepts[i].evaluate = search_eval_issue_valid && search_eval_issue_thread == ThreadID'(i);
            accepts[i].rfp = actions[i].rfp;
            accepts[i].terminal = |terminal_choices && terminal_tid == ThreadID'(i);
            accepts[i].consume_tt = search_tt_consume_valid && search_tt_consume_thread == ThreadID'(i);
            accepts[i].fold = search_return_mask[i] && return_tid == ThreadID'(i);
        end
    end

endmodule : search_scheduler
