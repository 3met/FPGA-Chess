// One independently scheduled destination-centric generation lane.

import chess_defs::*;
import engine_types::*;
import chess_helpers::*;
import move_generation_defs::*;
import move_generation_helpers::*;

module move_generation_lane #(
    parameter MoveGenerationClass GENERATION_CLASS = NOISY_MOVES,
    parameter int HISTORY_ENTRY_BITS = 8,
    parameter int QUIET_THRESHOLD_1 = 0,
    parameter int QUIET_THRESHOLD_2 = 16,
    parameter int QUIET_THRESHOLD_3 = 64,
    parameter int CASTLING_HISTORY_BONUS = 8,
    parameter bit ENABLE_STATS = 1'b0
) (
    input logic clk,
    input logic rst_n,
    input logic clear,
    input logic flush,
    output logic init_busy,

    input logic cmd_valid,
    output logic cmd_ready,
    input ThreadID cmd_thread,
    input PlyIndex cmd_ply,
    input FullBoard cmd_board,
    input logic cmd_in_check,
    input logic cmd_suppress_valid,
    input Move cmd_suppress_move,

    output logic cmd_resp_valid,
    output ThreadID cmd_resp_thread,
    output PlyIndex cmd_resp_ply,

    // Storage and destructive reads are owned by the independent read pipeline.
    output logic live_active,
    output ThreadID live_thread,
    output PlyIndex live_ply,
    output logic write_valid,
    output Move write_move,
    output MoveBucketIndex write_bucket,
    input MoveBucketTop write_top,

    output logic history_lookup_valid,
    output ThreadID history_lookup_thread,
    output Color history_lookup_color,
    output Position history_lookup_from,
    output Position history_lookup_to,
    input logic signed [HISTORY_ENTRY_BITS-1:0] history_lookup_value,

    output logic [39:0] stat_move_count,
    output logic [39:0] stat_destination_count,
    output logic [39:0] stat_candidate_count,
    output logic [39:0] stat_history_lookup_count,
    output logic [39:0] stat_generation_cycles,
    output logic [39:0] stat_bucket_count [MOVE_BUCKET_COUNT],
    output MoveBucketTop stat_bucket_high_water [MOVE_BUCKET_COUNT]
);

`ifndef SYNTHESIS
    // History thresholds apply only to the quiet lane.
    initial if (GENERATION_CLASS == QUIET_MOVES) begin
        if (!(QUIET_THRESHOLD_1 < QUIET_THRESHOLD_2 && QUIET_THRESHOLD_2 < QUIET_THRESHOLD_3))
            $fatal(1, "quiet history thresholds must be strictly increasing");
        if (CASTLING_HISTORY_BONUS < 0
                || CASTLING_HISTORY_BONUS > (2 ** HISTORY_ENTRY_BITS - 1))
            $fatal(1, "castling history bonus must fit the configured entry width");
    end
`endif

    GeneratorState state;
    ThreadID job_thread;
    PlyIndex job_ply;
    FullBoard job_board;
    logic job_in_check;
    logic job_suppress_valid;
    Move job_suppress_move;
    logic [63:0] destination_mask;
    logic [1:0] castle_legal_q;
    Position scan_destination;
    logic next_destination_valid;
    Position context_destination;
    Tile context_destination_tile;
    RayRecord context_ray[8];
    Tile context_knight[8];
    logic [15:0] source_mask;
    logic [3:0] source_select_index;
    Position selected_destination;
    RayRecord selected_context_ray[8];
    Tile selected_context_knight[8];
    logic [15:0] selected_source_mask;
    logic destination_examined_event;
    logic destination_with_source_event;
