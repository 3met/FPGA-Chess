// Lockstep board transformation and policy with one shared tag pipeline.
import chess_defs::*;
import engine_types::*;
import board_defs::*;
import search_defs::*;

module board_pipeline #(
    parameter int THREAD_COUNT = engine_config::THREAD_COUNT,
    parameter int STACK_DEPTH = engine_config::STACK_DEPTH
) (
    // Clock and control
    input logic clk,
    input logic core_rst_n,
    input SearchControllerState state,
    input logic search_running,

    // Shared setup and search request
    input BoardOp req_op,
    input ThreadID req_tid,
    input PlyIndex req_ply,
    input FullBoard req_board,
    input ZobristKey req_zobrist,
    input PstEvalPair req_pst,
    input PieceCount req_piece_count,
    input Move req_move,
    input logic [6:0] req_set_data,

    // Only search operations carry a valid tag through the stages.
    input logic search_req_valid,
    output ThreadID stage_tid[0:BOARD_UPDATE_PIPELINE_STAGE_CNT-1],

    // Policy inputs aligned with the tagged stages
    input BoardDepthContext depth_ctx,
    input BoardWindowContext window_ctx,
    input BoardCommitContext commit_ctx,
    input SearchStackEntry stack_parent,

    // Updated position for setup or search
    output FullBoard resp_board,
    output ZobristKey resp_zobrist,
    output PstEvalPair resp_pst,
    output PieceCount resp_piece_count,
    output logic resp_side_in_check,

    // Search response and parent stack write
    output logic search_resp_valid,
    output BoardPolicyResult policy_result,
    output ReturnPolicy return_decision,
    output logic stack_write_valid,

    // Lookup and line write share the child identity. Only committed moves write.
    output logic repetition_req_valid,
    output ThreadID repetition_tid,
    output PlyIndex repetition_ply,
    output PlyIndex repetition_req_start_ply,
    output ZobristKey repetition_key,
    output logic repetition_line_write_valid
);

    // Search tags and legality stay aligned with the board datapath.
    logic resp_mover_in_check;
    logic stage_valid[0:BOARD_UPDATE_PIPELINE_STAGE_CNT-1];
    BoardOp stage_op[0:BOARD_UPDATE_PIPELINE_STAGE_CNT-1];
    PlyIndex stage_ply[0:BOARD_UPDATE_PIPELINE_STAGE_CNT-1];

    board_update #(
        .THREAD_COUNT(THREAD_COUNT),
        .STACK_DEPTH(STACK_DEPTH)
    ) board_update (
        .clk(clk),
        .board_op(req_op),
        .board_in(req_board),
        .zobrist_key_in(req_zobrist),
        .pst_eval_in(req_pst),
        .piece_count_in(req_piece_count),
        .move_in(req_move),
        .set_data(req_set_data),
        .thread_id(req_tid),
        .search_ply(req_ply),
        .board_out(resp_board),
        .zobrist_key_out(resp_zobrist),
        .pst_eval_out(resp_pst),
        .piece_count_out(resp_piece_count),
        .mover_in_check_out(resp_mover_in_check),
        .side_in_check_out(resp_side_in_check)
    );

    // The physical board lane never stalls. Discard outstanding tags on stop.
    assign search_resp_valid = stage_valid[BOARD_UPDATE_PIPELINE_STAGE_CNT-1];
    always_ff @(posedge clk) begin
        if (!core_rst_n || !search_running) begin
            for (int i = 0; i < BOARD_UPDATE_PIPELINE_STAGE_CNT; i++)
                stage_valid[i] <= 1'b0;
        end else begin
            for (int idx = BOARD_UPDATE_PIPELINE_STAGE_CNT - 1; idx > 0; idx--) begin
                stage_tid[idx] <= stage_tid[idx - 1];
                stage_op[idx] <= stage_op[idx - 1];
                stage_ply[idx] <= stage_ply[idx - 1];
                stage_valid[idx] <= stage_valid[idx - 1];
            end
            stage_tid[0] <= req_tid;
            stage_op[0] <= req_op;
            stage_ply[0] <= req_ply;
            stage_valid[0] <= search_req_valid;
        end
    end

    // Only accepted child entries freeze a parent.
    assign stack_write_valid = search_resp_valid &&
        (policy_result.action == BOARD_ENTER || policy_result.action == BOARD_NULL);

    // A speculative TT history check reads repetition state but never enters the line.
    always_ff @(posedge clk) begin
        repetition_line_write_valid <= core_rst_n && search_resp_valid && policy_result.action == BOARD_ENTER;
        repetition_req_valid <= core_rst_n && search_resp_valid
            && (policy_result.action == BOARD_ENTER || policy_result.action == BOARD_VALIDATE);
        repetition_tid <= policy_result.tid;
        repetition_ply <= policy_result.ply + PlyIndex'(1);
        repetition_req_start_ply <= policy_result.repetition_start;
        repetition_key <= resp_zobrist;
    end

    board_policy #(.STACK_DEPTH(STACK_DEPTH)) policy (
        .clk, .core_rst_n, .state,
        .stage_valid, .stage_tid, .stage_op, .stage_ply,
        .depth_ctx, .window_ctx, .commit_ctx, .stack_parent,
        .resp_board, .resp_mover_in_check, .resp_side_in_check,
        .policy_result, .return_decision
    );

endmodule : board_pipeline
