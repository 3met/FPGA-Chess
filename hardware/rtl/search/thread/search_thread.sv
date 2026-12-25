// One independently scheduled thread. All live register fields have a single writer.
import chess_defs::*;
import chess_helpers::*;
import board_update_pipeline_defs::*;
import engine_defs::*;
import search_defs::*;
import move_generator_defs::*;
import nnue_defs::*;
import tt_defs::*;
import search_policy_defs::*;

module search_thread #(
    parameter int ASPIRATION_STARTING_DELTA = 15,
    parameter int THREAD_ID = 0
) (
    input SearchControllerState state,
    input EngineControllerRequest active_req,
    input FullBoard active_board,
    input logic active_board_in_check,
    input ZobristKey active_zobrist_key,
    input PstEvalPair active_pst_eval,
    input PieceCount active_piece_count,
    input logic terminal_result_valid_pipe,
    input ThreadID terminal_result_thread_pipe,
    input EvalScore terminal_result_score_pipe,
    input FullBoard board_update_out,
    input ZobristKey board_update_zobrist_out,
    input PstEvalPair board_update_pst_out,
    input PieceCount board_update_piece_count_out,
    input logic board_update_side_in_check,
    input MoveGenCommand move_cmd,
    input Move move_cmd_suppress_move,
    input logic move_cmd_resp_valid,
    input ThreadID move_cmd_resp_thread,
    input PlyIndex move_cmd_resp_ply,
    input logic move_cmd_resp_direct_valid,
    input Move move_cmd_resp_direct_move,
    input logic move_quiet_resp_valid,
    input ThreadID move_quiet_resp_thread,
    input PlyIndex move_quiet_resp_ply,
    input logic move_pop_resp_valid,
    input ThreadID move_pop_resp_thread,
    input logic move_pop_resp_found,
    input Move move_pop_resp_move,
    input MoveBucketIndex move_pop_resp_bucket,
    input logic move_node_init_valid,
    input logic move_node_init_ready,
    input logic search_node_init_request,
    input logic move_history_update_valid,
    input logic move_history_update_ready,
    input ThreadID move_history_update_thread,
    input logic nnue_roots_initialized,
    input logic nnue_setup_copy_pending,
    input ThreadID nnue_root_init_thread,
    input Position nnue_root_init_pos,
    input logic nnue_update_ready,
    input logic nnue_delta_update_valid,
    input NnueUpdateRequest nnue_delta_update_req,
    input logic nnue_update_done_valid,
    input ThreadID nnue_update_done_thread,
    input PlyIndex nnue_update_done_ply,
    input logic nnue_result_valid,
    input logic nnue_delta_busy,
    input ThreadID nnue_delta_thread,
    input logic kill_pending,
    input logic tt_lookup_resp_valid,
    input TTLookupResponse tt_lookup_resp,
    input logic search_board_issue_is_null,
    input logic [REPETITION_EPOCH_BITS-1:0] repetition_epoch,
    input logic repetition_resp_valid,
    input logic repetition_resp_is_draw,
    input ThreadID repetition_resp_thread,
    input logic [REPETITION_EPOCH_BITS-1:0] repetition_resp_epoch,
    input logic [1:0] repetition_resp_count,
    input NnueSetupStep nnue_setup_step,
    input Tile nnue_setup_new_tile,
    input logic nnue_quiescent,
    input BoardPolicyResult board_result,
    input ReturnPolicy return_decision,
    input NodePolicyResult tt_policy,
    input NodePolicyResult eval_policy,
    input ThreadID eval_tid,
    input logic terminal_no_move,
    input logic search_live,
    input logic search_running,
    input logic root_setup_advance,
    input logic perft_push,
    input logic perft_reverse,
    input logic initialize_search,
    input logic tt_rfp_eligible,
    input logic tt_null_eligible,
    input logic tt_history_required,
    input IterationResult iteration,
    input ThreadAccepts accepts,
    input logic reset_requested,
    input logic core_rst_n,
    input logic board_complete,
    input logic clk,
    input logic req_valid,
    input logic req_ready,
    input EngineControllerRequest req,
    output Move search_best_move,
    output Move search_ponder_move,
    output EvalScore search_root_best_score,
    output logic search_root_has_completed_move,
    output logic search_root_best_exact,
    output NodeCountType search_thread_nodes,
    output logic search_board_inflight,
    output logic search_move_inflight,
    output logic search_generation_inflight,
    output PlyIndex search_generation_ply,
    output logic search_tt_lookup_inflight,
    output logic search_tt_response_pending,
    output logic search_repetition_pending,
    output logic search_repetition_done,
    output logic search_repetition_draw,
    output logic search_repetition_seen_before,
    output logic search_tt_validation_pending,
    output logic search_tt_validation_passed,
    output logic search_tt_validation_forced,
    output logic search_tt_history_required,
    output TTLookupResponse search_tt_response,
    output Move search_pending_move,
    output MoveBucketIndex search_pending_move_bucket,
    output FullBoard search_board,
    output logic search_board_in_check,
    output ZobristKey search_zobrist_key,
    output PstEvalPair search_pst_eval,
    output PieceCount search_piece_count,
    output SearchStackEntry search_stack_top,
    output Move search_return_move,
    output Move search_return_ponder_move,
    output PlyIndex search_ply,
    output SearchDepth search_thread_target_depth,
    output EvalScore search_thread_root_alpha,
    output EvalScore search_thread_root_beta,
    output AspirationDelta search_thread_aspiration_delta,
    output logic search_thread_aspiration_active,
    output Move search_thread_iteration_best_move,
    output Move search_thread_iteration_ponder_move,
    output EvalScore search_thread_iteration_score,
    output logic [7:0] search_thread_completed_depth,
    output Move search_thread_completed_best_move,
    output SearchThreadPhase search_thread_phase,
    output EvalScore search_return_score,
    output logic search_return_valid,
    output logic search_return_was_scout,
    output logic search_return_was_reduced,
    output logic search_return_was_null,
    output logic search_pvs_research,
    output logic search_eval_is_stand_pat,
    output logic search_eval_is_rfp,
    output logic search_eval_is_futility,
    output logic search_futility_eval_pending,
    output logic search_node_init_pending,
    output logic search_node_init_done,
    output logic history_update_pending,
    output Color history_update_pending_color,
    output Position history_update_pending_from,
    output Position history_update_pending_to,
    output PlyIndex history_update_pending_depth,
    output logic [11:0] history_update_pending_failed0,
    output logic [11:0] history_update_pending_failed1,
    output logic [11:0] history_update_pending_failed2,
    output logic [1:0] history_update_pending_failed_count,
    output logic nnue_state_valid,
    output logic nnue_plan_pending,
    output logic nnue_plan_inflight,
    output SearchNnuePlan nnue_plan,
    output NnueSlot nnue_cached_reverses,
    output ReturnPolicy saved_return
);
    SearchThreadPhase phase_d;
    logic root_start;
    logic restart;
    logic on_board;
    logic on_eval;
    logic on_direct;
    logic on_pop;
    logic on_terminal;
    logic on_repetition;
    logic on_update;
    logic child_ready;
    logic child_draw;
    logic store_node;
    logic qsearch;

    search_thread_next_state #(
        .THREAD_ID(THREAD_ID)
    ) transitions (
        .state, .search_repetition_done, .search_repetition_draw, .search_tt_validation_pending,
        .search_board, .search_board_in_check, .search_stack_top, .search_ply, .search_thread_phase,
        .search_return_was_null, .search_eval_is_futility, .move_cmd, .move_cmd_resp_direct_valid,
        .move_pop_resp_found, .nnue_plan_pending, .nnue_plan, .kill_pending,
        .repetition_resp_is_draw, .repetition_resp_count, .nnue_quiescent, .board_result,
        .saved_return, .tt_policy, .eval_policy, .terminal_no_move, .search_running, .iteration,
        .accepts, .phase_d, .root_start, .restart, .on_board, .on_eval, .on_direct, .on_pop,
        .on_terminal, .on_repetition, .on_update, .child_ready, .child_draw, .store_node, .qsearch
    );

    localparam ThreadID ID = ThreadID'(THREAD_ID);

    // Only events owned by this context may write its registers.
    assign root_start = state == CTRL_SEARCH_ITER_START && nnue_roots_initialized;
    assign restart = iteration.restart && iteration.tid == ID;
    assign on_board = board_complete && board_result.tid == ID;
    assign on_eval = nnue_result_valid && eval_tid == ID;
    assign on_direct = move_cmd_resp_valid && move_cmd_resp_thread == ID && !search_generation_inflight;
    assign on_pop = move_pop_resp_valid && move_pop_resp_thread == ID;
    assign on_terminal = terminal_result_valid_pipe && terminal_result_thread_pipe == ID;
    assign on_repetition = repetition_resp_valid && repetition_resp_thread == ID
        && repetition_resp_epoch == repetition_epoch && search_repetition_pending;
    assign on_update = nnue_update_done_valid && nnue_update_done_thread == ID;

    // Board and ply survive warm reset together with the selected accumulator.
    initial begin
        search_board = '0;
        search_ply = '0;
    end

    // Generation can outlive its first move read and overlap a child's probe.
    always_ff @(posedge clk) begin
        if (!core_rst_n || state != CTRL_SEARCH_RUN || (req_valid && req.operation == ENGINE_CTRL_KILL)) begin
            search_generation_inflight <= 1'b0;
            search_generation_ply <= '0;
        end else begin
            if ((move_cmd_resp_valid && move_cmd_resp_thread == ID && move_cmd_resp_ply == search_generation_ply)
                    || (move_quiet_resp_valid && move_quiet_resp_thread == ID && move_quiet_resp_ply == search_generation_ply))
                search_generation_inflight <= 1'b0;
            if (accepts.quiet || (accepts.move_cmd && move_cmd == MOVE_GEN_GENERATE_NOISY)) begin
                search_generation_ply <= search_ply;
                search_generation_inflight <= 1'b1;
            end
        end
    end

    // Retain completed root candidates until the iteration controller takes a snapshot.
    task automatic finish_iteration(input EvalScore score, input Move best, input Move ponder);
        search_thread_iteration_score <= score;
        search_thread_iteration_best_move <= best;
        search_thread_iteration_ponder_move <= ponder;
