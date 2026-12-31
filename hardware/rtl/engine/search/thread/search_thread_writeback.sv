
// Field-level write enables keep wide payloads off the reset and dispatch paths.

import chess_defs::*;
import chess_helpers::*;
import engine_types::*;
import search_defs::*;
import move_generation_defs::*;
import nnue_defs::*;
import thread_defs::*;

module search_thread_writeback (
    input logic clk,
    input logic core_rst_n,
    input ThreadSearchState ctrl,
    input ThreadEvents events,
    input ThreadAccepts accepts,
    input ThreadIssue issue,
    input ThreadPosition root,
    input NodeData root_data,
    input BoardPipelineResult board,
    input MoveValidationResult validation,
    input MoveHead move_head,
    input TTProbeResult probe,
    input RepetitionResult repetition,
    input EvaluationResult evaluation,
    input TerminalResult terminal,
    input logic child_ready,
    input logic child_draw,
    input logic qsearch,
    output ThreadWorkingData data,
    output HistoryUpdate history
);
    // All right-hand sides read the old context, including on a parent restore.
    always @(posedge clk) begin
        if (events.clear) begin
            data.ponder_move <= NULL_MOVE;
            data.nodes <= '0;
            data.pending_move <= NULL_MOVE;
            data.pending_move_bucket <= QUIET_MEDIUM_BUCKET;
            data.return_score <= '0;
            data.nnue_plan.child_ply <= '0;
            data.nnue_plan.capture_valid <= 1'b0;
            data.nnue_plan.real_move <= 1'b0;
            data.nnue_plan.reverse <= 1'b0;
            if (!core_rst_n) data.nnue_cached_reverses <= '0;
            data.return_move <= NULL_MOVE;
            data.return_ponder_move <= NULL_MOVE;
            history.pending <= 1'b0;
        end else begin
            if (events.history_accepted) history.pending <= 1'b0;
            if (events.tt) data.tt_response <= probe.response;
            if (events.repetition && ctrl.tt_validation_pending && repetition.previous_count != 0)
                data.node.direct_attempted <= 1'b0;

            // A fresh iteration rebuilds only the root context.
            if (events.root_start || events.restart) begin
                if (events.root_start) data.nnue_cached_reverses <= '0;
                data.board <= board_data(root.board);
                data.zobrist_key <= root.zobrist_key;
                data.pst_eval <= root.pst_eval;
                data.piece_count <= root.piece_count;
                data.node <= root_data;
                data.ponder_move <= NULL_MOVE;
                data.pending_move <= NULL_MOVE;
                data.pending_move_bucket <= QUIET_MEDIUM_BUCKET;
                data.return_score <= '0;
                data.return_move <= NULL_MOVE;
                data.return_ponder_move <= NULL_MOVE;
            end
            if (events.running) begin
                // A completed reverse invalidates deeper accumulator slots.
                if (events.update) begin
                    if (data.nnue_plan.reverse) data.nnue_cached_reverses <= '0;
                    else if (data.nnue_cached_reverses != NnueSlot'(engine_config::NNUE_CACHE_ENTRIES-1))
                        data.nnue_cached_reverses <= data.nnue_cached_reverses + NnueSlot'(1);
                end
                if (child_ready && child_draw) data.return_score <= DRAW_EVAL_SCORE;
                if (events.terminal) data.return_score <= terminal.score;

                // Speculative candidates replace the position only on commit.
                if (events.board) begin
                    if (board.policy.action == BOARD_ENTER || board.policy.action == BOARD_NULL
                            || board.policy.action == BOARD_RESTORE) begin
                        data.board <= board_data(board.position.board);
                        data.zobrist_key <= board.position.zobrist_key;
                        data.pst_eval <= board.position.pst_eval;
                        data.piece_count <= board.position.piece_count;
                        data.node <= node_data(board.policy.node);
                        data.nnue_plan <= board.policy.plan;
                    end
                    case (board.policy.action)
                        BOARD_ENTER: data.nodes <= data.nodes + NodeCountType'(1);
                        BOARD_RESTORE: begin
                            data.saved_return <= board.return_policy;
                            data.return_move <= data.node.move;
                            data.return_ponder_move <= !is_null_move(data.node.best_move)
                                ? data.node.best_move : ctrl.node.tt_move;
                            if (!board.policy.refresh)
                                data.nnue_cached_reverses <= data.nnue_cached_reverses - NnueSlot'(1);
                        end
                        BOARD_REPLAY: data.node.direct_attempted <= 1'b0;
                        BOARD_PRUNE: if (data.node.legal_move_count != 8'hff)
                            data.node.legal_move_count <= data.node.legal_move_count + 8'd1;
                        default: begin end
                    endcase
                end

                // Retain forwarded candidates. A history proof must leave the move searchable.
                if (events.direct && validation.pseudo_legal) begin
                    data.node.direct_attempted <= !ctrl.tt_validation_pending;
                    data.pending_move <= validation.move;
                    data.pending_move_bucket <= QUIET_MEDIUM_BUCKET;
                end
                if (accepts.pop) begin
                    data.pending_move <= move_head.move;
                    data.pending_move_bucket <= move_head.bucket;
                end

                // The TT consumption owner can differ from the arriving probe owner.
                if (events.eval) begin
                    data.node.static_eval <= evaluation.policy.score;
                    data.node.static_eval_valid <= 1'b1;
                    if (ctrl.eval_is_stand_pat) data.node.best_score <= evaluation.policy.score;
                    if (evaluation.policy.raises) data.node.alpha <= evaluation.policy.score;
                    if (evaluation.policy.cutoff) data.return_score <= evaluation.policy.score;
                end
                if (accepts.consume_tt) begin
                    if (issue.tt_policy.raises) data.node.alpha <= issue.tt_policy.score;
                    if (issue.tt_policy.cutoff) data.return_score <= issue.tt_policy.score;
                    else if (issue.tt_policy.validate) data.pending_move <= data.tt_response.best_move;
                end

                // Fold only verified child results, retaining the root reply with its best move.
                if (accepts.fold) begin
                    if (ctrl.return_was_null) begin
                        if (data.saved_return.cutoff) data.return_score <= data.node.beta;
                    end else if (data.saved_return.research) begin
                        data.pending_move <= data.return_move;
                    end else begin
                        if (data.saved_return.better) begin
                            data.node.best_score <= data.saved_return.score;
                            data.node.best_move <= data.return_move;
                            if (ctrl.ply == 0) data.ponder_move <= data.return_ponder_move;
                        end
                        if (data.saved_return.raises) data.node.alpha <= data.saved_return.score;
                        if (data.saved_return.cutoff) begin
                            if (data.saved_return.quiet && !history.pending) begin
                                history.pending <= 1'b1;
                                history.color <= data.board.turn;
                                history.from_pos <= data.return_move.from_pos;
                                history.to_pos <= data.return_move.to_pos;
                                history.depth <= PlyIndex'(ctrl.node.remaining_depth);
                                history.failed0 <= data.node.failed_quiet0;
                                history.failed1 <= data.node.failed_quiet1;
                                history.failed2 <= data.node.failed_quiet2;
                                history.failed_count <= data.node.failed_quiet_count;
                            end
                            data.return_score <= data.saved_return.score;
                        end else if (!qsearch && data.saved_return.quiet && data.node.failed_quiet_count < 2'd3) begin
                            // Count a quiet failure only after any re-search completes.
                            case (data.node.failed_quiet_count)
                                2'd0: data.node.failed_quiet0 <= {data.return_move.from_pos, data.return_move.to_pos};
                                2'd1: data.node.failed_quiet1 <= {data.return_move.from_pos, data.return_move.to_pos};
                                default: data.node.failed_quiet2 <= {data.return_move.from_pos, data.return_move.to_pos};
                            endcase
                            data.node.failed_quiet_count <= data.node.failed_quiet_count + 2'd1;
                        end
                    end
                end
                if (accepts.terminal && !issue.terminal_no_move) data.return_score <= DRAW_EVAL_SCORE;
            end
            if (events.finish) history.pending <= 1'b0;
        end
    end
endmodule : search_thread_writeback
