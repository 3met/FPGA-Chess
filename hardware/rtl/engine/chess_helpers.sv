// By Emet Behrendt

// Shared operations on chess positions, moves and scores.
package chess_helpers;

    import chess_defs::*;

    // Return the rank for a square.
    function automatic BoardRank get_rank(input Position pos);
        return BoardRank'(pos[5:3]);
    endfunction

    // Return the file for a square.
    function automatic BoardFile get_file(input Position pos);
        return BoardFile'(pos[2:0]);
    endfunction

    // Return the square at a rank and file.
    function automatic Position get_position(input BoardRank rank, input BoardFile file);
        return Position'({rank, file});
    endfunction

    // Mirror a square between the White and Black sides of the board.
    function automatic Position mirror_position(Position in);
        return Position'({~get_rank(in), get_file(in)});
    endfunction

    // Returns the incrementally maintained king square for one color.
    function automatic Position king_position(input FullBoard board, input Color color);
        return Position'(board.king_positions[color]);
    endfunction

    // Return whether a direction is cardinal.
    function automatic logic is_cardinal_direction(Direction dir);
        return (dir==NORTH || dir==SOUTH || dir==EAST || dir==WEST);
    endfunction : is_cardinal_direction

    // Return whether a direction is diagonal.
    function automatic logic is_diagonal_direction(Direction dir);
        return (dir==NORTH_EAST || dir==SOUTH_EAST || dir==NORTH_WEST || dir==SOUTH_WEST);
    endfunction : is_diagonal_direction

    // Shift a square in a direction by a distance.
    function automatic Position shift_position(Position pos, Direction dir, logic [2:0] distance);
        logic [6:0] shifted_pos;

        // Squares intentionally wrap modulo 64 here; is_shift_on_board validates
        // the direction-specific rank and file movement separately. Widen the
        // addition before truncating so synthesis does not report the intended
        // wraparound as a constant overflow.
        shifted_pos = {1'b0, pos} + {1'b0, DIST_SHIFT[dir][distance]};
        return Position'(shifted_pos[5:0]);
    endfunction : shift_position

    // Return whether shifting a square by the requested direction and distance
    // remains on the board.
    function automatic bit is_shift_on_board(Position pos, Direction dir, logic [2:0] distance);
        automatic Position new_pos = shift_position(pos, dir, distance);
        automatic BoardRank old_rank = get_rank(pos);
        automatic BoardFile old_file = get_file(pos);
        automatic BoardRank new_rank = get_rank(new_pos);
        automatic BoardFile new_file = get_file(new_pos);

        if (distance == 0) return 1'b1;

        // Direction encodings select disjoint direction groups.
        unique case (dir)
            NORTH, NORTH_EAST, NORTH_WEST: if (new_rank <= old_rank) return 1'b0;
            SOUTH, SOUTH_EAST, SOUTH_WEST: if (new_rank >= old_rank) return 1'b0;
            default: ;
        endcase

        // Direction encodings select disjoint direction groups.
        unique case (dir)
            WEST, SOUTH_WEST, NORTH_WEST:  if (new_file >= old_file) return 1'b0;
            EAST, SOUTH_EAST, NORTH_EAST:  if (new_file <= old_file) return 1'b0;
            default: ;
        endcase

        return 1'b1;
    endfunction : is_shift_on_board

    // Shift a square by a knight move.
    function automatic Position shift_knight_position(Position pos, KnightDirection dir);
        logic [6:0] shifted_pos;

        shifted_pos = {1'b0, pos} + {1'b0, KNIGHT_SHIFT[dir]};
        return Position'(shifted_pos[5:0]);
    endfunction : shift_knight_position

    // Return whether a knight move remains on the board.
    function automatic bit is_knight_shift_on_board(Position pos, KnightDirection dir);
        // Direction encodings select disjoint direction groups.
        unique case (dir)
            NNE: return (is_shift_on_board(pos, NORTH, 2) && is_shift_on_board(pos, EAST, 1));
            NEE: return (is_shift_on_board(pos, NORTH, 1) && is_shift_on_board(pos, EAST, 2));
            SEE: return (is_shift_on_board(pos, SOUTH, 1) && is_shift_on_board(pos, EAST, 2));
            SSE: return (is_shift_on_board(pos, SOUTH, 2) && is_shift_on_board(pos, EAST, 1));
            SSW: return (is_shift_on_board(pos, SOUTH, 2) && is_shift_on_board(pos, WEST, 1));
            SWW: return (is_shift_on_board(pos, SOUTH, 1) && is_shift_on_board(pos, WEST, 2));
            NWW: return (is_shift_on_board(pos, NORTH, 1) && is_shift_on_board(pos, WEST, 2));
            NNW: return (is_shift_on_board(pos, NORTH, 2) && is_shift_on_board(pos, WEST, 1));
            default: return 1'bx;
        endcase
    endfunction : is_knight_shift_on_board

    // Return whether a sliding piece attacks along the supplied ray direction.
    function automatic logic is_line_attacker(input PieceType piece, input Direction dir);
        return piece == QUEEN
            || (piece == ROOK && is_cardinal_direction(dir))
            || (piece == BISHOP && is_diagonal_direction(dir));
    endfunction : is_line_attacker

    // Return whether a piece is a real piece (not NULL_PIECE or SPARE_PIECE)
    function automatic logic valid_piece_type(input PieceType piece);
        return piece != NULL_PIECE && piece != SPARE_PIECE;
    endfunction

    // Null moves ignore the promotion field.
    function automatic logic is_null_move(input Move move);
        return move.from_pos == Position'(0) && move.to_pos == Position'(0);
    endfunction : is_null_move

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

    // Concatenation avoids arithmetic in every hash lane. Empty and spare
    // piece encodings never enable a hash lane.
    function automatic ZobristFeature zobrist_tile_feature(input Tile tile, input Position pos);
        if (~valid_piece_type(tile.piece_type)) begin
            return ZobristFeature'('x);
        end

        return ZobristFeature'({tile, pos});
    endfunction : zobrist_tile_feature

    // Window arithmetic saturates at infinity rather than emitting the unused minimum code.
    function automatic EvalScore score_successor(input EvalScore score);
        return score >= MAX_EVAL_SCORE ? MAX_EVAL_SCORE : score + EvalScore'(1);
    endfunction

    // Return whether one color attacks a square on an unmodified board.
    function automatic logic square_attacked(
        input FullBoard board,
        input Position square,
        input Color attacker_color
    );
        automatic Position test_pos;
        automatic Tile test_tile;

        if (attacker_color == WHITE) begin
            if (is_shift_on_board(square, SOUTH_WEST, 3'd1)
                    && board.tiles[shift_position(square, SOUTH_WEST, 3'd1)] == WHITE_PAWN) return 1'b1;
            if (is_shift_on_board(square, SOUTH_EAST, 3'd1)
                    && board.tiles[shift_position(square, SOUTH_EAST, 3'd1)] == WHITE_PAWN) return 1'b1;
        end else begin
            if (is_shift_on_board(square, NORTH_WEST, 3'd1)
                    && board.tiles[shift_position(square, NORTH_WEST, 3'd1)] == BLACK_PAWN) return 1'b1;
            if (is_shift_on_board(square, NORTH_EAST, 3'd1)
                    && board.tiles[shift_position(square, NORTH_EAST, 3'd1)] == BLACK_PAWN) return 1'b1;
        end

        for (int knight_dir = 0; knight_dir < 8; knight_dir++) begin
            if (is_knight_shift_on_board(square, KnightDirection'(knight_dir))) begin
                test_pos = shift_knight_position(square, KnightDirection'(knight_dir));
                if (board.tiles[test_pos] == Tile'({attacker_color, KNIGHT})) return 1'b1;
            end
        end

        for (int dir_idx = 0; dir_idx < 8; dir_idx++) begin
            automatic Direction dir = Direction'(dir_idx);
            for (int distance = 1; distance < 8; distance++) begin
                if (is_shift_on_board(square, dir, distance[2:0])) begin
                    test_pos = shift_position(square, dir, distance[2:0]);
                    test_tile = board.tiles[test_pos];
                    if (test_tile.piece_type != NULL_PIECE) begin
                        if (test_tile.piece_color == attacker_color) begin
                            if (distance == 1 && test_tile.piece_type == KING) return 1'b1;
                            if (is_line_attacker(test_tile.piece_type, dir)) return 1'b1;
                        end
                        break;
                    end
                end
            end
        end

        return 1'b0;
    endfunction : square_attacked

    // Use fixed squares for each standard castling path to avoid dynamic tile muxes.
    // Check the king on e1, f1 and g1 with the corresponding occupancy.
    function automatic logic white_kingside_castle_pseudo_legal(input FullBoard board);
        automatic FullBoard transit_board = board;
        automatic FullBoard final_board = board;
        if (board.turn != WHITE || !board.castling_rights.white_kingside
                || board.tiles[5].piece_type != NULL_PIECE
                || board.tiles[6].piece_type != NULL_PIECE) return 1'b0;
        transit_board.tiles[4] = EMPTY_TILE;
        transit_board.tiles[5] = WHITE_KING;
        final_board.tiles[4] = EMPTY_TILE;
        final_board.tiles[7] = EMPTY_TILE;
        final_board.tiles[6] = WHITE_KING;
        final_board.tiles[5] = WHITE_ROOK;
        return !square_attacked(board, Position'(4), BLACK)
            && !square_attacked(transit_board, Position'(5), BLACK)
            && !square_attacked(final_board, Position'(6), BLACK);
    endfunction

    // Check the king on e1, d1 and c1 with the corresponding occupancy.
    function automatic logic white_queenside_castle_pseudo_legal(input FullBoard board);
        automatic FullBoard transit_board = board;
        automatic FullBoard final_board = board;
        if (board.turn != WHITE || !board.castling_rights.white_queenside
                || board.tiles[1].piece_type != NULL_PIECE
                || board.tiles[2].piece_type != NULL_PIECE
                || board.tiles[3].piece_type != NULL_PIECE) return 1'b0;
        transit_board.tiles[4] = EMPTY_TILE;
        transit_board.tiles[3] = WHITE_KING;
        final_board.tiles[4] = EMPTY_TILE;
        final_board.tiles[0] = EMPTY_TILE;
        final_board.tiles[2] = WHITE_KING;
        final_board.tiles[3] = WHITE_ROOK;
        return !square_attacked(board, Position'(4), BLACK)
            && !square_attacked(transit_board, Position'(3), BLACK)
            && !square_attacked(final_board, Position'(2), BLACK);
    endfunction

    // Check the king on e8, f8 and g8 with the corresponding occupancy.
    function automatic logic black_kingside_castle_pseudo_legal(input FullBoard board);
        automatic FullBoard transit_board = board;
        automatic FullBoard final_board = board;
        if (board.turn != BLACK || !board.castling_rights.black_kingside
                || board.tiles[61].piece_type != NULL_PIECE
                || board.tiles[62].piece_type != NULL_PIECE) return 1'b0;
        transit_board.tiles[60] = EMPTY_TILE;
        transit_board.tiles[61] = BLACK_KING;
        final_board.tiles[60] = EMPTY_TILE;
        final_board.tiles[63] = EMPTY_TILE;
        final_board.tiles[62] = BLACK_KING;
        final_board.tiles[61] = BLACK_ROOK;
        return !square_attacked(board, Position'(60), WHITE)
            && !square_attacked(transit_board, Position'(61), WHITE)
            && !square_attacked(final_board, Position'(62), WHITE);
    endfunction

    // Check the king on e8, d8 and c8 with the corresponding occupancy.
    function automatic logic black_queenside_castle_pseudo_legal(input FullBoard board);
        automatic FullBoard transit_board = board;
        automatic FullBoard final_board = board;
        if (board.turn != BLACK || !board.castling_rights.black_queenside
                || board.tiles[57].piece_type != NULL_PIECE
                || board.tiles[58].piece_type != NULL_PIECE
                || board.tiles[59].piece_type != NULL_PIECE) return 1'b0;
        transit_board.tiles[60] = EMPTY_TILE;
        transit_board.tiles[59] = BLACK_KING;
        final_board.tiles[60] = EMPTY_TILE;
        final_board.tiles[56] = EMPTY_TILE;
        final_board.tiles[58] = BLACK_KING;
        final_board.tiles[59] = BLACK_ROOK;
        return !square_attacked(board, Position'(60), WHITE)
            && !square_attacked(transit_board, Position'(59), WHITE)
            && !square_attacked(final_board, Position'(58), WHITE);
    endfunction

    // Share the castling rules between quiet generation and ordering move validation.
    function automatic logic castle_pseudo_legal(input FullBoard board, input Move move);
        // The four standard castling square pairs are distinct.
        unique case ({move.from_pos, move.to_pos})
            {Position'(4), Position'(6)}: return white_kingside_castle_pseudo_legal(board);
            {Position'(4), Position'(2)}: return white_queenside_castle_pseudo_legal(board);
            {Position'(60), Position'(62)}: return black_kingside_castle_pseudo_legal(board);
            {Position'(60), Position'(58)}: return black_queenside_castle_pseudo_legal(board);
            default: return 1'b0;
        endcase
    endfunction

    // Return whether the side to move has a pawn adjacent to an en-passant
    // target. King safety is intentionally left to normal move validation.
    function automatic logic has_ep_capturer(
        input FullBoard board,
        input Color turn,
        input BoardFile ep_file
    );
        automatic BoardRank pawn_rank = turn == WHITE ? BoardRank'(4) : BoardRank'(3);
        automatic Tile pawn = Tile'({turn, PAWN});

        return (ep_file != BoardFile'(0)
                && board.tiles[get_position(pawn_rank, ep_file - BoardFile'(1))] == pawn)
            || (ep_file != BoardFile'(7)
                && board.tiles[get_position(pawn_rank, ep_file + BoardFile'(1))] == pawn);
    endfunction : has_ep_capturer

    // Return the FEN character for a tile.
    function automatic string piece_to_char(Tile t);
        // Each color/piece encoding selects one character.
        unique case (t)
            WHITE_PAWN:   return "P";
            WHITE_KNIGHT: return "N";
            WHITE_BISHOP: return "B";
            WHITE_ROOK:   return "R";
            WHITE_QUEEN:  return "Q";
            WHITE_KING:   return "K";
            BLACK_PAWN:   return "p";
            BLACK_KNIGHT: return "n";
            BLACK_BISHOP: return "b";
            BLACK_ROOK:   return "r";
            BLACK_QUEEN:  return "q";
            BLACK_KING:   return "k";
            default: return "X";
        endcase
    endfunction

    // Return the FEN fields represented by the board state.
    function automatic string to_fen(FullBoard b);
        string str = "";
        int empty_cnt = 0;

        // Append piece placement.
        for (int row=0; row<8; row++) begin
            for (int col=0; col<8; col++) begin
                // FEN lists ranks from eight to one, with files ascending.
                int sq = 8 * (7 - row) + col;
                if (b.tiles[sq].piece_type == NULL_PIECE) begin
                    empty_cnt += 1;
                end else begin
                    if (empty_cnt > 0) begin
                        str = {str, $sformatf("%0d", empty_cnt)};
                        empty_cnt = 0;
                    end
                    str = {str, piece_to_char(b.tiles[sq])};
                end
            end

            if (empty_cnt > 0) begin
                str = {str, $sformatf("%0d", empty_cnt)};
                empty_cnt = 0;
            end

            if (row < 7) str = {str, "/"};
        end

        // Append side to move.
        if (b.turn == WHITE) str = {str, " w"};
        else                 str = {str, " b"};

        // Append castling rights.
        if (b.castling_rights == CastlingRights'(4'b0000)) begin
            str = {str, " -"};
        end else begin
            str = {str, " "};
            if (b.castling_rights.white_kingside)  str = {str, "K"};
            if (b.castling_rights.white_queenside) str = {str, "Q"};
            if (b.castling_rights.black_kingside)  str = {str, "k"};
            if (b.castling_rights.black_queenside) str = {str, "q"};
        end

        // Append en passant state.
        if (b.has_ep && has_ep_capturer(b, b.turn, b.ep_file)) begin
            if (b.turn == WHITE) str = {str, " ", byte'("a") + b.ep_file, "6"};
            else                 str = {str, " ", byte'("a") + b.ep_file, "3"};
        end else begin
            str = {str, " -"};
        end

        // Append the halfmove clock.
        str = {str, " ", $sformatf("%0d", b.halfmove_clock)};

        return str;
    endfunction

endpackage : chess_helpers
