`timescale 1ns/1ps

import chess_defs::*;
import chess_helpers::*;
import engine_types::*;
import engine_defs::*;
import search_defs::*;

module tb_search_results;
    import search_helpers::*;
    import engine_config::THREAD_COUNT;

    logic clk = 0;
    logic rst_n, search_start, allow_partial;
    logic partial_valid, completed_valid;
    logic [THREAD_COUNT-1:0] invalidate_partial;
    ThreadID partial_tid, completed_tid;
    SearchResultEntry partial_entry, completed_entry;
    logic result_valid, result_busy;
    SearchResultEntry result;
    SearchResultEntry first, next_pass, candidate;
    `include "hardware/tb/checks.svh"

    always #5 clk = !clk;
    search_result_tracker dut (.*);

    // Use ordinary opening moves as distinct completed, iteration, and partial fixtures.
    function automatic Move make_move(input Position from_pos, input Position to_pos, input PromoType promo);
        return Move'({from_pos, to_pos, promo});
    endfunction

    // Drive one edge and release all event strobes before the next one.
    task automatic tick();
        @(negedge clk);
        search_start = 0;
        partial_valid = 0;
        completed_valid = 0;
        invalidate_partial = 0;
        #1;
    endtask

    // Wait for a pass that includes all outstanding updates.
    task automatic settle();
        #1;
        while (result_busy) tick();
    endtask

    initial begin
        rst_n = 0;
        allow_partial = 1;
        search_start = 0;
        partial_valid = 0;
        completed_valid = 0;
        invalidate_partial = 0;
        partial_tid = 0;
        completed_tid = 0;
        tick();
        rst_n = 1;
        check(partial_root_result_eligible(
                5'd4, EvalScore'(40), 1'b1,
                make_move(Position'(12), Position'(28), PROMO_QUEEN), EvalScore'(60)),
            "partial deeper iteration accepts an exact resolved root candidate");
        check(!partial_root_result_eligible(
                5'd4, EvalScore'(40), 1'b1,
                make_move(Position'(12), Position'(28), PROMO_QUEEN), -MATE_THRESHOLD),
            "partial deeper iteration rejects an aborted losing mate");
        check(!partial_root_result_eligible(
                5'd4, MATE_THRESHOLD + EvalScore'(10), 1'b1,
                make_move(Position'(12), Position'(28), PROMO_QUEEN),
                MATE_THRESHOLD + EvalScore'(5)),
            "partial deeper iteration does not weaken a completed winning mate");
        check(partial_root_result_eligible(
                5'd4, MATE_THRESHOLD + EvalScore'(10), 1'b1,
                make_move(Position'(12), Position'(28), PROMO_QUEEN),
                MATE_THRESHOLD + EvalScore'(20)),
            "partial deeper iteration may improve a completed winning mate");
        check(!partial_root_result_eligible(
                5'd4, -MATE_THRESHOLD, 1'b1,
                make_move(Position'(12), Position'(28), PROMO_QUEEN), EvalScore'(60)),
            "partial deeper iteration retains a completed loss without a proven win");
        check(partial_root_result_eligible(
                5'd0, EvalScore'(0), 1'b1,
                make_move(Position'(12), Position'(28), PROMO_QUEEN), -MATE_THRESHOLD),
            "partial first iteration accepts an exact legal move");
        check(!partial_root_result_eligible(
                5'd0, EvalScore'(0), 1'b0,
                make_move(Position'(12), Position'(28), PROMO_QUEEN), EvalScore'(60)),
            "partial first iteration requires a fully searched root child");
        check(!partial_root_result_eligible(
                5'd0, EvalScore'(0), 1'b1, NULL_MOVE, EvalScore'(60)),
            "partial first iteration rejects a null best move");

        first = '{best_move: make_move(12, 28, PROMO_QUEEN), ponder_move: make_move(50, 34, PROMO_QUEEN),
                  score: 40, depth: 2};
        next_pass = '{best_move: make_move(11, 27, PROMO_QUEEN), ponder_move: make_move(57, 42, PROMO_QUEEN),
                      score: 60, depth: 3};
        candidate = '{best_move: make_move(12, 20, PROMO_QUEEN), ponder_move: make_move(51, 35, PROMO_QUEEN),
                      score: 50, depth: 3};

        // A resolved first child can supply a move without claiming a completed depth.
        partial_entry = candidate;
        partial_valid = 1;
        tick();
        settle();
        check(result_valid && result.best_move == candidate.best_move && result.depth == 0,
            "first partial has no completed depth");
        allow_partial = 0;
        settle();
        check(!result_valid, "timed search waits for a completed iteration");
        allow_partial = 1;
        settle();
        check(result_valid && result.best_move == candidate.best_move && result.depth == 0,
            "Kill can recover the partial result from a timed search");
        completed_entry = first;
        completed_valid = 1;
        tick();
        settle();
        check(result_valid && result == first, "completed pass retires partial");

        // A deeper helper wins even when a shallower primary has a better score.
        for (int t = 1; t < THREAD_COUNT; t++) begin
            partial_tid = ThreadID'(t);
            partial_valid = 1;
            tick();
            check(dut.valid[2*t] && dut.memory.mem[2*t] == candidate, "helper partial stored");
            completed_tid = ThreadID'(t);
            completed_entry = next_pass;
            completed_entry.score = -10;
            completed_valid = 1;
            partial_tid = 0;
            partial_valid = 1;
            tick();
            check(dut.valid[2*t+1] && !dut.valid[2*t] && dut.memory.mem[2*t+1] == completed_entry,
                "helper completion wins simultaneous partial write");
            check(!dut.valid[0], "colliding primary partial was dropped");
        end
        settle();
        if (THREAD_COUNT > 1) begin
            check(result_valid && result == completed_entry, "deeper helper wins regardless of score");
            partial_tid = ThreadID'(1);
            partial_entry = candidate;
            partial_entry.depth = next_pass.depth + 1'b1;
            partial_valid = 1;
            tick();
            settle();
            check(result_valid && result.best_move == candidate.best_move
                && result.ponder_move == candidate.ponder_move && result.score == candidate.score
                && result.depth == next_pass.depth, "winning helper uses its own partial and completed depth");
            allow_partial = 0;
            settle();
            check(result_valid && result == completed_entry, "time stop uses deepest completed result");

            // The last pair in the scan must be compared before publishing.
            completed_tid = 0;
            completed_entry = next_pass;
            completed_entry.score = -20;
            completed_valid = 1;
            tick();
            settle();
            check(result_valid && result == completed_entry, "primary wins equal-depth tie regardless of score");

            // A missing primary entry cannot mask a valid helper at the end of a scan.
            search_start = 1;
            tick();
            completed_tid = ThreadID'(THREAD_COUNT - 1);
            completed_entry = next_pass;
            completed_valid = 1;
            tick();
            settle();
            check(result_valid && result == next_pass, "helper alone can publish a completed result");
        end

        // Restart with only primary data to exercise invalidation and collisions.
        search_start = 1;
        allow_partial = 1;
        tick();
        completed_tid = 0;
        completed_entry = first;
        completed_valid = 1;
        partial_entry = candidate;
        tick();
        settle();
        check(result_valid && result == first, "new search drops deeper results from prior scans");

        // A late invalidation schedules a new pass while the old one publishes.
        partial_tid = 0;
        partial_valid = 1;
        tick();
        while (!(dut.read_pending && dut.read_addr == 0)) tick();
        invalidate_partial[0] = 1'b1;
        tick();
        check(result_busy && result_valid && result.best_move == candidate.best_move,
            "last-cycle update allows provisional publication and starts another pass");
        settle();
        check(result == first, "failed aspiration pass retains completed result");

        partial_valid = 1;
        tick();
        settle();
        check(result_valid && result.best_move == candidate.best_move
            && result.ponder_move == candidate.ponder_move && result.score == candidate.score
            && result.depth == first.depth, "node stop or Kill uses exact partial with completed depth");
        // Continuous partial writes collide with the primary partial read every pass.
        // Each pass should still publish the completed result and schedule another scan.
        repeat (2) begin
            do begin
                partial_valid = 1;
                tick();
            end while (!(dut.read_pending && dut.read_addr == 0));
            check(!dut.read_valid, "same-address write masks the returning RAM word");
            partial_valid = 1;
            tick();
            check(result_busy && result_valid && result == first,
                "colliding partial is skipped while the completed slot publishes");
        end
        settle();
        check(result_valid && result.best_move == candidate.best_move,
            "clean pass recovers the most recent partial");
        allow_partial = 0;
        settle();
        check(result_valid && result == first, "time stop rolls back partial result");

        // Replace a completed result during the same scan, then clear while reads are pending.
        completed_tid = 0;
        completed_valid = 1;
        completed_entry = first;
        tick();
        completed_valid = 1;
        completed_entry = next_pass;
        tick();
        settle();
        check(result_valid && result == next_pass, "latest completion survives overlapping updates");
        completed_valid = 1;
        tick();
        search_start = 1;
        tick();
        settle();
        check(!result_valid && dut.valid == '0, "new search forgets dirty memory and pending reads");

        completed_entry.best_move = NULL_MOVE;
        completed_entry.ponder_move = NULL_MOVE;
        completed_entry.depth = 0;
        completed_valid = 1;
        tick();
        settle();
        check(result_valid && is_null_move(result.best_move) && result.score == completed_entry.score,
            "terminal root with null move is a valid result");
        finish_test();
    end

    // Bound stalled scans even when the generated thread pool is large.
    initial begin
        #100000;
        $fatal(1, "search result test timed out");
    end
endmodule : tb_search_results
