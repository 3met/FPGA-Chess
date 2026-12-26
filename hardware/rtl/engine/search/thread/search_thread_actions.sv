// Decode one registered context independently of shared resource availability.
import chess_defs::*;
import engine_types::*;
import chess_helpers::*;
import search_defs::*;
import move_generation_defs::*;
import search_helpers::*;

module search_thread_actions #(
    parameter int THREAD_ID = 0,
    parameter int STACK_DEPTH = engine_config::STACK_DEPTH
) (
    input SearchThreadPhase phase,
    input SearchStackEntry node,
    input PlyIndex ply,
    input HalfmoveClock halfmove_clock,
    input logic in_check,
    input Move completed_best_move,
    input logic board_inflight,
    input logic move_inflight,
    input logic generation_inflight,
    input PlyIndex generation_ply,
    input logic tt_lookup_inflight,
    input logic tt_response_pending,
    input logic tt_validation_pending,
    input logic return_valid,
    input logic futility_eval_pending,
    input logic node_init_done,
    output ThreadActions actions
);
    // Resolve local dependencies in priority order without feedback from grants.
    always_comb begin
        logic ready, fifty_move_draw, entry_ready, null_ready, move_ready, regular_move_ready;

        // Depth-zero requests still need a root move. A checked child must prove
        // it has an evasion before claiming a fifty-move draw.
        ready = phase == SEARCH_PHASE_READY;
        actions.qsearch = ply != 0 && node.remaining_depth == 0;
        fifty_move_draw = ply != 0 && halfmove_clock >= HalfmoveClock'(FIFTY_MOVE_PLIES);
        actions.terminal = ready && ((fifty_move_draw && (!in_check || node.has_legal))
            || node.move_order_state == MOVE_ORDER_DONE);
        actions.terminal_no_move = actions.terminal && node.move_order_state == MOVE_ORDER_DONE
            && !(fifty_move_draw && node.has_legal);

        // Only the primary thread probes at the root. Keep alpha/beta arithmetic
        // off the lookup path and validate a retained TT move before pruning.
        actions.lookup = ready && !actions.terminal && !fifty_move_draw
            && !actions.qsearch && !node.tt_checked && (ply != 0 || THREAD_ID == 0)
            && !tt_lookup_inflight;
        entry_ready = ready && !actions.terminal && !actions.lookup && !tt_validation_pending;
        actions.rfp = entry_ready && node.tt_checked && !node.rfp_checked && node.rfp_eligible;
        null_ready = entry_ready && !generation_inflight && !actions.rfp
            && node.tt_checked && !node.null_attempted && node.unit_window && node.null_eligible;
        actions.evaluate = entry_ready && !fifty_move_draw
            && (actions.rfp || (!null_ready && (futility_eval_pending
                || (actions.qsearch && !node.stand_pat_done) || int'(ply) >= STACK_DEPTH - 1)));

        // Parent generation may overlap child TT and evaluation work. Deeper
        // move storage must wait until the parent has finished allocating moves.
        move_ready = ready && !actions.terminal && !actions.lookup && !null_ready
            && !actions.evaluate && !move_inflight;
        actions.quiet = move_ready && !generation_inflight
            && node.move_order_state == MOVE_ORDER_GENERATE_QUIET;
        regular_move_ready = move_ready && (!generation_inflight || ply == generation_ply)
            && node.move_order_state != MOVE_ORDER_GENERATE_QUIET;
        actions.pop = regular_move_ready && move_state_uses_pop(node.move_order_state);

        // The primary root follows the last completed PV before trying a TT hint.
        // Decode the command kind before arbitration to avoid a comparison after the mux.
        actions.order_move = THREAD_ID == 0 && ply == 0 ? completed_best_move : NULL_MOVE;
        if (node.has_tt_move && is_null_move(actions.order_move))
            actions.order_move = node.tt_move;
        actions.direct = node.move_order_state == MOVE_ORDER_DIRECT && !is_null_move(actions.order_move);
        actions.init_node = !node_init_done && (null_ready || (regular_move_ready && actions.direct));
        actions.null_move = null_ready && !actions.init_node;
        actions.move_cmd = regular_move_ready && !actions.pop && !actions.init_node;

        // Pending continuations remain eligible until the corresponding accept.
        actions.board = !board_inflight && (phase == SEARCH_PHASE_BOARD_WAIT
            || (phase == SEARCH_PHASE_REVERSE_WAIT && !generation_inflight));
        actions.store = phase == SEARCH_PHASE_STORE_PUBLISH;
        actions.fold = phase == SEARCH_PHASE_MOVE_WAIT && return_valid && !move_inflight;
        actions.consume_tt = phase == SEARCH_PHASE_TT_WAIT && tt_response_pending && !tt_lookup_inflight;
    end
endmodule : search_thread_actions
