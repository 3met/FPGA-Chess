// By Emet Behrendt

import chess_defs::*;
import board_defs::*;
import engine_defs::*;
import engine_protocol_defs::*;

module engine_command_layer #(
    parameter logic [63:0] BUILD_ID = 64'h0000_0000_0000_0000,
    parameter int CLOCK_FREQ = 100_000_000,
    parameter int THREAD_COUNT = engine_config::THREAD_COUNT,
    parameter int STACK_DEPTH = engine_config::STACK_DEPTH
) (
    // Clock and reset
    input logic clk,
    input logic rst_n,

    // Host command bytes
    input logic rx_valid,
    output logic rx_ready,
    input logic [7:0] rx_data,

    // Host response bytes
    output logic tx_valid,
    input logic tx_ready,
    output logic [7:0] tx_data,

    // Latched protocol or controller error
    output logic error_flag,

    // Search controller request
    output logic search_req_valid,
    input logic search_req_ready,
    output EngineControllerRequest search_req,

    // Search controller completion
    input logic search_resp_valid,
    output logic search_resp_ready,
    input EngineControllerResponse search_resp,

    // Debug counter selection and readback
    output logic [7:0] debug_stat_address,
    input logic [39:0] debug_stat_value
);

    // Two tiles per byte, followed by one update per metadata byte.
    localparam logic [6:0] BOARD_SQUARES = {ENGINE_BOARD_TILE_BYTES, 1'b0};
    localparam logic [6:0] BOARD_SETUP_STEPS = BOARD_SQUARES + 7'(ENGINE_BOARD_BYTES - ENGINE_BOARD_TILE_BYTES);
    localparam int OPERAND_BITS = 8 * int'(ENGINE_SEARCH_ON_CLOCK_BYTES);
    localparam logic [3:0] LAST_RESULT_INDEX = ENGINE_SEARCH_RESPONSE_BYTES - 4'd1;

    // Host transfers and command decoding
    EngineCommandState state;
    logic rx_accepted, tx_accepted;
    logic [7:0] cmd_opcode;
    logic [5:0] payload_byte_index;
    logic payload_invalid;
    logic [6:0] board_setup_step;

    // Scalar commands and debug snapshots share the largest scalar payload.
    logic [OPERAND_BITS-1:0] operand_bytes;

    // Command status and response to send when the controller completes
    logic [2:0] latched_error_code;
    logic search_active;
    ResponseKind pending_resp_kind;
    logic cached_result_valid, cached_result_error;

    // The result cache writer and host transmitter share the byte index.
    logic [3:0] resp_byte_index;
    ResponseKind resp_kind;
    logic [3:0] resp_status;
    logic [2:0] resp_error_code;

    // Payloads start at zero. The top quarter uses the response index directly, skipping the opcode.
    logic [7:0] scratch_ram [0:63];
    logic [5:0] ram_address;
    logic ram_read_enable, ram_write_enable;
    logic [7:0] ram_write_data, ram_read_data;

    always_ff @(posedge clk) begin
        if (ram_write_enable) scratch_ram[ram_address] <= ram_write_data;
        if (ram_read_enable) ram_read_data <= scratch_ram[ram_address];
    end

    // Encode directly from the controller's held completion; no duplicate result register bank.
    function automatic logic [7:0] search_result_byte(input logic [3:0] index);
        unique case (index)
            4'd1: return {search_resp.best_move.to_pos,
                (search_resp.best_move.from_pos == Position'(0) && search_resp.best_move.to_pos == Position'(0))
                    ? 2'b00 : search_resp.best_move.promo_piece};
            4'd2: return {2'b00, search_resp.best_move.from_pos};
            4'd3: return search_resp.score[7:0];
            4'd4: return 8'($signed(search_resp.score) >>> 8);
            4'd5: return search_resp.nodes_count[7:0];
            4'd6: return search_resp.nodes_count[15:8];
            4'd7: return search_resp.nodes_count[23:16];
            4'd8: return search_resp.nodes_count[31:24];
            4'd9: return search_resp.nodes_count[39:32];
            4'd10: return search_resp.completed_depth;
            ENGINE_SEARCH_END_INDEX: return {5'b0, search_resp.end_reason[2:0]};
            4'd12: return {search_resp.ponder_move.to_pos,
                (search_resp.ponder_move.from_pos == Position'(0) && search_resp.ponder_move.to_pos == Position'(0))
                    ? 2'b00 : search_resp.ponder_move.promo_piece};
            LAST_RESULT_INDEX: return {2'b00, search_resp.ponder_move.from_pos};
            default: return '0;
        endcase
    endfunction : search_result_byte

    // The FSM makes RAM users mutually exclusive, including cached-result output reads.
    always_comb begin
        ram_address = payload_byte_index;
        ram_read_enable = 1'b0;
        ram_write_enable = 1'b0;
        ram_write_data = rx_data;
        unique case (state)
            CMD_RECEIVE_PAYLOAD: ram_write_enable = rx_accepted;
            CMD_LOAD_READ: ram_read_enable = 1'b1;
            CMD_BOARD_READ: begin
                ram_read_enable = 1'b1;
                if (board_setup_step < BOARD_SQUARES) ram_address = board_setup_step[6:1];
                else unique case (board_setup_step[1:0])
                    2'd0: ram_address = ENGINE_BOARD_CASTLING_INDEX;
                    2'd1: ram_address = ENGINE_BOARD_TURN_INDEX;
                    2'd2: ram_address = ENGINE_BOARD_EN_PASSANT_INDEX;
                    2'd3: ram_address = ENGINE_BOARD_HALFMOVE_INDEX;
                endcase
            end
            CMD_CACHE_RESULT: begin
                ram_address = {2'b11, resp_byte_index};
                ram_write_data = search_result_byte(resp_byte_index);
                ram_write_enable = search_resp_valid;
            end
            CMD_OUTPUT_READ: begin
                ram_read_enable = 1'b1;
                ram_address = {2'b11, resp_byte_index};
            end
            default: begin end
        endcase
    end

    // Expand shared wire-format operands only at the controller boundary.
    always_comb begin
        search_req = '0;
        search_req.operation = ENGINE_CTRL_IDLE;
        search_req.board_op = BOARD_IDLE_OP;
        search_req_valid = 1'b0;
        if (state == CMD_BOARD_UPDATE) begin
            search_req_valid = 1'b1;
            search_req.operation = ENGINE_CTRL_BOARD_UPDATE;
            if (board_setup_step < BOARD_SQUARES) begin
                search_req.board_op = BOARD_SET_TILE_OP;
                search_req.move.to_pos = Position'(board_setup_step[5:0]);
                search_req.board_wr_data = {3'b0, board_setup_step[0] ? ram_read_data[7:4] : ram_read_data[3:0]};
            end else unique case (board_setup_step[1:0])
                2'd0: begin
                    search_req.board_op = BOARD_SET_CASTLING_RIGHTS_OP;
                    search_req.board_wr_data = {3'b0, ram_read_data[3:0]};
                end
                2'd1: begin
                    search_req.board_op = BOARD_SET_TURN_OP;
                    search_req.board_wr_data = {6'b0, ram_read_data[0]};
                end
                2'd2: begin
                    search_req.board_op = BOARD_SET_EN_PASSANT_OP;
                    search_req.board_wr_data = {3'b0, ram_read_data[3:0]};
                end
                2'd3: begin
                    search_req.board_op = BOARD_SET_HALFMOVE_CLOCK_OP;
                    search_req.board_wr_data = ram_read_data[6:0];
                end
            endcase
        end else if (state == CMD_ISSUE_KILL) begin
            // A completion that wins the stop race is already held for us to consume.
            search_req_valid = !search_resp_valid;
            search_req.operation = ENGINE_CTRL_KILL;
        end else if (state == CMD_ISSUE_REQUEST) begin
            search_req_valid = 1'b1;
            unique case (cmd_opcode)
                ENGINE_CMD_NEW_GAME: search_req.operation = ENGINE_CTRL_NEW_GAME;
                ENGINE_CMD_MAKE_MOVE: begin
                    search_req.operation = ENGINE_CTRL_BOARD_UPDATE;
                    search_req.board_op = BOARD_COMMIT_MOVE_OP;
                    search_req.move = Move'({operand_bytes[13:8], operand_bytes[7:2], operand_bytes[1:0]});
                end
                ENGINE_CMD_SEARCH_DEPTH: begin
                    search_req.operation = ENGINE_CTRL_SEARCH_DEPTH;
                    search_req.depth_limit = operand_bytes[7:0];
                end
                ENGINE_CMD_SEARCH_FIXED_TIME: begin
                    search_req.operation = ENGINE_CTRL_SEARCH_FIXED_TIME;
                    search_req.time_limit = operand_bytes[23:0];
                    search_req.move_overhead = operand_bytes[47:24];
                end
                ENGINE_CMD_SEARCH_ON_CLOCK: begin
                    search_req.operation = ENGINE_CTRL_SEARCH_ON_CLOCK;
                    search_req.remaining_time = operand_bytes[23:0];
                    search_req.increment = operand_bytes[47:24];
                    search_req.moves_to_go = operand_bytes[63:48];
                    search_req.move_overhead = operand_bytes[87:64];
                end
                ENGINE_CMD_SEARCH_NODES: begin
                    search_req.operation = ENGINE_CTRL_SEARCH_NODES;
                    search_req.node_limit = operand_bytes[39:0];
                end
                default: begin end
            endcase
        end
    end

    // Hold the current response byte until accepted, even if the sink waits for valid.
    assign rx_ready = rst_n && (state == CMD_IDLE || state == CMD_RECEIVE_PAYLOAD || state == CMD_WAIT_RESULT);
    assign tx_valid = rst_n && state == CMD_OUTPUT;
    assign rx_accepted = rx_valid && rx_ready;
    assign tx_accepted = tx_valid && tx_ready;
    // Replies are issued after retirement, so only ready and error can be set.
    assign resp_status = {resp_error_code != 3'd0, 2'b00, 1'b1};
    assign error_flag = latched_error_code != '0;

    // Hold live search results for caching. Drain abandoned completions in all other states
    // so a protocol error cannot leave a later command waiting behind an unaccepted response.
    always_comb begin
        search_resp_ready = 1'b1;
        if (state == CMD_WAIT_RESULT && search_active && !search_resp.error)
            search_resp_ready = 1'b0;
        if (state == CMD_CACHE_RESULT) search_resp_ready = resp_byte_index == LAST_RESULT_INDEX;
        if (state == CMD_ISSUE_KILL) search_resp_ready = 1'b0;
    end

    // Cache reads and constant/status responses share the same byte-at-a-time transmitter.
    always_comb begin
        tx_data = 'x;
        if (resp_byte_index == 4'd0) tx_data = response_opcode(resp_kind);
        else unique case (resp_kind)
            RESP_STATUS: unique case (resp_byte_index)
                4'd1: tx_data = {4'b0, resp_status};
                4'd2: tx_data = {5'b0, resp_error_code};
                4'd3: tx_data = 8'd0; // No active command when status is sent.
                default: tx_data = 'x;
            endcase
            RESP_ACK: tx_data = {4'b0, resp_status};
            RESP_ERROR: tx_data = resp_byte_index == 4'd1 ? {5'b0, resp_error_code} : {4'b0, resp_status};
            RESP_SEARCH: begin
                tx_data = cached_result_valid ? ram_read_data : 8'd0;
                if (resp_byte_index == ENGINE_SEARCH_END_INDEX && cached_result_error)
                    tx_data = ENGINE_END_ERROR;
            end
            RESP_DEBUG: unique case (resp_byte_index)
                4'd1: tx_data = debug_stat_address;
                4'd2: tx_data = operand_bytes[7:0];
                4'd3: tx_data = operand_bytes[15:8];
                4'd4: tx_data = operand_bytes[23:16];
                4'd5: tx_data = operand_bytes[31:24];
                4'd6: tx_data = operand_bytes[39:32];
                default: tx_data = 'x;
            endcase
            RESP_BUILD_INFO: begin
                // Explicit byte indices are distinct; default retains unused-index behavior.
                unique case (resp_byte_index)
                    4'd1:  tx_data = BUILD_ID[7:0];
                    4'd2:  tx_data = BUILD_ID[15:8];
                    4'd3:  tx_data = BUILD_ID[23:16];
                    4'd4:  tx_data = BUILD_ID[31:24];
                    4'd5:  tx_data = BUILD_ID[39:32];
                    4'd6:  tx_data = BUILD_ID[47:40];
                    4'd7:  tx_data = BUILD_ID[55:48];
                    4'd8:  tx_data = BUILD_ID[63:56];
                    4'd9:  tx_data = THREAD_COUNT[7:0];
                    4'd10: tx_data = CLOCK_FREQ[7:0];
                    4'd11: tx_data = CLOCK_FREQ[15:8];
                    4'd12: tx_data = CLOCK_FREQ[23:16];
                    4'd13: tx_data = CLOCK_FREQ[31:24];
                    4'd14: tx_data = STACK_DEPTH[7:0];
                    default: tx_data = 'x;
                endcase
            end

            default: tx_data = 'x;
        endcase
    end

    // Snapshot only response control; data lives in RAM or the held controller completion.
    task automatic start_response(input ResponseKind kind, input logic [2:0] code);
        resp_kind <= kind;
        resp_byte_index <= 4'd0;
        resp_error_code <= code;
        state <= CMD_OUTPUT_READ;
    endtask : start_response

    // Protocol errors leave the last completed search cache intact.
    task automatic latch_error(input logic [7:0] code);
        latched_error_code <= code[2:0];
        search_active <= 1'b0;
        start_response(RESP_ERROR, code[2:0]);
    endtask : latch_error

    // Advance a board replay only after the individual controller operation completes.
    task automatic finish_board_update();
        if (search_resp.error) latch_error(ENGINE_ERR_INTERNAL);
        else if (board_setup_step == BOARD_SETUP_STEPS - 7'd1) start_response(RESP_ACK, latched_error_code);
        else begin
            board_setup_step <= board_setup_step + 7'd1;
            state <= CMD_BOARD_READ;
        end
    endtask : finish_board_update

    // Receive one command, service its controller operations and serialize its response.
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            // Reset ownership/validity only. Every transaction sets its counters
            // and response metadata before the FSM can consume those payloads.
            state <= CMD_IDLE;
            latched_error_code <= '0;
            search_active <= 1'b0;
            cached_result_valid <= 1'b0;
            cached_result_error <= 1'b0;
            debug_stat_address <= '0;
        end else unique case (state)
            CMD_IDLE: begin
                if (rx_accepted) begin
                    cmd_opcode <= rx_data;
                    if (!command_known(rx_data)) latch_error(ENGINE_ERR_UNKNOWN_OPCODE);
                    else if (payload_length(rx_data) != 0) begin
                        payload_byte_index <= 6'd0;
                        payload_invalid <= 1'b0;
                        state <= CMD_RECEIVE_PAYLOAD;
                    end else unique case (rx_data)
                        ENGINE_CMD_GET_STATUS: start_response(RESP_STATUS, latched_error_code);
                        ENGINE_CMD_GET_SEARCH_RESULT: start_response(RESP_SEARCH, latched_error_code);
                        ENGINE_CMD_GET_BUILD_INFO: start_response(RESP_BUILD_INFO, latched_error_code);
                        ENGINE_CMD_NEW_GAME: begin
                            pending_resp_kind <= RESP_ACK;
                            state <= CMD_ISSUE_REQUEST;
                        end
                        ENGINE_CMD_KILL: begin end
                        default: latch_error(ENGINE_ERR_UNKNOWN_OPCODE);
                    endcase
                end
            end
            CMD_RECEIVE_PAYLOAD: if (rx_accepted) begin
                payload_invalid <= payload_invalid || payload_byte_invalid(cmd_opcode, payload_byte_index, rx_data);
                if (payload_byte_index == payload_length(cmd_opcode) - 6'd1) state <= CMD_PROCESS_PAYLOAD;
                else payload_byte_index <= payload_byte_index + 6'd1;
            end
            CMD_PROCESS_PAYLOAD: begin
                if (payload_invalid) latch_error(ENGINE_ERR_MALFORMED_PAYLOAD);
                else if (cmd_opcode == ENGINE_CMD_SET_BOARD) begin
                    board_setup_step <= 7'd0;
                    state <= CMD_BOARD_READ;
                end else begin
                    // Read all operand lanes in a fixed sequence; unused lanes are ignored by the opcode.
                    payload_byte_index <= 6'd0;
                    state <= CMD_LOAD_READ;
                end
            end
            CMD_LOAD_READ: state <= CMD_LOAD_LATCH;
            CMD_LOAD_LATCH: begin
                operand_bytes <= {ram_read_data, operand_bytes[OPERAND_BITS-1:8]};
                if (payload_byte_index == ENGINE_SEARCH_ON_CLOCK_BYTES - 6'd1) begin
                    if (cmd_opcode == ENGINE_CMD_GET_DEBUG_STAT) begin
                        // Byte zero is the final low byte after this last shift.
                        debug_stat_address <= operand_bytes[15:8];
                        start_response(RESP_DEBUG, latched_error_code);
                    end else begin
                        pending_resp_kind <= cmd_opcode == ENGINE_CMD_MAKE_MOVE ? RESP_ACK : RESP_SEARCH;
                        state <= CMD_ISSUE_REQUEST;
                    end
                end else begin
                    payload_byte_index <= payload_byte_index + 6'd1;
                    state <= CMD_LOAD_READ;
                end
            end
            CMD_BOARD_READ: state <= CMD_BOARD_UPDATE;
            CMD_BOARD_UPDATE: if (search_req_ready) begin
                if (search_resp_valid) finish_board_update();
                else state <= CMD_BOARD_WAIT;
            end
            CMD_BOARD_WAIT: if (search_resp_valid) finish_board_update();
            CMD_ISSUE_REQUEST: if (search_req_ready) begin
                search_active <= pending_resp_kind == RESP_SEARCH;
                if (cmd_opcode == ENGINE_CMD_NEW_GAME) begin
                    latched_error_code <= '0;
                    cached_result_valid <= 1'b0;
                    cached_result_error <= 1'b0;
                end
                state <= CMD_WAIT_RESULT;
            end
            CMD_WAIT_RESULT: begin
                if (rx_accepted && !(search_active && rx_data == ENGINE_CMD_KILL))
                    latch_error(ENGINE_ERR_MALFORMED_PAYLOAD);
                else if (search_resp_valid) begin
                    if (search_resp.error) begin
                        // A failed search supersedes the previous result. Other commands preserve it.
                        if (search_active) begin
                            cached_result_valid <= 1'b0;
                            cached_result_error <= 1'b1;
                        end
                        latch_error(ENGINE_ERR_INTERNAL);
                    end else if (search_active) begin
                        if (rx_accepted) pending_resp_kind <= RESP_STATUS;
                        resp_byte_index <= 4'd1;
                        state <= CMD_CACHE_RESULT;
                    end else start_response(pending_resp_kind, latched_error_code);
                end else if (rx_accepted) begin
                    pending_resp_kind <= RESP_STATUS;
                    state <= CMD_ISSUE_KILL;
                end
            end
            CMD_ISSUE_KILL: if (search_req_ready || search_resp_valid) state <= CMD_WAIT_RESULT;
            CMD_CACHE_RESULT: if (search_resp_valid) begin
                if (resp_byte_index == LAST_RESULT_INDEX) begin
                    cached_result_valid <= 1'b1;
                    cached_result_error <= 1'b0;
                    search_active <= 1'b0;
                    start_response(pending_resp_kind, latched_error_code);
                end else resp_byte_index <= resp_byte_index + 4'd1;
            end
            CMD_OUTPUT_READ: begin
                // Reuse the completed command's operand storage so all five debug
                // bytes come from one counter sample, even under backpressure.
                if (resp_kind == RESP_DEBUG && resp_byte_index == 0)
                    operand_bytes[39:0] <= debug_stat_value;
                state <= CMD_OUTPUT;
            end
            CMD_OUTPUT: if (tx_accepted) begin
                if (resp_byte_index == response_length(resp_kind) - 4'd1) state <= CMD_IDLE;
                else begin
                    resp_byte_index <= resp_byte_index + 4'd1;
                    state <= CMD_OUTPUT_READ;
                end
            end
            default: latch_error(ENGINE_ERR_INTERNAL);
        endcase
    end
endmodule : engine_command_layer
