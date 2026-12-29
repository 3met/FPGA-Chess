// Own the serial root scan, shared NNUE update stream and evaluation response tags.
import chess_defs::*;
import engine_types::*;
import search_defs::*;
import nnue_defs::*;

module nnue_pipeline #(
    parameter int THREAD_COUNT = engine_config::THREAD_COUNT
) (
    input logic clk,
    input logic core_rst_n,

    // Search control
    input SearchControllerState state,
    input logic search_running,

    // Root setup
    input FullBoard active_board,
    output logic root_setup_complete,

    // Accumulator updates
    input logic nnue_plan_valid,
    input ThreadID nnue_plan_thread,
    input SearchNnuePlan nnue_plan,
    output logic nnue_plan_issued,
    output logic nnue_update_done_valid,
    output ThreadID nnue_update_done_thread,

    // Evaluation
    input logic nnue_eval_req_valid,
    input NnueEvalRequest nnue_eval_req,
    output logic nnue_eval_req_ready,
    output logic nnue_result_valid,
    output ThreadID eval_tid,
    output EvalScore nnue_result
);

    // Root scan and feature sequencing stay local to this pipeline.
    ThreadID nnue_root_init_thread;
    Position nnue_root_init_pos;
    Tile root_tile;
    logic root_copy, root_waiting, root_advance;
    logic evaluator_rst_n;
    logic nnue_delta_update_valid;
    logic nnue_delta_accepted;
    NnueUpdateRequest nnue_delta_update_req;
    logic nnue_update_ready;

    logic nnue_update_valid;
    logic nnue_update_pipeline_empty;
    NnueUpdateRequest nnue_update_req;
    logic nnue_eval_valid;
    logic nnue_eval_ready;
    // Evaluations return in issue order. Only the thread ID is needed for routing.
    ThreadID nnue_eval_tag[2];
    logic nnue_eval_tag_read_ptr;
    logic nnue_eval_tag_write_ptr;
    logic [1:0] nnue_eval_tag_count;
    logic [2:0] nnue_delta_step;

    nnue_update_encoder nnue_update_encoder (
        .thread_id(nnue_plan_thread), .plan(nnue_plan),
        .step(nnue_delta_step),
        .req_valid(nnue_delta_update_valid), .req(nnue_delta_update_req)
    );

    // Seed thread zero from biases, add its pieces, then copy its root to helpers.
    assign root_tile = active_board.tiles[nnue_root_init_pos];
    assign root_advance = state == CTRL_SEARCH_ROOT_INIT && (root_waiting
        ? nnue_update_done_valid : !root_copy && root_tile.piece_type == NULL_PIECE);
    assign root_setup_complete = root_advance && int'(nnue_root_init_thread) == THREAD_COUNT-1
        && (nnue_root_init_thread != 0 || (!root_copy && nnue_root_init_pos == Position'(63)));

    always_ff @(posedge clk) begin
        if (!core_rst_n || state != CTRL_SEARCH_ROOT_INIT) begin
            nnue_root_init_thread <= '0;
            nnue_root_init_pos <= '0;
            root_copy <= 1'b1;
            root_waiting <= 1'b0;
        end else if (root_advance) begin
            root_waiting <= 1'b0;
            if (nnue_root_init_thread == 0 && root_copy)
                root_copy <= 1'b0;
            else if (nnue_root_init_pos != Position'(63))
                nnue_root_init_pos <= nnue_root_init_pos + 1'b1;
            else if (!root_setup_complete) begin
                nnue_root_init_thread <= nnue_root_init_thread + 1'b1;
                root_copy <= 1'b1;
            end
        end else if (nnue_update_valid && nnue_update_ready)
            root_waiting <= 1'b1;
    end

    // Reserve a response tag whenever the evaluator accepts a request.
    assign nnue_eval_req_ready = nnue_eval_ready && nnue_eval_tag_count != 2;

    // Root construction exclusively owns slot zero until traversal begins.
    always_comb begin
        nnue_eval_valid = search_running && nnue_eval_req_valid && nnue_eval_tag_count != 2;
        nnue_update_valid = search_running && nnue_plan_valid && nnue_delta_update_valid;
        nnue_update_req = nnue_delta_update_req;
        nnue_update_req.source_slot = nnue_plan.reverse
            ? NnueSlot'(nnue_update_req.ply + PlyIndex'(1))
            : NnueSlot'(nnue_update_req.ply - PlyIndex'(1));
        nnue_update_req.destination_slot = NnueSlot'(nnue_update_req.ply);
        if (state == CTRL_SEARCH_ROOT_INIT) begin
            nnue_update_valid = !root_waiting && (root_copy || root_tile.piece_type != NULL_PIECE);
            nnue_update_req = '0;
            nnue_update_req.thread_id = nnue_root_init_thread;
            nnue_update_req.apply = 1'b1;
            nnue_update_req.complete = 1'b1;
            nnue_update_req.copy = root_copy;
            nnue_update_req.root_copy = root_copy;
            nnue_update_req.add = 1'b1;
            nnue_update_req.white_feature = nnue_feature_index(nnue_root_init_pos, root_tile, WHITE);
            nnue_update_req.black_feature = nnue_feature_index(nnue_root_init_pos, root_tile, BLACK);
        end
    end

    // Dropping validity abandons even a partially written snapshot.
    assign evaluator_rst_n = core_rst_n && (state == CTRL_SEARCH_ROOT_INIT || search_running);
    nnue_evaluator #(
        .THREAD_COUNT(THREAD_COUNT)
    ) nnue_evaluator (
        .clk(clk),
        .rst_n(evaluator_rst_n),
        .update_valid(nnue_update_valid),
        .update_ready(nnue_update_ready),
        .update_pipeline_empty(nnue_update_pipeline_empty),
        .update_req(nnue_update_req),
        .update_done_valid(nnue_update_done_valid),
        .update_done_thread(nnue_update_done_thread),
        .eval_valid(nnue_eval_valid),
        .eval_ready(nnue_eval_ready),
        .eval_thread_id(nnue_eval_req.thread_id),
        .eval_slot(nnue_eval_req.slot),
        .eval_turn(nnue_eval_req.turn),
        .eval_piece_count(nnue_eval_req.piece_count),
        .eval_pst(nnue_eval_req.pst),
        .result_valid(nnue_result_valid),
        .result(nnue_result)
    );

    // The last accepted feature marks the plan in flight until the evaluator writes it.
    assign nnue_delta_accepted = search_running && nnue_plan_valid && nnue_delta_update_valid && nnue_update_ready;
    assign nnue_plan_issued = nnue_delta_accepted && nnue_delta_update_req.complete;

    assign eval_tid = nnue_eval_tag[nnue_eval_tag_read_ptr];

    // Only traversal owns the evaluation tags and pending child updates.
    always_ff @(posedge clk) begin
        if (!core_rst_n || !search_running) begin
            nnue_eval_tag_read_ptr <= 1'b0;
            nnue_eval_tag_write_ptr <= 1'b0;
            nnue_eval_tag_count <= '0;
            nnue_delta_step <= '0;
        end else begin
            automatic logic nnue_eval_enqueued = nnue_eval_valid && nnue_eval_ready;
            automatic logic nnue_eval_dequeued = nnue_result_valid;
            if (nnue_eval_enqueued) begin
                nnue_eval_tag[nnue_eval_tag_write_ptr] <= nnue_eval_req.thread_id;
                nnue_eval_tag_write_ptr <= !nnue_eval_tag_write_ptr;
            end
            if (nnue_eval_dequeued)
                nnue_eval_tag_read_ptr <= !nnue_eval_tag_read_ptr;
            // Enqueue-only and dequeue-only are disjoint; default holds the count.
            unique case ({nnue_eval_enqueued, nnue_eval_dequeued})
                2'b10: nnue_eval_tag_count <= nnue_eval_tag_count + 2'd1;
                2'b01: nnue_eval_tag_count <= nnue_eval_tag_count - 2'd1;
                default: nnue_eval_tag_count <= nnue_eval_tag_count;
            endcase

            // The scheduler can switch owners on the last accepted feature.
            if (nnue_delta_accepted)
                nnue_delta_step <= nnue_plan_issued ? 3'd0 : nnue_delta_step + 3'd1;
`ifndef SYNTHESIS
            if (nnue_result_valid) assert (nnue_eval_tag_count != 0);
`endif
        end
    end

endmodule : nnue_pipeline
