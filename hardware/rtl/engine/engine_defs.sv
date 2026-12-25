// Command sequencing and the internal search interface.
package engine_defs;

    import chess_defs::*;
    import engine_types::*;
    import board_update_pipeline_defs::*;

    // Search termination reasons are returned directly to the host.
    localparam logic [7:0] ENGINE_END_NORMAL      = 8'd0;
    localparam logic [7:0] ENGINE_END_DEPTH_LIMIT = 8'd1;
    localparam logic [7:0] ENGINE_END_TIME_LIMIT  = 8'd2;
    localparam logic [7:0] ENGINE_END_NODE_LIMIT  = 8'd3;
    localparam logic [7:0] ENGINE_END_KILLED      = 8'd4;
    localparam logic [7:0] ENGINE_END_ERROR       = 8'd5;

    // Shared FSM type keeps profiler decoding tied to the implementation.
    typedef enum logic [3:0] {
        CMD_IDLE, CMD_RECEIVE_PAYLOAD, CMD_PROCESS_PAYLOAD,
        CMD_LOAD_READ, CMD_LOAD_LATCH, CMD_BOARD_READ, CMD_BOARD_UPDATE,
        CMD_BOARD_WAIT, CMD_ISSUE_REQUEST, CMD_WAIT_RESULT, CMD_ISSUE_KILL,
        CMD_CACHE_RESULT, CMD_OUTPUT_READ, CMD_OUTPUT
    } EngineCommandState;

    // Commands submitted to the search master.
    typedef enum logic [3:0] {
        ENGINE_CTRL_IDLE,
        ENGINE_CTRL_BOARD_UPDATE,
        ENGINE_CTRL_NEW_GAME,
        ENGINE_CTRL_SEARCH_DEPTH,
        ENGINE_CTRL_SEARCH_FIXED_TIME,
        ENGINE_CTRL_SEARCH_ON_CLOCK,
        ENGINE_CTRL_SEARCH_NODES,
        ENGINE_CTRL_PERFT,
        ENGINE_CTRL_KILL
    } EngineControllerOp;

    typedef struct packed {
        EngineControllerOp operation;
        BoardOp board_op;
        Move move;
        logic [6:0] board_wr_data;
        TimeType time_limit;
        TimeType move_overhead;
        TimeType remaining_time;
        TimeType increment;
        logic [15:0] moves_to_go;
        logic [7:0] depth_limit;
        NodeCountType node_limit;
    } EngineControllerRequest;

    typedef struct packed {
        logic error;
        Move best_move;
        Move ponder_move;
        EvalScore score;
        NodeCountType nodes_count;
        logic [7:0] completed_depth;
        logic [7:0] end_reason;
    } EngineControllerResponse;

endpackage : engine_defs
