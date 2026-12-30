`timescale 1ns/1ns

import chess_defs::*;
import engine_types::*;

module tb_move_validation_pipeline;
    logic clk = 0, rst_n = 0, flush = 0;
    logic req_valid = 0, req_ready, resp_valid, resp_pseudo_legal;
    ThreadID req_tid, resp_tid;
    PlyIndex req_ply, resp_ply;
    FullBoard req_board;
    Move req_move, resp_move;

    `include "hardware/tb/checks.svh"

    move_validation_pipeline dut (.*);

    // Sample registered responses after the rising edge.
    task automatic tick();
        clk = 0; #5;
        clk = 1; #5;
    endtask

    // Start each movement fixture without castling or en passant rights.
    task automatic empty_board(output FullBoard board, input Color turn = WHITE);
        board = FullBoard'('0);
        for (int pos = 0; pos < 64; pos++) board.tiles[pos] = EMPTY_TILE;
        board.king_positions = KingPositions'(0);
        board.turn = turn;
        board.castling_rights = CastlingRights'(0);
        board.has_ep = 1'b0;
        board.ep_file = BoardFile'(0);
        board.halfmove_clock = HalfmoveClock'(0);
    endtask

    // Walk slider paths independently for every blocker pattern and destination capture state.
    task automatic check_direct_clearance();
        automatic FullBoard board;
        automatic logic [63:0] occupied;
        automatic Move move;
        automatic bit all_match = 1'b1;
        for (int source = 0; source < 64; source++) begin
            for (int destination = 0; destination < 64; destination++) begin
                automatic int dr = destination / 8 - source / 8;
                automatic int df = destination % 8 - source % 8;
                automatic int abs_dr = dr < 0 ? -dr : dr;
                automatic int abs_df = df < 0 ? -df : df;
                automatic int distance = abs_dr > abs_df ? abs_dr : abs_df;
                if (source != destination && (dr == 0 || df == 0 || abs_dr == abs_df)) begin
                    for (int pattern = 0; pattern < 128; pattern++) begin
                        automatic bit expected = 1'b1;
                        empty_board(board);
                        board.tiles[source] = WHITE_QUEEN;
                        if ((pattern & 64) != 0) board.tiles[destination] = BLACK_ROOK;
                        for (int step = 1; step < distance; step++) begin
                            automatic int rank = source / 8 + (dr < 0 ? -step : dr > 0 ? step : 0);
                            automatic int file = source % 8 + (df < 0 ? -step : df > 0 ? step : 0);
                            if ((pattern & (1 << (step - 1))) != 0) begin
                                board.tiles[rank * 8 + file] = step[0] ? BLACK_PAWN : WHITE_KNIGHT;
                                expected = 1'b0;
                            end
                        end
                        for (int square = 0; square < 64; square++)
                            occupied[square] = board.tiles[square].piece_type != NULL_PIECE;
                        move = Move'({Position'(source), Position'(destination), PROMO_QUEEN});
                        all_match &= dut.move_pseudo_legal(board, occupied, move) == expected;
                        board.tiles[source] = (dr == 0 || df == 0) ? WHITE_ROOK : WHITE_BISHOP;
                        all_match &= dut.move_pseudo_legal(board, occupied, move) == expected;
                    end
                end
            end
        end
        check(all_match, "direct sliders honor every intervening blocker pattern and destination capture");

        // Both pawn colors require an empty intermediate and destination square.
        all_match = 1'b1;
        for (int color = 0; color < 2; color++) begin
            for (int file = 0; file < 8; file++) begin
                for (int pattern = 0; pattern < 4; pattern++) begin
                    automatic int source = (color == 0 ? 8 : 48) + file;
                    automatic int middle = (color == 0 ? 16 : 40) + file;
                    automatic int destination = (color == 0 ? 24 : 32) + file;
                    empty_board(board, color == 0 ? WHITE : BLACK);
                    board.tiles[source] = color == 0 ? WHITE_PAWN : BLACK_PAWN;
                    if ((pattern & 1) != 0) board.tiles[middle] = WHITE_KNIGHT;
                    if ((pattern & 2) != 0) board.tiles[destination] = BLACK_ROOK;
                    for (int square = 0; square < 64; square++)
                        occupied[square] = board.tiles[square].piece_type != NULL_PIECE;
                    move = Move'({Position'(source), Position'(destination), PROMO_QUEEN});
                    all_match &= dut.move_pseudo_legal(board, occupied, move) == (pattern == 0);
                end
            end
        end
        check(all_match, "both pawn double pushes require clear intermediate and destination squares");
    endtask

    // Exercise the public interface with consecutive jobs, including rejection.
    initial begin
        automatic Move castle = Move'({Position'(4), Position'(6), PROMO_QUEEN});
        automatic Move push = Move'({Position'(12), Position'(28), PROMO_QUEEN});
        tick();
        rst_n = 1;
        check_direct_clearance();

        empty_board(req_board);
        req_board.tiles[4] = WHITE_KING;
        req_board.tiles[7] = WHITE_ROOK;
        req_board.tiles[56] = BLACK_KING;
        req_board.castling_rights.white_kingside = 1;
        req_tid = ThreadID'(0);
        req_ply = PlyIndex'(0);
        req_move = castle;
        req_valid = 1;
        #1;
        check(req_ready, "validator accepts castling");
        tick();
        check(!resp_valid && req_ready, "next request can follow immediately");

        // A blocked double push must return its own move, tags and rejection.
        empty_board(req_board);
        req_board.tiles[12] = WHITE_PAWN;
        req_board.tiles[20] = BLACK_KNIGHT;
        req_tid = ThreadID'(1);
        req_ply = PlyIndex'(1);
        req_move = push;
        tick();
        check(resp_valid && resp_pseudo_legal && resp_move == castle
            && resp_tid == ThreadID'(0) && resp_ply == PlyIndex'(0),
            "castling uses the first request board and tags");
        req_valid = 0;
        tick();
        check(resp_valid && !resp_pseudo_legal && resp_move == push
            && resp_tid == ThreadID'(1) && resp_ply == PlyIndex'(1),
            "blocked push returns a tagged rejection");
        tick();
        check(!resp_valid, "idle input creates no response");

        // Flush cancels the pending result and prevents admission on that edge.
        req_board.tiles[20] = EMPTY_TILE;
        req_valid = 1;
        tick();
        flush = 1;
        #1;
        check(!req_ready, "flush blocks admission");
        tick();
        check(!resp_valid, "flush discards pending validation");
        flush = 0;
        tick();
        check(!resp_valid, "canceled validation does not reappear");
        req_valid = 0;
        tick();
        check(resp_valid && resp_pseudo_legal && resp_move == push,
            "clear double push succeeds after flush");
        finish_test();
    end
endmodule : tb_move_validation_pipeline
