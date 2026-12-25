// Lockstep board transformation and policy with one shared tag pipeline.
import chess_defs::*;
import chess_helpers::*;
import board_update_pipeline_defs::*;
import engine_defs::*;
import search_defs::*;
import move_generator_defs::*;
import nnue_defs::*;
import tt_defs::*;
import search_policy_defs::*;

module search_board_pipeline #(
    parameter int SEARCH_THREAD_COUNT = THREAD_COUNT,
    parameter int SEARCH_STACK_DEPTH = MAX_PLY_COUNT,
    parameter int unsigned LMR_A_Q8 = 192,
    parameter int unsigned LMR_B_Q8 = 614,
    parameter int LMR_MINIMUM_DEPTH = 3,
    parameter int LMR_MINIMUM_MOVE_NUMBER = 3,
    parameter int NULL_MINIMUM_DEPTH = 3,
    parameter int NULL_DEEP_DEPTH_THRESHOLD = 7,
    parameter int NULL_SHALLOW_REDUCTION = 2,
    parameter int NULL_DEEP_REDUCTION = 3,
    parameter int FUTILITY_BASE_MARGIN = 192,
    parameter int FUTILITY_MARGIN_PER_DEPTH = 192,
    parameter int FUTILITY_MAXIMUM_DEPTH = 3,
    parameter int QDELTA_MARGIN = 384
) (
    input SearchControllerState state,
    input EngineControllerRequest active_req,
    input logic search_tt_validation_pending[0:SEARCH_THREAD_COUNT-1],
    input Move search_pending_move[0:SEARCH_THREAD_COUNT-1],
    input MoveBucketIndex search_pending_move_bucket[0:SEARCH_THREAD_COUNT-1],
    input FullBoard search_board[0:SEARCH_THREAD_COUNT-1],
    input logic search_board_in_check[0:SEARCH_THREAD_COUNT-1],
    input SearchStackEntry search_stack_top[0:SEARCH_THREAD_COUNT-1],
    input PlyIndex search_ply[0:SEARCH_THREAD_COUNT-1],
    input EvalScore search_return_score[0:SEARCH_THREAD_COUNT-1],
    input logic search_pvs_research[0:SEARCH_THREAD_COUNT-1],
    input BoardOp board_update_op,
    input FullBoard board_update_in,
    input ZobristKey board_update_zobrist_in,
    input PstEvalPair board_update_pst_in,
    input PieceCount board_update_piece_count_in,
    input Move board_update_move,
    input logic [6:0] board_update_set_data,
    input ThreadID board_update_thread_id,
    input PlyIndex board_update_ply,
    input logic search_board_issue_valid,
    input ThreadID search_board_issue_thread,
    input NnueSlot nnue_cached_reverses[SEARCH_THREAD_COUNT],
    input logic search_running,
    input logic perft_push,
    input logic perft_reverse,
    input logic core_rst_n,
    input SearchStackEntry stack_parent,
    input logic clk,
    output logic search_board_tag_valid_pipe[0:SEARCH_BOARD_TAG_PIPE_LEN-1],
    output FullBoard board_update_out,
    output ZobristKey board_update_zobrist_out,
    output PstEvalPair board_update_pst_out,
    output PieceCount board_update_piece_count_out,
    output logic board_update_mover_in_check,
    output logic board_update_side_in_check,
    output logic repetition_line_write_valid,
    output logic repetition_req_valid,
    output ThreadID repetition_line_write_thread,
    output ThreadID repetition_req_thread,
    output PlyIndex repetition_line_write_ply,
    output PlyIndex repetition_req_ply,
    output PlyIndex repetition_req_start_ply,
    output ZobristKey repetition_line_write_key,
    output ZobristKey repetition_req_key,
    output BoardPolicyResult board_result,
    output ReturnPolicy return_decision,
    output logic board_complete,
    output logic stack_write,
    output ThreadID stack_tid,
    output PlyIndex stack_ply,
    output SearchStackEntry stack_data
);
    ThreadID search_board_tag_pipe[0:SEARCH_BOARD_TAG_PIPE_LEN-1];
    BoardOp search_board_op_tag_pipe[0:SEARCH_BOARD_TAG_PIPE_LEN-1];
    PlyIndex search_board_ply_tag_pipe[0:SEARCH_BOARD_TAG_PIPE_LEN-1];
    logic parent_futility_eligible_q;
    logic parent_futility_prunes_q;
    logic parent_qdelta_prunes_q;

    board_update_pipeline #(
        .MOVE_RECORD_THREAD_COUNT(SEARCH_THREAD_COUNT),
        .MOVE_RECORD_PLY_COUNT(SEARCH_STACK_DEPTH)
    ) board_update_pipeline (
        .clk(clk),
        .board_op(board_update_op),
        .board_in(board_update_in),
        .zobrist_key_in(board_update_zobrist_in),
        .pst_eval_in(board_update_pst_in),
        .piece_count_in(board_update_piece_count_in),
        .move_in(board_update_move),
        .set_data(board_update_set_data),
        .thread_id(board_update_thread_id),
        .search_ply(board_update_ply),
        .board_out(board_update_out),
        .zobrist_key_out(board_update_zobrist_out),
        .pst_eval_out(board_update_pst_out),
        .piece_count_out(board_update_piece_count_out),
        .mover_in_check_out(board_update_mover_in_check),
        .side_in_check_out(board_update_side_in_check)
    );

    // The physical board lane never stalls. Drain all accepted tags on stop.
    assign board_complete = search_board_tag_valid_pipe[SEARCH_BOARD_TAG_PIPE_LEN-1];
    always_ff @(posedge clk) begin
        if (!core_rst_n || !search_running) begin
            for (int i = 0; i < SEARCH_BOARD_TAG_PIPE_LEN; i++)
                search_board_tag_valid_pipe[i] <= 1'b0;
        end else begin
            for (int idx = SEARCH_BOARD_TAG_PIPE_LEN - 1; idx > 0; idx--) begin
                search_board_tag_pipe[idx] <= search_board_tag_pipe[idx - 1];
                search_board_op_tag_pipe[idx] <= search_board_op_tag_pipe[idx - 1];
                search_board_ply_tag_pipe[idx] <= search_board_ply_tag_pipe[idx - 1];
                search_board_tag_valid_pipe[idx] <= search_board_tag_valid_pipe[idx - 1];
            end
            search_board_tag_pipe[0] <= search_board_issue_thread;
            search_board_op_tag_pipe[0] <= board_update_op;
            search_board_ply_tag_pipe[0] <= board_update_ply;
            search_board_tag_valid_pipe[0] <= search_board_issue_valid;
        end
    end

    // Only accepted child entries freeze a parent. Perft borrows thread zero.
    assign stack_write = perft_push || (board_complete &&
        (board_result.action == BOARD_ENTER || board_result.action == BOARD_NULL));
    assign stack_tid = active_req.operation == ENGINE_CTRL_PERFT ? '0 : board_result.tid;
    assign stack_ply = search_ply[stack_tid];
    assign stack_data = search_stack_top[stack_tid];

    // A speculative TT history check reads repetition state but never enters the line.
    always_ff @(posedge clk) begin
        repetition_line_write_valid <= core_rst_n && board_complete && board_result.action == BOARD_ENTER;
        repetition_req_valid <= core_rst_n && board_complete
            && (board_result.action == BOARD_ENTER || board_result.action == BOARD_VALIDATE);
        repetition_req_thread <= board_result.tid;
        repetition_line_write_thread <= board_result.tid;
        repetition_req_ply <= board_result.ply + PlyIndex'(1);
        repetition_line_write_ply <= board_result.ply + PlyIndex'(1);
        repetition_req_start_ply <= board_result.repetition_start;
        repetition_req_key <= board_update_zobrist_out;
        repetition_line_write_key <= board_update_zobrist_out;
    end

    search_board_policy_pipeline #(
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
    ) policy (
        .state, .search_tt_validation_pending, .search_board_tag_pipe, .search_board_op_tag_pipe,
        .search_board_ply_tag_pipe, .search_board_tag_valid_pipe, .parent_futility_eligible_q,
        .parent_futility_prunes_q, .parent_qdelta_prunes_q, .search_pending_move,
        .search_pending_move_bucket, .search_board, .search_board_in_check, .search_stack_top,
        .search_ply, .search_return_score, .search_pvs_research, .board_update_out,
        .board_update_mover_in_check, .board_update_side_in_check, .nnue_cached_reverses,
        .board_result, .return_decision, .perft_reverse, .core_rst_n, .stack_parent,
        .board_complete, .clk
    );

endmodule : search_board_pipeline
