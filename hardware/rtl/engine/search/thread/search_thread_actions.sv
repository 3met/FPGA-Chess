// Decode one registered context independently of shared resource availability.

import chess_defs::*;
import engine_types::*;
import chess_helpers::*;
import search_defs::*;
import thread_defs::*;
import move_generation_defs::*;
import search_helpers::*;

module search_thread_actions #(
    parameter int THREAD_ID = 0,
    parameter int STACK_DEPTH = engine_config::STACK_DEPTH
) (
    input logic search_running,
    input ThreadSearchState ctrl,
    input Move completed_best_move,
    output ThreadActions actions
);
    // Resolve local dependencies in priority order without feedback from grants.
    always_comb begin
        logic ready, fifty_move_draw, entry_ready, null_ready, move_ready, regular_move_ready;
        logic has_order_move;

        // Reset and canceled threads can be READY before the root is valid.
        ready = search_running && ctrl.state == SEARCH_STATE_READY;

        // Depth-zero requests still need a root move. A checked child must prove
        // it has an evasion before claiming a fifty-move draw.
        actions.qsearch = ctrl.ply != 0 && ctrl.node.remaining_depth == 0;
        fifty_move_draw = ctrl.ply != 0 && ctrl.halfmove_clock >= HalfmoveClock'(FIFTY_MOVE_PLIES);
        actions.terminal = ready && ((fifty_move_draw && (!ctrl.node.in_check || ctrl.node.has_legal))
            || ctrl.node.move_order_state == MOVE_ORDER_DONE);
        actions.terminal_no_move = actions.terminal && ctrl.node.move_order_state == MOVE_ORDER_DONE
            && !(fifty_move_draw && ctrl.node.has_legal);

        // Only the primary thread probes at the root. Keep alpha/beta arithmetic
        // off the lookup path and validate a retained TT move before pruning.
        actions.lookup = ready && !actions.terminal && !fifty_move_draw
            && !actions.qsearch && !ctrl.node.tt_checked && (ctrl.ply != 0 || THREAD_ID == 0);
        entry_ready = ready && !actions.terminal && !actions.lookup && !ctrl.tt_validation_pending;
        actions.rfp = entry_ready && ctrl.node.tt_checked && !ctrl.node.rfp_checked && ctrl.node.rfp_eligible;
        null_ready = entry_ready && !ctrl.generation_inflight && !actions.rfp
            && ctrl.node.tt_checked && !ctrl.node.null_attempted && ctrl.node.unit_window && ctrl.node.null_eligible;
        actions.evaluate = entry_ready && !fifty_move_draw
            && (actions.rfp || (!null_ready && (ctrl.futility_eval_pending
                || (actions.qsearch && !ctrl.node.stand_pat_done) || int'(ctrl.ply) >= STACK_DEPTH - 1)));

        // Parent generation may overlap child TT and evaluation work. Deeper
        // move storage must wait until the parent has finished allocating moves.
        move_ready = ready && !actions.terminal && !actions.lookup && !null_ready
            && !actions.evaluate;
        actions.quiet = move_ready && !ctrl.generation_inflight
            && ctrl.node.move_order_state == MOVE_ORDER_GENERATE_QUIET;
        regular_move_ready = move_ready && (!ctrl.generation_inflight || ctrl.ply == ctrl.generation_ply)
            && ctrl.node.move_order_state != MOVE_ORDER_GENERATE_QUIET;
        actions.pop = regular_move_ready && move_state_uses_pop(ctrl.node.move_order_state);

        // The primary root follows the last completed PV before trying a TT hint.
        actions.order_move = THREAD_ID == 0 && ctrl.ply == 0 ? completed_best_move : NULL_MOVE;
        if (ctrl.node.has_tt_move && is_null_move(actions.order_move))
            actions.order_move = ctrl.node.tt_move;
        has_order_move = ctrl.node.move_order_state == MOVE_ORDER_DIRECT && !is_null_move(actions.order_move);
        actions.init_node = !ctrl.node_init_done && (null_ready || (regular_move_ready && has_order_move));
        actions.null_move = null_ready && !actions.init_node;
        actions.validate = regular_move_ready && has_order_move && !actions.init_node;
        actions.noisy = regular_move_ready && !actions.pop && !has_order_move;

        // Pending continuations remain eligible until the corresponding accept.
        actions.board = ctrl.state == SEARCH_STATE_BOARD_ISSUE
            || (ctrl.state == SEARCH_STATE_REVERSE_WAIT && !ctrl.generation_inflight);
        actions.store = ctrl.state == SEARCH_STATE_STORE_PUBLISH;
        actions.fold = ctrl.state == SEARCH_STATE_FOLD;
        actions.consume_tt = ctrl.state == SEARCH_STATE_TT_CONSUME;
    end
endmodule : search_thread_actions
