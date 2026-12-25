// Select a complete primary snapshot at a stop or cancellation boundary.
import chess_defs::*;
import chess_helpers::*;
import board_update_pipeline_defs::*;
import engine_defs::*;
import search_defs::*;
import move_generator_defs::*;
import nnue_defs::*;
import tt_defs::*;
import search_policy_defs::*;

module search_result_selector #(
    parameter int SEARCH_THREAD_COUNT = THREAD_COUNT
) (
    input EngineControllerRequest active_req,
    input Move search_best_move[0:SEARCH_THREAD_COUNT-1],
    input Move search_ponder_move[0:SEARCH_THREAD_COUNT-1],
    input EvalScore search_root_best_score[0:SEARCH_THREAD_COUNT-1],
    input logic search_root_has_completed_move[0:SEARCH_THREAD_COUNT-1],
    input logic search_root_best_exact[0:SEARCH_THREAD_COUNT-1],
    input NodeCountType search_nodes,
    input SearchDepth search_thread_target_depth[0:SEARCH_THREAD_COUNT-1],
    input SearchDepth search_completed_depth,
    input Move search_completed_best_move,
    input Move search_root_fallback_move,
    input Move search_completed_ponder_move,
    input EvalScore search_completed_score,
    input EvalScore search_thread_root_alpha[0:SEARCH_THREAD_COUNT-1],
    input EvalScore search_thread_root_beta[0:SEARCH_THREAD_COUNT-1],
    input logic search_thread_aspiration_active[0:SEARCH_THREAD_COUNT-1],
    input Move search_thread_iteration_best_move[0:SEARCH_THREAD_COUNT-1],
    input Move search_thread_iteration_ponder_move[0:SEARCH_THREAD_COUNT-1],
    input EvalScore search_thread_iteration_score[0:SEARCH_THREAD_COUNT-1],
    input SearchThreadPhase search_thread_phase[0:SEARCH_THREAD_COUNT-1],
    input logic [7:0] stop_reason,
    input logic allow_partial,
    output EngineControllerResponse stopped_result
);

    // Prefer a completed pass, then an eligible resolved partial root candidate.
    // Time stops use a legal fallback if no pass finished; kills may use partial scores.
    function automatic EngineControllerResponse stopped_search_response(
        input logic search_active,
        input logic allow_partial,
        input logic [7:0] end_reason
    );
        automatic EngineControllerResponse result = EngineControllerResponse'('0);
        automatic SearchDepth completed_depth = search_completed_depth;
        automatic logic aspiration_failed = search_thread_aspiration_active[0]
            && (search_thread_iteration_score[0] <= search_thread_root_alpha[0]
                || search_thread_iteration_score[0] >= search_thread_root_beta[0]);

        result.best_move = NULL_MOVE;
        result.ponder_move = NULL_MOVE;
        result.end_reason = end_reason;
        if (search_active) begin
            if (completed_depth != SearchDepth'(0)) begin
                result.best_move = search_completed_best_move;
                result.ponder_move = search_completed_ponder_move;
                result.score = search_completed_score;
            end
            // A pass completed on the stop boundary is valid if aspiration succeeded.
            if (search_thread_phase[0] == SEARCH_PHASE_DONE && !aspiration_failed) begin
                result.best_move = search_thread_iteration_best_move[0];
                result.ponder_move = search_thread_iteration_ponder_move[0];
                result.score = search_thread_iteration_score[0];
                completed_depth = search_thread_target_depth[0];
            end
            if (allow_partial && search_thread_phase[0] != SEARCH_PHASE_DONE
                    && partial_root_result_eligible(
                        completed_depth, search_completed_score,
                        search_root_has_completed_move[0], search_root_best_exact[0],
                        search_best_move[0], search_root_best_score[0])) begin
                result.best_move = search_best_move[0];
                result.ponder_move = search_ponder_move[0];
                result.score = search_root_best_score[0];
            end
            // A legality-only fallback has no searched score or ponder reply.
            if (end_reason == ENGINE_END_TIME_LIMIT
                    && completed_depth == SearchDepth'(0)
                    && is_null_move(result.best_move))
                result.best_move = search_root_fallback_move;
            result.nodes_count = search_nodes;
            result.completed_depth = 8'(completed_depth);
        end
        return result;
    endfunction : stopped_search_response

    assign stopped_result = stopped_search_response(
        is_search_operation(active_req.operation), allow_partial, stop_reason);

endmodule : search_result_selector
