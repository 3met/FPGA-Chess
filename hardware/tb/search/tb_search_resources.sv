`timescale 1ns/1ps
import chess_defs::*;
import engine_types::*;
import search_defs::*;
import thread_defs::*;

// Exercise a non-power-of-two pool with two competing helpers and a primary.
module tb_search_resources;
    localparam int COUNT = 3;
    localparam int DEPTH = 5;
    bit clk, clear, ready;
    bit [COUNT-1:0] requests;
    ThreadID selected, cursor;

    bit read_valid, write_valid;
    ThreadID read_tid, write_tid;
    PlyIndex read_child_ply, write_parent_ply;
    SearchStackEntry write_entry, read_entry;
    `include "hardware/tb/checks.svh"

    search_arbiter #(.COUNT(COUNT)) arbiter (.valid(|requests), .*);
    search_stack #(.THREAD_COUNT(COUNT), .STACK_DEPTH(DEPTH)) stack (.*);

    bit on_repetition, on_update, repetition_done, plan_pending, validation;
    bit draw_now, draw_saved;
    SearchNnuePlan plan;
    ThreadSearchState ctrl, next_state;
    ThreadEvents events;
    ThreadAccepts accepts;
    MovePopResult pop;
    BoardPipelineResult board;
    SearchThreadState current;
    bit on_pop, on_board, on_tt;
    RepetitionResult repetition;
    logic child_ready, child_draw;

    // Isolate the two asynchronous child dependencies from the full datapaths.
    always_comb begin
        ctrl = '0;
        ctrl.state = current;
        ctrl.repetition_done = repetition_done;
        ctrl.repetition_draw = draw_saved;
        ctrl.tt_validation_pending = validation;
        ctrl.nnue_plan_pending = plan_pending;
        events = '0;
        events.pop = on_pop;
        events.board = on_board;
        events.tt = on_tt;
        events.running = 1'b1;
        events.repetition = on_repetition;
        events.update = on_update;
        repetition = '0;
        repetition.is_draw = draw_now;
    end

    search_thread_next_state transitions (
        .ctrl, .events, .accepts, .issue('0), .iteration('0),
        .root_node('0), .root_halfmove_clock('0), .plan, .fold('0), .retained_tt('0),
        .board, .validation('0), .pop, .repetition, .evaluation('0),
        .next_state, .child_ready, .child_draw, .qsearch()
    );

    // Advance only after the input payload has settled.
    task automatic tick();
        #2 clk = 1;
        #2 clk = 0;
    endtask

    // A distinct pattern for every thread and frozen ply makes aliasing visible.
    function automatic SearchStackEntry entry(input int tid, input int ply);
        SearchStackEntry node;
        node = (tid + ply) % 2 == 0 ? '1 : '0;
        node.initial_alpha = EvalScore'(tid * DEPTH + ply);
        return node;
    endfunction

    // Every bit must survive splitting the live registers and restoring shared formats.
    task automatic check_context_views();
        SearchStackEntry node;
        FullBoard board;
        for (int i = 0; i < $bits(node); i++) begin
            node = SearchStackEntry'(1) << i;
            check(stack_entry(node_control(node), node_data(node)) === node, "node round trip");
        end
        for (int i = 0; i < $bits(board); i++) begin
            board = FullBoard'(1) << i;
            check(full_board(board_data(board), board.halfmove_clock) === board, "board round trip");
        end
    endtask

    initial begin
        check_context_views();
        accepts = '0;
        pop = '0;
        board = '0;
        current = SEARCH_STATE_REPETITION_WAIT;
        plan = '0;
        plan.real_move = 1;
        plan_pending = 1;
        on_update = 1;
        #1;
        check(!child_ready && next_state.state == SEARCH_STATE_REPETITION_WAIT, "NNUE first waits for history");
        on_update = 0;
        plan_pending = 0;
        on_repetition = 1;
        #1;
        check(child_ready && next_state.state == SEARCH_STATE_READY, "history completes a prepared child");
        plan_pending = 1;
        draw_now = 1;
        #1;
        check(!child_ready && next_state.state == SEARCH_STATE_REPETITION_WAIT, "draw waits for NNUE");
        on_update = 1;
        #1;
        check(child_ready && child_draw && next_state.state == SEARCH_STATE_REVERSE_WAIT, "simultaneous draw and NNUE");
        on_repetition = 0;
        draw_now = 0;
        repetition_done = 1;
        draw_saved = 1;
        #1;
        check(child_ready && child_draw && next_state.state == SEARCH_STATE_REVERSE_WAIT, "NNUE consumes saved draw");
        validation = 1;
        on_update = 0;
        on_repetition = 1;
        plan_pending = 0;
        #1;
        check(!child_ready && next_state.state == SEARCH_STATE_TT_CONSUME, "history proof resumes retained TT result");

        // A move may be forwarded immediately or retained until board admission.
        validation = 0;
        on_repetition = 0;
        current = SEARCH_STATE_MOVE_WAIT;
        on_pop = 1;
        pop.found = 1;
        #1;
        check(next_state.state == SEARCH_STATE_BOARD_ISSUE, "unaccepted candidate needs board issue");
        accepts.board = 1;
        #1;
        check(next_state.state == SEARCH_STATE_BOARD_WAIT, "forwarded candidate skips issue");
        accepts = '0;
        on_pop = 0;
        current = SEARCH_STATE_BOARD_WAIT;
        on_board = 1;
        board.policy.action = BOARD_RESTORE;
        #1;
        check(next_state.state == SEARCH_STATE_FOLD, "cached reverse hands off the child result");
        board.policy.refresh = 1;
        #1;
        check(next_state.state == SEARCH_STATE_REPETITION_WAIT, "uncached reverse waits for NNUE");
        on_board = 0;
        current = SEARCH_STATE_REPETITION_WAIT;
        plan.real_move = 0;
        plan.reverse = 1;
        on_update = 1;
        #1;
        check(next_state.state == SEARCH_STATE_FOLD, "restored accumulator enables fold");

        // A buffered probe waits for consumption even if arbitration stalls.
        on_update = 0;
        current = SEARCH_STATE_TT_WAIT;
        on_tt = 1;
        #1;
        check(next_state.state == SEARCH_STATE_TT_CONSUME, "probe arrival hands off to policy");
        on_tt = 0;
        current = SEARCH_STATE_TT_CONSUME;
        #1;
        check(next_state.state == SEARCH_STATE_TT_CONSUME, "probe survives delayed consumption");
        accepts.consume_tt = 1;
        #1;
        check(next_state.state == SEARCH_STATE_READY, "consumed probe resumes dispatch");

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
                write_valid = tid < COUNT;
                write_tid = write_valid ? ThreadID'(tid) : '0;
                write_parent_ply = PlyIndex'(ply);
                write_entry = entry(tid, ply);
                read_valid = tid != 0;
                read_tid = tid == 0 ? '0 : ThreadID'(tid-1);
                read_child_ply = PlyIndex'(ply+1);
                tick();
                if (tid != 0) check(read_entry === entry(tid-1, ply), "interleaved parent restore");
            end
        end
        finish_test();
    end
endmodule : tb_search_resources