`ifdef FPGA_CHESS_PROFILE
    logic profile_candidate_event;
`endif
    logic castle_index;

    Move candidate_move;
    logic candidate_is_promotion;
    logic candidate_is_castle;
    logic [1:0] candidate_promo_counter;
    logic candidate_valid;
    logic candidate_slot_ready;

    logic source_valid, source_suppressed;
    Move source_move;
    Tile source_attacker;
    logic source_is_promotion;
    logic source_is_knight;
    Direction source_lane;

    // Register classification before RAM addressing and destructive-pop arbitration.
    logic store_valid;
    Move store_move;
    MoveBucketIndex store_bucket;
    MoveBucketIndex bucket_wr_select;

    Move castle_candidate_move;
    logic castle_candidate_pseudo_legal;
    logic castle_candidate_suppressed;

    // Build ray and knight context from a registered destination so the fixed
    // priority encoder and board scan occupy separate timing stages.
    always_comb begin
        selected_destination = first_destination(destination_mask);
        selected_source_mask = 16'd0;
        for (int dir = 0; dir < 8; dir++) begin
            selected_context_ray[dir] =
                nearest_ray(job_board, scan_destination, Direction'(dir));
            selected_context_knight[dir] =
                is_knight_shift_on_board(scan_destination, KnightDirection'(dir))
                    ? job_board.tiles[
                        shift_knight_position(scan_destination, KnightDirection'(dir))
                    ] : EMPTY_TILE;
            selected_source_mask[dir] = potential_ray_source(
                GENERATION_CLASS, job_board, context_destination, context_destination_tile,
                Direction'(dir), context_ray[dir]
            );
            selected_source_mask[dir + 8] = potential_knight_source(
                GENERATION_CLASS, job_board, context_destination_tile, context_knight[dir]
            );
        end
    end

    // These combinational events keep optional counters and simulation
    // profiling exact when a registered destination is analyzed.
    always_comb begin
        destination_examined_event = state == GEN_PREPARE_SOURCE;
        destination_with_source_event =
            destination_examined_event && selected_source_mask != 16'd0;
`ifdef FPGA_CHESS_PROFILE
        // Candidate analysis precedes suppression and may therefore exceed writes.
        profile_candidate_event =
            (state == GEN_EXPAND_SOURCE && candidate_slot_ready
                && source_mask != 16'd0 && source_valid)
            || castle_candidate_pseudo_legal;
`endif
    end

    // Castling uses the same pending writeback stage as ordinary quiet moves.
    always_comb begin
        castle_candidate_move = castle_move(job_board.turn, castle_index);
        castle_candidate_pseudo_legal = state == GEN_CASTLE && candidate_slot_ready
            && castle_legal_q[castle_index];
        castle_candidate_suppressed = job_suppress_valid
            && same_move(castle_candidate_move, job_suppress_move);
    end

    // The registered mask is exact for the selected destination and class.
    // Expansion only constructs the move; it does not repeat piece geometry.
    always_comb begin
        source_is_knight = source_select_index[3];
        source_lane = Direction'(source_select_index[2:0]);
        source_attacker = source_is_knight
            ? context_knight[source_select_index[2:0]]
            : context_ray[source_select_index[2:0]].tile;
        source_move.to_pos = context_destination;
        source_move.promo_piece = PROMO_QUEEN;
        source_move.from_pos = source_is_knight
            ? shift_knight_position(context_destination, KnightDirection'(source_lane))
            : shift_position(context_destination, source_lane,
                context_ray[source_select_index[2:0]].distance + 3'd1);
        source_suppressed = job_suppress_valid && same_move(source_move, job_suppress_move);
        source_is_promotion = GENERATION_CLASS == NOISY_MOVES
            && source_attacker.piece_type == PAWN
            && (get_rank(context_destination) == BoardRank'(0)
                || get_rank(context_destination) == BoardRank'(7));
        source_valid = source_mask[source_select_index];
    end

    assign cmd_ready = state == GEN_IDLE && !init_busy;
    assign init_busy = 1'b0;
    // A normal candidate is consumed every cycle; promotion variants retain
    // the slot until all four encodings have been written.
    assign candidate_slot_ready = GENERATION_CLASS == QUIET_MOVES
        || !candidate_valid || !candidate_is_promotion || candidate_promo_counter == 2'd0;
    assign live_active = state != GEN_IDLE;
    assign live_thread = job_thread;
    assign live_ply = job_ply;
    assign write_valid = store_valid && !flush && !clear && rst_n;
    assign write_move = store_move;
    assign write_bucket = store_bucket;

    // Evaluate captures and read quiet history in parallel with source expansion.
    // Each lane classifies its registered candidate on the following cycle.
    generate
        if (GENERATION_CLASS == NOISY_MOVES) begin : gen_noisy
            PieceType victim, candidate_victim;
            logic see_good, candidate_see_good;

            // Only en passant reaches an empty noisy destination without promoting.
            assign victim = context_destination_tile.piece_type == NULL_PIECE && !source_is_promotion
                ? PAWN : context_destination_tile.piece_type;
            move_generation_see see (
                .turn(job_board.turn), .attacker(source_attacker.piece_type), .victim,
                .is_knight(source_is_knight), .lane(source_lane),
                .rays(context_ray), .knights(context_knight), .nonnegative(see_good)
            );

            // Hold the capture metadata along with the candidate during promotion expansion.
            always_ff @(posedge clk) begin
                if (candidate_slot_ready) begin
                    candidate_victim <= victim;
                    candidate_see_good <= see_good;
                end
            end
            assign bucket_wr_select = noisy_bucket(candidate_victim, candidate_see_good,
                candidate_is_promotion, candidate_move.promo_piece);

            assign history_lookup_valid = 1'b0;
            assign history_lookup_thread = '0;
            assign history_lookup_color = WHITE;
            assign history_lookup_from = '0;
            assign history_lookup_to = '0;
        end else begin : gen_quiet
            // The history RAM returns the score when the candidate reaches classification.
            assign history_lookup_valid = (state == GEN_EXPAND_SOURCE && source_valid && !source_suppressed)
                || (castle_candidate_pseudo_legal && !castle_candidate_suppressed);
            assign history_lookup_thread = job_thread;
            assign history_lookup_color = job_board.turn;
            assign history_lookup_from = state == GEN_CASTLE
                ? castle_candidate_move.from_pos : source_move.from_pos;
            assign history_lookup_to = state == GEN_CASTLE
                ? castle_candidate_move.to_pos : source_move.to_pos;

            // Keep the castling bonus wider than the signed history entry.
            always_comb begin
                automatic int signed score = int'($signed(history_lookup_value));
                if (candidate_is_castle) score += CASTLING_HISTORY_BONUS;
                bucket_wr_select = quiet_bucket(score, QUIET_THRESHOLD_1, QUIET_THRESHOLD_2, QUIET_THRESHOLD_3);
            end
        end
    endgenerate

    // Both lanes use the same traversal, prefetch and registered writeback stages.
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state <= GEN_IDLE;
            store_valid <= 1'b0;
            candidate_valid <= 1'b0;
            source_select_index <= 4'd0;
            cmd_resp_valid <= 1'b0;
            cmd_resp_thread <= ThreadID'(0);
            cmd_resp_ply <= PlyIndex'(0);
            stat_move_count <= 40'd0;
            stat_destination_count <= 40'd0;
            stat_candidate_count <= 40'd0;
            stat_history_lookup_count <= 40'd0;
            stat_generation_cycles <= 40'd0;
            for (int bucket = 0; bucket < MOVE_BUCKET_COUNT; bucket++) begin
                stat_bucket_count[bucket] <= 40'd0;
                stat_bucket_high_water[bucket] <= MoveBucketTop'(0);
            end
        end else begin
            cmd_resp_valid <= 1'b0;
            if (flush || clear) begin
                state <= GEN_IDLE;
                store_valid <= 1'b0;
                candidate_valid <= 1'b0;
            end else begin
                store_valid <= candidate_valid;
                if (candidate_valid) begin
                    store_move <= candidate_move;
                    store_bucket <= bucket_wr_select;
                end
                if (state != GEN_IDLE && ENABLE_STATS)
                    stat_generation_cycles <= stat_generation_cycles + 40'd1;
                if (destination_examined_event && ENABLE_STATS)
                    stat_destination_count <= stat_destination_count + 40'd1;
                if (history_lookup_valid && ENABLE_STATS)
                    stat_history_lookup_count <= stat_history_lookup_count + 40'd1;

                // Candidate writeback runs independently of destination/source
                // walking, permitting one ordinary candidate to complete while
                // the next candidate or destination is prepared.
                if (write_valid && ENABLE_STATS) begin
                    stat_bucket_count[store_bucket] <= stat_bucket_count[store_bucket] + 40'd1;
                    stat_move_count <= stat_move_count + 40'd1;
                    if (write_top + MoveBucketTop'(1)
                            > stat_bucket_high_water[store_bucket])
                        stat_bucket_high_water[store_bucket]
                            <= write_top + MoveBucketTop'(1);
                end
                if (candidate_valid) begin
                    if (!candidate_slot_ready) begin
                        candidate_promo_counter <= candidate_promo_counter - 2'd1;
                        // Emit promotions in search order while retaining the
                        // remaining-variants counter used by candidate control.
                        // Promotion counter values select disjoint variants.
                        unique case (candidate_promo_counter)
                            2'd3: candidate_move.promo_piece <= PROMO_KNIGHT;
                            2'd2: candidate_move.promo_piece <= PROMO_ROOK;
                            default: candidate_move.promo_piece <= PROMO_BISHOP;
                        endcase
                    end else begin
                        candidate_valid <= 1'b0;
                    end
                end
                // FSM state encodings are mutually exclusive; default retains recovery/idle behavior.
                unique case (state)
                    GEN_IDLE: begin
                        // Idle tags are unused. Capture the arriving thread even
                        // without valid, keeping scheduler decoding off its enable.
                        job_thread <= cmd_thread;
                        // Idle payload is unused; preload the whole command so
                        // admission and arbitration only enable the small FSM.
                        job_ply <= cmd_ply;
                        job_board <= cmd_board;
                        job_in_check <= cmd_in_check;
                        job_suppress_valid <= cmd_suppress_valid;
                        job_suppress_move <= cmd_suppress_move;
                        if (cmd_valid && cmd_ready) begin
                            candidate_valid <= 1'b0;
                            state <= GEN_PREPARE_DEST;
                        end
                    end

                    // Decode destinations from the captured board so scheduler
                    // selection and king-line filtering occupy separate cycles.
                    GEN_PREPARE_DEST: begin
                        destination_mask <= generation_destination_mask(GENERATION_CLASS, job_board, job_in_check);
                        // Castling legality is constant throughout this job.
                        // Cache both sides before history lookups need it.
                        if (GENERATION_CLASS == QUIET_MOVES) begin
                            for (int side = 0; side < 2; side++) begin
                                castle_legal_q[side] <= castle_pseudo_legal(
                                    job_board, castle_move(job_board.turn, side == 1));
                            end
                        end
                        state <= GEN_SELECT_DEST;
                    end

                    GEN_SELECT_DEST: begin
                        if (destination_mask != 64'd0) begin
                            destination_mask[selected_destination] <= 1'b0;
                            scan_destination <= selected_destination;
                            state <= GEN_BUILD_CONTEXT;
                        end else if (candidate_slot_ready) begin
                            // Skip the castle sequencer once both rights are lost.
                            if (GENERATION_CLASS == QUIET_MOVES
                                    && (kingside_castle_permitted(job_board)
                                        || queenside_castle_permitted(job_board))) begin
                                castle_index <= !kingside_castle_permitted(job_board);
                                state <= GEN_CASTLE;
                            end else if (candidate_valid) begin
                                state <= GEN_FINISH;
                            end else begin
                                // No candidate remains in classification. Any
                                // registered store commits on this edge.
                                cmd_resp_valid <= 1'b1;
                                cmd_resp_thread <= job_thread;
                                cmd_resp_ply <= job_ply;
                                state <= GEN_IDLE;
                            end
                        end
                    end

                    GEN_EXPAND_SOURCE: begin
                        if (!candidate_slot_ready) begin
                            state <= GEN_EXPAND_SOURCE;
                        end else if (source_mask == 16'd0) begin
                            state <= GEN_SELECT_DEST;
                        end else begin
                            automatic logic [15:0] remaining_mask =
                                source_mask & ~(16'b1 << source_select_index);
                            source_mask <= remaining_mask;
                            source_select_index <= first_source(remaining_mask);
                            if (source_valid) begin
                                candidate_move <= source_move;
                                candidate_valid <= !source_suppressed;
                                candidate_is_castle <= 1'b0;
                                candidate_is_promotion <= source_is_promotion;
                                candidate_promo_counter <= source_is_promotion ? 2'd3 : 2'd0;
                                if (ENABLE_STATS)
                                    stat_candidate_count <= stat_candidate_count + 40'd1;
                            end
                            if (remaining_mask == 16'd0 && next_destination_valid) begin
                                // The next square was registered during source
                                // preparation. Capture its context while the
                                // final current source enters writeback.
                                for (int dir = 0; dir < 8; dir++) begin
                                    context_ray[dir] <= selected_context_ray[dir];
                                    context_knight[dir] <= selected_context_knight[dir];
                                end
                                context_destination <= scan_destination;
                                context_destination_tile <= job_board.tiles[scan_destination];
                                state <= GEN_PREPARE_SOURCE;
                            end else begin
                                state <= remaining_mask == 16'd0
                                    ? GEN_SELECT_DEST : GEN_EXPAND_SOURCE;
                            end
                        end
                    end

                    GEN_BUILD_CONTEXT: begin
                        for (int dir = 0; dir < 8; dir++) begin
                            context_ray[dir] <= selected_context_ray[dir];
                            context_knight[dir] <= selected_context_knight[dir];
                        end
                        context_destination <= scan_destination;
                        context_destination_tile <= job_board.tiles[scan_destination];
                        state <= GEN_PREPARE_SOURCE;
                    end

                    // Eligibility and priority encoding use only registered
                    // tiles, keeping them off the dynamic board-read path.
                    GEN_PREPARE_SOURCE: begin
                        if (selected_source_mask != 16'd0) begin
                            // Prefetch only the address: board scanning runs in
                            // parallel with expansion and reuses the context
                            // registers once the last source has consumed them.
                            next_destination_valid <= destination_mask != 64'd0;
                            if (destination_mask != 64'd0) begin
                                destination_mask[selected_destination] <= 1'b0;
                                scan_destination <= selected_destination;
                            end
                            source_mask <= selected_source_mask;
                            source_select_index <= first_source(selected_source_mask);
                            state <= GEN_EXPAND_SOURCE;
                        end else if (destination_mask != 64'd0) begin
                            // Skip the selection bubble for empty destinations.
                            destination_mask[selected_destination] <= 1'b0;
                            scan_destination <= selected_destination;
                            state <= GEN_BUILD_CONTEXT;
                        end else begin
                            state <= GEN_SELECT_DEST;
                        end
                    end

                    GEN_CASTLE: begin
                        if (!candidate_slot_ready) begin
                            state <= GEN_CASTLE;
                        end else if (castle_candidate_pseudo_legal) begin
                            candidate_move <= castle_candidate_move;
                            candidate_valid <= !castle_candidate_suppressed;
                            candidate_is_castle <= 1'b1;
                            if (ENABLE_STATS) stat_candidate_count <= stat_candidate_count + 40'd1;
                            if (!castle_index && queenside_castle_permitted(job_board)) begin
                                castle_index <= 1'b1;
                            end else begin
                                state <= GEN_FINISH;
                            end
                        end else if (!castle_index
                                && queenside_castle_permitted(job_board)) begin
                            castle_index <= 1'b1;
                        end else begin
                            // Drain any accepted castle through registered writeback.
                            state <= GEN_FINISH;
                        end
                    end

                    GEN_FINISH: begin
                        // The classification stage must drain before reporting final tops.
                        if (!candidate_valid) begin
                            cmd_resp_valid <= 1'b1;
                            cmd_resp_thread <= job_thread;
                            cmd_resp_ply <= job_ply;
                            state <= GEN_IDLE;
                        end
                    end

                    default: state <= GEN_IDLE;
                endcase
            end
        end
    end

endmodule : move_generation_lane
