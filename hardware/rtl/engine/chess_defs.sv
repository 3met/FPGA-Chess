// By Emet Behrendt

// Shared chess representations and evaluation ranges.
package chess_defs;

    // Pieces and colors
    typedef enum logic {
        WHITE, BLACK
    } Color;

    localparam Color UNKNOWN_COLOR = Color'(1'bx);

    typedef enum logic [2:0] {
        NULL_PIECE,
        PAWN,
        KNIGHT,
        BISHOP,
        ROOK,
        QUEEN,
        KING,
        SPARE_PIECE
    } PieceType;

    typedef struct packed {
        Color piece_color;
        PieceType piece_type;
    } Tile;

    localparam Tile EMPTY_TILE   = Tile'({UNKNOWN_COLOR, NULL_PIECE});
    localparam Tile WHITE_PAWN   = Tile'({WHITE, PAWN});
    localparam Tile WHITE_KNIGHT = Tile'({WHITE, KNIGHT});
    localparam Tile WHITE_BISHOP = Tile'({WHITE, BISHOP});
    localparam Tile WHITE_ROOK   = Tile'({WHITE, ROOK});
    localparam Tile WHITE_QUEEN  = Tile'({WHITE, QUEEN});
    localparam Tile WHITE_KING   = Tile'({WHITE, KING});
    localparam Tile BLACK_PAWN   = Tile'({BLACK, PAWN});
    localparam Tile BLACK_KNIGHT = Tile'({BLACK, KNIGHT});
    localparam Tile BLACK_BISHOP = Tile'({BLACK, BISHOP});
    localparam Tile BLACK_ROOK   = Tile'({BLACK, ROOK});
    localparam Tile BLACK_QUEEN  = Tile'({BLACK, QUEEN});
    localparam Tile BLACK_KING   = Tile'({BLACK, KING});

    // Board coordinates and directions
    typedef logic [5:0] Position;
    // Cached king squares indexed by Color.
    typedef logic [1:0][5:0] KingPositions;
    typedef logic [2:0] BoardRank;
    typedef logic [2:0] BoardFile;

    typedef enum logic [2:0] {
        NORTH, NORTH_EAST, EAST, SOUTH_EAST, SOUTH, SOUTH_WEST, WEST, NORTH_WEST
    } Direction;

    // Offsets wrap modulo 64. Check rank and file boundaries before using the square.
    localparam logic signed [5:0] DIST_SHIFT[8][8] = '{
        '{6'd0, 6'd8, 6'd16, 6'd24, 6'd32, 6'd40, 6'd48, 6'd56},
        '{6'd0, 6'd9, 6'd18, 6'd27, 6'd36, 6'd45, 6'd54, 6'd63},
        '{6'd0, 6'd1, 6'd2, 6'd3, 6'd4, 6'd5, 6'd6, 6'd7},
        '{6'd0, -6'd7, -6'd14, -6'd21, -6'd28, -6'd35, -6'd42, -6'd49},
        '{6'd0, -6'd8, -6'd16, -6'd24, -6'd32, -6'd40, -6'd48, -6'd56},
        '{6'd0, -6'd9, -6'd18, -6'd27, -6'd36, -6'd45, -6'd54, -6'd63},
        '{6'd0, -6'd1, -6'd2, -6'd3, -6'd4, -6'd5, -6'd6, -6'd7},
        '{6'd0, 6'd7, 6'd14, 6'd21, 6'd28, 6'd35, 6'd42, 6'd49}
    };

    typedef enum logic [2:0] {
        NNE, NEE, SEE, SSE, SSW, SWW, NWW, NNW
    } KnightDirection;

    localparam logic signed [5:0] KNIGHT_SHIFT[8] = '{
        6'd17, 6'd10, -6'd6, -6'd15, -6'd17, -6'd10, 6'd6, 6'd15
    };

    // Moves and special moves
    typedef enum logic [1:0] {
        PROMO_QUEEN, PROMO_KNIGHT, PROMO_ROOK, PROMO_BISHOP
    } PromoType;

    typedef struct packed {
        Position from_pos;
        Position to_pos;
        PromoType promo_piece;
    } Move;

    // The promotion bits are ignored when both squares are zero.
    localparam Move NULL_MOVE = Move'({6'd0, 6'd0, 2'dx});

    typedef struct packed {
        logic white_kingside;
        logic white_queenside;
        logic black_kingside;
        logic black_queenside;
    } CastlingRights;

    typedef logic [6:0] HalfmoveClock;

    // Board representation
    // Standard chess starts with 32 pieces; six bits include the full endpoint.
    localparam int MAX_BOARD_PIECES = 32;
    typedef logic [$clog2(MAX_BOARD_PIECES + 1)-1:0] PieceCount;

    typedef struct packed {
        Tile [63:0] tiles;
        KingPositions king_positions;
        Color turn;
        CastlingRights castling_rights;
        logic has_ep;
        BoardFile ep_file;
        HalfmoveClock halfmove_clock;
    } FullBoard;

    // Zobrist hashing
    typedef logic [63:0] ZobristKey;
    typedef logic [$bits(Tile) + $bits(Position) - 1:0] ZobristFeature;

    // Evaluation and score representation
    // Search values include finite evaluations, mate distances, and infinity.
    typedef logic signed [12:0] EvalScore;

    localparam EvalScore MAX_EVAL_SCORE = EvalScore'(2 ** ($bits(EvalScore)-1) - 1);
    localparam EvalScore MIN_EVAL_SCORE = -MAX_EVAL_SCORE;
    // Infinity is followed by exactly 255 mate distances, then finite scores.
    localparam int MAX_MATE_DISTANCE = 255;
    localparam EvalScore MAX_NON_MATE_EVAL_SCORE = MAX_EVAL_SCORE - EvalScore'(MAX_MATE_DISTANCE + 1);
    localparam EvalScore MATE_THRESHOLD = MAX_NON_MATE_EVAL_SCORE + EvalScore'(1);
    localparam EvalScore MATE_SCORE = MAX_EVAL_SCORE - EvalScore'(1);
    localparam EvalScore DRAW_EVAL_SCORE = EvalScore'(0);

    // PST ROM entries are individually small; expand them before accumulating.
    typedef logic signed [9:0] PstScore;
    // Evaluation constants derive from the selected quantized model file.
    localparam int PST_EVAL_BOUND = rtl_config::PST_EVAL_BOUND;
    localparam int PST_EVAL_BITS = $clog2(PST_EVAL_BOUND + 1) + 1;
    localparam EvalScore PIECE_VALS_128[8] = rtl_config::PIECE_VALS_128;
    localparam EvalScore PIECE_VALS_ENDGAME_128[8] = rtl_config::PIECE_VALS_ENDGAME_128;

    // Legal promotions bound incremental totals; never saturate reversible sums.
    typedef logic signed [PST_EVAL_BITS-1:0] PstEvalScore;
    typedef struct packed {
        PstEvalScore first;
        PstEvalScore endgame;
    } PstEvalPair;

endpackage : chess_defs
