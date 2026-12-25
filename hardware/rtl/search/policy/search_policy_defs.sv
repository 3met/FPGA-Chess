// Stateless helpers with explicit operands.
package search_policy_defs;
    import chess_defs::*;
    import chess_helpers::*;
    import board_update_pipeline_defs::*;
    import engine_defs::*;
    import search_defs::*;
    import move_generator_defs::*;
    import nnue_defs::*;
    import tt_defs::*;

    function automatic logic is_null_move(input Move move);
        return move.from_pos == Position'(0) && move.to_pos == Position'(0);
    endfunction : is_null_move

    // A synthetic pass cannot establish a mate-valued cutoff bound.
    function automatic logic null_beta_eligible(input EvalScore beta);
        return beta > -MATE_THRESHOLD && beta < MATE_THRESHOLD;
    endfunction : null_beta_eligible

    function automatic logic is_setup_op(input BoardOp op);
        return op == BOARD_SET_TILE_OP
            || op == BOARD_SET_TURN_OP
            || op == BOARD_SET_CASTLING_RIGHTS_OP
            || op == BOARD_SET_EN_PASSANT_OP
            || op == BOARD_SET_HALFMOVE_CLOCK_OP;
    endfunction : is_setup_op

    function automatic logic committed_move_is_irreversible(
        input FullBoard before_board,
        input FullBoard after_board,
        input Move move
    );
        automatic Tile moving_tile;
        automatic Tile destination_tile;

        moving_tile = before_board.tiles[move.from_pos];
        destination_tile = before_board.tiles[move.to_pos];
        return moving_tile.piece_type == PAWN
            || destination_tile.piece_type != NULL_PIECE
            || before_board.castling_rights != after_board.castling_rights;
    endfunction : committed_move_is_irreversible

    function automatic EvalScore terminal_no_move_score(input logic in_check, input PlyIndex ply);
        if (in_check) begin
            // Root checkmate has no played ply; report the closest losing mate.
            return ply == PlyIndex'(0) ? -MATE_SCORE
                : EvalScore'($signed({1'b0, ply}) - 1 - MATE_SCORE);
        end
        return DRAW_EVAL_SCORE;
    endfunction : terminal_no_move_score

    function automatic Tile initial_tile(input int pos);
        // Initial-position square groups are disjoint; default supplies empty squares.
        unique case (pos)
            0: return WHITE_ROOK;
            1: return WHITE_KNIGHT;
            2: return WHITE_BISHOP;
            3: return WHITE_QUEEN;
            4: return WHITE_KING;
            5: return WHITE_BISHOP;
            6: return WHITE_KNIGHT;
            7: return WHITE_ROOK;
            8, 9, 10, 11, 12, 13, 14, 15: return WHITE_PAWN;
            48, 49, 50, 51, 52, 53, 54, 55: return BLACK_PAWN;
            56: return BLACK_ROOK;
            57: return BLACK_KNIGHT;
            58: return BLACK_BISHOP;
            59: return BLACK_QUEEN;
            60: return BLACK_KING;
            61: return BLACK_BISHOP;
            62: return BLACK_KNIGHT;
            63: return BLACK_ROOK;
            default: return EMPTY_TILE;
        endcase
    endfunction : initial_tile

    function automatic logic [3:0] initial_tile_bits(input int pos);
        automatic Tile tile;

        tile = initial_tile(pos);
        if (tile.piece_type == NULL_PIECE) begin
            return 4'h0;
        end
        return tile;
    endfunction : initial_tile_bits

    function automatic EngineControllerRequest new_game_setup_request(input logic [6:0] idx);
        automatic EngineControllerRequest setup_req;

        setup_req = EngineControllerRequest'('0);
        setup_req.operation = ENGINE_CTRL_BOARD_UPDATE;
        setup_req.board_op = BOARD_IDLE_OP;
        // Tile indices and the three explicit metadata indices are disjoint.
        unique case (1'b1)
            (idx < 7'd64): begin
                setup_req.board_op = BOARD_SET_TILE_OP;
                setup_req.move.to_pos = Position'(idx[5:0]);
                setup_req.board_wr_data = {3'b000, initial_tile_bits(int'(idx))};
            end
            (idx == 7'd64): begin
                setup_req.board_op = BOARD_SET_CASTLING_RIGHTS_OP;
                setup_req.board_wr_data = 7'b000_1111;
            end
            (idx == 7'd65): begin
                setup_req.board_op = BOARD_SET_TURN_OP;
                setup_req.board_wr_data = 7'd0;
            end
            (idx == 7'd66): begin
                setup_req.board_op = BOARD_SET_EN_PASSANT_OP;
                setup_req.board_wr_data = 7'd0;
            end
            default: begin
                setup_req.board_op = BOARD_SET_HALFMOVE_CLOCK_OP;
                setup_req.board_wr_data = 7'd0;
            end
        endcase
        return setup_req;
    endfunction : new_game_setup_request

    function automatic PstEvalScore pov_eval(input FullBoard board, input PstEvalScore white_relative_eval);
        return (board.turn == WHITE) ? white_relative_eval : -white_relative_eval;
    endfunction : pov_eval

    function automatic EvalScore add_nnue_correction(
        input PstEvalScore material_pst,
        input NnueCorrection correction
    );
        // One carry bit preserves cancellation before finite-score saturation.
        localparam int SUM_BITS = 1 + (($bits(PstEvalScore) > $bits(NnueCorrection))
            ? $bits(PstEvalScore) : $bits(NnueCorrection));
        automatic logic signed [SUM_BITS-1:0] total =
            SUM_BITS'(material_pst) + SUM_BITS'(correction);
        if (total > SUM_BITS'(MAX_NON_MATE_EVAL_SCORE))
            return MAX_NON_MATE_EVAL_SCORE;
        if (total < SUM_BITS'(-MAX_NON_MATE_EVAL_SCORE))
            return -MAX_NON_MATE_EVAL_SCORE;
        return EvalScore'(total);
    endfunction : add_nnue_correction

    function automatic logic move_state_uses_pop(input MoveOrderState move_state);
        return move_state == MOVE_ORDER_GOOD_NOISY
            || move_state == MOVE_ORDER_QUIET
            || move_state == MOVE_ORDER_BAD_NOISY
            || move_state == MOVE_ORDER_LOW_QUIET;
    endfunction : move_state_uses_pop

    // A legal pawn promotion starts on one of the two penultimate ranks.
    // Select only their pawn flags instead of muxing an arbitrary board tile.
    function automatic logic is_promotion_move(input FullBoard board, input Move move);
        automatic logic [15:0] promotion_pawns;
        for (int file_index = 0; file_index < 8; file_index++) begin
            promotion_pawns[file_index] = board.tiles[8 + file_index].piece_type == PAWN;
            promotion_pawns[8 + file_index] = board.tiles[48 + file_index].piece_type == PAWN;
        end
        return ((move.from_pos[5:3] == BoardRank'(1) && move.to_pos[5:3] == BoardRank'(0))
                || (move.from_pos[5:3] == BoardRank'(6) && move.to_pos[5:3] == BoardRank'(7)))
            && promotion_pawns[{move.from_pos[5], move.from_pos[2:0]}];
    endfunction : is_promotion_move

    // History applies only to ordinary non-captures and castling. Promotions
    // and the empty-destination pawn diagonal used by en passant are noisy.
    function automatic logic is_quiet_move(input FullBoard board, input Move move);
        automatic Tile source_tile;
        automatic Tile destination_tile;
        automatic logic pawn_promotion;
        automatic logic pawn_diagonal;

        source_tile = board.tiles[move.from_pos];
        destination_tile = board.tiles[move.to_pos];
        pawn_promotion = is_promotion_move(board, move);
        pawn_diagonal = source_tile.piece_type == PAWN
            && move.from_pos[2:0] != move.to_pos[2:0];
        return destination_tile.piece_type == NULL_PIECE && !pawn_promotion && !pawn_diagonal;
    endfunction : is_quiet_move

    // Every newly entered node starts from the same empty search record.
    function automatic SearchStackEntry empty_search_stack_entry();
        automatic SearchStackEntry entry;
        entry.move = NULL_MOVE;
        entry.best_move = NULL_MOVE;
        entry.best_score = -MAX_EVAL_SCORE;
        entry.static_eval = EvalScore'(0);
        entry.initial_alpha = -MAX_EVAL_SCORE;
        entry.alpha = -MAX_EVAL_SCORE;
        entry.beta = MAX_EVAL_SCORE;
        entry.tt_move = NULL_MOVE;
        entry.repetition_start = PlyIndex'(0);
        entry.remaining_depth = SearchDepth'(0);
        entry.legal_move_count = 8'd0;
        entry.move_order_state = MOVE_ORDER_DIRECT;
        entry.direct_attempted = 1'b0;
        entry.has_legal = 1'b0;
        entry.tt_checked = 1'b0;
        entry.has_tt_move = 1'b0;
        entry.stand_pat_done = 1'b0;
        entry.static_eval_valid = 1'b0;
        entry.node_in_check = 1'b0;
        entry.scout_search = 1'b0;
        entry.zero_window_node = 1'b0;
        entry.unit_window = 1'b0;
        entry.count_move_on_return = 1'b0;
        entry.null_attempted = 1'b0;
        entry.entered_by_null = 1'b0;
        entry.rfp_checked = 1'b0;
        entry.rfp_eligible = 1'b0;
        entry.null_eligible = 1'b0;
        entry.nnue_undo = '0;
        entry.failed_quiet0 = 12'd0;
        entry.failed_quiet1 = 12'd0;
        entry.failed_quiet2 = 12'd0;
        entry.failed_quiet_count = 2'd0;
        return entry;
    endfunction : empty_search_stack_entry

    function automatic logic search_needs_research(
        input logic was_scout,
        input logic was_reduced,
        input EvalScore score,
        input EvalScore alpha,
        input EvalScore beta
    );
        // Every alpha-raising reduced scout is verified at full depth, including
        // apparent beta cutoffs. Ordinary PVS scouts retain cutoff behavior.
        return was_scout && score > alpha && (score < beta || was_reduced);
    endfunction : search_needs_research

    function automatic TTBoundType tt_bound_for_score(
        input EvalScore score,
        input EvalScore original_alpha,
        input EvalScore beta
    );
        if (score <= original_alpha) begin
            return TT_BOUND_UPPER;
        end
        if (score >= beta) begin
            return TT_BOUND_LOWER;
        end
        return TT_BOUND_EXACT;
    endfunction : tt_bound_for_score

    // A stopped first iteration may return any resolved legal move. Later
    // iterations may publish only exact root candidates; losing-mate bounds and
    // weakened completed mates roll back to the preceding iteration.
    function automatic logic partial_root_result_eligible(
        input SearchDepth completed_depth,
        input EvalScore completed_score,
        input logic has_completed_move,
        input logic best_exact,
        input Move best_move,
        input EvalScore best_score
    );
        if (!has_completed_move || is_null_move(best_move))
            return 1'b0;
        if (completed_depth == SearchDepth'(0))
            return 1'b1;
        if (!best_exact || best_score <= -MATE_THRESHOLD)
            return 1'b0;
        if (completed_score >= MATE_THRESHOLD)
            return best_score >= completed_score;
        if (completed_score <= -MATE_THRESHOLD)
            return best_score >= MATE_THRESHOLD;
        return 1'b1;
    endfunction : partial_root_result_eligible

    // Classify active operations before snapshotting a canceled search result.
    function automatic logic is_search_operation(input EngineControllerOp operation);
        return operation == ENGINE_CTRL_SEARCH_DEPTH
            || operation == ENGINE_CTRL_SEARCH_FIXED_TIME
            || operation == ENGINE_CTRL_SEARCH_ON_CLOCK
            || operation == ENGINE_CTRL_SEARCH_NODES;
    endfunction : is_search_operation
endpackage : search_policy_defs
