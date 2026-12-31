// Definitions for streamed move generation and bucketed move ordering.
package move_generation_defs;

    import chess_defs::*;

    // Bucket storage and ordering
    localparam int MOVE_BUCKET_COUNT = 8;
    localparam int BUFFER_CAPACITY[MOVE_BUCKET_COUNT] = engine_config::MOVE_BUFFER_CAPACITIES;

    // Each counter includes its full partition size.
    function automatic int bucket_bits(input int bucket);
        return $clog2(BUFFER_CAPACITY[bucket] + 1);
    endfunction

    // Internal counts share a width for dynamic selection. Frames pack each field separately.
    function automatic int max_count_bits();
        int width;
        width = 1;
        for (int i = 0; i < MOVE_BUCKET_COUNT; i++)
            if (bucket_bits(i) > width) width = bucket_bits(i);
        return width;
    endfunction
    localparam int MOVE_BUCKET_COUNT_BITS = max_count_bits();
    localparam int FRAME_BITS = bucket_bits(0)+bucket_bits(1)+bucket_bits(2)+bucket_bits(3)
        +bucket_bits(4)+bucket_bits(5)+bucket_bits(6)+bucket_bits(7);
    typedef logic [FRAME_BITS-1:0] PackedCounts;
    typedef logic [MOVE_BUCKET_COUNT_BITS+1:0] LaneCount;

    typedef logic [$clog2(MOVE_BUCKET_COUNT)-1:0] MoveBucketIndex;
    typedef logic [MOVE_BUCKET_COUNT_BITS-1:0] MoveBucketCount;
    typedef logic [MOVE_BUCKET_COUNT-1:0][MOVE_BUCKET_COUNT_BITS-1:0] MoveBucketCounts;
    typedef logic [MOVE_BUCKET_COUNT-1:0] MoveBucketMask;

    // The head is held until board acceptance. Waiting never indicates exhaustion.
    typedef enum logic [1:0] {
        MOVE_WAITING, MOVE_AVAILABLE, MOVE_NEED_QUIET, MOVE_EXHAUSTED
    } MoveStatus;

    typedef struct packed {
        MoveStatus status;
        Move move;
        MoveBucketIndex bucket;
    } MoveHead;

    // Constant slices remove unused high bits from the frozen count RAM.
    function automatic PackedCounts pack_counts(input MoveBucketCounts counts);
        automatic PackedCounts bits = '0;
        automatic int offset = 0;
        for (int i = 0; i < MOVE_BUCKET_COUNT; i++) begin
            bits |= (PackedCounts'(counts[i]) & PackedCounts'((1 << bucket_bits(i))-1)) << offset;
            offset += bucket_bits(i);
        end
        return bits;
    endfunction

    // Restore a common width for the live selector.
    function automatic MoveBucketCounts unpack_counts(input PackedCounts bits);
        automatic MoveBucketCounts counts = '0;
        automatic int offset = 0;
        for (int i = 0; i < MOVE_BUCKET_COUNT; i++) begin
            counts[i] = MoveBucketCount'(bits >> offset) & MoveBucketCount'((1 << bucket_bits(i))-1);
            offset += bucket_bits(i);
        end
        return counts;
    endfunction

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
