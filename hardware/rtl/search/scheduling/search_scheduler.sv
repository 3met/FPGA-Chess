// Select owners and format independent requests, including perft and fast move forwarding.
import chess_defs::*;
import chess_helpers::*;
import board_update_pipeline_defs::*;
import engine_defs::*;
import search_defs::*;
import move_generator_defs::*;
import nnue_defs::*;
import tt_defs::*;
import search_policy_defs::*;

module search_scheduler #(
    parameter int SEARCH_THREAD_COUNT = THREAD_COUNT,
    parameter int SEARCH_STACK_DEPTH = MAX_PLY_COUNT
) (
    input SearchControllerState state,
    input EngineControllerRequest active_req,
    input FullBoard active_board,
    input ZobristKey active_zobrist_key,
    input PstEvalPair active_pst_eval,
    input PieceCount active_piece_count,
    input logic [6:0] new_setup_index,
    input logic search_board_inflight[0:SEARCH_THREAD_COUNT-1],
    input logic search_move_inflight[0:SEARCH_THREAD_COUNT-1],
    input logic search_generation_inflight[0:SEARCH_THREAD_COUNT-1],
    input PlyIndex search_generation_ply[0:SEARCH_THREAD_COUNT-1],
    input logic search_tt_lookup_inflight[0:SEARCH_THREAD_COUNT-1],
    input logic search_tt_response_pending[0:SEARCH_THREAD_COUNT-1],
    input logic search_tt_validation_pending[0:SEARCH_THREAD_COUNT-1],
    input TTLookupResponse search_tt_response[0:SEARCH_THREAD_COUNT-1],
    input Move search_pending_move[0:SEARCH_THREAD_COUNT-1],
    input FullBoard search_board[0:SEARCH_THREAD_COUNT-1],
    input logic search_board_in_check[0:SEARCH_THREAD_COUNT-1],
    input ZobristKey search_zobrist_key[0:SEARCH_THREAD_COUNT-1],
    input PstEvalPair search_pst_eval[0:SEARCH_THREAD_COUNT-1],
    input PieceCount search_piece_count[0:SEARCH_THREAD_COUNT-1],
    input SearchStackEntry search_stack_top[0:SEARCH_THREAD_COUNT-1],
    input PlyIndex search_ply[0:SEARCH_THREAD_COUNT-1],
    input Move search_completed_best_move,
    input SearchThreadPhase search_thread_phase[0:SEARCH_THREAD_COUNT-1],
    input EvalScore search_return_score[0:SEARCH_THREAD_COUNT-1],
    input logic search_return_valid[0:SEARCH_THREAD_COUNT-1],
    input logic search_futility_eval_pending[0:SEARCH_THREAD_COUNT-1],
    input logic move_cmd_ready,
    input logic move_cmd_resp_valid,
    input ThreadID move_cmd_resp_thread,
    input logic move_cmd_resp_direct_valid,
    input Move move_cmd_resp_direct_move,
    input logic move_quiet_cmd_ready,
    input logic move_pop_ready_vec[SEARCH_THREAD_COUNT],
    input logic search_node_init_pending[SEARCH_THREAD_COUNT],
    input logic search_node_init_done[SEARCH_THREAD_COUNT],
    input PlyIndex move_pop_resp_ply_vec[SEARCH_THREAD_COUNT],
    input logic move_pop_resp_valid_vec[SEARCH_THREAD_COUNT],
    input logic move_pop_resp_found_vec[SEARCH_THREAD_COUNT],
    input logic move_pop_resp_pending_vec[SEARCH_THREAD_COUNT],
    input Move move_pop_resp_move_vec[SEARCH_THREAD_COUNT],
    input MoveBucketIndex move_pop_resp_bucket_vec[SEARCH_THREAD_COUNT],
    input logic history_update_pending[0:SEARCH_THREAD_COUNT-1],
    input Color history_update_pending_color[0:SEARCH_THREAD_COUNT-1],
    input Position history_update_pending_from[0:SEARCH_THREAD_COUNT-1],
    input Position history_update_pending_to[0:SEARCH_THREAD_COUNT-1],
    input PlyIndex history_update_pending_depth[0:SEARCH_THREAD_COUNT-1],
    input logic [11:0] history_update_pending_failed0[0:SEARCH_THREAD_COUNT-1],
    input logic [11:0] history_update_pending_failed1[0:SEARCH_THREAD_COUNT-1],
    input logic [11:0] history_update_pending_failed2[0:SEARCH_THREAD_COUNT-1],
    input logic [1:0] history_update_pending_failed_count[0:SEARCH_THREAD_COUNT-1],
    input logic nnue_build_busy,
    input logic nnue_state_valid[0:SEARCH_THREAD_COUNT-1],
    input logic tt_store_bank_valid,
    input logic tt_store_bank,
    input logic tt_lookup_req_ready,
    input logic tt_lookup_resp_valid,
    input TTLookupResponse tt_lookup_resp,
    input logic tt_store_req_ready,
    input TTAge tt_age,
    input logic search_live,
    input logic search_running,
    input logic core_rst_n,
    input logic clk,
    input logic req_valid,
    input EngineControllerRequest req,
    output logic [SEARCH_THREAD_COUNT-1:0] search_terminal_no_move_mask,
    output BoardOp board_update_op,
    output FullBoard board_update_in,
    output ZobristKey board_update_zobrist_in,
    output PstEvalPair board_update_pst_in,
    output PieceCount board_update_piece_count_in,
    output Move board_update_move,
    output logic [6:0] board_update_set_data,
    output ThreadID board_update_thread_id,
    output PlyIndex board_update_ply,
    output logic move_cmd_valid,
    output MoveGenCommand move_cmd,
    output ThreadID move_cmd_thread,
    output PlyIndex move_cmd_ply,
    output FullBoard move_cmd_board,
    output logic move_cmd_in_check,
    output logic move_cmd_suppress_valid,
    output Move move_cmd_suppress_move,
    output logic move_quiet_cmd_valid,
    output ThreadID move_quiet_cmd_thread,
    output PlyIndex move_quiet_cmd_ply,
    output FullBoard move_quiet_cmd_board,
    output logic move_quiet_cmd_in_check,
    output logic move_quiet_cmd_suppress_valid,
    output Move move_quiet_cmd_suppress_move,
    output logic move_pop_valid,
    output logic move_pop_ready,
    output logic move_pop_resp_valid,
    output ThreadID move_pop_resp_thread,
    output logic move_pop_resp_found,
    output Move move_pop_resp_move,
    output MoveBucketIndex move_pop_resp_bucket,
    output logic move_pop_valid_vec[SEARCH_THREAD_COUNT],
    output logic move_node_init_valid[SEARCH_THREAD_COUNT],
    output PlyIndex move_node_init_ply[SEARCH_THREAD_COUNT],
    output logic search_node_init_request[SEARCH_THREAD_COUNT],
    output logic move_bad_noisy_enable[SEARCH_THREAD_COUNT],
    output PlyIndex move_pop_ply_vec[SEARCH_THREAD_COUNT],
    output logic move_pop_resp_ready_vec[SEARCH_THREAD_COUNT],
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
    output logic tt_lookup_req_valid,
    output TTLookupRequest tt_lookup_req,
    output logic tt_store_req_valid,
    output TTStoreRequest tt_store_req,
    output logic search_board_issue_valid,
    output logic search_eval_issue_valid,
    output logic search_tt_consume_valid,
    output logic search_board_issue_is_null,
    output ThreadID search_board_issue_thread,
    output ThreadID search_eval_issue_thread,
    output ThreadID search_tt_lookup_issue_thread,
    output ThreadID search_tt_consume_thread,
    output TTLookupResponse search_tt_consume_response,
    output ThreadID return_tid,
    output ThreadID terminal_tid,
    output logic terminal_no_move,
    output ThreadAccepts accepts[SEARCH_THREAD_COUNT]
);
    logic [SEARCH_THREAD_COUNT-1:0] tt_transport_pending;
    SearchDispatchCursors search_dispatch;
    logic [SEARCH_THREAD_COUNT-1:0] search_store_mask;
    logic [SEARCH_THREAD_COUNT-1:0] search_board_mask;
    logic [SEARCH_THREAD_COUNT-1:0] search_move_mask;
    logic [SEARCH_THREAD_COUNT-1:0] search_quiet_mask;
    logic [SEARCH_THREAD_COUNT-1:0] search_eval_mask;
    logic [SEARCH_THREAD_COUNT-1:0] search_tt_lookup_mask;
    logic [SEARCH_THREAD_COUNT-1:0] search_return_mask;
    logic [SEARCH_THREAD_COUNT-1:0] search_tt_response_mask;
    logic [SEARCH_THREAD_COUNT-1:0] search_null_mask;
    logic [SEARCH_THREAD_COUNT-1:0] search_terminal_mask;
    ThreadID move_pop_thread;
    PlyIndex move_pop_resp_ply;
    logic search_direct_command[SEARCH_THREAD_COUNT];
    logic move_pop_response_pending;
    logic [SEARCH_THREAD_COUNT-1:0] move_pop_response_mask;
    ThreadID move_pop_response_thread;
    ThreadID move_pop_response_rr;
    logic [SEARCH_THREAD_COUNT-1:0] tt_noncolliding_lookup_mask;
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
    typedef logic [SEARCH_THREAD_COUNT-1:0] SearchThreadMask;

    // Even depth-zero requests select a root move; only descendants enter quiescence.
    function automatic logic search_in_qsearch(input ThreadID thread);
        return search_ply[thread] != PlyIndex'(0)
            && search_stack_top[thread].remaining_depth == SearchDepth'(0);
    endfunction : search_in_qsearch

    function automatic logic search_thread_ready(input int thread_index);
        return search_thread_phase[thread_index] == SEARCH_PHASE_READY;
    endfunction : search_thread_ready

    function automatic logic should_probe_search_tt(input ThreadID thread, input PlyIndex ply);
        return !(ply == PlyIndex'(0) && thread != ThreadID'(0));
    endfunction : should_probe_search_tt

    // Draw shortcuts apply below the root; the root must compare legal moves.
    function automatic logic search_fifty_move_draw(input int thread_index);
        return search_ply[thread_index] != PlyIndex'(0)
            && search_board[thread_index].halfmove_clock >= HalfmoveClock'(100);
    endfunction : search_fifty_move_draw

    // A checked child at the draw threshold must first prove an evasion
    // exists: checkmate ends the game before a fifty-move draw can be claimed.
    function automatic logic search_thread_terminal_ready(input int thread_index);
        return search_thread_ready(thread_index)
            && ((search_fifty_move_draw(thread_index)
                    && (!search_board_in_check[thread_index]
                        || search_stack_top[thread_index].has_legal))
                || search_stack_top[thread_index].move_order_state == MOVE_ORDER_DONE);
    endfunction : search_thread_terminal_ready

    // Keep TT arbitration independent of the later alpha/beta decisions. This
    // avoids placing the null-window adder ahead of the multi-thread TT index.
    function automatic logic search_thread_tt_lookup_ready(input int thread_index);
        return search_thread_ready(thread_index)
            && !search_thread_terminal_ready(thread_index)
            && !search_fifty_move_draw(thread_index)
            && !search_in_qsearch(ThreadID'(thread_index))
            && !search_stack_top[thread_index].tt_checked
            && should_probe_search_tt(
                ThreadID'(thread_index), search_ply[thread_index])
            && !search_tt_lookup_inflight[thread_index];
    endfunction : search_thread_tt_lookup_ready

    function automatic logic search_thread_store_pending(input int thread_index);
        return search_thread_phase[thread_index] == SEARCH_PHASE_STORE_PUBLISH;
    endfunction : search_thread_store_pending

    function automatic logic search_thread_return_pending(input int thread_index);
        return search_thread_phase[thread_index] == SEARCH_PHASE_MOVE_WAIT
            && search_return_valid[thread_index]
            && !search_move_inflight[thread_index];
    endfunction : search_thread_return_pending

    function automatic logic search_thread_tt_response_pending(input int thread_index);
        return search_thread_phase[thread_index] == SEARCH_PHASE_TT_WAIT
            && search_tt_response_pending[thread_index]
            && !search_tt_lookup_inflight[thread_index];
    endfunction : search_thread_tt_response_pending

    function automatic logic search_thread_board_pending(input int thread_index);
        return search_thread_phase[thread_index] == SEARCH_PHASE_BOARD_WAIT
            && !search_board_inflight[thread_index];
    endfunction : search_thread_board_pending

    function automatic logic search_thread_reverse_pending(input int thread_index);
        return search_thread_phase[thread_index] == SEARCH_PHASE_REVERSE_WAIT
            && !search_generation_inflight[thread_index]
            && !search_board_inflight[thread_index];
    endfunction : search_thread_reverse_pending

    function automatic logic search_thread_rfp_ready(input int thread_index);
        return search_thread_ready(thread_index)
            // Resolve the retained TT move before any entry-time pruning can
            // return this node or replace its probe context with a null child.
            && !search_tt_validation_pending[thread_index]
            && !search_thread_terminal_ready(thread_index)
            && !search_thread_tt_lookup_ready(thread_index)
            && search_stack_top[thread_index].tt_checked
            && !search_stack_top[thread_index].rfp_checked
            && search_stack_top[thread_index].rfp_eligible;
    endfunction : search_thread_rfp_ready

    function automatic logic search_thread_null_ready(input int thread_index);
        return search_thread_ready(thread_index)
            && !search_tt_validation_pending[thread_index]
            && !search_generation_inflight[thread_index]
            && !search_thread_terminal_ready(thread_index)
            && !search_thread_tt_lookup_ready(thread_index)
            && !search_thread_rfp_ready(thread_index)
            && search_stack_top[thread_index].tt_checked
            && !search_stack_top[thread_index].null_attempted
            && search_stack_top[thread_index].unit_window
            && search_stack_top[thread_index].null_eligible;
    endfunction : search_thread_null_ready

    function automatic logic search_thread_eval_ready(input int thread_index);
        return search_thread_ready(thread_index)
            && !search_tt_validation_pending[thread_index]
            && !search_thread_terminal_ready(thread_index)
            && !search_fifty_move_draw(thread_index)
            && !search_thread_tt_lookup_ready(thread_index)
            && (search_thread_rfp_ready(thread_index)
                || (!search_thread_null_ready(thread_index)
                    && (search_futility_eval_pending[thread_index]
                        || (search_in_qsearch(ThreadID'(thread_index))
                            && !search_stack_top[thread_index].stand_pat_done)
                        || int'(search_ply[thread_index]) >= SEARCH_STACK_DEPTH - 1)));
    endfunction : search_thread_eval_ready

    // Select requests from thread state alone; destination readiness depends on
    // the selected tags and is checked only when accepting the request.
    function automatic logic search_thread_move_ready(input int thread_index);
        automatic MoveOrderState order_state =
            search_stack_top[thread_index].move_order_state;
        return search_thread_ready(thread_index)
            // Child TT/evaluation work can overlap parent generation, but
            // moving deeper or allocating moves needs final parent bounds.
            && (!search_generation_inflight[thread_index]
                || search_ply[thread_index] == search_generation_ply[thread_index])
            && !search_thread_terminal_ready(thread_index)
            && !search_thread_tt_lookup_ready(thread_index)
            && !search_thread_null_ready(thread_index)
            && !search_thread_eval_ready(thread_index)
            && order_state != MOVE_ORDER_GENERATE_QUIET
            && !search_move_inflight[thread_index];
    endfunction : search_thread_move_ready

    function automatic logic search_thread_quiet_ready(input int thread_index);
        return search_thread_ready(thread_index)
            && !search_thread_terminal_ready(thread_index)
            && !search_thread_tt_lookup_ready(thread_index)
            && !search_thread_null_ready(thread_index)
            && !search_thread_eval_ready(thread_index)
            && search_stack_top[thread_index].move_order_state
                == MOVE_ORDER_GENERATE_QUIET
            && !search_generation_inflight[thread_index]
            && !search_move_inflight[thread_index];
    endfunction : search_thread_quiet_ready

    // Expired-clock root scores must not escape into a clock-independent TT entry.
    function automatic Move root_hint_for_thread(input ThreadID thread);
        // The primary thread follows the previous iteration's PV. Helpers use
        // normal legal move order, creating position-dependent diversification
        // without assuming opening-position moves are legal.
        return thread == ThreadID'(0) ? search_completed_best_move : NULL_MOVE;
    endfunction : root_hint_for_thread

    function automatic Move ordering_move_for_thread(input ThreadID thread);
        // Keep the primary root transactional: the preceding iteration's PV
        // must be searched before a shared-TT hint can introduce a challenger.
        if (thread == ThreadID'(0) && search_ply[thread] == PlyIndex'(0)
                && !search_in_qsearch(thread) && !is_null_move(search_completed_best_move))
            return search_completed_best_move;
        if (search_stack_top[thread].has_tt_move)
            return search_stack_top[thread].tt_move;
        if (search_ply[thread] == PlyIndex'(0) && !search_in_qsearch(thread))
            return root_hint_for_thread(thread);
        return NULL_MOVE;
    endfunction : ordering_move_for_thread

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
        for (int tid = 0; tid < SEARCH_THREAD_COUNT; tid++) begin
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

    // Classify ready work and choose a context for each shared pipeline.
    always_comb begin
        search_store_mask = '0;
        search_board_mask = '0;
        search_move_mask = '0;
        search_quiet_mask = '0;
        search_eval_mask = '0;
        search_tt_lookup_mask = '0;
        search_return_mask = '0;
        search_tt_response_mask = '0;
        search_null_mask = '0;
        search_terminal_mask = '0;
        search_terminal_no_move_mask = '0;
        for (int idx = 0; idx < SEARCH_THREAD_COUNT; idx++) begin
            automatic Move order_move = ordering_move_for_thread(ThreadID'(idx));
            automatic logic direct_init_needed;
            automatic logic null_init_needed = search_thread_null_ready(idx);
            // Decode command kind before thread selection so a wide move mux
            // and null-move comparison do not follow shared arbitration.
            search_direct_command[idx] = search_stack_top[idx].move_order_state == MOVE_ORDER_DIRECT
                && !is_null_move(order_move);
            direct_init_needed = search_thread_move_ready(idx) && search_direct_command[idx];
            search_node_init_request[idx]
                = !search_node_init_done[idx]
                    && (direct_init_needed || null_init_needed);
            search_store_mask[idx] = search_thread_store_pending(idx);
            search_board_mask[idx] = search_thread_board_pending(idx)
                || search_thread_reverse_pending(idx);
            // Only generation/direct commands share lane arbitration; bucket
            // pops use each thread's independent ready/valid channel.
            search_move_mask[idx] = search_thread_move_ready(idx)
                && !move_state_uses_pop(search_stack_top[idx].move_order_state)
                && !search_node_init_request[idx];
            search_quiet_mask[idx] = search_thread_quiet_ready(idx);
            search_eval_mask[idx] = search_thread_eval_ready(idx)
                && nnue_state_valid[idx];
            search_tt_lookup_mask[idx] = search_thread_tt_lookup_ready(idx)
                && !tt_transport_pending[idx];
            search_return_mask[idx] = search_thread_return_pending(idx);
            search_tt_response_mask[idx] = search_thread_tt_response_pending(idx);
            search_null_mask[idx] = search_thread_null_ready(idx)
                && !search_node_init_request[idx];
            search_terminal_mask[idx] = search_thread_terminal_ready(idx);
            search_terminal_no_move_mask[idx] = search_terminal_mask[idx]
                && search_stack_top[idx].move_order_state == MOVE_ORDER_DONE
                && !(search_fifty_move_draw(idx)
                    && search_stack_top[idx].has_legal);
        end
    end

    // Ready never selects a new payload. Bypass candidates are retained in the
    // thread even when a simultaneous pop or cancellation prevents forwarding.
    always_comb begin
        // Always consume a registered response. Keeping backend response
        // routing separate from score/window decisions breaks the bypass path
        // through TT classification into the board and move schedulers.
        search_tt_consume_valid = search_live && |search_tt_response_mask;
        search_tt_consume_response = search_tt_response[search_tt_consume_thread];

        move_board_bypass_valid = search_live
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
        search_null_issue_valid = (search_live)
            && !move_board_bypass_valid
            && !(|search_board_mask)
            && |search_null_mask;
        search_board_issue_valid = (search_live)
            // Match the physical board port's immediate Kill suppression:
            // drain must never receive a valid tag for an idle operation.
            && !(req_valid && req.operation == ENGINE_CTRL_KILL)
            && (move_board_bypass_valid
                || |search_board_mask
                || search_null_issue_valid);
        search_move_issue_valid = (search_live)
            && |search_move_mask;
        search_quiet_issue_valid = (search_live)
            && |search_quiet_mask;
        search_eval_issue_valid = (search_live)
            && !nnue_build_busy
            && |search_eval_mask;
        search_tt_lookup_issue_valid = (search_live)
            && |search_tt_lookup_mask;
        search_tt_store_issue_valid = (search_live)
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
        for (int tid = 0; tid < SEARCH_THREAD_COUNT; tid++)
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
        if (index >= SEARCH_THREAD_COUNT) begin
            return index - SEARCH_THREAD_COUNT;
        end
        return index;
    endfunction : search_wrap_thread_index

    function automatic ThreadID search_thread_after(input ThreadID thread);
        if (int'(thread) >= SEARCH_THREAD_COUNT - 1) begin
            return ThreadID'(0);
        end
        return ThreadID'(int'(thread) + 1);
    endfunction : search_thread_after

    // The primary thread has priority whenever it is eligible; helper threads
    // are selected round-robin from the subsystem-specific cursor.
    function automatic ThreadID search_select_thread(
        input SearchThreadMask ready_mask,
        input ThreadID cursor
    );
        if (ready_mask[0]) return ThreadID'(0);
        for (int offset = 0; offset < SEARCH_THREAD_COUNT; offset++) begin
            automatic int idx = search_wrap_thread_index(int'(cursor) + offset);
            if (ready_mask[idx]) return ThreadID'(idx);
        end
        return ThreadID'(0);
    endfunction : search_select_thread

    ThreadID board_cursor;
    assign search_dispatch.board = board_cursor;
    assign search_board_work_thread = search_select_thread(search_board_mask, search_dispatch.board);
    assign search_null_issue_thread = search_select_thread(search_null_mask, search_dispatch.board);
    always_ff @(posedge clk) begin
        if (!core_rst_n || !search_running) board_cursor <= '0;
        else if (search_board_issue_valid && search_board_issue_thread != 0)
            board_cursor <= search_thread_after(search_board_issue_thread);
    end

    search_arbiter #(.COUNT(SEARCH_THREAD_COUNT)) pop_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(move_pop_response_mask),
        .valid(move_pop_resp_valid), .ready(1'b1),
        .selected(move_pop_response_thread), .cursor(move_pop_response_rr)
    );

    search_arbiter #(.COUNT(SEARCH_THREAD_COUNT)) move_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(search_move_mask),
        .valid(search_move_issue_valid), .ready(move_cmd_ready),
        .selected(search_move_issue_thread), .cursor(search_dispatch.move)
    );

    search_arbiter #(.COUNT(SEARCH_THREAD_COUNT)) quiet_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(search_quiet_mask),
        .valid(search_quiet_issue_valid), .ready(move_quiet_cmd_ready),
        .selected(search_quiet_issue_thread), .cursor(search_dispatch.quiet)
    );

    search_arbiter #(.COUNT(SEARCH_THREAD_COUNT)) eval_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(search_eval_mask),
        .valid(search_eval_issue_valid), .ready(1'b1),
        .selected(search_eval_issue_thread), .cursor(search_dispatch.eval)
    );

    search_arbiter #(.COUNT(SEARCH_THREAD_COUNT)) lookup_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(probe_choices),
        .valid(search_tt_lookup_issue_valid), .ready(tt_lookup_req_ready),
        .selected(search_tt_lookup_issue_thread), .cursor(search_dispatch.tt_lookup)
    );

    search_arbiter #(.COUNT(SEARCH_THREAD_COUNT)) store_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(search_store_mask),
        .valid(search_tt_store_issue_valid), .ready(tt_store_req_ready),
        .selected(search_tt_store_issue_thread), .cursor(search_dispatch.tt_store)
    );

    search_arbiter #(.COUNT(SEARCH_THREAD_COUNT)) consume_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(search_tt_response_mask),
        .valid(search_tt_consume_valid), .ready(1'b1),
        .selected(search_tt_consume_thread), .cursor(search_dispatch.tt_response)
    );

    search_arbiter #(.COUNT(SEARCH_THREAD_COUNT)) fold_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(search_return_mask),
        .valid(|search_return_mask), .ready(1'b1),
        .selected(return_tid), .cursor(search_dispatch.return_result)
    );

    search_arbiter #(.COUNT(SEARCH_THREAD_COUNT)) terminal_arbiter (
        .clk, .clear(!core_rst_n || !search_running), .requests(terminal_choices),
        .valid(|terminal_choices), .ready(1'b1),
        .selected(terminal_tid), .cursor(search_dispatch.main)
    );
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
        end else if (state == CTRL_PERFT_GEN_WAIT
                && move_pop_resp_valid && move_pop_resp_thread == ThreadID'(0)
                && move_pop_resp_found) begin
            board_update_op = BOARD_PUSH_MOVE_OP;
        end else if (state == CTRL_PERFT_PUSH_ISSUE || state == CTRL_PERFT_REVERSE_ISSUE) begin
            board_update_op = (state == CTRL_PERFT_REVERSE_ISSUE) ? BOARD_REVERSE_MOVE_OP : BOARD_PUSH_MOVE_OP;
        end else if (state == CTRL_SEARCH_RUN
                && !(req_valid && req.operation == ENGINE_CTRL_KILL)) begin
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
            if (search_direct_command[search_move_issue_thread]) begin
                move_cmd = MOVE_GEN_VALIDATE_DIRECT;
                move_cmd_suppress_valid = 1'b1;
                move_cmd_suppress_move = ordering_move_for_thread(search_move_issue_thread);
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
        for (int idx = 0; idx < SEARCH_THREAD_COUNT; idx++) begin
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
        TTStoreRequest local_stores[SEARCH_THREAD_COUNT];
        for (int tid = 0; tid < SEARCH_THREAD_COUNT; tid++) begin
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
        for (int tid = 0; tid < SEARCH_THREAD_COUNT; tid++) begin
            automatic MoveOrderState order_state = search_stack_top[tid].move_order_state;
            move_bad_noisy_enable[tid] = 1'b0;
            move_node_init_valid[tid] = 1'b0;
            move_node_init_ply[tid] = PlyIndex'(0);
            if (search_live && search_node_init_pending[tid]) begin
                move_node_init_valid[tid] = 1'b1;
                move_node_init_ply[tid] = search_ply[tid];
            end
            move_pop_valid_vec[tid] = search_live
                && search_thread_move_ready(tid) && move_state_uses_pop(order_state);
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
        for (int i = 0; i < SEARCH_THREAD_COUNT; i++) begin
            accepts[i].board = search_board_issue_valid && search_board_issue_thread == ThreadID'(i);
            accepts[i].move_cmd = search_move_issue_valid && move_cmd_ready && search_move_issue_thread == ThreadID'(i);
            accepts[i].quiet = search_quiet_issue_valid && move_quiet_cmd_ready && search_quiet_issue_thread == ThreadID'(i);
            accepts[i].pop = move_pop_valid_vec[i] && move_pop_ready_vec[i];
            accepts[i].lookup = search_tt_lookup_issue_valid && tt_lookup_req_ready && search_tt_lookup_issue_thread == ThreadID'(i);
            accepts[i].store = search_tt_store_issue_valid && tt_store_req_ready && search_tt_store_issue_thread == ThreadID'(i);
            accepts[i].evaluate = search_eval_issue_valid && search_eval_issue_thread == ThreadID'(i);
            accepts[i].rfp = search_thread_rfp_ready(i);
            accepts[i].terminal = |terminal_choices && terminal_tid == ThreadID'(i);
            accepts[i].consume_tt = search_tt_consume_valid && search_tt_consume_thread == ThreadID'(i);
            accepts[i].fold = search_return_mask[i] && return_tid == ThreadID'(i);
        end
    end

endmodule : search_scheduler
