// Resolve local handshakes and tagged completion events without search arithmetic.
import chess_defs::*;
import chess_helpers::*;
import board_update_pipeline_defs::*;
import engine_defs::*;
import search_defs::*;
import move_generator_defs::*;
import nnue_defs::*;
import tt_defs::*;
import search_policy_defs::*;

module search_thread_next_state #(
    parameter int THREAD_ID = 0
) (
    input SearchControllerState state,
    input logic search_repetition_done,
    input logic search_repetition_draw,
    input logic search_tt_validation_pending,
    input FullBoard search_board,
    input logic search_board_in_check,
    input SearchStackEntry search_stack_top,
    input PlyIndex search_ply,
    input SearchThreadPhase search_thread_phase,
    input logic search_return_was_null,
    input logic search_eval_is_futility,
    input MoveGenCommand move_cmd,
    input logic move_cmd_resp_direct_valid,
    input logic move_pop_resp_found,
    input logic nnue_plan_pending,
    input SearchNnuePlan nnue_plan,
    input logic kill_pending,
    input logic repetition_resp_is_draw,
    input logic [1:0] repetition_resp_count,
    input logic nnue_quiescent,
    input BoardPolicyResult board_result,
    input ReturnPolicy saved_return,
    input NodePolicyResult tt_policy,
    input NodePolicyResult eval_policy,
    input logic terminal_no_move,
    input logic search_running,
    input IterationResult iteration,
    input ThreadAccepts accepts,
    input logic root_start,
    input logic restart,
    input logic on_board,
    input logic on_eval,
    input logic on_direct,
    input logic on_pop,
    input logic on_terminal,
    input logic on_repetition,
    input logic on_update,
    output SearchThreadPhase phase_d,
    output logic child_ready,
    output logic child_draw,
    output logic store_node,
    output logic qsearch
);

    // Join the two independent completions, including both on the same edge.
    assign child_ready = !search_tt_validation_pending &&
        ((on_repetition && (!nnue_plan_pending || on_update))
            || (on_update && nnue_plan.real_move && search_repetition_done));
    assign child_draw = on_repetition ? repetition_resp_is_draw : search_repetition_draw;
    assign qsearch = search_ply != 0 && search_stack_top.remaining_depth == 0;
    assign store_node = !qsearch && search_board.halfmove_clock < HalfmoveClock'(100)
        && !(search_board_in_check && !search_stack_top.has_legal);

    // Phase is the main continuation. Background generation ownership and
    // independent completions have separate write enables in the thread.
    always_comb begin
        phase_d = search_thread_phase;
        if (on_repetition && search_tt_validation_pending)
            phase_d = repetition_resp_count != 0 ? SEARCH_PHASE_READY : SEARCH_PHASE_TT_WAIT;
        if (search_running) begin
            if (on_update && !nnue_plan.real_move)
                phase_d = nnue_plan.reverse ? SEARCH_PHASE_MOVE_WAIT : SEARCH_PHASE_READY;
            if (child_ready)
                phase_d = child_draw ? SEARCH_PHASE_REVERSE_WAIT : SEARCH_PHASE_READY;
            if (iteration.tid == ThreadID'(THREAD_ID) && iteration.scale)
                phase_d = SEARCH_PHASE_TIME_SCALE;
            if (THREAD_ID == 0 && iteration.start_timer) phase_d = SEARCH_PHASE_TIME_SCALE_WAIT;
            if (THREAD_ID == 0 && iteration.timer_done) phase_d = SEARCH_PHASE_TIME_CHECK;
            if (on_terminal)
                phase_d = store_node ? SEARCH_PHASE_STORE_PUBLISH
                    : search_ply == 0 ? SEARCH_PHASE_DONE : SEARCH_PHASE_REVERSE_WAIT;
            if (on_board) begin
                case (board_result.action)
                    BOARD_ENTER, BOARD_NULL, BOARD_VALIDATE: phase_d = SEARCH_PHASE_REPETITION_WAIT;
                    BOARD_RESTORE: phase_d = board_result.refresh ? SEARCH_PHASE_REPETITION_WAIT : SEARCH_PHASE_MOVE_WAIT;
                    default: phase_d = SEARCH_PHASE_READY;
                endcase
            end
            if (on_direct) phase_d = move_cmd_resp_direct_valid ? SEARCH_PHASE_BOARD_WAIT : SEARCH_PHASE_READY;
            if (on_pop) phase_d = move_pop_resp_found ? SEARCH_PHASE_BOARD_WAIT : SEARCH_PHASE_READY;
            if (on_eval) begin
                phase_d = search_eval_is_futility ? SEARCH_PHASE_BOARD_WAIT : SEARCH_PHASE_READY;
                if (eval_policy.cutoff)
                    phase_d = search_ply == 0 ? SEARCH_PHASE_DONE : SEARCH_PHASE_REVERSE_WAIT;
            end
            if (accepts.consume_tt)
                phase_d = tt_policy.cutoff ? SEARCH_PHASE_REVERSE_WAIT : SEARCH_PHASE_READY;
            if (accepts.fold) begin
                phase_d = SEARCH_PHASE_READY;
                if (!search_return_was_null && saved_return.research)
                    phase_d = SEARCH_PHASE_BOARD_WAIT;
                else if (saved_return.cutoff)
                    phase_d = store_node ? SEARCH_PHASE_STORE_PUBLISH
                        : search_ply == 0 ? SEARCH_PHASE_DONE : SEARCH_PHASE_REVERSE_WAIT;
            end
            if (accepts.terminal)
                phase_d = terminal_no_move ? SEARCH_PHASE_TERMINAL_WAIT : SEARCH_PHASE_REVERSE_WAIT;
            if (accepts.lookup) phase_d = SEARCH_PHASE_TT_WAIT;
            if (accepts.evaluate) phase_d = SEARCH_PHASE_EVAL_WAIT;
            if (accepts.move_cmd && move_cmd == MOVE_GEN_VALIDATE_DIRECT) phase_d = SEARCH_PHASE_MOVE_WAIT;
            if (accepts.pop) phase_d = SEARCH_PHASE_MOVE_WAIT;
            if (accepts.board) phase_d = SEARCH_PHASE_BOARD_WAIT;
            if (accepts.store) phase_d = search_ply == 0 ? SEARCH_PHASE_DONE : SEARCH_PHASE_REVERSE_WAIT;
        end
        if (root_start || restart) phase_d = SEARCH_PHASE_READY;
        if (state == CTRL_SEARCH_DRAIN && nnue_quiescent
                && (kill_pending || search_thread_phase != SEARCH_PHASE_DONE))
            phase_d = SEARCH_PHASE_IDLE;
    end

endmodule : search_thread_next_state
