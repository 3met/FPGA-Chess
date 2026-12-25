// By Emet Behrendt

package board_update_pipeline_defs;

    import chess_defs::*;

    // Stage 0 captures the request, table plans, and special-move masks; stage
    // 1 aligns synchronous outputs and checks king safety; stage 2 registers
    // the transformed board and its check flags.
    localparam int BOARD_UPDATE_PIPELINE_STAGE_CNT = 3;

    typedef enum logic [3:0] {
        BOARD_PUSH_MOVE_OP,   // A move made during a search
        BOARD_COMMIT_MOVE_OP, // A move made to simply update the board
        BOARD_SET_TILE_OP,
        BOARD_SET_TURN_OP,
        BOARD_SET_CASTLING_RIGHTS_OP,
        BOARD_SET_EN_PASSANT_OP,
        BOARD_SET_HALFMOVE_CLOCK_OP,
        BOARD_REVERSE_MOVE_OP,
        BOARD_PUSH_NULL_OP,   // A synthetic null move made only by search
        BOARD_IDLE_OP
    } BoardOp;

    typedef enum logic [1:0] {
        NORM_MOVE,   // Move is a normal move
        PROMO_MOVE,  // Move is promotion
        EP_MOVE,     // Move is an en passant capture
        CASTLE_MOVE  // Move is a castle
    } MoveFlag;

    // Undo metadata saves the previous rights, en passant state and halfmove clock.
    typedef struct packed {
        Position from_pos;
        Position to_pos;
        PieceType captured_piece; // NULL_PIECE for non-captures and en passant
        CastlingRights castling_rights;
        MoveFlag move_flag;
        logic has_ep;
        BoardFile ep_file;
        HalfmoveClock halfmove_clock;
    } MoveRecord;

endpackage : board_update_pipeline_defs