`ifndef SYNTHESIS
        search_thread_completed_best_move <= best;
`endif
    endtask

    // Reset ownership, leaving invalid wide payloads untouched.
    always @(posedge clk) begin
        if (!core_rst_n || initialize_search || (state == CTRL_IDLE && req_valid
                && (req.operation == ENGINE_CTRL_NEW_GAME || req.operation == ENGINE_CTRL_KILL))) begin
            search_best_move <= NULL_MOVE;
            search_ponder_move <= NULL_MOVE;
            search_root_best_score <= -MAX_EVAL_SCORE;
            search_root_has_completed_move <= 1'b0;
            search_root_best_exact <= 1'b0;
            search_thread_phase <= SEARCH_PHASE_IDLE;
            search_thread_nodes <= NodeCountType'(0);
            search_thread_target_depth <= initialize_search && !(req.operation == ENGINE_CTRL_SEARCH_DEPTH
                && req.depth_limit == 0) ? SearchDepth'(1) : '0;
            search_thread_root_alpha <= -MAX_EVAL_SCORE;
            search_thread_root_beta <= MAX_EVAL_SCORE;
            search_thread_aspiration_delta <= AspirationDelta'(ASPIRATION_STARTING_DELTA + THREAD_ID % 8);
            search_thread_aspiration_active <= 1'b0;
            search_thread_iteration_best_move <= NULL_MOVE;
            search_thread_iteration_ponder_move <= NULL_MOVE;
            search_thread_iteration_score <= EvalScore'(0);
