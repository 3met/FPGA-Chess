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
    // Clock and search control
    input logic clk,
    input logic core_rst_n,
    input logic search_running,

    // TT issue decisions saved with the requesting node
    input TTPolicyContext tt_issue_ctx,
    output logic tt_rfp_eligible,
    output logic tt_null_eligible,
    output logic tt_history_required,

    // TT arrival captures score eligibility before arbitration.
    input logic tt_lookup_resp_valid,
    input TTLookupResponse tt_lookup_resp,
    input TTPolicyContext tt_arrival_ctx,

    // Buffered TT response selected for consumption
    input logic tt_consume_valid,
    input ThreadID tt_consume_tid,
    input TTLookupResponse tt_consume_resp,
    input TTPolicyContext tt_consume_ctx,
    output NodePolicyResult tt_policy,

    // Evaluation decision for the returning NNUE score
    input EvalScore eval_resp_score,
    input EvalPolicyContext eval_ctx,
    output NodePolicyResult eval_policy,

    // Move exhaustion produces a registered terminal score.
    input logic terminal_req_valid,
    input ThreadID terminal_req_tid,
    input TerminalPolicyContext terminal_req_ctx,
    output logic terminal_resp_valid,
    output ThreadID terminal_resp_tid,
    output EvalScore terminal_resp_score
);

    // Each thread retains its eligibility while the response is buffered.
    logic [THREAD_COUNT-1:0] tt_score_eligible;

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

    // Cache position/depth eligibility together with the beta-bound test in the
    // saved node when launching the TT lookup. Alpha can change on TT response,
    // so unit-window eligibility stays live.
    function automatic logic null_candidate(input TTPolicyContext ctx);
        automatic SearchDepth depth = ctx.depth;
        automatic SearchDepth reduction = depth < SearchDepth'(NULL_DEEP_DEPTH_THRESHOLD)
            ? SearchDepth'(NULL_SHALLOW_REDUCTION) : SearchDepth'(NULL_DEEP_REDUCTION);
        automatic logic [7:0] halfmove_depth_sum;
        // halfmove + null_child_depth + 1 < FIFTY_MOVE_PLIES is equivalent to this
        // single-adder form because null_child_depth = depth - 1 - reduction.
        halfmove_depth_sum = {1'b0, ctx.halfmove_clock}
            + 8'(depth);
        return ctx.ply != PlyIndex'(0)
            && ctx.depth >= SearchDepth'(NULL_MINIMUM_DEPTH)
            && !ctx.in_check
            && !ctx.entered_by_null
            && halfmove_depth_sum < 8'(FIFTY_MOVE_PLIES + int'(reduction));
    endfunction : null_candidate

    // Root and previously seen nodes use TT hits for ordering only; their
    // scores depend on the current search or repetition history.
    function automatic logic tt_score_cutoff_eligible(input TTPolicyContext ctx);
        // The key omits the halfmove clock: a horizon reaching the draw boundary
        // cannot reuse a score computed with a different reversible history.
        return ctx.ply != PlyIndex'(0)
            && !ctx.seen_before
            && (int'(ctx.halfmove_clock) + int'(TTDepth'(ctx.depth)) < FIFTY_MOVE_PLIES);
    endfunction : tt_score_cutoff_eligible

    // Repetition history can affect a TT score only after enough reversible
    // moves have accumulated; forced validation extends the depth check only.
    function automatic logic tt_history_validation_required(input TTPolicyContext ctx);
        return ctx.halfmove_clock
                > HalfmoveClock'(TT_VALIDATE_BYPASS_HALFMOVES)
            && (ctx.validation_forced
                || TTDepth'(ctx.depth) >= TTDepth'(TT_VALIDATE_MINIMUM_DEPTH));
    endfunction : tt_history_validation_required

    // Cache invariant comparisons while the probe is in flight.
    always_comb begin
        tt_rfp_eligible = rfp_node_eligible(tt_issue_ctx.depth, tt_issue_ctx.zero_window,
            tt_issue_ctx.in_check, tt_issue_ctx.beta);
        tt_null_eligible = null_candidate(tt_issue_ctx) && null_beta_eligible(tt_issue_ctx.beta);
        tt_history_required = tt_history_validation_required(tt_issue_ctx);
    end

    // Capture depth and position checks alongside the response, before consume
    // arbitration. The owner retains its node through speculative validation.
    always_ff @(posedge clk) begin
        if (tt_lookup_resp_valid)
            tt_score_eligible[tt_lookup_resp.thread_id] <=
                tt_lookup_resp.depth >= TTDepth'(tt_arrival_ctx.depth)
                && tt_score_cutoff_eligible(tt_arrival_ctx);
    end

    // Validation status can change while the response is held.
    always_comb begin
        automatic EvalScore alpha = tt_consume_ctx.alpha;
        automatic EvalScore beta = tt_consume_ctx.beta;
        automatic logic score_usable = tt_consume_resp.hit && tt_score_eligible[tt_consume_tid];
        automatic logic needs_validation = tt_consume_ctx.history_required && !tt_consume_ctx.validation_passed;
        tt_policy = '0;
        tt_policy.score = tt_consume_resp.score;
        tt_policy.validate = score_usable && needs_validation && tt_consume_resp.score > DRAW_EVAL_SCORE
            && !is_null_move(tt_consume_resp.best_move);
        tt_policy.raises = score_usable && !needs_validation
            && tt_consume_resp.bound_type == TT_BOUND_LOWER && tt_consume_resp.score > alpha;
        tt_policy.unit_window = beta == score_successor(tt_consume_resp.score);
        tt_policy.cutoff = score_usable && !needs_validation && (tt_consume_resp.bound_type == TT_BOUND_EXACT
            || (tt_consume_resp.bound_type == TT_BOUND_LOWER && (tt_consume_resp.score >= beta || alpha >= beta))
            || (tt_consume_resp.bound_type == TT_BOUND_UPPER && tt_consume_resp.score <= alpha));
    end

    // Eval responses are unstallable and can coincide with a different thread's probe.
    always_comb begin
        eval_policy = '0;
        eval_policy.score = eval_resp_score;
        eval_policy.raises = eval_ctx.stand_pat && eval_resp_score > eval_ctx.alpha;
        eval_policy.unit_window = eval_ctx.beta == score_successor(eval_resp_score);
        eval_policy.cutoff = eval_ctx.stand_pat ? eval_resp_score >= eval_ctx.beta
            : eval_ctx.rfp ? rfp_prunes(eval_resp_score, eval_ctx.beta, eval_ctx.depth)
            : !eval_ctx.futility;
    end

    // Stage terminal scoring separately so move exhaustion cannot lengthen dispatch.
    always_ff @(posedge clk) begin
        terminal_resp_valid <= core_rst_n && search_running && terminal_req_valid;
        terminal_resp_tid <= terminal_req_tid;
        terminal_resp_score <= terminal_req_ctx.has_legal
            || (terminal_req_ctx.qsearch && !terminal_req_ctx.in_check)
            ? terminal_req_ctx.best_score
            : terminal_no_move_score(terminal_req_ctx.in_check, terminal_req_ctx.ply);
    end

`ifndef SYNTHESIS
    // No cutoff may bypass a required child-history proof.
    always_ff @(posedge clk) begin
        if (tt_consume_valid) begin
            if (tt_consume_resp.hit)
                assert (tt_score_eligible[tt_consume_tid]
                    == (tt_consume_resp.depth >= TTDepth'(tt_consume_ctx.depth)
                        && tt_score_cutoff_eligible(tt_consume_ctx)));
            assert (tt_consume_ctx.history_required
                == tt_history_validation_required(tt_consume_ctx));
            if (tt_policy.cutoff && tt_consume_ctx.history_required)
                assert (tt_consume_ctx.validation_passed);
        end
    end
`endif

endmodule : node_policy_pipeline
