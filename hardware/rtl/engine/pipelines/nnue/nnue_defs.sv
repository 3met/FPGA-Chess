// NNUE dimensions, feature addressing and accumulator updates.
package nnue_defs;

    import chess_defs::*;
    import engine_types::*;
    import evaluation_config::NNUE_ACCUMULATOR_COUNT;
    import evaluation_config::NNUE_OUTPUT_BUCKET_COUNT;

    // Accumulator cache and model dimensions
    typedef logic [$clog2(engine_config::NNUE_CACHE_ENTRIES)-1:0] NnueSlot;

    localparam int NNUE_FEATURE_COUNT = 2 * 6 * 64;
    localparam int NNUE_FEATURE_WEIGHT_BITS = 2;
    localparam int NNUE_FEATURE_ROW_BITS = NNUE_ACCUMULATOR_COUNT * NNUE_FEATURE_WEIGHT_BITS;
    localparam int NNUE_STATE_VALUE_COUNT = 2 * NNUE_ACCUMULATOR_COUNT;
    localparam int NNUE_ACTIVATION_BITS = 4;
    localparam int NNUE_OUTPUT_WEIGHT_BITS = 4;
    localparam int NNUE_OUTPUT_BIAS_BITS = 6;
    // SCReLU is 0..15; retain every dot-product result before combining with PST.
    localparam int NNUE_CORRECTION_NEGATIVE_BOUND = NNUE_STATE_VALUE_COUNT * 15 * (1 << (NNUE_OUTPUT_WEIGHT_BITS - 1));
    localparam int NNUE_CORRECTION_POSITIVE_BOUND = NNUE_STATE_VALUE_COUNT * 15 * ((1 << (NNUE_OUTPUT_WEIGHT_BITS - 1)) - 1) + (1 << NNUE_OUTPUT_BIAS_BITS) - 1;
    localparam int NNUE_CORRECTION_BOUND =
        NNUE_CORRECTION_NEGATIVE_BOUND > NNUE_CORRECTION_POSITIVE_BOUND
        ? NNUE_CORRECTION_NEGATIVE_BOUND : NNUE_CORRECTION_POSITIVE_BOUND;
    typedef logic signed [$clog2(NNUE_CORRECTION_BOUND + 1):0] NnueCorrection;
    localparam int NNUE_OUTPUT_MAC_LANES = 256;
    localparam int NNUE_OUTPUT_MAC_CYCLES = (NNUE_STATE_VALUE_COUNT + NNUE_OUTPUT_MAC_LANES - 1) / NNUE_OUTPUT_MAC_LANES;
    typedef logic [(NNUE_OUTPUT_BUCKET_COUNT <= 1 ? 1 : $clog2(NNUE_OUTPUT_BUCKET_COUNT))-1:0] NnueOutputBucket;

    // Select the model output head for the remaining material.
    function automatic NnueOutputBucket nnue_output_bucket(input PieceCount piece_count);
        automatic int count = int'(piece_count) > MAX_BOARD_PIECES ? MAX_BOARD_PIECES : int'(piece_count);
        return NnueOutputBucket'(evaluation_config::NNUE_OUTPUT_BUCKET_MAP[count*$bits(NnueOutputBucket) +: $bits(NnueOutputBucket)]);
    endfunction

    typedef logic [$clog2(NNUE_FEATURE_COUNT)-1:0] NnueFeatureIndex;
    // Training penalizes values outside signed six-bit state. Modular updates
    // preserve exact inverse deltas if an extreme still wraps.
    localparam int NNUE_ACCUMULATOR_BITS = 6;
    localparam int NNUE_ACCUMULATOR_BIAS_BITS = 6;
    typedef logic signed [NNUE_ACCUMULATOR_BITS-1:0] NnueAccumulator;
    // Each perspective sees its own pieces first, followed by enemy pieces,
    // over six piece types and 64 vertically oriented squares: 2*6*64 rows.
    function automatic NnueFeatureIndex nnue_feature_index(
        input Position piece_square,
        input Tile piece,
        input Color perspective
    );
        automatic Position oriented_square = (perspective == WHITE)
            ? piece_square : Position'(piece_square ^ 6'b111000);
        automatic logic [3:0] category = 4'(piece.piece_type - PAWN)
            + (piece.piece_color == perspective ? 4'd0 : 4'd6);
        return NnueFeatureIndex'(int'(category) * 64 + int'(oriented_square));
    endfunction

    // Opposite colors on the same file separate the arriving piece and victim,
    // including en passant. Both castles touch two files in each bank.
    function automatic int nnue_feature_bank(input NnueFeatureIndex feature);
        automatic logic bank = feature[1] ^ (feature[9:6] >= 4'd6);
        return int'(bank);
    endfunction

    localparam int NNUE_ZERO_FEATURE_ROW = 0;
    localparam int NNUE_FEATURE_BANK_ROW_COUNT = 1 + 2 * (24 + 5 * 32);

    // Drop the bank-select file bit. Each pawn end rank omitted before this
    // feature saves four rows per bank. Row zero supplies unused read ports.
    function automatic int nnue_feature_bank_row(input NnueFeatureIndex feature);
        automatic logic [3:0] category = feature[9:6];
        automatic logic [2:0] rank = feature[5:3];
        automatic logic [8:0] row = {feature[9:2], feature[0]};
        automatic int skipped;
        if ((category == 0 || category == 6) && (rank == 0 || rank == 7))
            return NNUE_ZERO_FEATURE_ROW;
        if (category == 0) skipped = 4;
        else if (category < 6) skipped = 8;
        else if (category == 6) skipped = 12;
        else skipped = 16;
        return int'(row) + 1 - skipped;
    endfunction

    // One physical update to a cached accumulator pair.
    typedef struct packed {
        ThreadID thread_id;
        PlyIndex ply;
        // Physical snapshot addresses are supplied by the search cache controller.
        NnueSlot source_slot;
        NnueSlot destination_slot;
        // Root copies read shared biases for thread zero or its finished root for helpers.
        logic root_copy;
        logic copy;
        NnueFeatureIndex white_feature;
        NnueFeatureIndex black_feature;
        // False denotes an ordered completion marker with no accumulator write.
        // Feature deltas and zero-delta copies update both perspectives together.
        // Consecutive move deltas form one transaction.
        logic combine;
        logic apply;
        logic add;
        // Marks the last physical request belonging to one child-state update.
        logic complete;
    } NnueUpdateRequest;

endpackage : nnue_defs
