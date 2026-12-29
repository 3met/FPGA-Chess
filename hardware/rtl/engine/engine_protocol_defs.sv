// Byte encodings shared with the host.
package engine_protocol_defs;

    // Command opcodes
    localparam logic [7:0] ENGINE_CMD_GET_STATUS        = 8'h00;
    localparam logic [7:0] ENGINE_CMD_SET_BOARD         = 8'h01;
    localparam logic [7:0] ENGINE_CMD_MAKE_MOVE         = 8'h02;
    localparam logic [7:0] ENGINE_CMD_NEW_GAME          = 8'h04;
    localparam logic [7:0] ENGINE_CMD_SEARCH_DEPTH      = 8'h10;
    localparam logic [7:0] ENGINE_CMD_SEARCH_FIXED_TIME = 8'h11;
    localparam logic [7:0] ENGINE_CMD_SEARCH_ON_CLOCK   = 8'h12;
    localparam logic [7:0] ENGINE_CMD_SEARCH_NODES      = 8'h13;
    localparam logic [7:0] ENGINE_CMD_KILL              = 8'h1f;
    localparam logic [7:0] ENGINE_CMD_GET_SEARCH_RESULT = 8'h20;
    localparam logic [7:0] ENGINE_CMD_GET_DEBUG_STAT    = 8'h21;
    localparam logic [7:0] ENGINE_CMD_GET_BUILD_INFO    = 8'h22;

    // Response identifiers and lengths
    localparam logic [7:0] ENGINE_RESP_STATUS        = 8'h80;
    localparam logic [7:0] ENGINE_RESP_ACK           = 8'h81;
    localparam logic [7:0] ENGINE_RESP_SEARCH_RESULT = 8'h82;
    localparam logic [7:0] ENGINE_RESP_DEBUG_STAT    = 8'h84;
    localparam logic [7:0] ENGINE_RESP_BUILD_INFO    = 8'h85;
    localparam logic [7:0] ENGINE_RESP_ERROR         = 8'hff;
    localparam logic [3:0] ENGINE_SEARCH_RESPONSE_BYTES = 4'd14;

    // Debug statistic addresses
    localparam logic [7:0] ENGINE_STAT_ENABLED          = 8'd0;
    localparam logic [7:0] ENGINE_STAT_THREAD_COUNT     = 8'd1;
    localparam logic [7:0] ENGINE_STAT_PHASE_COUNT      = 8'd2;
    localparam logic [7:0] ENGINE_STAT_TT_LOOKUPS       = 8'd3;
    localparam logic [7:0] ENGINE_STAT_TT_HITS          = 8'd4;
    localparam logic [7:0] ENGINE_STAT_TT_CACHE_LOOKUPS = 8'd5;
    localparam logic [7:0] ENGINE_STAT_TT_CACHE_HITS    = 8'd6;
    localparam logic [7:0] ENGINE_STAT_PHASE_BASE       = 8'd16;
    localparam logic [7:0] ENGINE_STAT_MOVE_NOISY       = 8'd176;
    localparam logic [7:0] ENGINE_STAT_MOVE_QUIET       = 8'd177;
    localparam logic [7:0] ENGINE_STAT_MOVE_DESTINATIONS = 8'd178;
    localparam logic [7:0] ENGINE_STAT_MOVE_CANDIDATES  = 8'd179;
    localparam logic [7:0] ENGINE_STAT_HISTORY_LOOKUPS  = 8'd180;
    localparam logic [7:0] ENGINE_STAT_MOVE_GEN_CYCLES  = 8'd181;
    localparam logic [7:0] ENGINE_STAT_MOVE_OVERFLOW    = 8'd182;
    localparam logic [7:0] ENGINE_STAT_BUCKET_COUNT_BASE = 8'd200;
    localparam logic [7:0] ENGINE_STAT_BUCKET_HIGH_BASE = 8'd208;
    localparam logic [7:0] ENGINE_STAT_ACTIVE_PST_FIRST = 8'd240;
    localparam logic [7:0] ENGINE_STAT_ACTIVE_PST_ENDGAME = 8'd241;
    localparam int ENGINE_STAT_PHASE_COUNT_VALUE = 10;

    // Error codes
    localparam logic [7:0] ENGINE_ERR_NONE              = 8'd0;
    localparam logic [7:0] ENGINE_ERR_UNKNOWN_OPCODE    = 8'd1;
    localparam logic [7:0] ENGINE_ERR_MALFORMED_PAYLOAD = 8'd2;
    localparam logic [7:0] ENGINE_ERR_INTERNAL          = 8'd5;

    // Payload sizes and byte offsets in the host's packed board.
    localparam logic [5:0] ENGINE_SEARCH_ON_CLOCK_BYTES = 6'd11;
    localparam logic [5:0] ENGINE_BOARD_TILE_BYTES = 6'd32;
    localparam logic [5:0] ENGINE_BOARD_CASTLING_INDEX = ENGINE_BOARD_TILE_BYTES;
    localparam logic [5:0] ENGINE_BOARD_EN_PASSANT_INDEX = ENGINE_BOARD_TILE_BYTES + 6'd1;
    localparam logic [5:0] ENGINE_BOARD_TURN_INDEX = ENGINE_BOARD_TILE_BYTES + 6'd2;
    localparam logic [5:0] ENGINE_BOARD_HALFMOVE_INDEX = ENGINE_BOARD_TILE_BYTES + 6'd3;
    localparam logic [5:0] ENGINE_BOARD_BYTES = ENGINE_BOARD_HALFMOVE_INDEX + 6'd1;
    localparam logic [3:0] ENGINE_SEARCH_END_INDEX = 4'd11;

    typedef enum logic [2:0] {
        RESP_NONE, RESP_STATUS, RESP_ACK, RESP_SEARCH,
        RESP_DEBUG, RESP_ERROR, RESP_BUILD_INFO
    } ResponseKind;

    // Reject unknown host commands before receiving any payload.
    function automatic logic command_known(input logic [7:0] opcode);
        // Command opcodes are distinct; default retains handling of other bytes.
        unique case (opcode)
            ENGINE_CMD_GET_STATUS,
            ENGINE_CMD_SET_BOARD,
            ENGINE_CMD_MAKE_MOVE,
            ENGINE_CMD_NEW_GAME,
            ENGINE_CMD_SEARCH_DEPTH,
            ENGINE_CMD_SEARCH_FIXED_TIME,
            ENGINE_CMD_SEARCH_ON_CLOCK,
            ENGINE_CMD_SEARCH_NODES,
            ENGINE_CMD_KILL,
            ENGINE_CMD_GET_SEARCH_RESULT,
            ENGINE_CMD_GET_DEBUG_STAT,
            ENGINE_CMD_GET_BUILD_INFO: return 1'b1;
            default: return 1'b0;
        endcase
    endfunction : command_known

    // Count payload bytes following the command opcode.
    function automatic logic [5:0] payload_length(input logic [7:0] opcode);
        // Command opcodes are distinct; default retains handling of other bytes.
        unique case (opcode)
            ENGINE_CMD_SET_BOARD:         return ENGINE_BOARD_BYTES;
            ENGINE_CMD_MAKE_MOVE:         return 6'd2;
            ENGINE_CMD_SEARCH_DEPTH:      return 6'd1;
            ENGINE_CMD_SEARCH_FIXED_TIME: return 6'd6;
            ENGINE_CMD_SEARCH_ON_CLOCK:   return ENGINE_SEARCH_ON_CLOCK_BYTES;
            ENGINE_CMD_SEARCH_NODES:      return 6'd5;
            ENGINE_CMD_GET_DEBUG_STAT:    return 6'd1;
            default:                      return 6'd0;
        endcase
    endfunction : payload_length

    // Count the full response including its leading opcode.
    function automatic logic [3:0] response_length(input ResponseKind kind);
        // Response kinds have distinct encodings.
        unique case (kind)
            RESP_STATUS: return 4'd4;
            RESP_ACK:    return 4'd2;
            RESP_SEARCH: return ENGINE_SEARCH_RESPONSE_BYTES;
            RESP_DEBUG:  return 4'd7;
            RESP_ERROR:  return 4'd3;
            RESP_BUILD_INFO: return 4'd15;
            default:     return 4'd0;
        endcase
    endfunction : response_length

    // Select the first byte of the host response.
    function automatic logic [7:0] response_opcode(input ResponseKind kind);
        // Response kinds have distinct encodings.
        unique case (kind)
            RESP_STATUS: return ENGINE_RESP_STATUS;
            RESP_ACK:    return ENGINE_RESP_ACK;
            RESP_SEARCH: return ENGINE_RESP_SEARCH_RESULT;
            RESP_DEBUG:  return ENGINE_RESP_DEBUG_STAT;
            RESP_ERROR:  return ENGINE_RESP_ERROR;
            RESP_BUILD_INFO: return ENGINE_RESP_BUILD_INFO;
            default:     return 8'h00;
        endcase
    endfunction : response_opcode

    // Check reserved fields as each payload byte arrives.
    function automatic logic payload_byte_invalid(
        input logic [7:0] opcode,
        input logic [5:0] byte_index,
        input logic [7:0] value
    );
        // Command opcodes are distinct; default retains handling of other bytes.
        unique case (opcode)
            ENGINE_CMD_SET_BOARD: begin
                if (byte_index < ENGINE_BOARD_TILE_BYTES) begin
                    return (value[2:0] == chess_defs::SPARE_PIECE) || (value[6:4] == chess_defs::SPARE_PIECE);
                end
                if (byte_index == ENGINE_BOARD_CASTLING_INDEX || byte_index == ENGINE_BOARD_EN_PASSANT_INDEX) begin
                    return value[7:4] != 4'b0000;
                end
                if (byte_index == ENGINE_BOARD_TURN_INDEX) begin
                    return value[7:1] != 7'b0000000;
                end
                if (byte_index == ENGINE_BOARD_HALFMOVE_INDEX) begin
                    return value[7] != 1'b0;
                end
                return 1'b0;
            end

            ENGINE_CMD_MAKE_MOVE: begin
                return byte_index == 6'd1 && value[7:6] != 2'b00;
            end

            default: return 1'b0;
        endcase
    endfunction : payload_byte_invalid

endpackage : engine_protocol_defs
