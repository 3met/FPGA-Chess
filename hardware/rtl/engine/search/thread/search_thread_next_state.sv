// Compute the complete traversal control state. Wide operands stay in writeback.
import chess_defs::*;
import chess_helpers::*;
import engine_types::*;
import search_defs::*;
import move_generation_defs::*;
import thread_defs::*;

module search_thread_next_state #(
    parameter int THREAD_ID = 0
) (
    input ThreadSearchState ctrl,
    input ThreadEvents events,
    input ThreadAccepts accepts,
    input ThreadIssue issue,
    input IterationResult iteration,
    input NodeControl root_node,
    input HalfmoveClock root_halfmove_clock,

    // Current transaction owners retain these facts until completion.
    input SearchNnuePlan plan,
    input ReturnPolicy fold,
    input tt_defs::TTLookupResponse retained_tt,

    input BoardPipelineResult board,
    input MoveCommandResult command,
    input MovePopResult pop,
    input RepetitionResult repetition,
    input EvaluationResult evaluation,

    output ThreadSearchState next_state,
    output logic child_ready,
    output logic child_draw,
    output logic qsearch
);
    SearchThreadState fsm_d;
    logic store_node;

    // Join the two independent completions, including both on the same edge.
    assign child_ready = !ctrl.tt_validation_pending &&
        ((events.repetition && (!ctrl.nnue_plan_pending || events.update))
            || (events.update && plan.real_move && ctrl.repetition_done));
    assign child_draw = events.repetition ? repetition.is_draw : ctrl.repetition_draw;
    assign qsearch = ctrl.ply != 0 && ctrl.node.remaining_depth == 0;
    assign store_node = !qsearch && ctrl.halfmove_clock < HalfmoveClock'(FIFTY_MOVE_PLIES)
        && !(ctrl.node.in_check && !ctrl.node.has_legal);

    // Thread state tracks the main continuation. Later events take priority on bypass.
    always_comb begin
        fsm_d = ctrl.state;
        // Validation can resume the retained probe without issuing another lookup.
        if (events.tt) fsm_d = SEARCH_STATE_TT_CONSUME;
        if (events.repetition && ctrl.tt_validation_pending)
            fsm_d = repetition.previous_count != 0 ? SEARCH_STATE_READY : SEARCH_STATE_TT_CONSUME;
        if (events.running) begin
            if (events.update && !plan.real_move)
                fsm_d = plan.reverse ? SEARCH_STATE_FOLD : SEARCH_STATE_READY;
            if (child_ready)
                fsm_d = child_draw ? SEARCH_STATE_REVERSE_WAIT : SEARCH_STATE_READY;
            if (iteration.tid == ThreadID'(THREAD_ID) && iteration.scale)
                fsm_d = SEARCH_STATE_TIME_SCALE;
            if (THREAD_ID == 0 && iteration.start_timer) fsm_d = SEARCH_STATE_TIME_SCALE_WAIT;
            if (THREAD_ID == 0 && iteration.timer_done) fsm_d = SEARCH_STATE_TIME_CHECK;
            if (events.terminal)
                fsm_d = store_node ? SEARCH_STATE_STORE_PUBLISH
                    : ctrl.ply == 0 ? SEARCH_STATE_DONE : SEARCH_STATE_REVERSE_WAIT;
            if (events.board) begin
                case (board.policy.action)
                    BOARD_ENTER, BOARD_NULL, BOARD_VALIDATE: fsm_d = SEARCH_STATE_REPETITION_WAIT;
                    BOARD_RESTORE: fsm_d = board.policy.refresh ? SEARCH_STATE_REPETITION_WAIT : SEARCH_STATE_FOLD;
                    default: fsm_d = SEARCH_STATE_READY;
                endcase
            end
            if (events.direct) fsm_d = command.direct_valid ? SEARCH_STATE_BOARD_ISSUE : SEARCH_STATE_READY;
            if (events.pop) fsm_d = pop.found ? SEARCH_STATE_BOARD_ISSUE : SEARCH_STATE_READY;
            if (events.eval) begin
                fsm_d = ctrl.eval_is_futility ? SEARCH_STATE_BOARD_ISSUE : SEARCH_STATE_READY;
                if (evaluation.policy.cutoff)
                    fsm_d = ctrl.ply == 0 ? SEARCH_STATE_DONE : SEARCH_STATE_REVERSE_WAIT;
            end
            if (accepts.consume_tt)
                fsm_d = issue.tt_policy.cutoff ? SEARCH_STATE_REVERSE_WAIT : SEARCH_STATE_READY;
            if (accepts.fold) begin
                fsm_d = SEARCH_STATE_READY;
                if (!ctrl.return_was_null && fold.research)
                    fsm_d = SEARCH_STATE_BOARD_ISSUE;
                else if (fold.cutoff)
                    fsm_d = store_node ? SEARCH_STATE_STORE_PUBLISH
                        : ctrl.ply == 0 ? SEARCH_STATE_DONE : SEARCH_STATE_REVERSE_WAIT;
            end
            if (accepts.terminal)
                fsm_d = issue.terminal_no_move ? SEARCH_STATE_TERMINAL_WAIT : SEARCH_STATE_REVERSE_WAIT;
            if (accepts.lookup) fsm_d = SEARCH_STATE_TT_WAIT;
            if (accepts.evaluate) fsm_d = SEARCH_STATE_EVAL_WAIT;
            if (accepts.move_cmd && issue.move_cmd == MOVE_GEN_VALIDATE_DIRECT) fsm_d = SEARCH_STATE_MOVE_WAIT;
            if (accepts.pop) fsm_d = SEARCH_STATE_MOVE_WAIT;
            // A forwarded move can skip BOARD_ISSUE on the response edge.
            if (accepts.board) fsm_d = SEARCH_STATE_BOARD_WAIT;
            if (accepts.store) fsm_d = ctrl.ply == 0 ? SEARCH_STATE_DONE : SEARCH_STATE_REVERSE_WAIT;
        end
        if (events.root_start || events.restart) fsm_d = SEARCH_STATE_READY;
        if (events.finish && ctrl.state != SEARCH_STATE_DONE)
            fsm_d = SEARCH_STATE_READY;
    end

    // Start from the registered context. All decisions read the pre-edge values.
    always_comb begin
        next_state = ctrl;
        next_state.state = fsm_d;

        if (events.clear) begin
            next_state = '0;
            next_state.node = ctrl.node;
            next_state.halfmove_clock = ctrl.halfmove_clock;
            next_state.ply = ctrl.ply;
            next_state.state = SEARCH_STATE_READY;
        end else begin
            // A TT proof probes history without entering the candidate child.
            if (events.repetition) begin
                next_state.repetition_pending = 1'b0;
                next_state.repetition_done = 1'b1;
                next_state.repetition_draw = repetition.is_draw;
                if (ctrl.tt_validation_pending) begin
                    next_state.tt_validation_pending = 1'b0;
                    if (repetition.previous_count != 0) begin
                        next_state.node.move_order_state = MOVE_ORDER_DIRECT;
                        next_state.tt_validation_forced = 1'b1;
                    end else begin
                        next_state.tt_validation_passed = 1'b1;
                    end
                end else next_state.repetition_seen_before = repetition.previous_count != 0;
            end

            // Retries reuse the restored root accumulator.
            if (events.root_start || events.restart) begin
                if (events.root_start) next_state.nnue_state_valid = 1'b1;
                next_state.node = root_node;
                next_state.halfmove_clock = root_halfmove_clock;
                next_state.ply = '0;
                next_state.repetition_seen_before = 1'b0;
                next_state.return_was_null = 1'b0;
                next_state.pvs_research = 1'b0;
                next_state.eval_is_stand_pat = 1'b0;
                next_state.eval_is_rfp = 1'b0;
                next_state.eval_is_futility = 1'b0;
                next_state.futility_eval_pending = 1'b0;
                next_state.node_init_pending = 1'b0;
                next_state.node_init_done = 1'b0;
                next_state.tt_validation_pending = 1'b0;
                next_state.tt_validation_passed = 1'b0;
                next_state.tt_validation_forced = 1'b0;
            end

            if (events.running) begin
                // Generation can outlive its first read and overlap a child probe.
                if (events.generation_done) next_state.generation_inflight = 1'b0;
                if (accepts.quiet || (accepts.move_cmd && issue.move_cmd == MOVE_GEN_GENERATE_NOISY)) begin
                    next_state.generation_ply = ctrl.ply;
                    next_state.generation_inflight = 1'b1;
                end
                if (events.node_request) next_state.node_init_pending = 1'b1;
                if (events.node_ready) begin
                    next_state.node_init_pending = 1'b0;
                    next_state.node_init_done = 1'b1;
                end

                // Retire accumulator ownership independently of repetition.
                if (events.update_accepted) next_state.nnue_plan_inflight = 1'b1;
                if (events.update) begin
                    next_state.nnue_state_valid = 1'b1;
                    next_state.nnue_plan_pending = 1'b0;
                    next_state.nnue_plan_inflight = 1'b0;
                end

                // A committed board result replaces the live node in both banks.
                if (events.board) begin
                    if (board.policy.action == BOARD_ENTER || board.policy.action == BOARD_NULL
                            || board.policy.action == BOARD_RESTORE) begin
                        next_state.node = node_control(board.policy.node);
                        next_state.halfmove_clock = board.position.board.halfmove_clock;
                        next_state.nnue_plan_pending = board.policy.refresh;
                        next_state.nnue_plan_inflight = 1'b0;
                        next_state.nnue_state_valid = !board.policy.refresh;
                    end
                    if (board.policy.action == BOARD_VALIDATE || board.policy.action == BOARD_ENTER) begin
                        next_state.repetition_pending = 1'b1;
                        next_state.repetition_done = 1'b0;
                        next_state.repetition_draw = 1'b0;
                    end
                    case (board.policy.action)
                        BOARD_ENTER, BOARD_NULL: begin
                            next_state.ply = ctrl.ply + PlyIndex'(1);
                            next_state.repetition_seen_before = 1'b0;
                            next_state.node_init_pending = 1'b0;
                            next_state.node_init_done = 1'b0;
                            next_state.eval_is_stand_pat = 1'b0;
                            next_state.eval_is_rfp = 1'b0;
                            next_state.eval_is_futility = 1'b0;
                            next_state.futility_eval_pending = 1'b0;
                            next_state.pvs_research = 1'b0;
                        end
                        BOARD_RESTORE: begin
                            next_state.ply = ctrl.ply - PlyIndex'(1);
                            next_state.return_was_null = ctrl.node.entered_by_null;
                            next_state.node_init_done = board.policy.node.move_order_state != MOVE_ORDER_DIRECT
                                || board.policy.node.null_attempted;
                        end
                        BOARD_REPLAY: begin
                            next_state.tt_validation_pending = 1'b0;
                            next_state.node.move_order_state = MOVE_ORDER_DIRECT;
                        end
                        BOARD_IGNORE: next_state.tt_validation_pending = 1'b0;
                        BOARD_DRAW_PROOF: next_state.node.has_legal = 1'b1;
                        BOARD_FUTILITY_EVAL: next_state.futility_eval_pending = 1'b1;
                        default: begin end
                    endcase
                end

                // Advance move ordering only when a bucket is exhausted.
                if (events.direct) begin
                    next_state.node.move_order_state = MOVE_ORDER_GENERATE_NOISY;
                    if (command.direct_valid) next_state.node.tt_move = command.direct_move;
                    else next_state.tt_validation_pending = 1'b0;
                end
                if (events.pop) begin
                    if (!pop.found) begin
                        case (ctrl.node.move_order_state)
                            MOVE_ORDER_GOOD_NOISY: next_state.node.move_order_state =
                                qsearch && !ctrl.node.in_check ? MOVE_ORDER_DONE : MOVE_ORDER_GENERATE_QUIET;
                            MOVE_ORDER_QUIET: next_state.node.move_order_state = MOVE_ORDER_BAD_NOISY;
                            MOVE_ORDER_BAD_NOISY: next_state.node.move_order_state = MOVE_ORDER_LOW_QUIET;
                            default: next_state.node.move_order_state = MOVE_ORDER_DONE;
                        endcase
                    end
                end

                // Apply evaluation and TT policy alongside the score writeback.
                if (events.eval) begin
                    next_state.nnue_state_valid = 1'b1;
                    next_state.eval_is_stand_pat = 1'b0;
                    next_state.eval_is_rfp = 1'b0;
                    next_state.eval_is_futility = 1'b0;
                    next_state.futility_eval_pending = 1'b0;
                    if (ctrl.eval_is_stand_pat) next_state.node.stand_pat_done = 1'b1;
                    if (ctrl.eval_is_rfp) next_state.node.rfp_checked = 1'b1;
                    if (evaluation.policy.raises) next_state.node.unit_window = evaluation.policy.unit_window;
                end
                if (accepts.consume_tt) begin
                    next_state.tt_validation_passed = 1'b0;
                    if (retained_tt.hit) begin
                        next_state.node.tt_move = retained_tt.best_move;
                        next_state.node.has_tt_move = !is_null_move(retained_tt.best_move);
                    end
                    if (issue.tt_policy.raises) next_state.node.unit_window = issue.tt_policy.unit_window;
                    if (!issue.tt_policy.cutoff && issue.tt_policy.validate) next_state.tt_validation_pending = 1'b1;
                end

                // A re-search defers the final fold of this child.
                if (accepts.fold) begin
                    next_state.return_was_null = 1'b0;
                    if (!ctrl.return_was_null) begin
                        if (fold.research) next_state.pvs_research = 1'b1;
                        else begin
                            next_state.node.has_legal = 1'b1;
                            if (fold.raises) next_state.node.unit_window = fold.unit_window;
                        end
                    end
                end

                // Admission takes priority over completion on a forwarded request.
                if (accepts.lookup) begin
                    next_state.node.rfp_eligible = issue.rfp_eligible;
                    next_state.node.null_eligible = issue.null_eligible;
                    next_state.tt_history_required = issue.history_required;
                    next_state.node.tt_checked = 1'b1;
                end
                if (accepts.evaluate) begin
                    next_state.eval_is_stand_pat = qsearch && !ctrl.node.stand_pat_done;
                    next_state.eval_is_rfp = accepts.rfp;
                    next_state.eval_is_futility = ctrl.futility_eval_pending;
                end
                if (accepts.move_cmd) begin
                    next_state.node.rfp_checked = 1'b1;
                    if (issue.move_cmd == MOVE_GEN_GENERATE_NOISY) begin
                        next_state.node_init_done = 1'b1;
                        next_state.node.move_order_state = MOVE_ORDER_GOOD_NOISY;
                    end else if (!ctrl.node.has_tt_move) begin
                        next_state.node.tt_move = issue.suppress_move;
                        next_state.node.has_tt_move = 1'b1;
                    end
                end
                if (accepts.pop) next_state.node.rfp_checked = 1'b1;
                if (accepts.quiet) begin
                    next_state.node.move_order_state = MOVE_ORDER_QUIET;
                    next_state.node.rfp_checked = 1'b1;
                end
                if (accepts.board && issue.null_move) next_state.node.null_attempted = 1'b1;
            end

            // Discard ownership on interruption without repairing the old position.
            if (events.finish) begin
                next_state.repetition_pending = 1'b0;
                next_state.repetition_done = 1'b0;
                next_state.repetition_draw = 1'b0;
                next_state.repetition_seen_before = 1'b0;
                next_state.tt_validation_pending = 1'b0;
                next_state.tt_validation_passed = 1'b0;
                next_state.tt_validation_forced = 1'b0;
                next_state.return_was_null = 1'b0;
                next_state.pvs_research = 1'b0;
                next_state.nnue_plan_pending = 1'b0;
                next_state.nnue_plan_inflight = 1'b0;
                next_state.nnue_state_valid = 1'b0;
            end
        end
        if (!events.running) begin
            next_state.generation_inflight = 1'b0;
            next_state.generation_ply = '0;
        end
    end
endmodule : search_thread_next_state
