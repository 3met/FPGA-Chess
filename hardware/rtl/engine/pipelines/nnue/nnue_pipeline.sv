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

    // Hold the plan and thread through acceptance of the last feature.
    // The tagged response follows when the accumulator is usable.
    input logic update_req_valid,
    input ThreadID update_req_tid,
    input SearchNnuePlan update_req,
    output logic update_req_ready,
    output logic update_resp_valid,
    output ThreadID update_resp_tid,

    // Evaluation
    input logic eval_req_valid,
    input NnueEvalRequest eval_req,
    output logic eval_req_ready,
    output logic eval_resp_valid,
    output ThreadID eval_resp_tid,
    output EvalScore eval_resp_score
);

    // Root scan and feature sequencing stay local to this pipeline.
    ThreadID root_tid;
    Position root_pos;
    Tile root_tile;
    logic root_copy, root_waiting, root_advance;
    logic evaluator_rst_n;
    logic delta_valid;
    logic delta_accepted;
    NnueUpdateRequest delta_req;
    logic [2:0] delta_step;

    logic feature_valid, feature_ready;
    logic update_pipeline_empty;
    NnueUpdateRequest feature_req;

    logic eval_valid, eval_ready;

    // Evaluations return in issue order. Only the thread ID is needed for routing.
    ThreadID eval_tag[2];
    logic eval_tag_read_ptr;
    logic eval_tag_write_ptr;
    logic [1:0] eval_tag_count;

    nnue_update_encoder nnue_update_encoder (
        .thread_id(update_req_tid), .plan(update_req),
        .step(delta_step),
        .req_valid(delta_valid), .req(delta_req)
    );

    // Seed thread zero from biases, add its pieces, then copy its root to helpers.
    assign root_tile = active_board.tiles[root_pos];
    assign root_advance = state == CTRL_SEARCH_ROOT_INIT && (root_waiting
        ? update_resp_valid : !root_copy && root_tile.piece_type == NULL_PIECE);
    assign root_setup_complete = root_advance && int'(root_tid) == THREAD_COUNT-1
        && (root_tid != 0 || (!root_copy && root_pos == Position'(63)));

    always_ff @(posedge clk) begin
        if (!core_rst_n || state != CTRL_SEARCH_ROOT_INIT) begin
            root_tid <= '0;
            root_pos <= '0;
            root_copy <= 1'b1;
            root_waiting <= 1'b0;
        end else if (root_advance) begin
            root_waiting <= 1'b0;
            if (root_tid == 0 && root_copy)
                root_copy <= 1'b0;
            else if (root_pos != Position'(63))
                root_pos <= root_pos + 1'b1;
            else if (!root_setup_complete) begin
                root_tid <= root_tid + 1'b1;
                root_copy <= 1'b1;
            end
        end else if (feature_valid && feature_ready)
            root_waiting <= 1'b1;
    end

    // Reserve a response tag whenever the evaluator accepts a request.
    assign eval_req_ready = eval_ready && eval_tag_count != 2;

    // Root construction exclusively owns slot zero until traversal begins.
    always_comb begin
        eval_valid = search_running && eval_req_valid && eval_tag_count != 2;
        feature_valid = search_running && update_req_valid && delta_valid;
        feature_req = delta_req;
        feature_req.source_slot = update_req.reverse
            ? NnueSlot'(feature_req.ply + PlyIndex'(1))
            : NnueSlot'(feature_req.ply - PlyIndex'(1));
        feature_req.destination_slot = NnueSlot'(feature_req.ply);
        if (state == CTRL_SEARCH_ROOT_INIT) begin
            feature_valid = !root_waiting && (root_copy || root_tile.piece_type != NULL_PIECE);
            feature_req = '0;
            feature_req.thread_id = root_tid;
            feature_req.apply = 1'b1;
            feature_req.complete = 1'b1;
            feature_req.copy = root_copy;
            feature_req.root_copy = root_copy;
            feature_req.add = 1'b1;
            feature_req.white_feature = nnue_feature_index(root_pos, root_tile, WHITE);
            feature_req.black_feature = nnue_feature_index(root_pos, root_tile, BLACK);
        end
    end

    // Dropping validity abandons even a partially written snapshot.
    assign evaluator_rst_n = core_rst_n && (state == CTRL_SEARCH_ROOT_INIT || search_running);
    nnue_evaluator #(
        .THREAD_COUNT(THREAD_COUNT)
    ) nnue_evaluator (
        .clk(clk),
        .rst_n(evaluator_rst_n),
        .update_valid(feature_valid),
        .update_ready(feature_ready),
        .update_pipeline_empty(update_pipeline_empty),
        .update_req(feature_req),
        .update_done_valid(update_resp_valid),
        .update_done_thread(update_resp_tid),
        .eval_valid(eval_valid),
        .eval_ready(eval_ready),
        .eval_thread_id(eval_req.thread_id),
        .eval_slot(eval_req.slot),
        .eval_turn(eval_req.turn),
        .eval_piece_count(eval_req.piece_count),
        .eval_pst(eval_req.pst),
        .result_valid(eval_resp_valid),
        .result(eval_resp_score)
    );

    // The last accepted feature marks the plan in flight until the evaluator writes it.
    assign delta_accepted = search_running && update_req_valid && delta_valid && feature_ready;
    assign update_req_ready = delta_accepted && delta_req.complete;

    assign eval_resp_tid = eval_tag[eval_tag_read_ptr];

    // Only traversal owns the evaluation tags and pending child updates.
    always_ff @(posedge clk) begin
        if (!core_rst_n || !search_running) begin
            eval_tag_read_ptr <= 1'b0;
            eval_tag_write_ptr <= 1'b0;
            eval_tag_count <= '0;
            delta_step <= '0;
        end else begin
            automatic logic eval_enqueued = eval_valid && eval_ready;
            automatic logic eval_dequeued = eval_resp_valid;
            if (eval_enqueued) begin
                eval_tag[eval_tag_write_ptr] <= eval_req.thread_id;
                eval_tag_write_ptr <= !eval_tag_write_ptr;
            end
            if (eval_dequeued)
                eval_tag_read_ptr <= !eval_tag_read_ptr;
            // Enqueue-only and dequeue-only are disjoint; default holds the count.
            unique case ({eval_enqueued, eval_dequeued})
                2'b10: eval_tag_count <= eval_tag_count + 2'd1;
                2'b01: eval_tag_count <= eval_tag_count - 2'd1;
                default: eval_tag_count <= eval_tag_count;
            endcase

            // The scheduler can switch owners on the last accepted feature.
            if (delta_accepted)
                delta_step <= update_req_ready ? 3'd0 : delta_step + 3'd1;
`ifndef SYNTHESIS
            if (eval_resp_valid) assert (eval_tag_count != 0);
`endif
        end
    end

endmodule : nnue_pipeline
