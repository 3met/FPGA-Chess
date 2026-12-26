// Classify registered probe, evaluation and terminal events across all threads.
import chess_defs::*;
import engine_types::*;
import chess_helpers::*;
import search_defs::*;
import search_config::*;
import tt_defs::*;
import search_helpers::*;

module node_policy_pipeline #(
    parameter int THREAD_COUNT = engine_config::THREAD_COUNT
) (
    input logic search_repetition_seen_before[0:THREAD_COUNT-1],
    input logic search_tt_validation_passed[0:THREAD_COUNT-1],
    input logic search_tt_validation_forced[0:THREAD_COUNT-1],
    input logic search_tt_history_required[0:THREAD_COUNT-1],
    input FullBoard search_board[0:THREAD_COUNT-1],
    input logic search_board_in_check[0:THREAD_COUNT-1],
    input SearchStackEntry search_stack_top[0:THREAD_COUNT-1],
    input PlyIndex search_ply[0:THREAD_COUNT-1],
    input logic [THREAD_COUNT-1:0] search_terminal_no_move_mask,
    input logic search_eval_is_stand_pat[0:THREAD_COUNT-1],
    input logic search_eval_is_rfp[0:THREAD_COUNT-1],
    input logic search_eval_is_futility[0:THREAD_COUNT-1],
    input EvalScore nnue_result,
    input logic tt_lookup_resp_valid,
    input TTLookupResponse tt_lookup_resp,
    input logic search_tt_consume_valid,
    input ThreadID search_tt_lookup_issue_thread,
    input ThreadID search_tt_consume_thread,
    input TTLookupResponse search_tt_consume_response,
    input ThreadID eval_tid,
    input ThreadID terminal_tid,
    input logic search_running,
    input logic core_rst_n,
    input logic clk,
    output logic terminal_result_valid_pipe,
    output ThreadID terminal_result_thread_pipe,
    output EvalScore terminal_result_score_pipe,
    output NodePolicyResult tt_policy,
    output NodePolicyResult eval_policy,
    output logic tt_rfp_eligible,
    output logic tt_null_eligible,
    output logic tt_history_required
);

    // Keep the RFP score comparison wide so a configured margin cannot wrap
    // either operand near the edge of the signed evaluation representation.
    function automatic logic rfp_prunes(
        input EvalScore static_eval,
        input EvalScore beta,
        input SearchDepth depth
    );
        automatic logic signed [31:0] static_eval_wide =
            $signed({{(32-$bits(EvalScore)){static_eval[$bits(EvalScore)-1]}}, static_eval});
        automatic logic signed [31:0] beta_wide =
            $signed({{(32-$bits(EvalScore)){beta[$bits(EvalScore)-1]}}, beta});
        automatic logic signed [31:0] margin =
            RFP_BASE_MARGIN + RFP_MARGIN_PER_DEPTH * int'(depth);
        return static_eval_wide - margin >= beta_wide;
    endfunction : rfp_prunes

    // RFP applies only to positive-depth zero-window nodes with a finite beta.
    function automatic logic rfp_node_eligible(
        input SearchDepth depth,
        input logic zero_window,
        input logic in_check,
        input EvalScore beta
    );
        return depth != SearchDepth'(0)
            && int'(depth) <= RFP_MAXIMUM_DEPTH
            && zero_window
            && !in_check
            && beta > -MATE_THRESHOLD
            && beta < MATE_THRESHOLD;
    endfunction : rfp_node_eligible

    // Even depth-zero requests select a root move; only descendants enter quiescence.
    function automatic logic search_in_qsearch(input ThreadID thread);
        return search_ply[thread] != PlyIndex'(0)
            && search_stack_top[thread].remaining_depth == SearchDepth'(0);
    endfunction : search_in_qsearch

    // Cache position/depth eligibility together with the beta-bound test in the
    // saved node when launching the TT lookup. Alpha can change on TT response,
    // so unit-window eligibility stays live.
    function automatic logic search_thread_null_candidate(input int thread_index);
        automatic SearchDepth depth = search_stack_top[thread_index].remaining_depth;
        automatic SearchDepth reduction = depth < SearchDepth'(NULL_DEEP_DEPTH_THRESHOLD)
            ? SearchDepth'(NULL_SHALLOW_REDUCTION) : SearchDepth'(NULL_DEEP_REDUCTION);
        automatic logic [7:0] halfmove_depth_sum;
        // halfmove + null_child_depth + 1 < FIFTY_MOVE_PLIES is equivalent to this
        // single-adder form because null_child_depth = depth - 1 - reduction.
        halfmove_depth_sum = {1'b0, search_board[thread_index].halfmove_clock}
            + 8'(depth);
        return search_ply[thread_index] != PlyIndex'(0)
            && search_stack_top[thread_index].remaining_depth >= SearchDepth'(NULL_MINIMUM_DEPTH)
            && !search_board_in_check[thread_index]
            && !search_stack_top[thread_index].entered_by_null
            && halfmove_depth_sum < 8'(FIFTY_MOVE_PLIES + int'(reduction));
    endfunction : search_thread_null_candidate

    function automatic TTDepth search_remaining_depth(input ThreadID thread);
        return TTDepth'(search_stack_top[thread].remaining_depth);
    endfunction : search_remaining_depth

    // Root and previously seen nodes use TT hits for ordering only; their
    // scores depend on the current search or repetition history.
    function automatic logic tt_score_cutoff_eligible(input ThreadID thread);
        // The key omits the halfmove clock: a horizon reaching the draw boundary
        // cannot reuse a score computed with a different reversible history.
        return search_ply[thread] != PlyIndex'(0)
            && !search_repetition_seen_before[thread]
            && (int'(search_board[thread].halfmove_clock) + int'(search_remaining_depth(thread)) < FIFTY_MOVE_PLIES);
    endfunction : tt_score_cutoff_eligible

    // Repetition history can affect a TT score only after enough reversible
    // moves have accumulated; forced validation extends the depth check only.
    function automatic logic tt_history_validation_required(input ThreadID thread);
        return search_board[thread].halfmove_clock
                > HalfmoveClock'(TT_VALIDATE_BYPASS_HALFMOVES)
            && (search_tt_validation_forced[thread]
                || search_remaining_depth(thread) >= TTDepth'(TT_VALIDATE_MINIMUM_DEPTH));
    endfunction : tt_history_validation_required

    // Cache invariant comparisons while the probe is in flight.
    always_comb begin
        automatic ThreadID tid = search_tt_lookup_issue_thread;
        tt_rfp_eligible = rfp_node_eligible(search_stack_top[tid].remaining_depth,
            search_stack_top[tid].zero_window_node, search_board_in_check[tid], search_stack_top[tid].beta);
        tt_null_eligible = search_thread_null_candidate(tid) && null_beta_eligible(search_stack_top[tid].beta);
        tt_history_required = tt_history_validation_required(tid);
    end

    // Capture depth and position checks alongside the response, before consume
    // arbitration. The owner retains its node through speculative validation.
    logic [THREAD_COUNT-1:0] score_eligible;
    always_ff @(posedge clk) begin
        if (tt_lookup_resp_valid)
            score_eligible[tt_lookup_resp.thread_id] <=
                tt_lookup_resp.depth >= search_remaining_depth(tt_lookup_resp.thread_id)
                && tt_score_cutoff_eligible(tt_lookup_resp.thread_id);
    end

    // Validation status can change while the response is held.
    always_comb begin
        automatic ThreadID tid = search_tt_consume_thread;
        automatic TTLookupResponse hit = search_tt_consume_response;
        automatic EvalScore alpha = search_stack_top[tid].alpha;
        automatic EvalScore beta = search_stack_top[tid].beta;
        automatic logic eligible = hit.hit && score_eligible[tid];
        automatic logic validate = search_tt_history_required[tid] && !search_tt_validation_passed[tid];
        tt_policy = '0;
        tt_policy.score = hit.score;
        tt_policy.validate = eligible && validate && hit.score > DRAW_EVAL_SCORE
            && !is_null_move(hit.best_move);
        tt_policy.raises = eligible && !validate && hit.bound_type == TT_BOUND_LOWER && hit.score > alpha;
        tt_policy.unit_window = beta == score_successor(hit.score);
        tt_policy.cutoff = eligible && !validate && (hit.bound_type == TT_BOUND_EXACT
            || (hit.bound_type == TT_BOUND_LOWER && (hit.score >= beta || alpha >= beta))
            || (hit.bound_type == TT_BOUND_UPPER && hit.score <= alpha));
    end

    // Eval responses are unstallable and can coincide with a different thread's probe.
    always_comb begin
        automatic SearchStackEntry node = search_stack_top[eval_tid];
        automatic EvalScore score = nnue_result;
        eval_policy = '0;
        eval_policy.score = score;
        eval_policy.raises = search_eval_is_stand_pat[eval_tid] && score > node.alpha;
        eval_policy.unit_window = node.beta == score_successor(score);
        eval_policy.cutoff = search_eval_is_stand_pat[eval_tid] ? score >= node.beta
            : search_eval_is_rfp[eval_tid] ? rfp_prunes(score, node.beta, node.remaining_depth)
            : !search_eval_is_futility[eval_tid];
    end

    // Stage terminal scoring separately so move exhaustion cannot lengthen dispatch.
    always_ff @(posedge clk) begin
        terminal_result_valid_pipe <= core_rst_n && search_running && |search_terminal_no_move_mask;
        terminal_result_thread_pipe <= terminal_tid;
        terminal_result_score_pipe <= search_stack_top[terminal_tid].has_legal
            || (search_in_qsearch(terminal_tid) && !search_board_in_check[terminal_tid])
            ? search_stack_top[terminal_tid].best_score
            : terminal_no_move_score(search_board_in_check[terminal_tid], search_ply[terminal_tid]);
    end

`ifndef SYNTHESIS
    // No cutoff may bypass a required child-history proof.
    always_ff @(posedge clk) begin
        if (search_tt_consume_valid) begin
            if (search_tt_consume_response.hit)
                assert (score_eligible[search_tt_consume_thread]
                    == (search_tt_consume_response.depth >= search_remaining_depth(search_tt_consume_thread)
                        && tt_score_cutoff_eligible(search_tt_consume_thread)));
            assert (search_tt_history_required[search_tt_consume_thread]
                == tt_history_validation_required(search_tt_consume_thread));
            if (tt_policy.cutoff && search_tt_history_required[search_tt_consume_thread])
                assert (search_tt_validation_passed[search_tt_consume_thread]);
        end
    end
`endif

endmodule : node_policy_pipeline
