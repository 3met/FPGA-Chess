// Select owners and format independent requests, including fast move forwarding.
import chess_defs::*;
import engine_types::*;
import chess_helpers::*;
import board_defs::*;
import engine_defs::*;
import search_defs::*;
import thread_defs::*;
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

    // Active command
    input EngineControllerRequest active_req,
    input FullBoard active_board,
    input ZobristKey active_zobrist_key,
    input PstEvalPair active_pst_eval,
    input PieceCount active_piece_count,
    input logic [6:0] new_setup_index,

    // Thread requests and live positions
    input ThreadActions actions[THREAD_COUNT],
    input ThreadSearchState thread_ctrl[THREAD_COUNT],
    input ThreadWorkingData thread_data[THREAD_COUNT],
    input HistoryUpdate thread_history[THREAD_COUNT],
    input SearchStackEntry search_stack_top[0:THREAD_COUNT-1],
    input FullBoard search_board[0:THREAD_COUNT-1],
    output ThreadAccepts accepts[THREAD_COUNT],
    output ThreadID return_tid,

    // Board issue
    output logic search_board_issue_valid,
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
    output BoardDepthContext depth_ctx,
    output BoardWindowContext window_ctx,
    output BoardCommitContext commit_ctx,
    output PlyIndex stack_write_parent_ply,
    output SearchStackEntry stack_write_entry,

    // Ordering move validation and direct board bypass
    output logic validation_req_valid,
    input logic validation_req_ready,
    output ThreadID validation_req_tid,
    output PlyIndex validation_req_ply,
    output FullBoard validation_req_board,
    output Move validation_req_move,
    input logic validation_resp_valid,
    input ThreadID validation_resp_tid,
    input logic validation_resp_pseudo_legal,
    input Move validation_resp_move,

    // Noisy generation
    output logic move_noisy_cmd_valid,
    input logic move_noisy_cmd_ready,
    output ThreadID move_noisy_cmd_thread,
    output PlyIndex move_noisy_cmd_ply,
    output FullBoard move_noisy_cmd_board,
    output logic move_noisy_cmd_in_check,
    output logic move_noisy_cmd_suppress_valid,
    output Move move_noisy_cmd_suppress_move,

    // Quiet generation
    output logic move_quiet_cmd_valid,
    input logic move_quiet_cmd_ready,
    output ThreadID move_quiet_cmd_thread,
    output PlyIndex move_quiet_cmd_ply,
    output FullBoard move_quiet_cmd_board,
    output logic move_quiet_cmd_in_check,
    output logic move_quiet_cmd_suppress_valid,
    output Move move_quiet_cmd_suppress_move,

    // Per-thread move storage
    output logic move_node_init_valid[THREAD_COUNT],
    output PlyIndex move_node_init_ply[THREAD_COUNT],
    output logic move_pop_valid_vec[THREAD_COUNT],
    input logic move_pop_ready_vec[THREAD_COUNT],
    output PlyIndex move_pop_ply_vec[THREAD_COUNT],
    input logic move_pop_resp_pending_vec[THREAD_COUNT],
    input logic move_pop_resp_valid_vec[THREAD_COUNT],
    output logic move_pop_resp_ready_vec[THREAD_COUNT],
    input logic move_pop_resp_found_vec[THREAD_COUNT],
    input Move move_pop_resp_move_vec[THREAD_COUNT],
    input MoveBucketIndex move_pop_resp_bucket_vec[THREAD_COUNT],

    // Shared pop response
    output logic move_pop_resp_valid,
    output ThreadID move_pop_resp_thread,
    output logic move_pop_resp_found,
    output Move move_pop_resp_move,
    output MoveBucketIndex move_pop_resp_bucket,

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
    input logic board_complete,
    input logic board_refresh,
    input ThreadID board_result_tid,
    output logic nnue_update_req_valid,
    output ThreadID nnue_update_req_tid,
    output SearchNnuePlan nnue_update_req,
    input logic nnue_update_req_ready,

    // NNUE evaluation
    output logic nnue_eval_req_valid,
    input logic nnue_eval_req_ready,
    output NnueEvalRequest nnue_eval_req,

    // TT lookup and store
    input TTAge tt_age,
    input logic tt_store_bank_valid,
    input logic tt_store_bank,
    output logic tt_lookup_req_valid,
    input logic tt_lookup_req_ready,
    output TTLookupRequest tt_lookup_req,
    input logic tt_lookup_resp_valid,
    input TTLookupResponse tt_lookup_resp,
    output logic tt_store_req_valid,
    input logic tt_store_req_ready,
    output TTStoreRequest tt_store_req,

    // TT response consumption and policy
    output logic tt_consume_valid,
    output ThreadID tt_consume_tid,
    output TTLookupResponse tt_consume_resp,
    output TTPolicyContext tt_issue_ctx,
    output TTPolicyContext tt_arrival_ctx,
    output TTPolicyContext tt_consume_ctx,

    // Evaluation and terminal policy
    input ThreadID nnue_eval_resp_tid,
    output EvalPolicyContext eval_ctx,
    output ThreadID terminal_req_tid,
    output logic terminal_no_move,
    output TerminalPolicyContext terminal_req_ctx
);
    logic [THREAD_COUNT-1:0] search_terminal_no_move_mask;
    logic [THREAD_COUNT-1:0] tt_transport_pending;
    SearchDispatchCursors search_dispatch;
    logic [THREAD_COUNT-1:0] search_store_mask;
    logic [THREAD_COUNT-1:0] search_board_mask;
    logic [THREAD_COUNT-1:0] validation_mask;
    logic [THREAD_COUNT-1:0] search_noisy_mask;
    logic [THREAD_COUNT-1:0] search_quiet_mask;
    logic [THREAD_COUNT-1:0] search_eval_mask;
    logic [THREAD_COUNT-1:0] search_tt_lookup_mask;
    logic [THREAD_COUNT-1:0] search_return_mask;
    logic [THREAD_COUNT-1:0] search_tt_response_mask;
    logic [THREAD_COUNT-1:0] search_null_mask;
    logic [THREAD_COUNT-1:0] search_terminal_mask;
    logic move_pop_response_pending;
    logic [THREAD_COUNT-1:0] move_pop_response_mask;
    logic [THREAD_COUNT-1:0] tt_noncolliding_lookup_mask;
    EngineControllerRequest setup_req_comb;
    logic search_eval_issue_valid;
    ThreadID search_eval_issue_thread;
    ThreadID search_tt_lookup_issue_thread;
    ThreadID search_board_issue_thread;
    logic search_noisy_issue_valid;
    logic search_quiet_issue_valid;
    logic search_tt_lookup_issue_valid;
    logic search_tt_store_issue_valid;
    logic search_null_issue_valid;
    ThreadID search_board_work_thread;
    ThreadID search_null_issue_thread;
    ThreadID search_noisy_issue_thread;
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
        move_pop_resp_found = move_pop_resp_found_vec[move_pop_resp_thread];
        move_pop_resp_move = move_pop_resp_move_vec[move_pop_resp_thread];
        move_pop_resp_bucket = move_pop_resp_bucket_vec[move_pop_resp_thread];
    end
    assign setup_req_comb = new_game_setup_request(new_setup_index);

    // Transpose local actions into lane requests. Account for shared transport
    // ownership here so it cannot change the action chosen by a thread.
    always_comb begin
        for (int idx = 0; idx < THREAD_COUNT; idx++) begin
            search_store_mask[idx] = actions[idx].store;
            search_board_mask[idx] = actions[idx].board;
            validation_mask[idx] = actions[idx].validate;
            search_noisy_mask[idx] = actions[idx].noisy;
            search_quiet_mask[idx] = actions[idx].quiet;
            search_eval_mask[idx] = actions[idx].evaluate && thread_ctrl[idx].nnue_state_valid;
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
        tt_consume_valid = search_running && |search_tt_response_mask;
        tt_consume_resp = thread_data[tt_consume_tid].tt_response;

        move_board_bypass_valid = search_running
            && ((move_pop_resp_valid && move_pop_resp_found)
                || (validation_resp_valid && validation_resp_pseudo_legal));
        // Payload selection uses only registered response ownership. The valid
        // signal above independently controls whether a board request is issued.
        move_board_bypass_pending = (move_pop_response_pending && move_pop_resp_found)
            || (validation_resp_valid && validation_resp_pseudo_legal);
        move_board_bypass_thread = move_pop_response_pending && move_pop_resp_found
            ? move_pop_resp_thread : validation_resp_tid;
        move_board_bypass_move = move_pop_response_pending && move_pop_resp_found
            ? move_pop_resp_move : validation_resp_move;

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
        validation_req_valid = search_running && |validation_mask;
        search_noisy_issue_valid = search_running
            && |search_noisy_mask;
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
                && thread_data[tid].zobrist_key[$bits(ZobristKey)-1] != tt_store_bank;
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
        .selected(move_pop_resp_thread), .cursor()
    );

    // Validation and generation can select different owners on the same cycle.
    search_arbiter #(.COUNT(THREAD_COUNT)) validation_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(validation_mask),
        .valid(validation_req_valid), .ready(validation_req_ready),
        .selected(validation_req_tid), .cursor(search_dispatch.validation)
    );

    search_arbiter #(.COUNT(THREAD_COUNT)) noisy_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(search_noisy_mask),
        .valid(search_noisy_issue_valid), .ready(move_noisy_cmd_ready),
        .selected(search_noisy_issue_thread), .cursor(search_dispatch.noisy)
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
        .valid(tt_consume_valid), .ready(1'b1),
        .selected(tt_consume_tid), .cursor(search_dispatch.tt_response)
    );

    search_arbiter #(.COUNT(THREAD_COUNT)) fold_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(search_return_mask),
        .valid(|search_return_mask), .ready(1'b1),
        .selected(return_tid), .cursor(search_dispatch.return_result)
    );

    search_arbiter #(.COUNT(THREAD_COUNT)) terminal_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(terminal_choices),
        .valid(|terminal_choices), .ready(1'b1),
        .selected(terminal_req_tid), .cursor(search_dispatch.main)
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
        slot: NnueSlot'(thread_ctrl[nnue_eval_thread].ply),
        turn: search_board[nnue_eval_thread].turn,
        piece_count: thread_data[nnue_eval_thread].piece_count,
        pst: thread_data[nnue_eval_thread].pst_eval
    };

    // A plan owns the encoder through its final feature. Exclude that owner
    // before its in-flight flag is set so another plan can start immediately.
    SearchThreadMask plan_choices;
    ThreadID plan_cursor, plan_next_thread;
    logic plan_start;
    always_comb begin
        for (int tid = 0; tid < THREAD_COUNT; tid++)
            plan_choices[tid] = thread_ctrl[tid].nnue_plan_pending && !thread_ctrl[tid].nnue_plan_inflight
                && (!nnue_update_req_valid || nnue_update_req_tid != ThreadID'(tid));

        // A fresh board result may bypass only into an idle encoder. The
        // thread captures its plan on the same edge that we capture its ID.
        plan_next_thread = |plan_choices
            ? search_select_thread(plan_choices, plan_cursor, 1'b0) : board_result_tid;
        plan_start = nnue_update_req_valid
            ? nnue_update_req_ready && |plan_choices
            : !nnue_eval_req_valid && (|plan_choices || (board_complete && board_refresh));
    end

    // Advance on acquisition, including bypasses, and hold through stalls.
    always_ff @(posedge clk) begin
        if (!core_rst_n || !search_running) begin
            nnue_update_req_valid <= 1'b0;
            nnue_update_req_tid <= '0;
            plan_cursor <= '0;
        end else if (plan_start) begin
            nnue_update_req_valid <= 1'b1;
            nnue_update_req_tid <= plan_next_thread;
            plan_cursor <= search_thread_after(plan_next_thread);
        end else if (nnue_update_req_valid && nnue_update_req_ready)
            nnue_update_req_valid <= 1'b0;
    end
    assign nnue_update_req = thread_data[nnue_update_req_tid].nnue_plan;

    // Read the live owner of each board stage after its tag register. This
    // includes the move and bucket saved on the edge of a bypassed push.
    always_comb begin
        automatic ThreadID depth_tid = search_board_tag_pipe[0];
        automatic ThreadID window_tid = search_board_tag_pipe[1];
        automatic ThreadID commit_tid = search_board_tag_pipe[2];
        depth_ctx = '{
            depth: search_stack_top[depth_tid].remaining_depth,
            legal_move_count: search_stack_top[depth_tid].legal_move_count,
            ply: thread_ctrl[depth_tid].ply,
            research: thread_ctrl[depth_tid].pvs_research,
            bucket: thread_data[depth_tid].pending_move_bucket
        };
        window_ctx = '{
            node: search_stack_top[window_tid],
            board: search_board[window_tid],
            candidate: thread_data[window_tid].pending_move,
            ply: thread_ctrl[window_tid].ply,
            in_check: thread_ctrl[window_tid].node.in_check,
            research: thread_ctrl[window_tid].pvs_research,
            return_score: thread_data[window_tid].return_score
        };
        commit_ctx = '{
            node: search_stack_top[commit_tid],
            board: search_board[commit_tid],
            candidate: thread_data[commit_tid].pending_move,
            research: thread_ctrl[commit_tid].pvs_research,
            validation_pending: thread_ctrl[commit_tid].tt_validation_pending,
            cached_reverses: thread_data[commit_tid].nnue_cached_reverses
        };
    end
    assign stack_write_parent_ply = thread_ctrl[board_result_tid].ply;
    assign stack_write_entry = search_stack_top[board_result_tid];

    // Assemble policy inputs directly from the live fields so updates are
    // visible even when successive events belong to the same thread.
    TTPolicyContext tt_context[THREAD_COUNT];
    always_comb begin
        for (int tid = 0; tid < THREAD_COUNT; tid++) begin
            tt_context[tid] = '{
                depth: search_stack_top[tid].remaining_depth,
                ply: thread_ctrl[tid].ply,
                halfmove_clock: search_board[tid].halfmove_clock,
                alpha: search_stack_top[tid].alpha,
                beta: search_stack_top[tid].beta,
                zero_window: search_stack_top[tid].zero_window_node,
                entered_by_null: search_stack_top[tid].entered_by_null,
                in_check: thread_ctrl[tid].node.in_check,
                seen_before: thread_ctrl[tid].repetition_seen_before,
                validation_forced: thread_ctrl[tid].tt_validation_forced,
                history_required: thread_ctrl[tid].tt_history_required,
                validation_passed: thread_ctrl[tid].tt_validation_passed
            };
        end
    end

    // A returning score, incoming probe and buffered hit may all differ from
    // the thread selected for a new lookup or a terminal result.
    assign tt_issue_ctx = tt_context[search_tt_lookup_issue_thread];
    assign tt_arrival_ctx = tt_context[tt_lookup_resp.thread_id];
    assign tt_consume_ctx = tt_context[tt_consume_tid];
    assign eval_ctx = '{
        depth: search_stack_top[nnue_eval_resp_tid].remaining_depth,
        alpha: search_stack_top[nnue_eval_resp_tid].alpha,
        beta: search_stack_top[nnue_eval_resp_tid].beta,
        stand_pat: thread_ctrl[nnue_eval_resp_tid].eval_is_stand_pat,
        rfp: thread_ctrl[nnue_eval_resp_tid].eval_is_rfp,
        futility: thread_ctrl[nnue_eval_resp_tid].eval_is_futility
    };
    assign terminal_req_ctx = '{
        ply: thread_ctrl[terminal_req_tid].ply,
        best_score: search_stack_top[terminal_req_tid].best_score,
        has_legal: search_stack_top[terminal_req_tid].has_legal,
        qsearch: actions[terminal_req_tid].qsearch,
        in_check: thread_ctrl[terminal_req_tid].node.in_check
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
        // wide payloads from that stable ownership, outside live admission.
        if (is_search_operation(active_req.operation)) begin
            board_update_in = search_board[search_board_issue_thread];
            board_update_zobrist_in = thread_data[search_board_issue_thread].zobrist_key;
            board_update_pst_in = thread_data[search_board_issue_thread].pst_eval;
            board_update_piece_count_in = thread_data[search_board_issue_thread].piece_count;
            board_update_ply = thread_ctrl[search_board_issue_thread].ply;
            board_update_move = move_board_bypass_pending
                ? move_board_bypass_move
                : |search_board_mask
                ? thread_data[search_board_work_thread].pending_move : NULL_MOVE;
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
        end else if (search_running) begin
            // Select wide context independently of admission. Only the narrow
            // operation needs validity; idle payloads cannot publish a result.
            board_update_op = !search_board_issue_valid ? BOARD_IDLE_OP
                : search_board_issue_is_null
                ? BOARD_PUSH_NULL_OP
                : !move_board_bypass_valid
                    && thread_ctrl[search_board_issue_thread].state == SEARCH_STATE_REVERSE_WAIT
                ? BOARD_REVERSE_MOVE_OP : BOARD_PUSH_MOVE_OP;
        end
    end

    // Select operands independently of admission so backpressure stays off
    // the wide board muxes. Only generation needs the suppression metadata.
    assign validation_req_ply = thread_ctrl[validation_req_tid].ply;
    assign validation_req_board = search_board[validation_req_tid];
    assign validation_req_move = actions[validation_req_tid].order_move;

    assign move_noisy_cmd_valid = search_noisy_issue_valid;
    assign move_noisy_cmd_thread = search_noisy_issue_thread;
    assign move_noisy_cmd_ply = thread_ctrl[search_noisy_issue_thread].ply;
    assign move_noisy_cmd_board = search_board[search_noisy_issue_thread];
    assign move_noisy_cmd_in_check = thread_ctrl[search_noisy_issue_thread].node.in_check;
    assign move_noisy_cmd_suppress_valid = search_stack_top[search_noisy_issue_thread].direct_attempted;
    assign move_noisy_cmd_suppress_move = search_stack_top[search_noisy_issue_thread].tt_move;

    assign move_quiet_cmd_valid = search_quiet_issue_valid;
    assign move_quiet_cmd_thread = search_quiet_issue_thread;
    assign move_quiet_cmd_ply = thread_ctrl[search_quiet_issue_thread].ply;
    assign move_quiet_cmd_board = search_board[search_quiet_issue_thread];
    assign move_quiet_cmd_in_check = thread_ctrl[search_quiet_issue_thread].node.in_check;
    assign move_quiet_cmd_suppress_valid = search_stack_top[search_quiet_issue_thread].direct_attempted;
    assign move_quiet_cmd_suppress_move = search_stack_top[search_quiet_issue_thread].tt_move;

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
            if (!move_history_update_valid && thread_history[idx].pending) begin
                move_history_update_valid = 1'b1;
                move_history_update_thread = ThreadID'(idx);
                move_history_update_color = thread_history[idx].color;
                move_history_update_from = thread_history[idx].from_pos;
                move_history_update_to = thread_history[idx].to_pos;
                move_history_update_depth = thread_history[idx].depth;
                move_history_update_failed0 = thread_history[idx].failed0;
                move_history_update_failed1 = thread_history[idx].failed1;
                move_history_update_failed2 = thread_history[idx].failed2;
                move_history_update_failed_count = thread_history[idx].failed_count;
            end
        end
    end

    // TT probes use their selected lookup tag independently of store publication.
    always_comb begin
        tt_lookup_req_valid = search_tt_lookup_issue_valid;
        tt_lookup_req = TTLookupRequest'('0);
        tt_lookup_req.thread_id = (state == CTRL_SEARCH_RUN) ? search_tt_lookup_issue_thread : ThreadID'(0);
        tt_lookup_req.zobrist_key = thread_data[tt_lookup_req.thread_id].zobrist_key;
        tt_lookup_req.depth = search_remaining_depth(tt_lookup_req.thread_id);
        tt_lookup_req.alpha = search_stack_top[tt_lookup_req.thread_id].alpha;
        tt_lookup_req.beta = search_stack_top[tt_lookup_req.thread_id].beta;
        tt_lookup_req.ply = thread_ctrl[tt_lookup_req.thread_id].ply;
    end

    // Decode each local store before arbitration selects its payload, keeping
    // scheduler selection out of bound comparison and promotion-tile lookup.
    always_comb begin
        TTStoreRequest local_stores[THREAD_COUNT];
        for (int tid = 0; tid < THREAD_COUNT; tid++) begin
            local_stores[tid] = TTStoreRequest'('0);
            local_stores[tid].zobrist_key = thread_data[tid].zobrist_key;
            local_stores[tid].depth = search_remaining_depth(tid);
            local_stores[tid].score = thread_data[tid].return_score;
            local_stores[tid].bound_type = tt_bound_for_score(
                thread_data[tid].return_score, search_original_alpha(tid),
                search_stack_top[tid].beta);
            local_stores[tid].best_move = search_stack_top[tid].best_move;
            // Underpromotions cannot be represented by the external TT entry.
            if (is_promotion_move(search_board[tid], local_stores[tid].best_move)
                    && local_stores[tid].best_move.promo_piece != PROMO_QUEEN)
                local_stores[tid].best_move = NULL_MOVE;
            local_stores[tid].age = tt_age;
            local_stores[tid].ply = thread_ctrl[tid].ply;
        end
        tt_store_req_valid = search_tt_store_issue_valid;
        tt_store_req = local_stores[search_tt_store_issue_thread];
    end

    // Independent bucket readers and move-storage initialization.
    always_comb begin
        // Each search thread can launch a bucket pop independently. The
        // shared controller consumes completed results one per cycle while
        // every reader retains its own result until selected here.
        for (int tid = 0; tid < THREAD_COUNT; tid++) begin
            move_node_init_valid[tid] = 1'b0;
            move_node_init_ply[tid] = PlyIndex'(0);
            if (search_running && thread_ctrl[tid].node_init_pending) begin
                move_node_init_valid[tid] = 1'b1;
                move_node_init_ply[tid] = thread_ctrl[tid].ply;
            end
            move_pop_valid_vec[tid] = search_running && actions[tid].pop;
            move_pop_ply_vec[tid] = thread_ctrl[tid].ply;
            move_pop_resp_ready_vec[tid] = move_pop_resp_valid
                && move_pop_resp_thread == ThreadID'(tid);
        end
    end

    // Only the accepted owner advances. Generation and bucket reads are independent.
    always_comb begin
        for (int i = 0; i < THREAD_COUNT; i++) begin
            accepts[i].board = search_board_issue_valid && search_board_issue_thread == ThreadID'(i);
            accepts[i].validate = validation_req_valid && validation_req_ready && validation_req_tid == ThreadID'(i);
            accepts[i].noisy = search_noisy_issue_valid && move_noisy_cmd_ready && search_noisy_issue_thread == ThreadID'(i);
            accepts[i].quiet = search_quiet_issue_valid && move_quiet_cmd_ready && search_quiet_issue_thread == ThreadID'(i);
            accepts[i].pop = move_pop_valid_vec[i] && move_pop_ready_vec[i];
            accepts[i].lookup = search_tt_lookup_issue_valid && tt_lookup_req_ready && search_tt_lookup_issue_thread == ThreadID'(i);
            accepts[i].store = search_tt_store_issue_valid && tt_store_req_ready && search_tt_store_issue_thread == ThreadID'(i);
            accepts[i].evaluate = search_eval_issue_valid && search_eval_issue_thread == ThreadID'(i);
            accepts[i].rfp = actions[i].rfp;
            accepts[i].terminal = |terminal_choices && terminal_req_tid == ThreadID'(i);
            accepts[i].consume_tt = tt_consume_valid && tt_consume_tid == ThreadID'(i);
            accepts[i].fold = search_return_mask[i] && return_tid == ThreadID'(i);
        end
    end

endmodule : search_scheduler
