// Command admission, game position, time limits and cancellation.
import chess_defs::*;
import engine_types::*;
import chess_helpers::*;
import board_update_pipeline_defs::*;
import engine_defs::*;
import search_defs::*;
import move_generator_defs::*;
import tt_defs::*;
import search_helpers::*;

module search_master_fsm #(
    parameter int SEARCH_THREAD_COUNT = THREAD_COUNT,
    parameter int SEARCH_STACK_DEPTH = MAX_PLY_COUNT,
    parameter int SOFT_FACTOR_DEFAULT = 4
) (
    input Move search_pending_move[0:SEARCH_THREAD_COUNT-1],
    input SearchStackEntry search_stack_top[0:SEARCH_THREAD_COUNT-1],
    input PlyIndex search_ply[0:SEARCH_THREAD_COUNT-1],
    input SearchDepth search_thread_target_depth[0:SEARCH_THREAD_COUNT-1],
    input Move search_thread_iteration_best_move[0:SEARCH_THREAD_COUNT-1],
    input Move search_thread_iteration_ponder_move[0:SEARCH_THREAD_COUNT-1],
    input EvalScore search_thread_iteration_score[0:SEARCH_THREAD_COUNT-1],
    input SearchThreadPhase search_thread_phase[0:SEARCH_THREAD_COUNT-1],
    input logic search_return_was_null[0:SEARCH_THREAD_COUNT-1],
    input logic search_pvs_research[0:SEARCH_THREAD_COUNT-1],
    input FullBoard board_update_out,
    input ZobristKey board_update_zobrist_out,
    input PstEvalPair board_update_pst_out,
    input PieceCount board_update_piece_count_out,
    input logic board_update_mover_in_check,
    input logic board_update_side_in_check,
    input logic move_cmd_valid,
    input logic move_cmd_ready,
    input logic move_cmd_resp_valid,
    input ThreadID move_cmd_resp_thread,
    input logic move_quiet_cmd_valid,
    input logic move_quiet_cmd_ready,
    input logic move_quiet_resp_valid,
    input ThreadID move_quiet_resp_thread,
    input logic move_pop_valid,
    input logic move_pop_ready,
    input logic move_pop_resp_valid,
    input ThreadID move_pop_resp_thread,
    input logic move_pop_resp_found,
    input logic move_init_busy,
    input logic nnue_roots_initialized,
    input logic tt_clear_busy,
    input TimeType elapsed_ms,
    input logic time_management_done,
    input SearchTimeBase allocated_base_ms,
    input TimeType allocated_next_depth_ms,
    input TimeType allocated_hard_ms,
    input logic repetition_init_done,
    input logic nnue_quiescent,
    input logic nnue_draining,
    input BoardPolicyResult board_result,
    input ReturnPolicy saved_return[SEARCH_THREAD_COUNT],
    input logic root_setup_complete,
    input IterationResult iteration,
    input ThreadAccepts accepts[SEARCH_THREAD_COUNT],
    input EngineControllerResponse stopped_result,
    input logic board_complete,
    input logic clk,
    input logic rst_n,
    input logic req_valid,
    input EngineControllerRequest req,
    input logic resp_ready,
    output SearchControllerState state,
    output EngineControllerRequest active_req,
    output FullBoard active_board,
    output logic active_board_in_check,
    output ZobristKey active_zobrist_key,
    output PstEvalPair active_pst_eval,
    output PieceCount active_piece_count,
    output logic [6:0] new_setup_index,
    output NodeCountType search_nodes,
    output SearchDepth search_max_depth,
    output SearchDepth search_completed_depth,
    output Move search_completed_best_move,
    output Move search_root_fallback_move,
    output Move search_completed_ponder_move,
    output EvalScore search_completed_score,
    output logic kill_pending,
    output logic tt_clear,
    output TTAge tt_age,
    output logic timer_rst,
    output logic timer_run,
    output SearchTimeBase search_base_ms,
    output TimeType search_next_depth_ms,
    output TimeType search_hard_ms,
    output logic time_management_cancel,
    output logic time_setup_start,
    output logic time_adaptive_start,
    output logic [3:0] pending_soft_factor,
    output logic pending_single_legal_move,
    output Move previous_depth_best_move,
    output logic [7:0] best_move_stable_depths,
    output EvalScore previous_depth_score,
    output NodeCountType total_root_nodes,
    output NodeCountType current_best_move_root_nodes,
    output logic [REPETITION_EPOCH_BITS-1:0] repetition_epoch,
    output logic repetition_init_start,
    output logic repetition_history_reset,
    output logic repetition_history_write,
    output ZobristKey repetition_history_key,
    output logic search_live,
    output logic search_running,
    output logic perft_push,
    output logic perft_reverse,
    output logic initialize_search,
    output logic [7:0] stop_reason,
    output logic allow_partial,
    output logic reset_requested,
    output logic core_rst_n,
    output logic req_ready,
    output logic resp_valid,
    output EngineControllerResponse resp
);

    // The countdown includes the full board pipeline latency and zero.
    typedef logic [$clog2(SEARCH_BOARD_TAG_PIPE_LEN+1)-1:0] BoardWaitCount;

    EngineControllerResponse resp_reg;
    BoardWaitCount board_wait_count;
    logic search_node_stop_q;
    logic search_time_stop_q;
    NodeCountType current_root_move_start_nodes;
    logic startup_active;
    SearchControllerState nnue_setup_return;
    logic search_stopping;

    // Only a quiescent accumulator and board pair may enter warm reset.
    logic reset_active = 1, reset_pending = 0;
    assign core_rst_n = !reset_active;
    assign reset_requested = reset_pending || !rst_n;
    // A warm reset drains accepted board/NNUE work before resetting ownership.
    // The selected RAM image and its existing board survive together.
    always_ff @(posedge clk) begin
        if (reset_active) begin
            reset_pending <= 1'b0;
            if (rst_n) reset_active <= 1'b0;
        end else begin
            if (!rst_n) reset_pending <= 1'b1;
            if (reset_requested && nnue_quiescent
                    && state != CTRL_SEARCH_ROOT_INIT) begin
                reset_active <= 1'b1;
                reset_pending <= 1'b0;
            end
        end
    end
    assign resp = resp_reg;
    // Completed operations retain their response until the command sequencer consumes it.
    assign resp_valid = core_rst_n && rst_n && !reset_pending
        && (state == CTRL_DIRECT_DONE || state == CTRL_RESPOND || state == CTRL_FLUSH_RESPOND);
    assign req_ready = core_rst_n && rst_n && !reset_pending && !kill_pending && !startup_active
        && (state == CTRL_IDLE || (req_valid && req.operation == ENGINE_CTRL_KILL && !resp_valid));
    // Reset work is infrequent: register the clear pulse rather than routing
    // the controller's wide state decoder into cache-bank read controls.
    always_ff @(posedge clk) begin
        if (!core_rst_n) tt_clear <= 1'b0;
        else tt_clear <= state == CTRL_NEW_CLEAR_START;
    end
    // Budget comparators have their own register boundary instead of gating
    // every search-state update. A reached budget is observed one clock later.
    always_ff @(posedge clk) begin
        if (!core_rst_n || state != CTRL_SEARCH_RUN) begin
            search_node_stop_q <= 1'b0;
            search_time_stop_q <= 1'b0;
        end else begin
            search_node_stop_q <= active_req.operation == ENGINE_CTRL_SEARCH_NODES
                && search_nodes >= active_req.node_limit;
            search_time_stop_q <= (active_req.operation == ENGINE_CTRL_SEARCH_FIXED_TIME
                    || active_req.operation == ENGINE_CTRL_SEARCH_ON_CLOCK)
                && elapsed_ms >= search_hard_ms
                // Before the first result, prove a legal move or a terminal root.
                && (search_completed_depth != SearchDepth'(0)
                    || !is_null_move(search_root_fallback_move)
                    || search_thread_phase[0] == SEARCH_PHASE_DONE);
        end
    end
    function automatic logic [7:0] requested_search_depth(input EngineControllerRequest request);
        if (request.operation == ENGINE_CTRL_SEARCH_DEPTH) begin
            return request.depth_limit;
        end
        return 8'(SEARCH_STACK_DEPTH - 1);
    endfunction : requested_search_depth

    // Operation timers depend only on the controller lifecycle state.
    always_comb begin
        timer_rst = (state == CTRL_IDLE);
        timer_run = ((state == CTRL_PERFT_GEN_ISSUE)
            || (state == CTRL_PERFT_GEN_WAIT)
            || (state == CTRL_PERFT_PUSH_ISSUE)
            || (state == CTRL_PERFT_PUSH_WAIT)
            || (state == CTRL_PERFT_REVERSE_ISSUE)
            || (state == CTRL_PERFT_REVERSE_WAIT))
            || (state == CTRL_SEARCH_ITER_START)
            || (state == CTRL_SEARCH_ROOT_INIT)
            || (state == CTRL_SEARCH_RUN);
        time_management_cancel = state != CTRL_SEARCH_TIME_SETUP
            && state != CTRL_SEARCH_TIME_WAIT
            && state != CTRL_SEARCH_RUN;
    end

    assign search_stopping = search_node_stop_q || search_time_stop_q;
    assign search_running = state == CTRL_SEARCH_RUN || state == CTRL_SEARCH_DRAIN;
    assign search_live = state == CTRL_SEARCH_RUN && !nnue_draining && !search_stopping;
    assign initialize_search = state == CTRL_IDLE && req_valid && is_search_operation(req.operation)
        && requested_search_depth(req) < 8'(SEARCH_STACK_DEPTH);
    assign stop_reason = req_valid && req.operation == ENGINE_CTRL_KILL ? ENGINE_END_KILLED
        : search_node_stop_q ? ENGINE_END_NODE_LIMIT : ENGINE_END_TIME_LIMIT;
    assign allow_partial = stop_reason != ENGINE_END_TIME_LIMIT;
    assign perft_push = state == CTRL_PERFT_PUSH_WAIT && board_wait_count == 0
        && !board_update_mover_in_check && int'(search_ply[0]) + 1 < int'(active_req.depth_limit);
    assign perft_reverse = state == CTRL_PERFT_REVERSE_WAIT && board_wait_count == 0;

    // Coordinate commands, perft traversal and the primary result snapshot.
    always_ff @(posedge clk) begin
        if (!core_rst_n) begin
            kill_pending <= 1'b0;
            nnue_setup_return <= CTRL_IDLE;
            state <= CTRL_NEW_CLEAR_START;
            startup_active <= 1'b1;
            active_req <= EngineControllerRequest'('0);
            active_req.operation <= ENGINE_CTRL_NEW_GAME;
            resp_reg <= EngineControllerResponse'('0);
            board_wait_count <= BoardWaitCount'(0);
            active_board <= FullBoard'('0);
            active_board_in_check <= 1'b0;
            active_zobrist_key <= ZobristKey'(0);
            active_pst_eval <= PstEvalPair'('0);
            active_piece_count <= PieceCount'(0);
            repetition_epoch <= '0;
            repetition_init_start <= 1'b0;
            repetition_history_reset <= 1'b0;
            repetition_history_write <= 1'b0;
            repetition_history_key <= '0;
            new_setup_index <= 7'd0;
            search_nodes <= NodeCountType'(0);
            search_max_depth <= SearchDepth'(0);
            search_completed_depth <= SearchDepth'(0);
            search_completed_best_move <= NULL_MOVE;
            search_root_fallback_move <= NULL_MOVE;
            search_completed_ponder_move <= NULL_MOVE;
            search_completed_score <= EvalScore'(0);
            search_base_ms <= SearchTimeBase'(0);
            search_next_depth_ms <= TimeType'(0);
            search_hard_ms <= TimeType'(0);
            time_setup_start <= 1'b0;
            time_adaptive_start <= 1'b0;
            pending_soft_factor <= 4'(SOFT_FACTOR_DEFAULT);
            pending_single_legal_move <= 1'b0;
            previous_depth_best_move <= NULL_MOVE;
            best_move_stable_depths <= 8'd0;
            previous_depth_score <= EvalScore'(0);
            total_root_nodes <= NodeCountType'(0);
            current_best_move_root_nodes <= NodeCountType'(0);
            current_root_move_start_nodes <= NodeCountType'(0);
            tt_age <= TTAge'(0);
        end else begin
            time_setup_start <= 1'b0;
            time_adaptive_start <= 1'b0;
            repetition_init_start <= 1'b0;
            repetition_history_reset <= 1'b0;
            repetition_history_write <= 1'b0;
            // FSM state encodings are mutually exclusive; default retains recovery/idle behavior.
            unique case (state)
                CTRL_IDLE: begin
                    if (req_valid) begin
                        active_req <= req;
                        // Controller operation encodings are disjoint, including grouped search operations.
                        unique case (req.operation)
                            ENGINE_CTRL_BOARD_UPDATE: begin
                                if (req.board_op == BOARD_REVERSE_MOVE_OP) begin
                                    resp_reg <= EngineControllerResponse'('0);
                                    resp_reg.error <= 1'b1;
                                    resp_reg.end_reason <= ENGINE_END_ERROR;
                                    state <= CTRL_DIRECT_DONE;
                                end else begin
                                    state <= CTRL_BOARD_ISSUE;
                                end
                            end

                            ENGINE_CTRL_NEW_GAME: begin
                                repetition_epoch <= repetition_epoch + 1'b1;
                                search_nodes <= NodeCountType'(0);
                                tt_age <= TTAge'(0);
                                state <= CTRL_NEW_CLEAR_START;
                            end

                            ENGINE_CTRL_PERFT: begin
                                if (req.depth_limit >= 8'(SEARCH_STACK_DEPTH)) begin
                                    resp_reg <= EngineControllerResponse'('0);
                                    resp_reg.error <= 1'b1;
                                    resp_reg.end_reason <= ENGINE_END_ERROR;
                                    state <= CTRL_RESPOND;
                                end else begin
                                    // Perft borrows the idle first search context and leaves the game board intact.
                                    nnue_setup_return <= req.depth_limit == 8'd0
                                        ? CTRL_RESPOND : CTRL_PERFT_GEN_ISSUE;
                                    search_nodes <= (req.depth_limit == 8'd0) ? NodeCountType'(1) : NodeCountType'(0);
                                    if (req.depth_limit == 8'd0) begin
                                        resp_reg <= EngineControllerResponse'('0);
                                        resp_reg.nodes_count <= NodeCountType'(1);
                                        resp_reg.completed_depth <= 8'd0;
                                        resp_reg.end_reason <= ENGINE_END_DEPTH_LIMIT;
                                        state <= CTRL_NNUE_SETUP_START;
                                    end else begin
                                        state <= CTRL_NNUE_SETUP_START;
                                    end
                                end
                            end

                            ENGINE_CTRL_SEARCH_DEPTH,
                            ENGINE_CTRL_SEARCH_FIXED_TIME,
                            ENGINE_CTRL_SEARCH_ON_CLOCK,
                            ENGINE_CTRL_SEARCH_NODES: begin
                                if (requested_search_depth(req) >= 8'(SEARCH_STACK_DEPTH)) begin
                                    resp_reg <= EngineControllerResponse'('0);
                                    resp_reg.error <= 1'b1;
                                    resp_reg.end_reason <= ENGINE_END_ERROR;
                                    state <= CTRL_RESPOND;
                                end else begin
                                    search_max_depth <= SearchDepth'(requested_search_depth(req));
                                    search_completed_depth <= SearchDepth'(0);
                                    search_completed_best_move <= NULL_MOVE;
                                    search_root_fallback_move <= NULL_MOVE;
                                    search_completed_ponder_move <= NULL_MOVE;
                                    search_completed_score <= EvalScore'(0);
                                    search_nodes <= NodeCountType'(0);
                                    tt_age <= tt_age + TTAge'(1);
                                    pending_soft_factor <= 4'(SOFT_FACTOR_DEFAULT);
                                    pending_single_legal_move <= 1'b0;
                                    previous_depth_best_move <= NULL_MOVE;
                                    best_move_stable_depths <= 8'd0;
                                    previous_depth_score <= EvalScore'(0);
                                    total_root_nodes <= NodeCountType'(0);
                                    current_best_move_root_nodes <= NodeCountType'(0);
                                    current_root_move_start_nodes <= NodeCountType'(0);
                                    repetition_epoch <= repetition_epoch + 1'b1;
                                    // Time arithmetic starts from the registered request so the
                                    // command handshake cannot feed the timing-register muxes.
                                    state <= CTRL_SEARCH_TIME_SETUP;
                                end
                            end

                            ENGINE_CTRL_KILL: begin
                                repetition_epoch <= repetition_epoch + 1'b1;
                                resp_reg <= EngineControllerResponse'('0);
                                resp_reg.end_reason <= ENGINE_END_KILLED;
                                state <= CTRL_FLUSH_RESPOND;
                            end

                            default: begin
                                resp_reg <= EngineControllerResponse'('0);
                                resp_reg.error <= 1'b1;
                                resp_reg.end_reason <= ENGINE_END_ERROR;
                                state <= CTRL_RESPOND;
                            end
                        endcase
                    end
                end

                CTRL_BOARD_ISSUE: begin
                    board_wait_count <= BoardWaitCount'(BOARD_UPDATE_PIPELINE_STAGE_CNT - 1);
                    state <= CTRL_BOARD_WAIT;
                end

                CTRL_BOARD_WAIT: begin
                    if (board_wait_count == BoardWaitCount'(0)) begin
                        active_board <= board_update_out;
                        active_board_in_check <= board_update_side_in_check;
                        active_zobrist_key <= board_update_zobrist_out;
                        active_pst_eval <= board_update_pst_out;
                        active_piece_count <= board_update_piece_count_out;
                        // Setup advances only after the shared pipeline result is committed.
                        if (active_req.operation == ENGINE_CTRL_NEW_GAME) begin
                            if (new_setup_index == 7'd67) begin
                                repetition_history_reset <= 1'b1;
                                repetition_history_key <= board_update_zobrist_out;
                                resp_reg <= EngineControllerResponse'('0);
                                // Power-up uses the normal serial setup without a response.
                                nnue_setup_return <= startup_active ? CTRL_IDLE : CTRL_DIRECT_DONE;
                                state <= CTRL_NNUE_SETUP_START;
                            end else begin
                                new_setup_index <= new_setup_index + 7'd1;
                                state <= CTRL_BOARD_ISSUE;
                            end
                        end else begin
                            if (active_req.board_op == BOARD_COMMIT_MOVE_OP) begin
                                if (committed_move_is_irreversible(active_board, board_update_out, active_req.move)) begin
                                    repetition_history_reset <= 1'b1;
                                    repetition_history_key <= board_update_zobrist_out;
                                end else begin
                                    repetition_history_write <= 1'b1;
                                    repetition_history_key <= board_update_zobrist_out;
                                end
                            end else if (is_setup_op(active_req.board_op)) begin
                                repetition_history_reset <= 1'b1;
                                repetition_history_key <= board_update_zobrist_out;
                            end
                            resp_reg <= EngineControllerResponse'('0);
                            state <= CTRL_DIRECT_DONE;
                        end
                    end else begin
                        board_wait_count <= board_wait_count - BoardWaitCount'(1);
                    end
                end

                CTRL_DIRECT_DONE: begin
                    if (resp_ready) state <= CTRL_IDLE;
                end

                CTRL_NEW_CLEAR_START: begin
                    state <= CTRL_NEW_CLEAR_WAIT;
                end

                CTRL_NEW_CLEAR_WAIT: begin
                    if (!tt_clear_busy && !move_init_busy) begin
                        new_setup_index <= 7'd0;
                        state <= CTRL_BOARD_ISSUE;
                    end
                end

                CTRL_PERFT_GEN_ISSUE: begin
                    if (search_stack_top[0].move_order_state == MOVE_ORDER_DONE) begin
                        if (search_ply[0] == PlyIndex'(0)) begin
                            resp_reg <= EngineControllerResponse'('0);
                            resp_reg.nodes_count <= search_nodes;
                            resp_reg.completed_depth <= active_req.depth_limit;
                            resp_reg.end_reason <= ENGINE_END_DEPTH_LIMIT;
                            state <= CTRL_RESPOND;
                        end else begin
                            state <= CTRL_PERFT_REVERSE_ISSUE;
                        end
                    end else if ((move_cmd_valid && move_cmd_ready)
                            || (move_quiet_cmd_valid && move_quiet_cmd_ready)
                            || (move_pop_valid && move_pop_ready)) begin
                        state <= CTRL_PERFT_GEN_WAIT;
                    end
                end

                CTRL_PERFT_GEN_WAIT: begin
                    if (move_cmd_resp_valid && move_cmd_resp_thread == ThreadID'(0)) begin
                        state <= CTRL_PERFT_GEN_ISSUE;
                    end else if (move_quiet_resp_valid
                            && move_quiet_resp_thread == ThreadID'(0)) begin
                        state <= CTRL_PERFT_GEN_ISSUE;
                    end else if (move_pop_resp_valid && move_pop_resp_thread == ThreadID'(0)) begin
                        if (move_pop_resp_found) begin
                            board_wait_count <= BoardWaitCount'(BOARD_UPDATE_PIPELINE_STAGE_CNT - 1);
                            state <= CTRL_PERFT_PUSH_WAIT;
                        end else begin
                            state <= CTRL_PERFT_GEN_ISSUE;
                        end
                    end
                end

                CTRL_PERFT_PUSH_ISSUE: begin
                    board_wait_count <= BoardWaitCount'(BOARD_UPDATE_PIPELINE_STAGE_CNT - 1);
                    state <= CTRL_PERFT_PUSH_WAIT;
                end

                CTRL_PERFT_PUSH_WAIT: begin
                    if (board_wait_count == BoardWaitCount'(0)) begin
                        if (board_update_mover_in_check) begin
                            state <= CTRL_PERFT_GEN_ISSUE;
                        end else if (int'(search_ply[0]) + 1 >= int'(active_req.depth_limit)) begin
                            search_nodes <= search_nodes + NodeCountType'(1);
                            state <= CTRL_PERFT_GEN_ISSUE;
                        end else begin
                            state <= CTRL_PERFT_GEN_ISSUE;
                        end
                    end else begin
                        board_wait_count <= board_wait_count - BoardWaitCount'(1);
                    end
                end

                CTRL_PERFT_REVERSE_ISSUE: begin
                    board_wait_count <= BoardWaitCount'(BOARD_UPDATE_PIPELINE_STAGE_CNT - 1);
                    state <= CTRL_PERFT_REVERSE_WAIT;
                end

                CTRL_PERFT_REVERSE_WAIT: begin
                    if (board_wait_count == BoardWaitCount'(0)) begin
                        state <= CTRL_PERFT_GEN_ISSUE;
                    end else begin
                        board_wait_count <= board_wait_count - BoardWaitCount'(1);
                    end
                end

                // Time policy arithmetic is owned by the dedicated control-plane module.
                CTRL_SEARCH_TIME_SETUP: begin
                    time_setup_start <= 1'b1;
                    state <= CTRL_SEARCH_TIME_WAIT;
                end

                CTRL_SEARCH_TIME_WAIT: begin
                    if (time_management_done) begin
                        search_base_ms <= allocated_base_ms;
                        search_next_depth_ms <= allocated_next_depth_ms;
                        search_hard_ms <= allocated_hard_ms;
                        repetition_init_start <= 1'b1;
                        state <= CTRL_REPETITION_INIT;
                    end
                end

                CTRL_REPETITION_INIT: begin
                    // Wait until the checker consumes start, since done may
                    // still reflect an earlier search. Only descendants probe.
                    if (repetition_init_done && !repetition_init_start)
                        state <= CTRL_SEARCH_ITER_START;
                end

                CTRL_SEARCH_ITER_START: begin
                    if (!nnue_roots_initialized) begin
                        nnue_setup_return <= CTRL_SEARCH_ITER_START;
                        state <= CTRL_NNUE_SETUP_START;
                    end else begin
                    total_root_nodes <= NodeCountType'(0);
                    current_best_move_root_nodes <= NodeCountType'(0);
                    current_root_move_start_nodes <= NodeCountType'(0);
                    state <= CTRL_SEARCH_RUN;
                    end
                end

                CTRL_NNUE_SETUP_START: state <= CTRL_SEARCH_ROOT_INIT;
                CTRL_SEARCH_ROOT_INIT: if (root_setup_complete) begin
                    state <= kill_pending || reset_requested ? CTRL_SEARCH_DRAIN : nnue_setup_return;
                    if (nnue_setup_return == CTRL_IDLE || nnue_setup_return == CTRL_DIRECT_DONE)
                        startup_active <= 1'b0;
                end

                // Publish only the primary thread. A stop overrides a same-edge iteration.
                CTRL_SEARCH_RUN, CTRL_SEARCH_DRAIN: begin
                    time_adaptive_start <= iteration.start_timer;
                    if (iteration.timer_done) search_next_depth_ms <= allocated_next_depth_ms;
                    if (iteration.tid == 0) begin
                        if (iteration.publish) begin
                            search_completed_depth <= search_thread_target_depth[0];
                            search_completed_best_move <= search_thread_iteration_best_move[0];
                            search_completed_ponder_move <= search_thread_iteration_ponder_move[0];
                            search_completed_score <= search_thread_iteration_score[0];
                            previous_depth_best_move <= search_thread_iteration_best_move[0];
                            best_move_stable_depths <= iteration.stable_depths;
                            previous_depth_score <= search_thread_iteration_score[0];
                            pending_soft_factor <= iteration.soft_factor;
                            pending_single_legal_move <= search_stack_top[0].legal_move_count == 8'd1;
                        end
                        if (iteration.restart) begin
                            total_root_nodes <= '0;
                            current_best_move_root_nodes <= '0;
                            current_root_move_start_nodes <= '0;
                        end
                        if (iteration.finish || iteration.timeout) begin
                            resp_reg <= '0;
                            resp_reg.best_move <= search_thread_iteration_best_move[0];
                            resp_reg.ponder_move <= search_thread_iteration_ponder_move[0];
                            resp_reg.score <= search_thread_iteration_score[0];
                            resp_reg.nodes_count <= search_nodes;
                            resp_reg.completed_depth <= 8'(search_thread_target_depth[0]);
                            resp_reg.end_reason <= iteration.finish ? ENGINE_END_DEPTH_LIMIT : ENGINE_END_TIME_LIMIT;
                            state <= CTRL_SEARCH_DRAIN;
                        end
                    end

                    // Keep the first legal move even when the time budget expires during setup.
                    if (board_complete && board_result.tid == 0 && board_result.ply == 0
                            && board_result.action != BOARD_RESTORE && board_result.action != BOARD_NULL
                            && !board_update_mover_in_check && is_null_move(search_root_fallback_move))
                        search_root_fallback_move <= search_pending_move[0];
                    if (board_complete && board_result.action == BOARD_ENTER) begin
                        if (search_live) search_nodes <= search_nodes + NodeCountType'(1);
                        if (board_result.tid == 0) begin
                            total_root_nodes <= total_root_nodes + NodeCountType'(1);
                            if (board_result.ply == 0 && !search_pvs_research[0])
                                current_root_move_start_nodes <= total_root_nodes;
                        end
                    end
                    if (accepts[0].fold && search_ply[0] == 0 && saved_return[0].better
                            && !saved_return[0].research && !search_return_was_null[0])
                        current_best_move_root_nodes <= total_root_nodes - current_root_move_start_nodes;
                    if (state == CTRL_SEARCH_RUN && search_stopping) begin
                        resp_reg <= stopped_result;
                        state <= CTRL_SEARCH_DRAIN;
                    end
                    if (state == CTRL_SEARCH_DRAIN && nnue_quiescent)
                        state <= CTRL_FLUSH_RESPOND;
                    if (state == CTRL_SEARCH_RUN && (reset_requested || kill_pending))
                        state <= CTRL_SEARCH_DRAIN;
                end
                CTRL_RESPOND: begin
                    if (resp_ready) state <= CTRL_IDLE;
                end

                CTRL_FLUSH_RESPOND: begin
                    if (resp_ready) state <= CTRL_IDLE;
                end

                default: begin
                    resp_reg <= EngineControllerResponse'('0);
                    resp_reg.error <= 1'b1;
                    resp_reg.end_reason <= ENGINE_END_ERROR;
                    state <= CTRL_RESPOND;
                end
            endcase
            if (state == CTRL_FLUSH_RESPOND) kill_pending <= 1'b0;
            if (req_valid && req_ready && req.operation == ENGINE_CTRL_KILL && state != CTRL_IDLE) begin
                kill_pending <= 1'b1;
                repetition_epoch <= repetition_epoch + 1'b1;
                resp_reg <= stopped_result;
                // Finish the scan, but never launch traversal when Kill is
                // accepted on the same edge as the final square.
                if (root_setup_complete
                        || (state != CTRL_SEARCH_ROOT_INIT && state != CTRL_NNUE_SETUP_START))
                    state <= CTRL_SEARCH_DRAIN;
            end
        end
    end

endmodule : search_master_fsm
