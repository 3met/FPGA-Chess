`timescale 1ns/1ns

import chess_defs::*;
import chess_helpers::*;
import engine_types::*;
import board_defs::*;
import move_generation_defs::*;

// Traverse the real move memories and board history without search or pruning.
module tb_perft;
    `include "hardware/tb/checks.svh"

    logic clk, rst_n, init_busy, overflow_sticky;
    logic noisy_valid, noisy_ready, noisy_done, quiet_valid, quiet_ready, quiet_done;
    logic pop_valid[1], pop_ready[1], pop_done[1], found[1], init_valid[1], init_ready[1];
    Move candidate[1];
    PlyIndex ply;
    FullBoard board, result;
    logic in_check, illegal, next_check;
    BoardOp op;
    Move move;
    string label;

    move_generation_pipeline #(.THREAD_COUNT(1)) generator (
        .clk, .rst_n, .clear_start(1'b0), .flush(1'b0), .init_busy,

        .noisy_req_valid(noisy_valid), .noisy_req_ready(noisy_ready),
        .noisy_req_cmd(MOVE_GEN_GENERATE_NOISY), .noisy_req_tid('0), .noisy_req_ply(ply),
        .noisy_req_board(board), .noisy_req_in_check(in_check), .noisy_req_suppress_valid(1'b0),
        .noisy_req_suppress_move(NULL_MOVE),

        .noisy_resp_valid(noisy_done), .noisy_resp_tid(), .noisy_resp_ply(), .noisy_resp_direct_valid(),
        .noisy_resp_direct_move(),

        .quiet_req_valid(quiet_valid), .quiet_req_ready(quiet_ready), .quiet_req_tid('0),
        .quiet_req_ply(ply), .quiet_req_board(board), .quiet_req_in_check(in_check),
        .quiet_req_suppress_valid(1'b0), .quiet_req_suppress_move(NULL_MOVE),

        .quiet_resp_valid(quiet_done), .quiet_resp_tid(), .quiet_resp_ply(),

        .node_init_valid(init_valid), .node_init_ready(init_ready), .node_init_ply('{ply}),
        .bad_noisy_enable('{1'b0}),

        .pop_req_valid(pop_valid), .pop_req_ready(pop_ready), .pop_req_ply('{ply}),

        .pop_resp_pending(), .pop_resp_valid(pop_done), .pop_resp_ready('{1'b1}),
        .pop_resp_found(found), .pop_resp_move(candidate), .pop_resp_bucket(),

        .history_update_valid(1'b0), .history_update_ready(), .history_update_tid('0),
        .history_update_color(WHITE), .history_update_from('0), .history_update_to('0),
        .history_update_depth('0), .history_update_failed0('0), .history_update_failed1('0),
        .history_update_failed2('0), .history_update_failed_count('0),

        .overflow_sticky,

        .stat_noisy_count(), .stat_quiet_count(), .stat_destination_count(), .stat_candidate_count(),
        .stat_history_lookup_count(), .stat_generation_cycles(), .stat_bucket_count(),
        .stat_bucket_high_water()
    );

    board_update #(.THREAD_COUNT(1)) update (
        .clk, .board_op(op), .board_in(board), .move_in(move), .search_ply(ply),
        .thread_id('0), .set_data('0), .zobrist_key_in('0), .pst_eval_in('0),
        .piece_count_in('0), .board_out(result), .mover_in_check_out(illegal),
        .side_in_check_out(next_check), .zobrist_key_out(), .pst_eval_out(), .piece_count_out()
    );

    // Settle registered outputs before inspecting handshakes.
    task automatic tick();
        clk = 0; #5;
        clk = 1; #5;
        if (overflow_sticky) $fatal(1, "%s move memory overflow", label);
    endtask

    // Advance one board operation through the fixed-latency pipeline.
    task automatic apply_op(input BoardOp operation);
        op = operation;
        tick();
        op = BOARD_IDLE_OP;
        repeat (BOARD_UPDATE_PIPELINE_STAGE_CNT - 1) tick();
    endtask

    // Empty tile colors and an absent EP file carry no position information.
    function automatic FullBoard canonical(input FullBoard b);
        for (int i = 0; i < 64; i++)
            if (b.tiles[i].piece_type == NULL_PIECE) b.tiles[i].piece_color = WHITE;
        if (!b.has_ep) b.ep_file = '0;
        return b;
    endfunction

    // Print a failing root move in the same notation as the reference generator.
    function automatic string uci(input Move m);
        string suffix = "";
        if (board.tiles[m.from_pos].piece_type == PAWN && get_rank(m.to_pos) inside {3'd0, 3'd7}) begin
            case (m.promo_piece)
                PROMO_QUEEN: suffix = "q";
                PROMO_KNIGHT: suffix = "n";
                PROMO_ROOK: suffix = "r";
                PROMO_BISHOP: suffix = "b";
            endcase
        end
        return $sformatf("%c%0d%c%0d%s", 97 + int'(get_file(m.from_pos)), 1 + int'(get_rank(m.from_pos)),
            97 + int'(get_file(m.to_pos)), 1 + int'(get_rank(m.to_pos)), suffix);
    endfunction

    // Initialize only the new ply. The reader retains each parent's remaining moves.
    task automatic start_node();
        init_valid[0] = 1;
        #1;
        while (!init_ready[0]) tick();
        tick();
        init_valid[0] = 0;
        noisy_valid = 1;
        #1;
        while (!noisy_ready) tick();
        tick();
        noisy_valid = 0;
        while (!noisy_done) tick();
        tick();
    endtask

    // Exhaust good noisy moves before asking for quiet, bad noisy and low quiet moves.
    task automatic start_quiet();
        quiet_valid = 1;
        #1;
        while (!quiet_ready) tick();
        tick();
        quiet_valid = 0;
        while (!quiet_done) tick();
        tick();
    endtask

    // Iterative DFS also works on simulators that cannot elaborate recursive tasks.
    task automatic traverse(input int depth, input longint expected, input bit [16383:0] legal);
        FullBoard parents[engine_config::STACK_DEPTH];
        logic parent_check[engine_config::STACK_DEPTH];
        int phase[engine_config::STACK_DEPTH];
        longint nodes;
        bit available;
        if (depth < 0 || depth >= engine_config::STACK_DEPTH) $fatal(1, "Invalid depth %0d", depth);
        ply = '0;
        nodes = 0;
        phase[0] = 0;
        if (depth > 0) start_node();
        forever begin
            if (int'(ply) == depth) nodes++;
            else if (phase[ply] < 4) begin
                pop_valid[0] = 1;
                #1;
                while (!pop_ready[0]) tick();
                tick();
                pop_valid[0] = 0;
                while (!pop_done[0]) tick();
                if ($isunknown(found[0])) $fatal(1, "%s unknown pop result", label);
                available = found[0];
                move = candidate[0];
                tick();
                if (!available) begin
                    phase[ply]++;
                    if (phase[ply] == 1) start_quiet();
                    continue;
                end
                apply_op(BOARD_PUSH_MOVE_OP);
                if ($isunknown(illegal)) $fatal(1, "%s unknown king safety", label);
                if (illegal) continue;
                if ($isunknown(next_check)) $fatal(1, "%s unknown child check status", label);
                if (ply == 0) begin
                    if (!legal[move]) $fatal(1, "%s unexpected or duplicate move %s in %s", label, uci(move), to_fen(board));
                    legal[move] = 0;
                end
                parents[ply] = board;
                parent_check[ply] = in_check;
                board = result;
                in_check = next_check;
                ply++;
                phase[ply] = 0;
                if (int'(ply) < depth) start_node();
                continue;
            end
            if (ply == 0) break;
            apply_op(BOARD_REVERSE_MOVE_OP);
            ply--;
            if (canonical(result) !== canonical(parents[ply]))
                $fatal(1, "%s reversal at ply %0d got %s expected %s", label, ply, to_fen(result), to_fen(parents[ply]));
            board = result;
            // Search restores the cached parent check flag from its stack.
            in_check = parent_check[ply];
        end
        if (depth > 0 && |legal)
            for (int i = 0; i < 16384; i++)
                if (legal[i]) $fatal(1, "%s missing move %s in %s", label, uci(Move'(i)), to_fen(board));
        check(nodes == expected, $sformatf("%s depth %0d got %0d expected %0d", label, depth, nodes, expected));
    endtask

    // Decode the host's board payload and the python-chess legal root set.
    initial begin
        string path;
        int fd, cases, depth, count;
        longint expected;
        logic [287:0] payload;
        bit [16383:0] legal;
        Move reference;
        rst_n = 0;
        op = BOARD_IDLE_OP;
        noisy_valid = 0;
        quiet_valid = 0;
        init_valid[0] = 0;
        pop_valid[0] = 0;
        repeat (3) tick();
        rst_n = 1;
        tick();
        while (init_busy) tick();
        if (!$value$plusargs("VECTORS=%s", path)) $fatal(1, "Missing +VECTORS");
        fd = $fopen(path, "r");
        if (fd == 0 || $fscanf(fd, "%d", cases) != 1) $fatal(1, "Cannot read %s", path);
        repeat (cases) begin
            if ($fscanf(fd, "%s %h %d %d %d %d", label, payload, in_check, depth, expected, count) != 6)
                $fatal(1, "Malformed position in %s", path);
            board = '0;
            board.tiles = payload[255:0];
            board.castling_rights = payload[259:256];
            board.has_ep = payload[264];
            board.ep_file = payload[267:265];
            board.turn = Color'(payload[272]);
            board.halfmove_clock = payload[286:280];
            for (int i = 0; i < 64; i++)
                if (board.tiles[i].piece_type == KING)
                    board.king_positions[board.tiles[i].piece_color] = Position'(i);
            legal = '0;
            repeat (count) begin
                if ($fscanf(fd, "%h", reference) != 1) $fatal(1, "Missing move for %s", label);
                legal[reference] = 1;
            end
            traverse(depth, expected, legal);
        end
        $fclose(fd);
        finish_test();
    end
endmodule
