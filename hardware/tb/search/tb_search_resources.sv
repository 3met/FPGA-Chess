`timescale 1ns/1ps
import chess_defs::*;
import engine_types::*;
import search_defs::*;
import board_update_pipeline_defs::*;

// Exercise a non-power-of-two pool with two competing helpers and a primary.
module tb_search_resources;
    localparam int COUNT = 3;
    localparam int DEPTH = 5;
    bit clk, clear, ready, stack_write;
    bit [COUNT-1:0] requests;
    ThreadID selected, cursor, board_update_thread_id, stack_tid;
    BoardOp board_update_op = BOARD_IDLE_OP;
    PlyIndex board_update_ply, stack_ply;
    SearchStackEntry stack_data, stack_parent;
    int pass_count, fail_count;

    search_arbiter #(.COUNT(COUNT)) arbiter (.valid(|requests), .*);
    search_stack #(.SEARCH_THREAD_COUNT(COUNT), .SEARCH_STACK_DEPTH(DEPTH)) stack (.*);

    bit on_repetition, on_update, repetition_done, plan_pending, validation;
    bit draw_now, draw_saved;
    SearchNnuePlan plan;
    SearchThreadPhase phase;
    logic child_ready, child_draw;

    // Isolate the two asynchronous child dependencies from the full datapaths.
    search_thread_next_state transitions (
        .state(CTRL_SEARCH_RUN), .search_running(1'b1), .search_thread_phase(SEARCH_PHASE_REPETITION_WAIT),
        .search_repetition_done(repetition_done), .search_repetition_draw(draw_saved),
        .search_tt_validation_pending(validation), .nnue_plan_pending(plan_pending), .nnue_plan(plan),
        .on_repetition, .on_update, .repetition_resp_is_draw(draw_now), .repetition_resp_count('0),
        .search_board('0), .search_board_in_check('0), .search_stack_top('0), .search_ply('0),
        .search_return_was_null('0), .search_eval_is_futility('0),
        .move_cmd(move_generator_defs::MOVE_GEN_GENERATE_NOISY), .move_cmd_resp_direct_valid('0),
        .move_pop_resp_found('0), .kill_pending('0), .nnue_quiescent('0), .board_result('0),
        .saved_return('0), .tt_policy('0), .eval_policy('0), .terminal_no_move('0),
        .iteration('0), .accepts('0), .root_start('0), .restart('0), .on_board('0), .on_eval('0),
        .on_direct('0), .on_pop('0), .on_terminal('0),
        .phase_d(phase), .child_ready, .child_draw, .store_node(), .qsearch()
    );

    // Advance only after the input payload has settled.
    task automatic tick();
        #2 clk = 1;
        #2 clk = 0;
    endtask

    // Compare all fields, including bits outside the score and move fields.
    task automatic check(input logic ok, input string label);
        if (ok) pass_count++;
        else begin
            fail_count++;
            $error("[FAIL] %s", label);
        end
    endtask

    // A distinct pattern for every thread and frozen ply makes aliasing visible.
    function automatic SearchStackEntry entry(input int tid, input int ply);
        SearchStackEntry node;
        node = (tid + ply) % 2 == 0 ? '1 : '0;
        node.initial_alpha = EvalScore'(tid * DEPTH + ply);
        return node;
    endfunction

    initial begin
        plan = '0;
        plan.real_move = 1;
        plan_pending = 1;
        on_update = 1;
        #1;
        check(!child_ready && phase == SEARCH_PHASE_REPETITION_WAIT, "NNUE first waits for history");
        on_update = 0;
        plan_pending = 0;
        on_repetition = 1;
        #1;
        check(child_ready && phase == SEARCH_PHASE_READY, "history completes a prepared child");
        plan_pending = 1;
        draw_now = 1;
        #1;
        check(!child_ready && phase == SEARCH_PHASE_REPETITION_WAIT, "draw waits for NNUE");
        on_update = 1;
        #1;
        check(child_ready && child_draw && phase == SEARCH_PHASE_REVERSE_WAIT, "simultaneous draw and NNUE");
        on_repetition = 0;
        draw_now = 0;
        repetition_done = 1;
        draw_saved = 1;
        #1;
        check(child_ready && child_draw && phase == SEARCH_PHASE_REVERSE_WAIT, "NNUE consumes saved draw");
        validation = 1;
        on_update = 0;
        on_repetition = 1;
        plan_pending = 0;
        #1;
        check(!child_ready && phase == SEARCH_PHASE_TT_WAIT, "history proof resumes retained TT result");

        clear = 1;
        tick();
        clear = 0;
        requests = 3'b110;
        tick();
        requests = 3'b111;
        #1;
        check(selected == 1 && cursor == 0, "stalled helper retains grant over arriving primary");
        ready = 1;
        tick();
        check(selected == 0 && cursor == 2, "accepted helper advances rotation");
        tick();
        requests = 3'b110;
        #1;
        check(selected == 2, "primary service preserves helper order");
        tick();
        check(selected == 1, "rotation wraps");
        ready = 0;
        tick();
        clear = 1;
        tick();
        clear = 0;
        requests = 3'b100;
        #1;
        check(selected == 2, "cancel releases a stalled owner");
        requests = '0;

        // Write one context while the previous one restores the same parent ply.
        for (int tid = 0; tid <= COUNT; tid++) begin
            for (int ply = 0; ply < DEPTH-1; ply++) begin
                stack_write = tid < COUNT;
                stack_tid = stack_write ? ThreadID'(tid) : '0;
                stack_ply = PlyIndex'(ply);
                stack_data = entry(tid, ply);
                board_update_op = tid == 0 ? BOARD_IDLE_OP : BOARD_REVERSE_MOVE_OP;
                board_update_thread_id = tid == 0 ? '0 : ThreadID'(tid-1);
                board_update_ply = PlyIndex'(ply+1);
                tick();
                if (tid != 0) check(stack_parent === entry(tid-1, ply), "interleaved parent restore");
            end
        end
        $display("Pass Count: %0d", pass_count);
        $display("Fail Count: %0d", fail_count);
        if (fail_count) $fatal(1, "search resource test failed");
        $finish;
    end
endmodule : tb_search_resources
