`timescale 1ns/1ns

import chess_defs::*;
import engine_types::*;
import board_update_pipeline_defs::*;
import engine_defs::*;
import engine_protocol_defs::*;

module tb_engine;

    logic clk;
    logic rst_n;
    logic [7:0] rx_data;
    logic rx_valid;
    logic tx_ready;
    logic error_flag;
    logic rx_ready;
    logic [7:0] tx_data;
    logic tx_valid;

    logic search_req_valid;
    logic search_req_ready;
    EngineControllerRequest search_req;
    logic search_resp_valid;
    logic search_resp_ready;
    EngineControllerResponse search_resp;
    logic [7:0] debug_stat_address;
    logic [39:0] debug_stat_value;

    initial debug_stat_value = '0;

    int pass_count = 0;
    int fail_count = 0;

    engine_command_layer #(
        .BUILD_ID(64'h0123_4567_89ab_cdef),
        .CLOCK_FREQ(75_000_000),
        .SEARCH_THREAD_COUNT(3),
        .SEARCH_STACK_DEPTH(24)
    ) dut (
        .clk(clk),
        .rst_n(rst_n),
        .rx_data, .rx_valid, .rx_ready,
        .tx_data, .tx_valid, .tx_ready,
        .error_flag,
        .search_req_valid(search_req_valid),
        .search_req_ready(search_req_ready),
        .search_req(search_req),
        .search_resp_valid(search_resp_valid),
        .search_resp_ready(search_resp_ready),
        .search_resp(search_resp),
        .debug_stat_address(debug_stat_address),
        .debug_stat_value(debug_stat_value)
    );

    task automatic do_clock(input int count = 1);
        for (int idx = 0; idx < count; idx++) begin
            clk = 1'b0; #5;
            clk = 1'b1; #5;
        end
    endtask : do_clock

    task automatic check(input logic condition, input string label);
        if (condition) begin
            pass_count += 1;
        end else begin
            fail_count += 1;
            $error("[FAIL] %s", label);
        end
    endtask : check

    task automatic reset_dut();
        rx_data = 8'h00;
        rx_valid = 1'b0;
        tx_ready = 1'b1;
        search_req_ready = 1'b1;
        search_resp_valid = 1'b0;
        search_resp = EngineControllerResponse'('0);
        rst_n = 1'b0;
        do_clock(3);
        rst_n = 1'b1;
        do_clock(2);
        check(rx_ready, "engine ready after reset");
        check(!error_flag, "error clear after reset");
    endtask : reset_dut

    task automatic send_byte(input logic [7:0] value);
        rx_data = value;
        rx_valid = 1'b1;
        while (!rx_ready) do_clock(1);
        do_clock(1);
        rx_valid = 1'b0;
        rx_data = 8'h00;
    endtask : send_byte

    task automatic expect_byte(input logic [7:0] expected, input string label);
        #1;
        while (!(tx_valid && tx_ready)) begin
            do_clock(1);
        end
        #1;
        if (tx_data !== expected) begin
            $display("[BYTE MISMATCH] %s expected=0x%02h actual=0x%02h time=%0t", label, expected, tx_data, $time);
        end
        check(tx_data === expected, label);
        do_clock(1);
    endtask : expect_byte

    task automatic accept_request(output EngineControllerRequest captured);
        #1;
        while (!search_req_valid) begin
            do_clock(1);
        end
        #1;
        captured = search_req;
        if (captured.operation == ENGINE_CTRL_BOARD_UPDATE
                && captured.board_op != BOARD_COMMIT_MOVE_OP
                && captured.board_op != BOARD_REVERSE_MOVE_OP) begin
            search_resp = EngineControllerResponse'('0);
            search_resp_valid = 1'b1;
            #1;
            while (!search_resp_ready) do_clock(1);
            do_clock(1);
            search_resp_valid = 1'b0;
            search_resp = EngineControllerResponse'('0);
        end else if (captured.operation == ENGINE_CTRL_BOARD_UPDATE
                || captured.operation == ENGINE_CTRL_NEW_GAME
                || captured.operation == ENGINE_CTRL_KILL) begin
            do_clock(1);
            search_resp = EngineControllerResponse'('0);
            if (captured.operation == ENGINE_CTRL_KILL) begin
                // The controller returns its current completed iteration on
                // Kill even though the command layer emits a Status packet.
                search_resp.best_move = make_move(Position'('d12), Position'('d28), PROMO_QUEEN);
                search_resp.ponder_move = make_move(Position'('d52), Position'('d36), PROMO_QUEEN);
                search_resp.score = EvalScore'(24);
                search_resp.nodes_count = NodeCountType'(9);
                search_resp.completed_depth = 8'd2;
                search_resp.end_reason = ENGINE_END_KILLED;
            end
            search_resp_valid = 1'b1;
            #1;
            while (!search_resp_ready) do_clock(1);
            do_clock(1);
            search_resp_valid = 1'b0;
            search_resp = EngineControllerResponse'('0);
        end else begin
            do_clock(1);
        end
    endtask : accept_request

    task automatic capture_request_without_response(output EngineControllerRequest captured);
        #1;
        while (!search_req_valid) begin
            do_clock(1);
        end
        #1;
        captured = search_req;
        do_clock(1);
    endtask : capture_request_without_response

    task automatic expect_no_output(input int cycles, input string label);
        automatic logic output_seen = 1'b0;

        for (int idx = 0; idx < cycles; idx++) begin
            #1;
            output_seen |= tx_valid;
            do_clock(1);
        end
        check(!output_seen, label);
    endtask : expect_no_output

    task automatic send_mock_response(
        input Move best_move,
        input EvalScore score,
        input NodeCountType nodes,
        input logic [7:0] depth,
        input logic [7:0] end_reason,
        input Move ponder_move
    );
        search_resp = EngineControllerResponse'('0);
        search_resp.best_move = best_move;
        search_resp.ponder_move = ponder_move;
        search_resp.score = score;
        search_resp.nodes_count = nodes;
        search_resp.completed_depth = depth;
        search_resp.end_reason = end_reason;
        search_resp_valid = 1'b1;
        #1;
        while (!search_resp_ready) do_clock(1);
        do_clock(1);
        search_resp_valid = 1'b0;
        search_resp = EngineControllerResponse'('0);
    endtask : send_mock_response

    function automatic Move make_move(input Position from_pos, input Position to_pos, input PromoType promo);
        automatic Move move;

        move.from_pos = from_pos;
        move.to_pos = to_pos;
        move.promo_piece = promo;
        return move;
    endfunction : make_move

    task automatic expect_status_response(
        input logic [7:0] expected_status,
        input logic [7:0] expected_error,
        input logic [7:0] expected_active
    );
        expect_byte(ENGINE_RESP_STATUS, "status response type");
        expect_byte(expected_status, "status response status byte");
        expect_byte(expected_error, "status response error byte");
        expect_byte(expected_active, "status response active op");
    endtask : expect_status_response

    task automatic expect_ack(input logic [7:0] expected_status);
        expect_byte(ENGINE_RESP_ACK, "ack response type");
        expect_byte(expected_status, "ack status byte");
    endtask : expect_ack

    task automatic expect_error_response(input logic [7:0] expected_error);
        expect_byte(ENGINE_RESP_ERROR, "error response type");
        expect_byte(expected_error, "error response code");
        expect_byte(8'h09, "error response status byte");
        check(error_flag, "error flag latched");
    endtask : expect_error_response

    task automatic clear_error_with_new_game();
        automatic EngineControllerRequest captured;

        send_byte(ENGINE_CMD_NEW_GAME);
        accept_request(captured);
        check(captured.operation == ENGINE_CTRL_NEW_GAME, "new game request op");
        expect_ack(8'h01);
        check(!error_flag, "new game clears error");
    endtask : clear_error_with_new_game

    task automatic test_status_and_errors();
        $display("=== engine status and error tests ===");
        send_byte(ENGINE_CMD_GET_STATUS);
        expect_status_response(8'h01, ENGINE_ERR_NONE, 8'h00);

        send_byte(ENGINE_CMD_GET_DEBUG_STAT);
        send_byte(8'd0);
        expect_byte(ENGINE_RESP_DEBUG_STAT, "debug statistic response type");
        expect_byte(8'd0, "debug statistic address");
        for (int idx = 0; idx < 5; idx++) begin
            expect_byte(8'd0, "disabled debug statistic value");
        end

        send_byte(ENGINE_CMD_GET_BUILD_INFO);
        expect_byte(ENGINE_RESP_BUILD_INFO, "build info response type");
        expect_byte(8'hef, "build ID byte 0");
        expect_byte(8'hcd, "build ID byte 1");
        expect_byte(8'hab, "build ID byte 2");
        expect_byte(8'h89, "build ID byte 3");
        expect_byte(8'h67, "build ID byte 4");
        expect_byte(8'h45, "build ID byte 5");
        expect_byte(8'h23, "build ID byte 6");
        expect_byte(8'h01, "build ID byte 7");
        expect_byte(8'd3, "build thread count");
        expect_byte(8'hc0, "build clock byte 0");
        expect_byte(8'h68, "build clock byte 1");
        expect_byte(8'h78, "build clock byte 2");
        expect_byte(8'h04, "build clock byte 3");
        expect_byte(8'd24, "build search stack depth");

        // Wait for valid before raising ready. A queued RX command must stay
        // unconsumed until the previous response has fully transferred.
        tx_ready = 0;
        send_byte(ENGINE_CMD_GET_STATUS);
        rx_data = ENGINE_CMD_GET_DEBUG_STAT;
        rx_valid = 1;
        do_clock(5);
        check(tx_valid && tx_data == ENGINE_RESP_STATUS && !rx_ready, "status held under backpressure");
        tx_ready = 1;
        expect_status_response(8'h01, ENGINE_ERR_NONE, 8'h00);
        check(rx_ready, "next command accepted only after last status byte");
        do_clock(1);
        rx_valid = 0;
        debug_stat_value = 40'h123456789a;
        send_byte(8'd4);
        expect_byte(ENGINE_RESP_DEBUG_STAT, "queued command response");
        expect_byte(8'd4, "queued debug address");
        tx_ready = 0;
        do_clock(1);
        debug_stat_value = '0;
        repeat (4) begin
            do_clock(1);
            check(tx_valid && tx_data == 8'h9a, "debug byte stable despite live counter changes");
        end
        tx_ready = 1;
        for (int idx = 0; idx < 5; idx++)
            expect_byte(8'(40'h123456789a >> (8 * idx)), "debug response retains a single sample");

        send_byte(8'h55);
        expect_error_response(ENGINE_ERR_UNKNOWN_OPCODE);
        clear_error_with_new_game();

        send_byte(ENGINE_CMD_MAKE_MOVE);
        do_clock(2);
        send_byte(8'h00);
        send_byte(8'h80);
        expect_error_response(ENGINE_ERR_MALFORMED_PAYLOAD);
        clear_error_with_new_game();

        send_byte(ENGINE_CMD_SET_BOARD);
        for (int idx = 0; idx < 32; idx++) begin
            send_byte((idx == 3) ? 8'h07 : 8'h00);
        end
        send_byte(8'h00);
        send_byte(8'h00);
        send_byte(8'h00);
        send_byte(8'h00);
        expect_error_response(ENGINE_ERR_MALFORMED_PAYLOAD);
        clear_error_with_new_game();

        send_byte(ENGINE_CMD_SET_BOARD);
        for (int idx = 0; idx < 32; idx++) begin
            send_byte(8'h00);
        end
        send_byte(8'h10);
        send_byte(8'h00);
        send_byte(8'h00);
        send_byte(8'h00);
        expect_error_response(ENGINE_ERR_MALFORMED_PAYLOAD);
        clear_error_with_new_game();
    endtask : test_status_and_errors

    task automatic test_set_board_and_moves();
        automatic logic [7:0] board_payload [0:35];
        automatic EngineControllerRequest captured;

        $display("=== engine board-update tests ===");
        for (int idx = 0; idx < 36; idx++) begin
            board_payload[idx] = 8'h00;
        end
        board_payload[0] = 8'he1;
        board_payload[32] = 8'h0f;
        board_payload[33] = 8'h05;
        board_payload[34] = 8'h01;
        board_payload[35] = 8'h02;

        send_byte(ENGINE_CMD_SET_BOARD);
        for (int idx = 0; idx < 36; idx++) begin
            send_byte(board_payload[idx]);
        end

        for (int idx = 0; idx < 68; idx++) begin
            automatic logic [3:0] expected_tile;

            accept_request(captured);
            if (idx < 64) begin
                expected_tile = idx[0]
                    ? board_payload[idx / 2][7:4]
                    : board_payload[idx / 2][3:0];
                check(captured.operation == ENGINE_CTRL_BOARD_UPDATE
                        && captured.board_op == BOARD_SET_TILE_OP
                        && captured.move.to_pos == Position'(idx)
                        && captured.board_wr_data[3:0] == expected_tile,
                    $sformatf("set board tile request %0d", idx));
            end else begin
                case (idx)
                    64: check(captured.operation == ENGINE_CTRL_BOARD_UPDATE
                            && captured.board_op == BOARD_SET_CASTLING_RIGHTS_OP
                            && captured.board_wr_data[3:0] == 4'hf,
                        "set board castle request");
                    65: check(captured.operation == ENGINE_CTRL_BOARD_UPDATE
                            && captured.board_op == BOARD_SET_TURN_OP
                            && captured.board_wr_data[0] == 1'b1,
                        "set board turn request");
                    66: check(captured.operation == ENGINE_CTRL_BOARD_UPDATE
                            && captured.board_op == BOARD_SET_EN_PASSANT_OP
                            && captured.board_wr_data[3:0] == 4'h5,
                        "set board en passant request");
                    67: check(captured.operation == ENGINE_CTRL_BOARD_UPDATE
                            && captured.board_op == BOARD_SET_HALFMOVE_CLOCK_OP
                            && captured.board_wr_data == 7'd2,
                        "set board halfmove request");
                endcase
            end
        end
        expect_ack(8'h01);

        send_byte(ENGINE_CMD_MAKE_MOVE);
        send_byte(8'h72);
        send_byte(8'h0c);
        capture_request_without_response(captured);
        check(captured.operation == ENGINE_CTRL_BOARD_UPDATE, "make move board-update op");
        check(captured.board_op == BOARD_COMMIT_MOVE_OP, "make move commit board op");
        check(captured.move.from_pos == Position'('d12), "make move from position");
        check(captured.move.to_pos == Position'('d28), "make move to position");
        check(captured.move.promo_piece == PROMO_ROOK, "make move promo");
        expect_no_output(5, "make move waits for controller completion");
        send_mock_response(NULL_MOVE, EvalScore'(0), NodeCountType'(0), 8'd0, ENGINE_END_NORMAL, NULL_MOVE);
        expect_ack(8'h01);

    endtask : test_set_board_and_moves

    task automatic test_search_and_perft();
        automatic EngineControllerRequest captured;
        automatic Move best_move;
        automatic Move ponder_move;

        $display("=== engine search/perft tests ===");
        best_move = make_move(Position'('d12), Position'('d28), PROMO_QUEEN);
        ponder_move = make_move(Position'('d52), Position'('d36), PROMO_QUEEN);

        send_byte(ENGINE_CMD_SEARCH_DEPTH);
        send_byte(8'd5);
        accept_request(captured);
        check(captured.operation == ENGINE_CTRL_SEARCH_DEPTH, "search depth request op");
        check(captured.depth_limit == 8'd5, "search depth limit");
        do_clock(2);
        send_mock_response(best_move, EvalScore'(-16), NodeCountType'(40'h0102_0304_05), 8'd5, ENGINE_END_DEPTH_LIMIT, ponder_move);
        expect_byte(ENGINE_RESP_SEARCH_RESULT, "search response type");
        expect_byte(8'h70, "search best move byte 0");
        expect_byte(8'h0c, "search best move byte 1");
        expect_byte(8'hf0, "search score byte 0");
        expect_byte(8'hff, "search score byte 1");
        expect_byte(8'h05, "search nodes byte 0");
        expect_byte(8'h04, "search nodes byte 1");
        expect_byte(8'h03, "search nodes byte 2");
        expect_byte(8'h02, "search nodes byte 3");
        expect_byte(8'h01, "search nodes byte 4");
        expect_byte(8'h05, "search completed depth");
        expect_byte(ENGINE_END_DEPTH_LIMIT, "search end reason");
        expect_byte(8'h90, "search ponder move byte 0");
        expect_byte(8'h34, "search ponder move byte 1");

        // Reusing the command RAM must preserve the last search result.
        test_set_board_and_moves();
        send_byte(ENGINE_CMD_GET_SEARCH_RESULT);
        expect_byte(ENGINE_RESP_SEARCH_RESULT, "cached search response type");
        expect_byte(8'h70, "cached search best move byte 0");
        expect_byte(8'h0c, "cached search best move byte 1");
        // A stalled read must preserve the RAM output and the response index.
        tx_ready = 1'b0;
        while (!tx_valid) do_clock(1);
        repeat (4) begin
            do_clock(1);
            check(tx_valid && tx_data == 8'hf0, "cached score stable under backpressure");
        end
        tx_ready = 1'b1;
        expect_byte(8'hf0, "cached search score byte 0");
        expect_byte(8'hff, "cached search score byte 1");
        expect_byte(8'h05, "cached search nodes byte 0");
        expect_byte(8'h04, "cached search nodes byte 1");
        expect_byte(8'h03, "cached search nodes byte 2");
        expect_byte(8'h02, "cached search nodes byte 3");
        expect_byte(8'h01, "cached search nodes byte 4");
        expect_byte(8'h05, "cached search completed depth");
        expect_byte(ENGINE_END_DEPTH_LIMIT, "cached search end reason");
        expect_byte(8'h90, "cached search ponder move byte 0");
        expect_byte(8'h34, "cached search ponder move byte 1");

        send_byte(ENGINE_CMD_PERFT);
        send_byte(8'd3);
        accept_request(captured);
        check(captured.operation == ENGINE_CTRL_PERFT, "perft request op");
        check(captured.depth_limit == 8'd3, "perft depth limit");
        do_clock(1);
        send_mock_response(best_move, EvalScore'(0), NodeCountType'(40'h0000_0000_2a), 8'd3, ENGINE_END_DEPTH_LIMIT, NULL_MOVE);
        expect_byte(ENGINE_RESP_PERFT_RESULT, "perft response type");
        expect_byte(8'h2a, "perft nodes byte 0");
        expect_byte(8'h00, "perft nodes byte 1");
        expect_byte(8'h00, "perft nodes byte 2");
        expect_byte(8'h00, "perft nodes byte 3");
        expect_byte(8'h00, "perft nodes byte 4");
        expect_byte(8'h03, "perft completed depth");
    endtask : test_search_and_perft

    task automatic test_search_limit_payloads();
        automatic EngineControllerRequest captured;
        automatic Move best_move;

        $display("=== engine search payload tests ===");
        best_move = make_move(Position'('d8), Position'('d16), PROMO_KNIGHT);

        send_byte(ENGINE_CMD_SEARCH_FIXED_TIME);
        send_byte(8'h56);
        send_byte(8'h34);
        send_byte(8'h12);
        send_byte(8'h0a);
        send_byte(8'h00);
        send_byte(8'h00);
        accept_request(captured);
        check(captured.operation == ENGINE_CTRL_SEARCH_FIXED_TIME, "fixed-time request op");
        check(captured.time_limit == TimeType'(24'h123456), "fixed-time payload little-endian");
        check(captured.move_overhead == TimeType'(10), "fixed-time move overhead");
        send_mock_response(best_move, EvalScore'(12), NodeCountType'(2), 8'd0, ENGINE_END_TIME_LIMIT, NULL_MOVE);
        expect_byte(ENGINE_RESP_SEARCH_RESULT, "fixed-time response type");
        expect_byte(8'h41, "fixed-time best move byte 0");
        expect_byte(8'h08, "fixed-time best move byte 1");
        expect_byte(8'h0c, "fixed-time score byte 0");
        expect_byte(8'h00, "fixed-time score byte 1");
        expect_byte(8'h02, "fixed-time nodes byte 0");
        expect_byte(8'h00, "fixed-time nodes byte 1");
        expect_byte(8'h00, "fixed-time nodes byte 2");
        expect_byte(8'h00, "fixed-time nodes byte 3");
        expect_byte(8'h00, "fixed-time nodes byte 4");
        expect_byte(8'h00, "fixed-time completed depth");
        expect_byte(ENGINE_END_TIME_LIMIT, "fixed-time end reason");
        expect_byte(8'h00, "fixed-time ponder move byte 0");
        expect_byte(8'h00, "fixed-time ponder move byte 1");

        send_byte(ENGINE_CMD_SEARCH_ON_CLOCK);
        send_byte(8'h01);
        send_byte(8'h00);
        send_byte(8'h00);
        send_byte(8'h03);
        send_byte(8'h00);
        send_byte(8'h00);
        send_byte(8'h1e);
        send_byte(8'h00);
        send_byte(8'h0a);
        send_byte(8'h00);
        send_byte(8'h00);
        accept_request(captured);
        check(captured.operation == ENGINE_CTRL_SEARCH_ON_CLOCK, "clock search request op");
        check(captured.remaining_time == TimeType'(1), "clock search remaining time");
        check(captured.increment == TimeType'(3), "clock search increment");
        check(captured.moves_to_go == 16'd30, "clock search moves to go");
        check(captured.move_overhead == TimeType'(10), "clock search move overhead");
        send_mock_response(best_move, EvalScore'(0), NodeCountType'(3), 8'd1, ENGINE_END_TIME_LIMIT, NULL_MOVE);
        expect_byte(ENGINE_RESP_SEARCH_RESULT, "clock search response type");
        expect_byte(8'h41, "clock search best move byte 0");
        expect_byte(8'h08, "clock search best move byte 1");
        expect_byte(8'h00, "clock search score byte 0");
        expect_byte(8'h00, "clock search score byte 1");
        expect_byte(8'h03, "clock search nodes byte 0");
        expect_byte(8'h00, "clock search nodes byte 1");
        expect_byte(8'h00, "clock search nodes byte 2");
        expect_byte(8'h00, "clock search nodes byte 3");
        expect_byte(8'h00, "clock search nodes byte 4");
        expect_byte(8'h01, "clock search completed depth");
        expect_byte(ENGINE_END_TIME_LIMIT, "clock search end reason");
        expect_byte(8'h00, "clock search ponder move byte 0");
        expect_byte(8'h00, "clock search ponder move byte 1");

        send_byte(ENGINE_CMD_SEARCH_NODES);
        send_byte(8'h05);
        send_byte(8'h04);
        send_byte(8'h03);
        send_byte(8'h02);
        send_byte(8'h01);
        accept_request(captured);
        check(captured.operation == ENGINE_CTRL_SEARCH_NODES, "normal nodes request op");
        check(captured.node_limit == NodeCountType'(40'h0102_0304_05), "normal nodes payload little-endian");
        send_mock_response(best_move, EvalScore'(0), NodeCountType'(5), 8'd2, ENGINE_END_NODE_LIMIT, NULL_MOVE);
        expect_byte(ENGINE_RESP_SEARCH_RESULT, "normal nodes response type");
        expect_byte(8'h41, "normal nodes best move byte 0");
        expect_byte(8'h08, "normal nodes best move byte 1");
        expect_byte(8'h00, "normal nodes score byte 0");
        expect_byte(8'h00, "normal nodes score byte 1");
        expect_byte(8'h05, "normal nodes count byte 0");
        expect_byte(8'h00, "normal nodes count byte 1");
        expect_byte(8'h00, "normal nodes count byte 2");
        expect_byte(8'h00, "normal nodes count byte 3");
        expect_byte(8'h00, "normal nodes count byte 4");
        expect_byte(8'h02, "normal nodes completed depth");
        expect_byte(ENGINE_END_NODE_LIMIT, "normal nodes end reason");
        expect_byte(8'h00, "normal nodes ponder move byte 0");
        expect_byte(8'h00, "normal nodes ponder move byte 1");
    endtask : test_search_limit_payloads

    task automatic test_kill_and_active_reject();
        automatic EngineControllerRequest captured;

        $display("=== engine kill tests ===");
        send_byte(ENGINE_CMD_SEARCH_NODES);
        send_byte(8'h01);
        send_byte(8'h00);
        send_byte(8'h00);
        send_byte(8'h00);
        send_byte(8'h00);
        accept_request(captured);
        check(captured.operation == ENGINE_CTRL_SEARCH_NODES, "search nodes request op");
        check(captured.node_limit == NodeCountType'(1), "search nodes limit");

        send_byte(ENGINE_CMD_KILL);
        accept_request(captured);
        check(captured.operation == ENGINE_CTRL_KILL, "in-band kill request op");
        expect_status_response(8'h01, ENGINE_ERR_NONE, 8'h00);

        send_byte(ENGINE_CMD_GET_SEARCH_RESULT);
        expect_byte(ENGINE_RESP_SEARCH_RESULT, "killed cached search response type");
        expect_byte(8'h70, "killed cached best move byte 0");
        expect_byte(8'h0c, "killed cached best move byte 1");
        expect_byte(8'h18, "killed cached score byte 0");
        expect_byte(8'h00, "killed cached score byte 1");
        expect_byte(8'h09, "killed cached nodes byte 0");
        expect_byte(8'h00, "killed cached nodes byte 1");
        expect_byte(8'h00, "killed cached nodes byte 2");
        expect_byte(8'h00, "killed cached nodes byte 3");
        expect_byte(8'h00, "killed cached nodes byte 4");
        expect_byte(8'h02, "killed cached completed depth");
        expect_byte(ENGINE_END_KILLED, "killed cached end reason");
        expect_byte(8'h90, "killed cached ponder move byte 0");
        expect_byte(8'h34, "killed cached ponder move byte 1");

        send_byte(ENGINE_CMD_KILL);
        do_clock(3);
        check(rx_ready && !tx_valid, "late idle kill is ignored without a stale response");

        send_byte(ENGINE_CMD_SEARCH_DEPTH);
        send_byte(8'd4);
        accept_request(captured);
        check(captured.operation == ENGINE_CTRL_SEARCH_DEPTH, "reject test search request op");
        send_byte(ENGINE_CMD_GET_STATUS);
        expect_error_response(ENGINE_ERR_MALFORMED_PAYLOAD);
        clear_error_with_new_game();
    endtask : test_kill_and_active_reject

    // A rejected mid-search command abandons its result, which may return after another request starts.
    task automatic test_abandoned_completion();
        automatic EngineControllerRequest captured;
        send_byte(ENGINE_CMD_SEARCH_DEPTH);
        send_byte(8'd1);
        accept_request(captured);
        send_byte(ENGINE_CMD_GET_STATUS);
        expect_error_response(ENGINE_ERR_MALFORMED_PAYLOAD);
        search_req_ready = 1'b0;
        send_byte(ENGINE_CMD_NEW_GAME);
        while (!search_req_valid) do_clock(1);
        search_resp = '0;
        search_resp_valid = 1'b1;
        #1;
        check(search_resp_ready, "abandoned completion can drain while the next request waits");
        do_clock(1);
        search_resp_valid = 1'b0;
        search_req_ready = 1'b1;
        accept_request(captured);
        check(captured.operation == ENGINE_CTRL_NEW_GAME, "recovery request remains pending after abandoned completion");
        expect_ack(8'h01);
        check(!error_flag, "new game recovers after abandoned search response");
    endtask : test_abandoned_completion

    // A completion arriving with, or immediately before, Kill must retire exactly once.
    task automatic test_stop_completion_race();
        automatic EngineControllerRequest captured;
        for (int delayed = 0; delayed < 2; delayed++) begin
            send_byte(ENGINE_CMD_SEARCH_DEPTH);
            send_byte(8'd1);
            accept_request(captured);
            if (delayed != 0) send_byte(ENGINE_CMD_KILL);
            else begin
                rx_data = ENGINE_CMD_KILL;
                rx_valid = 1'b1;
            end
            search_resp = '0;
            search_resp.nodes_count = NodeCountType'(7);
            search_resp.completed_depth = 8'd1;
            search_resp_valid = 1'b1;
            do_clock(1);
            rx_valid = 1'b0;
            rx_data = '0;
            while (!search_resp_ready) begin
                check(!search_req_valid, "completed operation suppresses redundant kill request");
                do_clock(1);
            end
            do_clock(1);
            search_resp_valid = 1'b0;
            search_resp = '0;
            expect_status_response(8'h01, ENGINE_ERR_NONE, 8'h00);
            expect_no_output(4, "stop race produces exactly one response");
        end
    endtask : test_stop_completion_race

    // Reset can interrupt any command phase without exposing stale scratch RAM
    // or resuming a partially received command after release.
    task automatic test_reset_interruption();
        automatic EngineControllerRequest captured;
        for (int phase = 0; phase < 4; phase++) begin
            case (phase)
                0: begin
                    send_byte(ENGINE_CMD_SET_BOARD);
                    repeat (7) send_byte(8'h55);
                end
                1: begin
                    send_byte(ENGINE_CMD_SEARCH_DEPTH);
                    send_byte(8'd2);
                    accept_request(captured);
                end
                2: begin
                    send_byte(ENGINE_CMD_SEARCH_DEPTH);
                    send_byte(8'd2);
                    accept_request(captured);
                    search_resp = '1;
                    search_resp.error = 0;
                    search_resp_valid = 1;
                    // Stop while only part of the cached result has been written.
                    do_clock(5);
                end
                3: begin
                    tx_ready = 0;
                    send_byte(ENGINE_CMD_GET_BUILD_INFO);
                    do_clock(4);
                end
            endcase
            reset_dut();
            check(!search_req_valid && !tx_valid, "reset discards interrupted transaction");
            send_byte(ENGINE_CMD_GET_SEARCH_RESULT);
            expect_byte(ENGINE_RESP_SEARCH_RESULT, "reset cached result header");
            repeat (13) expect_byte(8'd0, "reset masks stale result RAM");
            clear_error_with_new_game();
        end
    endtask : test_reset_interruption

    initial begin
        reset_dut();
        test_status_and_errors();
        test_set_board_and_moves();
        test_search_and_perft();
        test_search_limit_payloads();
        test_kill_and_active_reject();
        test_stop_completion_race();
        test_abandoned_completion();
        test_reset_interruption();

        $display("Pass Count: %0d", pass_count);
        $display("Fail Count: %0d", fail_count);
        if (fail_count != 0) begin
            $fatal(1, "engine testbench failed");
        end
        $finish;
    end

    initial begin
        #200_000;
        fail_count += 1;
        $error("[FAIL] tb_engine timeout");
        $display("Pass Count: %0d", pass_count);
        $display("Fail Count: %0d", fail_count);
        $fatal(1, "tb_engine timeout");
    end

endmodule : tb_engine
