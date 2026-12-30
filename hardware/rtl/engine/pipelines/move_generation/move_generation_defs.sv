// Definitions for streamed move generation and bucketed move ordering.
package move_generation_defs;

    import chess_defs::*;

    // Bucket storage and ordering
    localparam int MOVE_BUCKET_COUNT = 8;
    // External bucket-relative pointers include the one-past-last entry.
    // Device configurations must keep every partition below 2**11 entries.
    localparam int MOVE_BUCKET_TOP_BITS = 11;

    typedef logic [$clog2(MOVE_BUCKET_COUNT)-1:0] MoveBucketIndex;
    typedef logic [MOVE_BUCKET_TOP_BITS-1:0] MoveBucketTop;
    typedef logic [MOVE_BUCKET_COUNT-1:0][MOVE_BUCKET_TOP_BITS-1:0] MoveBucketTops;
    typedef logic [MOVE_BUCKET_COUNT-1:0] MoveBucketMask;

    // Move memory owns the bucket cursor so callers only request the next move.
    typedef enum logic [2:0] {
        MOVE_MEMORY_GOOD_NOISY = 3'd0,
        MOVE_MEMORY_WAIT_QUIET = 3'd1,
        MOVE_MEMORY_QUIET = 3'd2,
        MOVE_MEMORY_BAD_NOISY = 3'd3,
        MOVE_MEMORY_LOW_QUIET = 3'd4,
        MOVE_MEMORY_DONE = 3'd6,
        MOVE_MEMORY_INITIALIZED = 3'd5
    } MoveMemoryPhase;

    // Four quiet groups share eight slots with four capture groups.
    localparam MoveBucketIndex BAD_NOISY_LOW_BUCKET = MoveBucketIndex'(1);
    localparam MoveBucketIndex BAD_NOISY_HIGH_BUCKET = MoveBucketIndex'(2);
    localparam MoveBucketIndex QUIET_LOW_BUCKET = MoveBucketIndex'(0);
    localparam MoveBucketIndex QUIET_MEDIUM_BUCKET = MoveBucketIndex'(3);
    localparam MoveBucketIndex QUIET_HIGH_BUCKET = MoveBucketIndex'(4);
    localparam MoveBucketIndex QUIET_HIGHEST_BUCKET = MoveBucketIndex'(5);
    localparam MoveBucketIndex GOOD_NOISY_LOW_BUCKET = MoveBucketIndex'(6);
    localparam MoveBucketIndex GOOD_NOISY_HIGH_BUCKET = MoveBucketIndex'(7);

    localparam MoveBucketMask GOOD_NOISY_BUCKET_MASK = MoveBucketMask'(8'b1100_0000);
    localparam MoveBucketMask QUIET_BUCKET_MASK = MoveBucketMask'(8'b0011_1001);
    localparam MoveBucketMask BAD_NOISY_BUCKET_MASK = MoveBucketMask'(8'b0000_0110);
    localparam MoveBucketMask REGULAR_QUIET_BUCKET_MASK = MoveBucketMask'(8'b0011_1000);
    localparam MoveBucketMask LOW_QUIET_BUCKET_MASK = MoveBucketMask'(8'b0000_0001);
    localparam MoveBucketMask ALL_BUCKET_MASK = MoveBucketMask'('1);

    // Nearest occupant on a destination ray. Adjacent pieces have distance zero.
    typedef struct packed {
        Tile tile;
        logic [2:0] distance;
    } RayRecord;

    localparam RayRecord NULL_RAY = RayRecord'({EMPTY_TILE, 3'd0});

    // Each generation lane handles one fixed class of moves.
    typedef enum logic {
        NOISY_MOVES,
        QUIET_MOVES
    } MoveGenerationClass;

    typedef enum logic [2:0] {
        MOVE_ORDER_DIRECT,
        MOVE_ORDER_GENERATE_NOISY,
        MOVE_ORDER_GOOD_NOISY,
        MOVE_ORDER_GENERATE_QUIET,
        MOVE_ORDER_QUIET,
        MOVE_ORDER_BAD_NOISY,
        MOVE_ORDER_LOW_QUIET,
        MOVE_ORDER_DONE
    } MoveOrderState;

    // Shared history FSM type prevents testbench encoding assumptions.
    typedef enum logic [1:0] {
        HISTORY_UPDATE_IDLE,
        HISTORY_UPDATE_READ,
        HISTORY_UPDATE_CAPTURE,
        HISTORY_UPDATE_WRITE
    } HistoryUpdateState;

    // Shared FSM type keeps profiler decoding tied to the implementation.
    typedef enum logic [2:0] {
        GEN_IDLE,
        GEN_PREPARE_DEST,
        GEN_SELECT_DEST,
        GEN_EXPAND_SOURCE,
        GEN_BUILD_CONTEXT,
        GEN_PREPARE_SOURCE,
        GEN_CASTLE,
        GEN_FINISH
    } GeneratorState;

endpackage : move_generation_defs
