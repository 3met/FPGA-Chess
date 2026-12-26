// Serialize aspiration retries, completed depths and adaptive clock decisions.
import chess_defs::*;
import engine_types::*;
import engine_defs::*;
import search_defs::*;
import search_config::*;

module search_iteration_controller #(
    parameter int THREAD_COUNT = engine_config::THREAD_COUNT
) (
    input EngineControllerRequest active_req,
    input SearchDepth search_thread_target_depth[0:THREAD_COUNT-1],
    input SearchDepth search_max_depth,
    input SearchDepth search_completed_depth,
    input EvalScore search_thread_root_alpha[0:THREAD_COUNT-1],
    input EvalScore search_thread_root_beta[0:THREAD_COUNT-1],
    input AspirationDelta search_thread_aspiration_delta[0:THREAD_COUNT-1],
    input logic search_thread_aspiration_active[0:THREAD_COUNT-1],
    input SearchStackEntry search_stack_top[0:THREAD_COUNT-1],
    input EvalScore search_return_score[0:THREAD_COUNT-1],
    input SearchThreadPhase search_thread_phase[0:THREAD_COUNT-1],
    input TimeType elapsed_ms,
    input TimeType search_next_depth_ms,
    input logic time_management_done,
    input Move previous_depth_best_move,
    input logic [7:0] best_move_stable_depths,
    input EvalScore previous_depth_score,
    input NodeCountType total_root_nodes,
    input NodeCountType current_best_move_root_nodes,
    input logic search_live,
    input logic interrupt_search,
    input logic core_rst_n,
    input logic [THREAD_COUNT-1:0] done_mask,
    input logic clk,
    output IterationResult iteration
);
    typedef logic [THREAD_COUNT-1:0] SearchThreadMask;

    // Select the adaptive scale separately from the budget arithmetic so root
    // node counters never feed the next iteration's board-register enables.
    function automatic logic [3:0] adaptive_soft_factor(
        input Move best_move,
        input EvalScore score,
        input logic [7:0] stable_depths,
        input NodeCountType root_nodes,
        input NodeCountType best_nodes
    );
        automatic integer factor;
        automatic logic [40:0] twice_best;
        automatic logic [41:0] four_best;
        automatic logic [41:0] three_total;
        automatic logic signed [16:0] score_wide;
        automatic logic signed [16:0] previous_wide;

        factor = SOFT_FACTOR_DEFAULT;
        twice_best = {1'b0, best_nodes} * 2;
        four_best = {2'b00, best_nodes} * 4;
        three_total = {2'b00, root_nodes} * 3;
        if (twice_best < {1'b0, root_nodes})
            factor = factor + 1;
        else if (four_best > three_total)
            factor = factor - 1;
        if (best_move != previous_depth_best_move)
            factor = factor + 1;
        else if (stable_depths >= STABLE_DEPTH_THRESHOLD)
            factor = factor - 1;
        score_wide = score;
        previous_wide = previous_depth_score;
        if (search_completed_depth != SearchDepth'(0)
                && score_wide < previous_wide - SCORE_DROP_THRESHOLD)
            factor = factor + 2;
        if (factor < SOFT_FACTOR_MINIMUM)
            factor = SOFT_FACTOR_MINIMUM;
        else if (factor > SOFT_FACTOR_MAXIMUM)
            factor = SOFT_FACTOR_MAXIMUM;
        return 4'(factor);
    endfunction : adaptive_soft_factor

    // Stagger the initial windows across threads to diversify Lazy SMP searches.
    function automatic AspirationDelta aspiration_initial_delta(input int unsigned thread_id);
        return AspirationDelta'(ASPIRATION_STARTING_DELTA + (thread_id % 8));
    endfunction : aspiration_initial_delta

    // Grow each thread's current delta with a small constant Q3 multiply.
    function automatic AspirationDelta aspiration_next_delta(input AspirationDelta delta);
        automatic logic [31:0] scaled = delta * ASPIRATION_DELTA_MULTIPLIER_Q3;
        automatic logic [31:0] rounded = (scaled + 32'd4) >> 3;
        if (rounded >= 32'(MAX_EVAL_SCORE))
            return AspirationDelta'(MAX_EVAL_SCORE);
        // Ensure that quantization cannot leave a narrow window stuck at one size.
        if (rounded <= delta)
            return delta + AspirationDelta'(1);
        return AspirationDelta'(rounded);
    endfunction : aspiration_next_delta

    // Clamp aspiration bounds before narrowing them to the score representation.
    function automatic EvalScore aspiration_lower_bound(
        input EvalScore score,
        input AspirationDelta delta
    );
        automatic logic signed [$bits(EvalScore):0] bound =
            $signed({score[$bits(EvalScore)-1], score}) - $signed({2'b00, delta});
        return (bound <= ($bits(EvalScore)+1)'(-MAX_EVAL_SCORE)) ? -MAX_EVAL_SCORE : EvalScore'(bound);
    endfunction : aspiration_lower_bound

    function automatic EvalScore aspiration_upper_bound(
        input EvalScore score,
        input AspirationDelta delta
    );
        automatic logic signed [$bits(EvalScore):0] bound =
            $signed({score[$bits(EvalScore)-1], score}) + $signed({2'b00, delta});
        return (bound >= ($bits(EvalScore)+1)'(MAX_EVAL_SCORE)) ? MAX_EVAL_SCORE : EvalScore'(bound);
    endfunction : aspiration_upper_bound

    ThreadID selected;
    logic busy;
    SearchThreadMask parked;

    // Capture one completed pass. Finished helpers stay parked at their depth limit.
    always_ff @(posedge clk) begin
        if (!core_rst_n || !search_live) begin
            busy <= 1'b0;
            selected <= '0;
            parked <= '0;
        end else if (busy) begin
            busy <= 1'b0;
            if (iteration.finish) parked[selected] <= 1'b1;
        end else begin
            for (int i = THREAD_COUNT-1; i >= 0; i--) begin
                if (done_mask[i] && !parked[i]) begin
                    selected <= ThreadID'(i);
                    busy <= 1'b1;
                end
            end
        end
    end

    // Keep stop decoding off the shared aspiration arithmetic. Only publication
    // needs to inspect an unarbitrated primary result on the stop edge.
    function automatic logic failed_window(input ThreadID tid);
        return search_thread_aspiration_active[tid]
            && (search_return_score[tid] <= search_thread_root_alpha[tid]
                || search_return_score[tid] >= search_thread_root_beta[tid]);
    endfunction

    // Window arithmetic uses only the registered owner, even during an interrupt.
    always_comb begin
        automatic EvalScore score = search_return_score[selected];
        automatic Move best = search_stack_top[selected].best_move;
        automatic SearchDepth depth = search_thread_target_depth[selected];
        automatic logic retry = failed_window(selected);
        automatic logic at_limit = depth >= search_max_depth;
        automatic logic primary_clock = selected == 0 && active_req.operation == ENGINE_CTRL_SEARCH_ON_CLOCK;
        iteration = '0;
        iteration.tid = selected;
        iteration.depth = retry ? depth : depth + SearchDepth'(1);
        iteration.delta = retry ? aspiration_next_delta(search_thread_aspiration_delta[selected])
                                : aspiration_initial_delta(selected);
        // Only a one-point delta clipped at a score limit gives a unit window.
        // Decode once here so thread writeback never compares the clamped bounds.
        iteration.unit_window = iteration.delta == AspirationDelta'(1)
            && (score == MAX_EVAL_SCORE || score == -MAX_EVAL_SCORE);
        iteration.alpha = aspiration_lower_bound(score, iteration.delta);
        iteration.beta = aspiration_upper_bound(score, iteration.delta);
        iteration.stable_depths = best == previous_depth_best_move ? best_move_stable_depths + 8'd1 : 8'd1;
        iteration.soft_factor = adaptive_soft_factor(best, score, iteration.stable_depths,
            total_root_nodes, current_best_move_root_nodes);
        // A stopped primary may have finished before normal publication arbitration.
        if (interrupt_search) begin
            iteration.tid = '0;
            iteration.publish = search_thread_phase[0] == SEARCH_PHASE_DONE && !failed_window(ThreadID'(0));
        end else if (busy && search_live) begin
            if (search_thread_phase[selected] == SEARCH_PHASE_TIME_CHECK) begin
                iteration.timeout = elapsed_ms >= search_next_depth_ms;
                iteration.restart = !iteration.timeout;
            end else begin
                iteration.publish = !retry;
                iteration.finish = !retry && at_limit;
                iteration.scale = !retry && !at_limit && primary_clock;
                iteration.restart = retry || (!at_limit && !primary_clock);
            end
        end
        iteration.start_timer = search_live && search_thread_phase[0] == SEARCH_PHASE_TIME_SCALE;
        iteration.timer_done = search_live && search_thread_phase[0] == SEARCH_PHASE_TIME_SCALE_WAIT
            && time_management_done;
    end

endmodule : search_iteration_controller