`ifndef SYNTHESIS
            search_thread_completed_depth <= 8'd0;
            search_thread_completed_best_move <= NULL_MOVE;
`endif
            search_board_inflight <= 1'b0;
            search_move_inflight <= 1'b0;
            search_tt_lookup_inflight <= 1'b0;
            search_tt_response_pending <= 1'b0;
            search_repetition_pending <= 1'b0;
            search_repetition_done <= 1'b0;
            search_repetition_draw <= 1'b0;
            search_repetition_seen_before <= 1'b0;
            search_tt_validation_pending <= 1'b0;
            search_tt_validation_passed <= 1'b0;
            search_tt_validation_forced <= 1'b0;
            search_tt_history_required <= 1'b0;
            search_pending_move <= NULL_MOVE;
            search_pending_move_bucket <= QUIET_MEDIUM_BUCKET;
            search_return_score <= EvalScore'(0);
            search_return_valid <= 1'b0;
            search_return_was_scout <= 1'b0;
            search_return_was_reduced <= 1'b0;
            search_return_was_null <= 1'b0;
            search_pvs_research <= 1'b0;
            search_eval_is_stand_pat <= 1'b0;
            search_eval_is_rfp <= 1'b0;
            search_eval_is_futility <= 1'b0;
            search_futility_eval_pending <= 1'b0;
            search_node_init_pending <= 1'b0;
            search_node_init_done <= 1'b0;
            nnue_plan_pending <= 1'b0;
            nnue_plan_inflight <= 1'b0;
            nnue_plan.child_ply <= PlyIndex'(0);
            nnue_plan.capture_valid <= 1'b0;
            nnue_plan.real_move <= 1'b0;
            nnue_plan.reverse <= 1'b0;
            nnue_state_valid <= 1'b0;
            if (!core_rst_n) nnue_cached_reverses <= '0;
            search_return_move <= NULL_MOVE;
            search_return_ponder_move <= NULL_MOVE;
            history_update_pending <= 1'b0;
        end else begin
            search_thread_phase <= phase_d;
            if (move_history_update_valid && move_history_update_ready && move_history_update_thread == ID)
                history_update_pending <= 1'b0;
            if (tt_lookup_resp_valid && tt_lookup_resp.thread_id == ID && search_tt_lookup_inflight
                    && search_thread_phase == SEARCH_PHASE_TT_WAIT) begin
                search_tt_response <= tt_lookup_resp;
                search_tt_response_pending <= 1'b1;
                search_tt_lookup_inflight <= 1'b0;
            end

            // TT validation probes the child without actually entering it.
            if (on_repetition) begin
                search_repetition_pending <= 1'b0;
                search_repetition_done <= 1'b1;
                search_repetition_draw <= repetition_resp_is_draw;
                if (search_tt_validation_pending) begin
                    search_tt_validation_pending <= 1'b0;
                    if (repetition_resp_count != 0) begin
                        search_stack_top.move_order_state <= MOVE_ORDER_DIRECT;
                        search_stack_top.direct_attempted <= 1'b0;
                        search_tt_validation_forced <= 1'b1;
                    end else begin
                        search_tt_validation_passed <= 1'b1;
                        search_tt_response_pending <= 1'b1;
                    end
                end else search_repetition_seen_before <= repetition_resp_count != 0;
            end

            // Serial root setup only replaces tiles after their features commit.
            if (state == CTRL_SEARCH_ROOT_INIT && nnue_root_init_thread == ID) begin
                if (nnue_setup_step == SETUP_WAIT && nnue_update_done_valid) begin
                    search_ply <= '0;
                    if (!nnue_setup_copy_pending) search_board.tiles[nnue_root_init_pos] <= nnue_setup_new_tile;
                end
                if (root_setup_advance && nnue_root_init_pos == Position'(63)) begin
                    search_board <= active_board;
                    search_board_in_check <= active_board_in_check;
                    search_zobrist_key <= active_zobrist_key;
                    search_pst_eval <= active_pst_eval;
                    search_piece_count <= active_piece_count;
                    nnue_cached_reverses <= '0;
                    search_ply <= '0;
                    nnue_state_valid <= 1'b1;
                end
            end

            // Perft borrows the primary context without modifying its accumulator.
            if (THREAD_ID == 0) begin
                if (state == CTRL_IDLE && req_valid && req.operation == ENGINE_CTRL_PERFT) begin
                    search_stack_top <= empty_search_stack_entry();
                    search_stack_top.move_order_state <= MOVE_ORDER_GENERATE_NOISY;
                    search_pending_move <= NULL_MOVE;
                end
                if (state == CTRL_PERFT_GEN_WAIT) begin
                    if (move_cmd_resp_valid) search_stack_top.move_order_state <= MOVE_ORDER_GOOD_NOISY;
                    else if (move_quiet_resp_valid) search_stack_top.move_order_state <= MOVE_ORDER_QUIET;
                    else if (on_pop && move_pop_resp_found) search_pending_move <= move_pop_resp_move;
                    else if (on_pop) begin
                        // Move-order state comparisons select distinct enum values.
                        unique case (1'b1)
                            (search_stack_top.move_order_state == MOVE_ORDER_GOOD_NOISY):
                                search_stack_top.move_order_state <= MOVE_ORDER_GENERATE_QUIET;
                            (search_stack_top.move_order_state == MOVE_ORDER_QUIET):
                                search_stack_top.move_order_state <= MOVE_ORDER_BAD_NOISY;
                            (search_stack_top.move_order_state == MOVE_ORDER_BAD_NOISY):
                                search_stack_top.move_order_state <= MOVE_ORDER_LOW_QUIET;
                            default:
                                search_stack_top.move_order_state <= MOVE_ORDER_DONE;
                        endcase
                    end
                end
                if (perft_push || perft_reverse) begin
                    search_board <= board_update_out;
                    search_board_in_check <= board_update_side_in_check;
                    search_zobrist_key <= board_update_zobrist_out;
                    search_pst_eval <= board_update_pst_out;
                    search_piece_count <= board_update_piece_count_out;

                    search_ply <= perft_push ? search_ply + PlyIndex'(1) : search_ply - PlyIndex'(1);
                    if (perft_push) begin
                        search_stack_top <= empty_search_stack_entry();
                        search_stack_top.move_order_state <= MOVE_ORDER_GENERATE_NOISY;
                    end else search_stack_top <= board_result.node;
                end
                // Only traversal borrows the board. During setup its tiles
                // still describe the accumulator and must survive cancellation.
                if (active_req.operation == ENGINE_CTRL_PERFT
                        && state != CTRL_NNUE_SETUP_START && state != CTRL_SEARCH_ROOT_INIT
                        && ((req_valid && req_ready && req.operation == ENGINE_CTRL_KILL && state != CTRL_IDLE)
                            || (reset_requested && nnue_quiescent))) begin
                    search_board <= active_board;
                    search_ply <= '0;
                end
            end

            // First launch and subsequent retries share one context initialization path.
            if (root_start || restart) begin
                automatic EvalScore alpha = restart ? iteration.alpha : search_thread_root_alpha;
                automatic EvalScore beta = restart ? iteration.beta : search_thread_root_beta;
                search_board <= active_board;
                search_board_in_check <= active_board_in_check;
                search_zobrist_key <= active_zobrist_key;
                search_pst_eval <= active_pst_eval;
                search_piece_count <= active_piece_count;
                search_ply <= PlyIndex'(0);
                search_repetition_seen_before <= 1'b0;
                search_best_move <= NULL_MOVE;
                search_ponder_move <= NULL_MOVE;
                search_root_best_score <= -MAX_EVAL_SCORE;
                search_root_has_completed_move <= 1'b0;
                search_root_best_exact <= 1'b0;
                search_pending_move <= NULL_MOVE;
                search_pending_move_bucket <= QUIET_MEDIUM_BUCKET;
                search_return_score <= EvalScore'(0);
                search_return_valid <= 1'b0;
                search_return_was_scout <= 1'b0;
                search_return_was_reduced <= 1'b0;
                search_return_was_null <= 1'b0;
                search_pvs_research <= 1'b0;
                search_return_ponder_move <= NULL_MOVE;
                search_eval_is_stand_pat <= 1'b0;
                search_eval_is_rfp <= 1'b0;
                search_eval_is_futility <= 1'b0;
                search_futility_eval_pending <= 1'b0;
                search_node_init_pending <= 1'b0;
                search_node_init_done <= 1'b0;
                search_stack_top <= empty_search_stack_entry();
                search_tt_validation_pending <= 1'b0;
                search_tt_validation_passed <= 1'b0;
                search_tt_validation_forced <= 1'b0;

                search_stack_top.remaining_depth <= restart ? iteration.depth : search_thread_target_depth;
                search_stack_top.alpha <= alpha;
                search_stack_top.initial_alpha <= alpha;
                search_stack_top.beta <= beta;
                search_stack_top.unit_window <= restart && iteration.unit_window;
                search_stack_top.zero_window_node <= restart && iteration.unit_window;
                search_stack_top.stand_pat_done <= active_board_in_check;
                search_stack_top.node_in_check <= active_board_in_check;
                search_return_move <= NULL_MOVE;
                if (restart) begin
                    search_thread_target_depth <= iteration.depth;
                    search_thread_root_alpha <= alpha;
                    search_thread_root_beta <= beta;
                    search_thread_aspiration_delta <= iteration.delta;
                    search_thread_aspiration_active <= 1'b1;
                end
            end
`ifndef SYNTHESIS
            if (iteration.publish && iteration.tid == ID)
                search_thread_completed_depth <= 8'(search_thread_target_depth);
`endif
            if (search_running) begin
                if (search_node_init_request) search_node_init_pending <= 1'b1;
                if (move_node_init_valid && move_node_init_ready) begin
                    search_node_init_pending <= 1'b0;
                    search_node_init_done <= 1'b1;
                end

                // Retire accumulator ownership separately from repetition evidence.
                if (nnue_delta_busy && nnue_delta_thread == ID && nnue_delta_update_valid &&
                        nnue_update_ready && nnue_delta_update_req.complete)
                    nnue_plan_inflight <= 1'b1;
                if (on_update) begin
`ifndef SYNTHESIS
                    assert (nnue_plan_pending && nnue_plan_inflight && nnue_plan.child_ply == nnue_update_done_ply);
`endif
                    if (nnue_plan.reverse) nnue_cached_reverses <= '0;
                    else if (nnue_cached_reverses != NnueSlot'(NNUE_CACHE_ENTRIES-1))
                        nnue_cached_reverses <= nnue_cached_reverses + NnueSlot'(1);
                    nnue_state_valid <= 1'b1;
                    nnue_plan_pending <= 1'b0;
                    nnue_plan_inflight <= 1'b0;
                end
                if (child_ready && child_draw) begin
                    search_return_score <= DRAW_EVAL_SCORE;
                    search_return_valid <= 1'b1;
                end
                if (on_terminal) begin
                    search_return_score <= terminal_result_score_pipe;
                    search_return_valid <= 1'b1;
                    if (search_ply == 0 && !store_node)
                        finish_iteration(terminal_result_score_pipe, search_best_move, search_ponder_move);
                end

                // A rejected speculative push leaves both board and backing stack intact.
                if (on_board) begin
                    search_board_inflight <= 1'b0;
                    if (board_result.action == BOARD_ENTER || board_result.action == BOARD_NULL
                            || board_result.action == BOARD_RESTORE) begin
                        search_board <= board_update_out;
                        search_board_in_check <= board_result.node.node_in_check;
                        search_zobrist_key <= board_update_zobrist_out;
                        search_pst_eval <= board_update_pst_out;
                        search_piece_count <= board_update_piece_count_out;
                        search_stack_top <= board_result.node;
                        nnue_plan <= board_result.plan;
                        nnue_plan_pending <= board_result.refresh;
                        nnue_plan_inflight <= 1'b0;
                        nnue_state_valid <= !board_result.refresh;
                    end
                    if (board_result.action == BOARD_VALIDATE || board_result.action == BOARD_ENTER) begin
                        search_repetition_pending <= 1'b1;
                        search_repetition_done <= 1'b0;
                        search_repetition_draw <= 1'b0;
                    end
                    case (board_result.action)
                        BOARD_ENTER, BOARD_NULL: begin
                            search_ply <= search_ply + PlyIndex'(1);
                            search_repetition_seen_before <= 1'b0;
                            search_node_init_pending <= 1'b0;
                            search_node_init_done <= 1'b0;
                            search_eval_is_stand_pat <= 1'b0;
                            search_eval_is_rfp <= 1'b0;
                            search_eval_is_futility <= 1'b0;
                            search_futility_eval_pending <= 1'b0;
                            search_return_valid <= 1'b0;
                            search_pvs_research <= 1'b0;
                            if (board_result.action == BOARD_ENTER && search_live)
                                search_thread_nodes <= search_thread_nodes + NodeCountType'(1);
                        end
                        BOARD_RESTORE: begin
                            search_ply <= search_ply - PlyIndex'(1);
                            saved_return <= return_decision;
                            search_return_move <= search_stack_top.move;
                            search_return_ponder_move <= !is_null_move(search_stack_top.best_move)
                                ? search_stack_top.best_move : search_stack_top.tt_move;
                            search_return_was_scout <= search_stack_top.scout_search;
                            search_return_was_reduced <= board_result.reduced;
                            search_return_was_null <= search_stack_top.entered_by_null;
                            search_node_init_done <= board_result.node.move_order_state != MOVE_ORDER_DIRECT
                                || board_result.node.null_attempted;
                            if (!board_result.refresh) nnue_cached_reverses <= nnue_cached_reverses - NnueSlot'(1);
                        end
                        BOARD_REPLAY: begin
                            search_tt_validation_pending <= 1'b0;
                            search_stack_top.move_order_state <= MOVE_ORDER_DIRECT;
                            search_stack_top.direct_attempted <= 1'b0;
                        end
                        BOARD_IGNORE: search_tt_validation_pending <= 1'b0;
                        BOARD_DRAW_PROOF: search_stack_top.has_legal <= 1'b1;
                        BOARD_FUTILITY_EVAL: search_futility_eval_pending <= 1'b1;
                        BOARD_PRUNE: if (search_stack_top.legal_move_count != 8'hff)
                            search_stack_top.legal_move_count <= search_stack_top.legal_move_count + 8'd1;
                        default: begin end
                    endcase
                end

                // Write the candidate even when it forwards to the board port.
                if (on_direct) begin
                    search_move_inflight <= 1'b0;
                    search_stack_top.move_order_state
                        <= MOVE_ORDER_GENERATE_NOISY;
                    if (move_cmd_resp_direct_valid) begin
                        // A TT history proof does not search the child. If its
                        // bound cannot cut off, normal generation must retain
                        // this move, which may be the only legal check evasion.
                        search_stack_top.direct_attempted
                            <= !search_tt_validation_pending;
                        search_stack_top.tt_move <= move_cmd_resp_direct_move;
                        search_pending_move <= move_cmd_resp_direct_move;
                        search_pending_move_bucket <= QUIET_MEDIUM_BUCKET;
                    end else begin
                        search_tt_validation_pending <= 1'b0;
                    end
                end

                if (on_pop) begin
                    search_move_inflight
                        <= 1'b0;
                    if (move_pop_resp_found) begin
                        search_pending_move <= move_pop_resp_move;
                        search_pending_move_bucket <= move_pop_resp_bucket;
                    end else begin
                        // Move-order states have distinct encodings.
                        unique case (search_stack_top.move_order_state)
                            MOVE_ORDER_GOOD_NOISY:
                                search_stack_top.move_order_state
                                    <= qsearch
                                            && !search_board_in_check
                                        ? MOVE_ORDER_DONE
                                        : MOVE_ORDER_GENERATE_QUIET;
                            MOVE_ORDER_QUIET:
                                search_stack_top.move_order_state <= MOVE_ORDER_BAD_NOISY;
                            MOVE_ORDER_BAD_NOISY:
                                search_stack_top.move_order_state <= MOVE_ORDER_LOW_QUIET;
                            default:
                                search_stack_top.move_order_state <= MOVE_ORDER_DONE;
                        endcase
                    end
                end

                // Node-policy decisions can coincide with other threads' writebacks.
                if (on_eval) begin
                    nnue_state_valid <= 1'b1;
                    search_eval_is_stand_pat <= 1'b0;
                    search_eval_is_rfp <= 1'b0;
                    search_eval_is_futility <= 1'b0;
                    search_futility_eval_pending <= 1'b0;
                    search_stack_top.static_eval <= eval_policy.score;
                    search_stack_top.static_eval_valid <= 1'b1;
                    if (search_eval_is_stand_pat) begin
                        search_stack_top.stand_pat_done <= 1'b1;
                        search_stack_top.best_score <= eval_policy.score;
                    end
                    if (search_eval_is_rfp) search_stack_top.rfp_checked <= 1'b1;
                    if (eval_policy.raises) begin
                        search_stack_top.alpha <= eval_policy.score;
                        search_stack_top.unit_window <= eval_policy.unit_window;
                    end
                    if (eval_policy.cutoff) begin
                        search_return_score <= eval_policy.score;
                        search_return_valid <= 1'b1;
                        if (search_ply == 0) finish_iteration(eval_policy.score, NULL_MOVE, NULL_MOVE);
                    end
                end
                if (accepts.consume_tt) begin
                    search_tt_response_pending <= 1'b0;
                    search_tt_validation_passed <= 1'b0;
                    if (search_tt_response.hit) begin
                        search_stack_top.tt_move <= search_tt_response.best_move;
                        search_stack_top.has_tt_move <= !is_null_move(search_tt_response.best_move);
                    end
                    if (tt_policy.raises) begin
                        search_stack_top.alpha <= tt_policy.score;
                        search_stack_top.unit_window <= tt_policy.unit_window;
                    end
                    if (tt_policy.cutoff) begin
                        search_return_score <= tt_policy.score;
                        search_return_valid <= 1'b1;
                    end else if (tt_policy.validate) begin
                        search_tt_validation_pending <= 1'b1;
                        search_pending_move <= search_tt_response.best_move;
                    end
                end

                // Fold each verified result once, after any uncached NNUE restore.
                if (accepts.fold) begin
                    search_return_was_scout <= 1'b0;
                    search_return_was_reduced <= 1'b0;
                    search_return_was_null <= 1'b0;
                    search_return_valid <= saved_return.cutoff && !saved_return.research;
                    if (search_return_was_null) begin
                        if (saved_return.cutoff) search_return_score <= search_stack_top.beta;
                    end else if (saved_return.research) begin
                        search_pending_move <= search_return_move;
                        search_pvs_research <= 1'b1;
                    end else begin
                        if (search_ply == 0) search_root_has_completed_move <= 1'b1;
                        if (saved_return.better) begin
                            search_stack_top.best_score <= saved_return.score;
                            search_stack_top.best_move <= search_return_move;
                            if (search_ply == 0) begin
                                search_best_move <= search_return_move;
                                search_ponder_move <= search_return_ponder_move;
                                search_root_best_score <= saved_return.score;
                                search_root_best_exact <= saved_return.exact;
                            end
                        end
                        search_stack_top.has_legal <= 1'b1;
                        if (saved_return.raises) begin
                            search_stack_top.alpha <= saved_return.score;
                            search_stack_top.unit_window <= saved_return.unit_window;
                        end
                        if (saved_return.cutoff) begin
                            if (saved_return.quiet && !history_update_pending) begin
                                history_update_pending <= 1'b1;
                                history_update_pending_color
                                    <= search_board.turn;
                                history_update_pending_from
                                    <= search_return_move.from_pos;
                                history_update_pending_to
                                    <= search_return_move.to_pos;
                                history_update_pending_depth
                                    <= PlyIndex'(search_stack_top.remaining_depth);
                                history_update_pending_failed0
                                    <= search_stack_top.failed_quiet0;
                                history_update_pending_failed1
                                    <= search_stack_top.failed_quiet1;
                                history_update_pending_failed2
                                    <= search_stack_top.failed_quiet2;
                                history_update_pending_failed_count
                                    <= search_stack_top.failed_quiet_count;
                            end

                            search_return_score <= saved_return.score;
                            if (!store_node && search_ply == 0)
                                finish_iteration(saved_return.score,
                                    is_null_move(search_best_move) ? search_return_move : search_best_move,
                                    is_null_move(search_best_move) ? search_return_ponder_move : search_ponder_move);
                        end else begin
                            // Record a quiet only after its complete logical search, including
                            // any PVS/LMR recovery, has definitively failed to cut off.
                            if (!qsearch
                                    && saved_return.quiet
                                    && search_stack_top.failed_quiet_count < 2'd3) begin
                                // Failed-quiet counts select distinct storage slots.
                                unique case (search_stack_top.failed_quiet_count)
                                    2'd0: search_stack_top.failed_quiet0
                                        <= {search_return_move.from_pos,
                                            search_return_move.to_pos};
                                    2'd1: search_stack_top.failed_quiet1
                                        <= {search_return_move.from_pos,
                                            search_return_move.to_pos};
                                    default: search_stack_top.failed_quiet2
                                        <= {search_return_move.from_pos,
                                            search_return_move.to_pos};
                                endcase
                                search_stack_top.failed_quiet_count
                                    <= search_stack_top.failed_quiet_count + 2'd1;
                            end
                        end
                    end
                end

                // Admission wins over completion for a directly forwarded request.
                if (accepts.terminal && !terminal_no_move) begin
                    search_return_score <= DRAW_EVAL_SCORE;
                    search_return_valid <= 1'b1;
                end
                if (accepts.lookup) begin
                    search_stack_top.rfp_eligible <= tt_rfp_eligible;
                    search_stack_top.null_eligible <= tt_null_eligible;
                    search_tt_history_required <= tt_history_required;
                    search_stack_top.tt_checked <= 1'b1;
                    search_tt_lookup_inflight <= 1'b1;
                end
                if (accepts.evaluate) begin
                    search_eval_is_stand_pat <= qsearch && !search_stack_top.stand_pat_done;
                    search_eval_is_rfp <= accepts.rfp;
                    search_eval_is_futility <= search_futility_eval_pending;
                end
                if (accepts.move_cmd) begin
                    search_move_inflight <= move_cmd == MOVE_GEN_VALIDATE_DIRECT;
                    search_stack_top.rfp_checked <= 1'b1;
                    if (move_cmd == MOVE_GEN_GENERATE_NOISY) begin
                        search_node_init_done <= 1'b1;
                        search_stack_top.move_order_state <= MOVE_ORDER_GOOD_NOISY;
                    end else if (!search_stack_top.has_tt_move) begin
                        search_stack_top.tt_move <= move_cmd_suppress_move;
                        search_stack_top.has_tt_move <= 1'b1;
                    end
                end
                if (accepts.pop) begin
                    search_move_inflight <= 1'b1;
                    search_stack_top.rfp_checked <= 1'b1;
                end
                if (accepts.quiet) begin
                    search_move_inflight <= 1'b0;
                    search_stack_top.move_order_state <= MOVE_ORDER_QUIET;
                    search_stack_top.rfp_checked <= 1'b1;
                end
                if (accepts.board) begin
                    search_board_inflight <= 1'b1;
                    if (search_board_issue_is_null) search_stack_top.null_attempted <= 1'b1;
                end
                if (accepts.store) begin
                    search_return_valid <= 1'b1;
                    if (search_ply == 0)
                        finish_iteration(search_return_score, search_stack_top.best_move, search_ponder_move);
                end
            end

            // Cancellation retires ownership only after the reversible state is coherent.
            if (state == CTRL_SEARCH_DRAIN && nnue_quiescent) begin
                search_board_inflight <= 1'b0;
                search_move_inflight <= 1'b0;
                search_tt_lookup_inflight <= 1'b0;
                search_tt_response_pending <= 1'b0;
                search_repetition_pending <= 1'b0;
                search_repetition_done <= 1'b0;
                search_repetition_draw <= 1'b0;
                search_repetition_seen_before <= 1'b0;
                search_tt_validation_pending <= 1'b0;
                search_tt_validation_passed <= 1'b0;
                search_tt_validation_forced <= 1'b0;
                search_root_has_completed_move <= 1'b0;
                search_root_best_exact <= 1'b0;
                search_return_was_scout <= 1'b0;
                search_return_was_reduced <= 1'b0;
                search_return_was_null <= 1'b0;
                search_pvs_research <= 1'b0;
                history_update_pending <= 1'b0;
                nnue_plan_pending <= 1'b0;
                nnue_plan_inflight <= 1'b0;
                if (kill_pending) nnue_state_valid <= 1'b0;
            end
        end
    end

`ifndef SYNTHESIS
    // Verify cached policy facts and that the two generation lanes cannot
    // complete a single thread's command twice.
    always_ff @(posedge clk) begin
        if (core_rst_n && search_running) begin
            assert (search_stack_top.unit_window ==
                (search_stack_top.beta == score_successor(search_stack_top.alpha)));
            if (search_thread_phase == SEARCH_PHASE_READY && qsearch && search_board_in_check)
                assert (search_stack_top.stand_pat_done);
            if (move_cmd_resp_valid && move_cmd_resp_thread == ID && move_quiet_resp_valid)
                assert (move_quiet_resp_thread != ID);
            if (accepts.fold && !search_return_was_null)
                assert (saved_return.quiet == is_quiet_move(search_board, search_return_move));
        end
    end
`endif

endmodule : search_thread
