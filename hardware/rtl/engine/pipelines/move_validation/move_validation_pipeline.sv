
// Check one supplied ordering move independently of move generation and storage.

import chess_defs::*;
import chess_helpers::*;
import engine_types::*;

module move_validation_pipeline (
    input logic clk,
    input logic rst_n,
    input logic flush,

    input logic req_valid,
    output logic req_ready,
    input ThreadID req_tid,
    input PlyIndex req_ply,
    input FullBoard req_board,
    input Move req_move,

    output logic resp_valid,
    output ThreadID resp_tid,
    output PlyIndex resp_ply,
    output logic resp_pseudo_legal,
    output Move resp_move
);
    logic pending;
    ThreadID tid;
    PlyIndex ply;
    FullBoard board_q;
    Move move_q;
    logic [63:0] occupied;

    // Path checks share the decoded occupancy map and avoid full-tile muxes.
    function automatic logic line_path_clear(
        input logic [63:0] board_occupied,
        input Position from_pos,
        input Position to_pos
    );
        automatic BoardRank from_rank = get_rank(from_pos);
        automatic BoardFile from_file = get_file(from_pos);
        automatic BoardRank to_rank = get_rank(to_pos);
        automatic BoardFile to_file = get_file(to_pos);
        automatic logic signed [1:0] rank_step =
            (to_rank > from_rank) ? 2'sd1 : (to_rank < from_rank) ? -2'sd1 : 2'sd0;
        automatic logic signed [1:0] file_step =
            (to_file > from_file) ? 2'sd1 : (to_file < from_file) ? -2'sd1 : 2'sd0;
        automatic logic [2:0] distance = (to_rank == from_rank)
            ? ((to_file > from_file) ? to_file - from_file : from_file - to_file)
            : ((to_rank > from_rank) ? to_rank - from_rank : from_rank - to_rank);
        for (int step = 1; step < 8; step++) begin
            automatic logic signed [4:0] path_rank =
                $signed({1'b0, from_rank}) + rank_step * 4'(step);
            automatic logic signed [4:0] path_file =
                $signed({1'b0, from_file}) + file_step * 4'(step);
            automatic Position path_pos = Position'({path_rank[2:0], path_file[2:0]});
            if (step < distance
                    && board_occupied[path_pos])
                return 1'b0;
        end
        return 1'b1;
    endfunction

    // Direct moves use the same pseudo-legality contract as generated candidates.
    function automatic logic move_pseudo_legal(
        input FullBoard board,
        input logic [63:0] board_occupied,
        input Move move
    );
        automatic Tile source = board.tiles[move.from_pos];
        automatic Tile destination = board.tiles[move.to_pos];
        automatic BoardRank from_rank = get_rank(move.from_pos);
        automatic BoardFile from_file = get_file(move.from_pos);
        automatic BoardRank to_rank = get_rank(move.to_pos);
        automatic BoardFile to_file = get_file(move.to_pos);
        automatic logic signed [3:0] dr =
            $signed({1'b0, to_rank}) - $signed({1'b0, from_rank});
        automatic logic signed [3:0] df =
            $signed({1'b0, to_file}) - $signed({1'b0, from_file});
        automatic logic [2:0] abs_dr = dr[3] ? 3'(-dr) : 3'(dr);
        automatic logic [2:0] abs_df = df[3] ? 3'(-df) : 3'(df);
        if (move.from_pos == move.to_pos || source.piece_type == NULL_PIECE
                || source.piece_color != board.turn
                || (destination.piece_type != NULL_PIECE && destination.piece_color == board.turn))
            return 1'b0;
        // Piece type encodings select disjoint movement rules.
        unique case (source.piece_type)
            PAWN: begin
                if (board.turn == WHITE) begin
                    if (df == 0 && destination.piece_type == NULL_PIECE
                            && (dr == 1 || (dr == 2 && from_rank == 1
                                && !board_occupied[Position'(move.from_pos + Position'(8))])))
                        return 1'b1;
                    if (dr == 1 && abs_df == 1
                            && ((destination.piece_type != NULL_PIECE && destination.piece_color == BLACK)
                                || (board.has_ep && to_rank == 3'd5 && to_file == board.ep_file
                                    && from_rank == 4)))
                        return 1'b1;
                end else begin
                    if (df == 0 && destination.piece_type == NULL_PIECE
                            && (dr == -1 || (dr == -2 && from_rank == 6
                                && !board_occupied[Position'(move.from_pos - Position'(8))])))
                        return 1'b1;
                    if (dr == -1 && abs_df == 1
                            && ((destination.piece_type != NULL_PIECE && destination.piece_color == WHITE)
                                || (board.has_ep && to_rank == 3'd2 && to_file == board.ep_file
                                    && from_rank == 3)))
                        return 1'b1;
                end
                return 1'b0;
            end
            KNIGHT: return (abs_dr == 2 && abs_df == 1) || (abs_dr == 1 && abs_df == 2);
            BISHOP: return abs_dr == abs_df && line_path_clear(board_occupied, move.from_pos, move.to_pos);
            ROOK: return (dr == 0 || df == 0) && line_path_clear(board_occupied, move.from_pos, move.to_pos);
            QUEEN: return (dr == 0 || df == 0 || abs_dr == abs_df)
                && line_path_clear(board_occupied, move.from_pos, move.to_pos);
            KING: begin
                if (abs_dr <= 1 && abs_df <= 1) return 1'b1;
                return castle_pseudo_legal(board, move);
            end
            default: return 1'bx;
        endcase
    endfunction

    // Decode occupancy once for pawn pushes and sliding-piece paths.
    always_comb begin
        for (int square = 0; square < 64; square++)
            occupied[square] = board_q.tiles[square].piece_type != NULL_PIECE;
    end

    assign req_ready = rst_n && !flush;

    // Register the board before checking the move. Consecutive requests can
    // overlap because search consumes every tagged response immediately.
    always_ff @(posedge clk) begin
        if (!rst_n || flush) begin
            pending <= 1'b0;
            resp_valid <= 1'b0;
        end else begin
            pending <= req_valid;
            resp_valid <= pending;
        end

        // Only the valid bits need cancellation. Keep enables off the board registers.
        tid <= req_tid;
        ply <= req_ply;
        board_q <= req_board;
        move_q <= req_move;

        resp_tid <= tid;
        resp_ply <= ply;
        resp_pseudo_legal <= move_pseudo_legal(board_q, occupied, move_q);
        resp_move <= move_q;
    end
endmodule : move_validation_pipeline
