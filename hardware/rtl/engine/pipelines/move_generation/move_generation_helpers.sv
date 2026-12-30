// Stateless move generation operations shared by the two fixed lane classes.
package move_generation_helpers;
    import chess_defs::*;
    import chess_helpers::*;
    import move_generation_defs::*;

    // The fixed table is edge-in; traversing it backwards generates central
    // destinations first so FIFO readers see useful moves as early as possible.
    localparam Position DESTINATION_ORDER[0:63] = '{
        Position'(0),  Position'(7),  Position'(56), Position'(63),
        Position'(1),  Position'(6),  Position'(8),  Position'(15),
        Position'(48), Position'(55), Position'(57), Position'(62),
        Position'(2),  Position'(5),  Position'(9),  Position'(14),
        Position'(16), Position'(23), Position'(40), Position'(47),
        Position'(49), Position'(54), Position'(58), Position'(61),
        Position'(3),  Position'(4),  Position'(10), Position'(13),
        Position'(17), Position'(22), Position'(24), Position'(31),
        Position'(32), Position'(39), Position'(41), Position'(46),
        Position'(50), Position'(53), Position'(59), Position'(60),
        Position'(11), Position'(12), Position'(18), Position'(21),
        Position'(25), Position'(30), Position'(33), Position'(38),
        Position'(42), Position'(45), Position'(51), Position'(52),
        Position'(19), Position'(20), Position'(26), Position'(29),
        Position'(34), Position'(37), Position'(43), Position'(44),
        Position'(27), Position'(28), Position'(35), Position'(36)
    };

    // Select the least significant set bit within one group.
    function automatic logic [2:0] first_set_lane(input logic [7:0] mask);
        for (int lane = 0; lane < 8; lane++)
            if (mask[lane]) return 3'(lane);
        return 3'd0;
    endfunction

    // Encode the fixed destination preference in two balanced eight-entry
    // levels instead of a timing-critical 64-entry priority chain.
    function automatic Position first_destination(input logic [63:0] mask);
        automatic logic [63:0] ordered_mask;
        automatic logic [7:0] group_mask;
        automatic logic [7:0] lane_mask;
        automatic logic [2:0] group_index;
        automatic logic [2:0] lane_index;
        automatic logic [5:0] order_index;
        for (int index = 0; index < 64; index++)
            ordered_mask[index] = mask[DESTINATION_ORDER[63-index]];
        for (int group = 0; group < 8; group++)
            group_mask[group] = |ordered_mask[group*8 +: 8];
        group_index = first_set_lane(group_mask);
        lane_mask = ordered_mask[int'(group_index)*8 +: 8];
        lane_index = first_set_lane(lane_mask);
        order_index = {group_index, lane_index};
        return DESTINATION_ORDER[63-order_index];
    endfunction

    // An empty promotion square is noisy only if a pawn can push onto it.
    function automatic logic promotion_push_available(input FullBoard board, input Position destination);
        automatic Direction backward = board.turn == WHITE ? SOUTH : NORTH;
        return get_rank(destination) == (board.turn == WHITE ? BoardRank'(7) : BoardRank'(0))
            && board.tiles[shift_position(destination, backward, 3'd1)] == Tile'({board.turn, PAWN});
    endfunction

    // Evasions land on a king line except captures of checking knights and
    // en passant. Preserve all knight captures and add EP after filtering;
    // this needs no checker identification or additional generation stage.
    function automatic logic [63:0] generation_destination_mask(
        input MoveGenerationClass move_class,
        input FullBoard board, input logic in_check
    );
        automatic logic [63:0] mask;
        automatic Position king_square = board.king_positions[board.turn];
        automatic BoardRank king_rank = get_rank(king_square);
        automatic BoardFile king_file = get_file(king_square);
        automatic logic [3:0] king_diagonal_sum = {1'b0, king_rank} + {1'b0, king_file};
        automatic logic [3:0] king_diagonal_difference = {1'b0, king_rank} + {1'b0, ~king_file};
        mask = '0;
        for (int pos = 0; pos < 64; pos++) begin
            if (move_class == NOISY_MOVES) begin
                if ((board.tiles[pos].piece_type != NULL_PIECE
                        && board.tiles[pos].piece_color != board.turn)
                        || (board.tiles[pos].piece_type == NULL_PIECE
                            && promotion_push_available(board, Position'(pos))))
                    mask[pos] = 1'b1;
            end else if (move_class == QUIET_MOVES
                    && board.tiles[pos].piece_type == NULL_PIECE) begin
                mask[pos] = 1'b1;
            end
            if (in_check
                    && get_rank(Position'(pos)) != king_rank
                    && get_file(Position'(pos)) != king_file
                    && 4'(pos / 8 + pos % 8) != king_diagonal_sum
                    && 4'(pos / 8 + 7 - pos % 8) != king_diagonal_difference
                    && !(move_class == NOISY_MOVES
                        && board.tiles[pos].piece_type == KNIGHT))
                mask[pos] = 1'b0;
        end
        if (move_class == NOISY_MOVES && board.has_ep) begin
            automatic Position ep_destination = Position'({
                board.turn == WHITE ? BoardRank'(5) : BoardRank'(2), board.ep_file
            });
            mask[ep_destination] = 1'b1;
        end
        return mask;
    endfunction

    // Bound a ray at the nearest board edge in its direction.
    function automatic logic [2:0] ray_max_distance(input Position pos, input Direction dir);
        automatic BoardRank rank = get_rank(pos);
        automatic BoardFile file = get_file(pos);
        // Direction encodings select disjoint direction groups.
        unique case (dir)
            NORTH:      return 3'd7 - rank;
            NORTH_EAST: return ((3'd7 - rank) < (3'd7 - file))
                ? (3'd7 - rank) : (3'd7 - file);
            EAST:       return 3'd7 - file;
            SOUTH_EAST: return (rank < (3'd7 - file)) ? rank : (3'd7 - file);
            SOUTH:      return rank;
            SOUTH_WEST: return (rank < file) ? rank : file;
            WEST:       return file;
            default:    return ((3'd7 - rank) < file) ? (3'd7 - rank) : file;
        endcase
    endfunction

    // One shared nearest-occupant selector is evaluated for the active destination.
    function automatic RayRecord nearest_ray(
        input FullBoard board,
        input Position destination,
        input Direction dir
    );
        automatic RayRecord result;
        automatic Tile candidates[7];
        automatic logic [6:0] occupied;
        result = NULL_RAY;
        for (int index = 0; index < 7; index++) begin
            automatic logic on_ray = 3'(index + 1)
                <= ray_max_distance(destination, dir);
            automatic Position pos = shift_position(destination, dir, 3'(index + 1));
            candidates[index] = board.tiles[pos];
            occupied[index] = on_ray
                && candidates[index].piece_type != NULL_PIECE;
        end
        // Decode the nearest occupied square without carrying the selected tile
        // through seven dependent conditional assignments on long rays.
        // Each ray pattern requires all nearer bits to be zero, so patterns cannot overlap.
        unique casez (occupied)
            7'b??????1: begin result.tile = candidates[0]; result.distance = 3'd0; end
            7'b?????10: begin result.tile = candidates[1]; result.distance = 3'd1; end
            7'b????100: begin result.tile = candidates[2]; result.distance = 3'd2; end
            7'b???1000: begin result.tile = candidates[3]; result.distance = 3'd3; end
            7'b??10000: begin result.tile = candidates[4]; result.distance = 3'd4; end
            7'b?100000: begin result.tile = candidates[5]; result.distance = 3'd5; end
            7'b1000000: begin result.tile = candidates[6]; result.distance = 3'd6; end
            default: begin end
        endcase
        return result;
    endfunction

    // Promotions use their own priority. Captures use SEE and the victim class.
    function automatic MoveBucketIndex noisy_bucket(
        input PieceType victim, input logic see_good,
        input logic promotion, input PromoType promo_piece
    );
        if (promotion) begin
            return promo_piece == PROMO_QUEEN
                ? GOOD_NOISY_HIGH_BUCKET : GOOD_NOISY_LOW_BUCKET;
        end
        if (see_good) begin
            return victim == ROOK || victim == QUEEN ? GOOD_NOISY_HIGH_BUCKET : GOOD_NOISY_LOW_BUCKET;
        end
        return victim == ROOK || victim == QUEEN ? BAD_NOISY_HIGH_BUCKET : BAD_NOISY_LOW_BUCKET;
    endfunction

    // Negative-history quiets follow unfavorable captures; other quiets use three priorities.
    function automatic MoveBucketIndex quiet_bucket(
        input int signed score,
        input int signed threshold_1, threshold_2, threshold_3
    );
        if (score < threshold_1) return QUIET_LOW_BUCKET;
        if (score >= threshold_3) return QUIET_HIGHEST_BUCKET;
        if (score >= threshold_2) return QUIET_HIGH_BUCKET;
        return QUIET_MEDIUM_BUCKET;
    endfunction

    // Move suppression distinguishes promotion choices.
    function automatic logic same_move(input Move left, input Move right);
        return left.from_pos == right.from_pos
            && left.to_pos == right.to_pos
            && left.promo_piece == right.promo_piece;
    endfunction

    // Build the same castle for legality checks and candidate emission.
    function automatic Move castle_move(input Color turn, input logic queenside);
        automatic Move move;
        move.from_pos = turn == WHITE ? Position'(4) : Position'(60);
        move.to_pos = turn == WHITE
            ? (queenside ? Position'(2) : Position'(6))
            : (queenside ? Position'(58) : Position'(62));
        move.promo_piece = PROMO_QUEEN;
        return move;
    endfunction

    // Select the moving side's kingside right before sequencing castles.
    function automatic logic kingside_castle_permitted(input FullBoard board);
        return board.turn == WHITE
            ? board.castling_rights.white_kingside : board.castling_rights.black_kingside;
    endfunction

    // Select the moving side's queenside right before sequencing castles.
    function automatic logic queenside_castle_permitted(input FullBoard board);
        return board.turn == WHITE
            ? board.castling_rights.white_queenside : board.castling_rights.black_queenside;
    endfunction

    // Give ray sources priority over knight sources.
    function automatic logic [3:0] first_source(input logic [15:0] mask);
        // Encode each half independently before selecting the winning half.
        automatic logic high_half = !(|mask[7:0]);
        automatic logic [2:0] low_index = first_set_lane(mask[7:0]);
        automatic logic [2:0] high_index = first_set_lane(mask[15:8]);
        return {high_half, high_half ? high_index : low_index};
    endfunction

    // Build an exact eligibility mask once per destination; the expander
    // can then trust each selected lane without repeating geometry checks.
    function automatic logic potential_ray_source(
        input MoveGenerationClass move_class,
        input FullBoard board,
        input Position destination,
        input Tile destination_tile,
        input Direction dir,
        input RayRecord ray
    );
        automatic Tile source = ray.tile;
        automatic logic destination_occupied =
            destination_tile.piece_type != NULL_PIECE;
        automatic logic promotion_destination =
            get_rank(destination) == BoardRank'(0)
            || get_rank(destination) == BoardRank'(7);
        automatic logic ep_destination = board.has_ep
            && !destination_occupied
            && get_file(destination) == board.ep_file
            && ((board.turn == WHITE && get_rank(destination) == BoardRank'(5))
                || (board.turn == BLACK && get_rank(destination) == BoardRank'(2)));
        automatic logic phase_matches = move_class == NOISY_MOVES
            ? destination_occupied : !destination_occupied;

        if (source.piece_type == NULL_PIECE || source.piece_color != board.turn)
            return 1'b0;
        // Piece type encodings select disjoint movement rules.
        unique case (source.piece_type)
            PAWN: begin
                if (board.turn == WHITE) begin
                    if (move_class == NOISY_MOVES)
                        return (!destination_occupied && promotion_destination
                                && dir == SOUTH && ray.distance == 3'd0)
                            || ((destination_occupied || ep_destination)
                                && (dir == SOUTH_WEST || dir == SOUTH_EAST)
                                && ray.distance == 3'd0);
                    return !promotion_destination && dir == SOUTH
                        && (ray.distance == 3'd0
                            || (ray.distance == 3'd1
                                && get_rank(destination) == BoardRank'(3)));
                end
                if (move_class == NOISY_MOVES)
                    return (!destination_occupied && promotion_destination
                            && dir == NORTH && ray.distance == 3'd0)
                        || ((destination_occupied || ep_destination)
                            && (dir == NORTH_WEST || dir == NORTH_EAST)
                            && ray.distance == 3'd0);
                return !promotion_destination && dir == NORTH
                    && (ray.distance == 3'd0
                        || (ray.distance == 3'd1
                            && get_rank(destination) == BoardRank'(4)));
            end
            BISHOP: return phase_matches && is_diagonal_direction(dir);
            ROOK: return phase_matches && is_cardinal_direction(dir);
            QUEEN: return phase_matches;
            KING: return phase_matches && ray.distance == 3'd0;
            SPARE_PIECE: return 1'bx;
            default: return 1'b0;
        endcase
    endfunction

    // The destination must match the lane even for promotion and en passant squares.
    function automatic logic potential_knight_source(
        input MoveGenerationClass move_class,
        input FullBoard board,
        input Tile destination_tile,
        input Tile source
    );
        return source.piece_type == KNIGHT
            && source.piece_color == board.turn
            && ((move_class == NOISY_MOVES)
                == (destination_tile.piece_type != NULL_PIECE));
    endfunction

endpackage : move_generation_helpers
