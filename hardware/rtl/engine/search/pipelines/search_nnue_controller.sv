// Own the serial root scan, shared NNUE update stream and evaluation response tags.
import chess_defs::*;
import engine_types::*;
import engine_defs::*;
import search_defs::*;
import nnue_defs::*;

module search_nnue_controller #(
    parameter int SEARCH_THREAD_COUNT = THREAD_COUNT
) (
    input SearchControllerState state,
    input FullBoard active_board,
    input logic search_board_tag_valid_pipe[0:SEARCH_BOARD_TAG_PIPE_LEN-1],
    input FullBoard search_board[0:SEARCH_THREAD_COUNT-1],
    input PstEvalPair search_pst_eval[0:SEARCH_THREAD_COUNT-1],
    input PieceCount search_piece_count[0:SEARCH_THREAD_COUNT-1],
    input PlyIndex search_ply[0:SEARCH_THREAD_COUNT-1],
    input logic nnue_plan_pending[0:SEARCH_THREAD_COUNT-1],
    input logic nnue_plan_inflight[0:SEARCH_THREAD_COUNT-1],
    input SearchNnuePlan nnue_plan[0:SEARCH_THREAD_COUNT-1],
    input logic kill_pending,
    input logic search_eval_issue_valid,
    input ThreadID search_eval_issue_thread,
    input BoardPolicyResult board_result,
    input logic search_running,
    input logic initialize_search,
    input logic reset_requested,
    input logic core_rst_n,
    input logic board_complete,
    input logic clk,
    input logic req_valid,
    input EngineControllerRequest req,
    output logic nnue_build_busy,
    output logic nnue_roots_initialized,
    output logic nnue_setup_copy_pending,
    output ThreadID nnue_root_init_thread,
    output Position nnue_root_init_pos,
    output logic nnue_update_ready,
    output logic nnue_delta_update_valid,
    output NnueUpdateRequest nnue_delta_update_req,
    output logic nnue_update_done_valid,
    output ThreadID nnue_update_done_thread,
    output PlyIndex nnue_update_done_ply,
    output logic nnue_result_valid,
    output NnueCorrection nnue_result,
    output PstEvalScore nnue_result_pst,
    output logic nnue_delta_busy,
    output ThreadID nnue_delta_thread,
    output NnueSetupStep nnue_setup_step,
    output Tile nnue_setup_new_tile,
    output logic nnue_quiescent,
    output logic nnue_draining,
    output ThreadID eval_tid,
    output logic root_setup_advance,
    output logic root_setup_complete
);

    // Routing metadata retained until the corresponding evaluation returns.
    typedef struct packed {
        ThreadID thread_id;
        PlyIndex ply;
    } SearchPipelineTag;

    ThreadID nnue_build_thread;
    logic nnue_clear;
    logic nnue_update_valid;
    logic nnue_update_idle;
    NnueUpdateRequest nnue_update_req;
    logic nnue_eval_valid;
    logic nnue_eval_ready;
    SearchPipelineTag nnue_eval_tag[2];
    logic nnue_eval_tag_read_ptr;
    logic nnue_eval_tag_write_ptr;
    logic [1:0] nnue_eval_tag_count;
    logic nnue_plan_any;
    ThreadID nnue_plan_rr_ptr;
    ThreadID nnue_plan_select_thread;
    logic nnue_plan_select_valid;
    logic [2:0] nnue_delta_step;
    NnueSlot nnue_slot[SEARCH_THREAD_COUNT];
    Tile nnue_setup_old_tile;
    logic nnue_setup_same;

    function automatic ThreadID search_thread_after(input ThreadID thread);
        if (int'(thread) >= SEARCH_THREAD_COUNT - 1) begin
            return ThreadID'(0);
        end
        return ThreadID'(int'(thread) + 1);
    endfunction : search_thread_after

    always_comb begin
        for (int tid = 0; tid < SEARCH_THREAD_COUNT; tid++)
            nnue_slot[tid] = NnueSlot'(search_ply[tid]);
    end
    // Start a selected or newly prepared plan without adding an issue-cycle bubble.
    task automatic start_nnue_plan(input ThreadID thread_id);
        nnue_delta_busy <= 1'b1;
        nnue_delta_thread <= thread_id;
        nnue_delta_step <= 3'd0;
        nnue_plan_rr_ptr <= search_thread_after(thread_id);
    endtask : start_nnue_plan

    // Keep NNUE scheduling separate from the engine's shared-pipeline selection.
    always_comb begin
        nnue_plan_any = 1'b0;
        for (int idx = 0; idx < SEARCH_THREAD_COUNT; idx++)
            nnue_plan_any |= nnue_plan_pending[idx];
        // Rotate child-plan priority and exclude the plan currently being
        // emitted so its final request can hand directly to another thread.
        nnue_plan_select_valid = 1'b0;
        nnue_plan_select_thread = ThreadID'(0);
        for (int offset = 0; offset < SEARCH_THREAD_COUNT; offset++) begin
            automatic int candidate = int'(nnue_plan_rr_ptr) + offset;
            if (candidate >= SEARCH_THREAD_COUNT)
                candidate -= SEARCH_THREAD_COUNT;
            if (!nnue_plan_select_valid
                    && nnue_plan_pending[candidate]
                    && !nnue_plan_inflight[candidate]
                    && (!nnue_delta_busy || ThreadID'(candidate) != nnue_delta_thread)) begin
                nnue_plan_select_valid = 1'b1;
                nnue_plan_select_thread = ThreadID'(candidate);
            end
        end
    end

    search_nnue_update_encoder nnue_update_encoder (
        .thread_id(nnue_delta_thread), .plan(nnue_plan[nnue_delta_thread]),
        .step(nnue_delta_step),
        .req_valid(nnue_delta_update_valid), .req(nnue_delta_update_req)
    );

    // A tile replacement subtracts its old feature and adds its new feature as
    // one transaction. Commit the existing board tile only after NNUE completion.
    assign nnue_setup_old_tile = search_board[nnue_root_init_thread].tiles[nnue_root_init_pos];
    assign nnue_setup_new_tile = active_board.tiles[nnue_root_init_pos];
    assign nnue_setup_same = nnue_setup_old_tile.piece_type == nnue_setup_new_tile.piece_type
        && (nnue_setup_old_tile.piece_type == NULL_PIECE
            || nnue_setup_old_tile.piece_color == nnue_setup_new_tile.piece_color);
    always_comb begin
        nnue_eval_valid = nnue_build_busy && nnue_eval_tag_count != 2;
        nnue_update_valid = nnue_delta_busy && nnue_delta_update_valid;
        nnue_update_req = nnue_delta_update_req;
        if (state == CTRL_SEARCH_ROOT_INIT) begin
            nnue_update_req = '0;
            nnue_update_req.thread_id = nnue_root_init_thread;
            nnue_update_req.ply = '0;
            nnue_update_req.apply = 1'b1;
            nnue_update_req.combine = 1'b1;
            nnue_update_req.add = nnue_setup_step == SETUP_ADD;
            nnue_update_req.complete = nnue_setup_step == SETUP_ADD
                || nnue_setup_new_tile.piece_type == NULL_PIECE;
            nnue_update_req.white_feature = nnue_feature_index(nnue_root_init_pos,
                nnue_setup_step == SETUP_ADD ? nnue_setup_new_tile : nnue_setup_old_tile, WHITE);
            nnue_update_req.black_feature = nnue_feature_index(nnue_root_init_pos,
                nnue_setup_step == SETUP_ADD ? nnue_setup_new_tile : nnue_setup_old_tile, BLACK);
            nnue_update_valid = !nnue_setup_same && (
                (nnue_setup_step == SETUP_REMOVE && nnue_setup_old_tile.piece_type != NULL_PIECE)
                || (nnue_setup_step == SETUP_ADD && nnue_setup_new_tile.piece_type != NULL_PIECE));
            if (nnue_setup_step == SETUP_COPY) begin
                nnue_update_valid = 1'b1;
                nnue_update_req.copy = 1'b1;
                nnue_update_req.combine = 1'b0;
                nnue_update_req.complete = 1'b1;
            end
        end
        nnue_update_req.source_slot = state == CTRL_SEARCH_ROOT_INIT
            ? nnue_slot[nnue_root_init_thread]
            : nnue_plan[nnue_update_req.thread_id].reverse
                ? NnueSlot'(nnue_update_req.ply + PlyIndex'(1))
                : NnueSlot'(nnue_update_req.ply - PlyIndex'(1));
        nnue_update_req.destination_slot = NnueSlot'(nnue_update_req.ply);
    end

    // The scan advances only after the board tile and accumulator agree.
    task automatic advance_nnue_setup();
        nnue_setup_step <= SETUP_REMOVE;
        if (nnue_root_init_pos != Position'(63)) begin
            nnue_root_init_pos <= nnue_root_init_pos + Position'(1);
        end else begin
            if (int'(nnue_root_init_thread) == SEARCH_THREAD_COUNT-1) begin
                nnue_roots_initialized <= 1'b1;
            end else begin
                nnue_root_init_thread <= nnue_root_init_thread + ThreadID'(1);
                nnue_root_init_pos <= '0;
                nnue_setup_copy_pending <= nnue_slot[nnue_root_init_thread+ThreadID'(1)] != NnueSlot'(0);
                nnue_setup_step <= nnue_slot[nnue_root_init_thread+ThreadID'(1)] != NnueSlot'(0)
                    ? SETUP_COPY : SETUP_REMOVE;
            end
        end
    endtask
    nnue_evaluator #(
        .STATE_THREAD_COUNT(SEARCH_THREAD_COUNT)
    ) nnue_evaluator (
        .clk(clk),
        .rst_n(core_rst_n),
        .clear(nnue_clear),
        .update_valid(nnue_update_valid),
        .update_ready(nnue_update_ready),
        .update_idle(nnue_update_idle),
        .update_req(nnue_update_req),
        .update_done_valid(nnue_update_done_valid),
        .update_done_thread(nnue_update_done_thread),
        .update_done_ply(nnue_update_done_ply),
        .eval_valid(nnue_eval_valid),
        .eval_ready(nnue_eval_ready),
        .eval_thread_id(nnue_build_thread),
        .eval_slot(nnue_slot[nnue_build_thread]),
        .eval_turn(search_board[nnue_build_thread].turn),
        .eval_piece_count(search_piece_count[nnue_build_thread]),
        .eval_pst(search_pst_eval[nnue_build_thread]),
        .result_valid(nnue_result_valid),
        .result(nnue_result),
        .result_pst(nnue_result_pst)
    );

    // Accumulator contents need not be erased because validity is tracked per
    // state, but queued and in-flight work must not cross lifecycle boundaries.
    assign nnue_clear = state == CTRL_FLUSH_RESPOND;
    assign nnue_draining = state == CTRL_SEARCH_DRAIN || kill_pending || reset_requested;
    always_comb begin
        nnue_quiescent = nnue_update_idle && nnue_eval_ready && nnue_eval_tag_count == 0
            && !nnue_delta_busy && !nnue_build_busy && !nnue_plan_any;
        for (int stage = 0; stage < SEARCH_BOARD_TAG_PIPE_LEN; stage++)
            nnue_quiescent &= !search_board_tag_valid_pipe[stage];
    end

    // Broadcast only committed square replacements to the addressed thread.
    assign root_setup_advance = state == CTRL_SEARCH_ROOT_INIT
        && ((nnue_setup_step == SETUP_REMOVE && nnue_setup_same)
            || (nnue_setup_step == SETUP_WAIT && nnue_update_done_valid && !nnue_setup_copy_pending));
    assign root_setup_complete = root_setup_advance && nnue_root_init_pos == Position'(63)
        && int'(nnue_root_init_thread) == SEARCH_THREAD_COUNT - 1;
    assign eval_tid = nnue_eval_tag[nnue_eval_tag_read_ptr].thread_id;

    // Drain issued evaluations and updates before releasing ownership on reset.
    always_ff @(posedge clk) begin
        if (!core_rst_n) begin
            nnue_setup_step <= SETUP_REMOVE;
            nnue_build_busy <= 1'b0;
            nnue_build_thread <= ThreadID'(0);
            nnue_roots_initialized <= 1'b0;
            nnue_setup_copy_pending <= 1'b0;
            nnue_root_init_thread <= ThreadID'(0);
            nnue_root_init_pos <= Position'(0);
            nnue_eval_tag_read_ptr <= 1'b0;
            nnue_eval_tag_write_ptr <= 1'b0;
            nnue_eval_tag_count <= 2'd0;
            nnue_delta_busy <= 1'b0;
            nnue_delta_thread <= ThreadID'(0);
            nnue_plan_rr_ptr <= ThreadID'(0);
            nnue_delta_step <= 3'd0;
        end else begin
            if (state == CTRL_IDLE && req_valid && req.operation == ENGINE_CTRL_NEW_GAME)
                nnue_plan_rr_ptr <= '0;
            if (initialize_search) nnue_roots_initialized <= 1'b0;
            if (state == CTRL_NNUE_SETUP_START) begin
                nnue_root_init_thread <= '0;
                nnue_root_init_pos <= '0;
                nnue_setup_copy_pending <= nnue_slot[0] != NnueSlot'(0);
                nnue_setup_step <= nnue_slot[0] != NnueSlot'(0) ? SETUP_COPY : SETUP_REMOVE;
            end else if (state == CTRL_SEARCH_ROOT_INIT) begin
                case (nnue_setup_step)
                    SETUP_COPY: if (nnue_update_ready) nnue_setup_step <= SETUP_WAIT;
                    SETUP_REMOVE: begin
                        if (nnue_setup_same) advance_nnue_setup();
                        else if (nnue_setup_old_tile.piece_type == NULL_PIECE)
                            nnue_setup_step <= SETUP_ADD;
                        else if (nnue_update_ready)
                            nnue_setup_step <= nnue_setup_new_tile.piece_type == NULL_PIECE
                                ? SETUP_WAIT : SETUP_ADD;
                    end
                    SETUP_ADD: if (nnue_update_ready) nnue_setup_step <= SETUP_WAIT;
                    SETUP_WAIT: if (nnue_update_done_valid) begin
                        if (nnue_setup_copy_pending) begin
                            nnue_setup_copy_pending <= 1'b0;
                            nnue_setup_step <= SETUP_REMOVE;
                        end else begin
                            advance_nnue_setup();
                        end
                    end
                endcase
            end
            if (search_running) begin
                automatic logic nnue_eval_enqueued = nnue_eval_valid && nnue_eval_ready;
                automatic logic nnue_eval_dequeued = nnue_result_valid;
                if (nnue_eval_enqueued) begin
                    nnue_eval_tag[nnue_eval_tag_write_ptr].thread_id <= nnue_build_thread;
                    nnue_eval_tag[nnue_eval_tag_write_ptr].ply
                        <= search_ply[nnue_build_thread];
                    nnue_eval_tag_write_ptr <= !nnue_eval_tag_write_ptr;
                    nnue_build_busy <= 1'b0;
                end
                if (nnue_eval_dequeued)
                    nnue_eval_tag_read_ptr <= !nnue_eval_tag_read_ptr;
                // Enqueue-only and dequeue-only are disjoint; default holds the count.
                unique case ({nnue_eval_enqueued, nnue_eval_dequeued})
                    2'b10: nnue_eval_tag_count <= nnue_eval_tag_count + 2'd1;
                    2'b01: nnue_eval_tag_count <= nnue_eval_tag_count - 2'd1;
                    default: nnue_eval_tag_count <= nnue_eval_tag_count;
                endcase

                if (!nnue_delta_busy && !nnue_build_busy
                        && nnue_plan_select_valid) begin
                    start_nnue_plan(nnue_plan_select_thread);
                end

                if (nnue_delta_busy && nnue_delta_update_valid && nnue_update_ready) begin
                    if (nnue_delta_update_req.complete) begin
                        if (nnue_plan_select_valid)
                            start_nnue_plan(nnue_plan_select_thread);
                        else nnue_delta_busy <= 1'b0;
                    end else nnue_delta_step <= nnue_delta_step + 3'd1;
                end

                // Forward a newly created plan directly when no older plan won.
                if (board_complete && board_result.refresh && !nnue_delta_busy && !nnue_build_busy
                        && !nnue_plan_select_valid)
                    start_nnue_plan(board_result.tid);
                if (search_eval_issue_valid) begin
                    nnue_build_busy <= 1'b1;
                    nnue_build_thread <= search_eval_issue_thread;
                end
`ifndef SYNTHESIS
                if (nnue_result_valid) assert (nnue_eval_tag_count != 0);
`endif
            end else begin
                nnue_build_busy <= 1'b0;
                nnue_eval_tag_read_ptr <= 1'b0;
                nnue_eval_tag_write_ptr <= 1'b0;
                nnue_eval_tag_count <= 2'd0;
                nnue_delta_busy <= 1'b0;
            end
        end
    end

endmodule : search_nnue_controller
