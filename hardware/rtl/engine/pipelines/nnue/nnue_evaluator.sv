import chess_defs::*;
import engine_types::*;
import evaluation_config::NNUE_ACCUMULATOR_COUNT;
import evaluation_config::NNUE_OUTPUT_BUCKET_COUNT;
import engine_config::NNUE_CACHE_ENTRIES;
import nnue_defs::*;

module nnue_evaluator #(
    parameter int THREAD_COUNT = engine_config::THREAD_COUNT
) (
    input logic clk,
    input logic rst_n,

    // Accumulator Update Interface
    input NnueUpdateRequest update_req,
    input logic update_valid,
    output logic update_ready,
    output logic update_pipeline_empty,
    output logic update_done_valid,
    output ThreadID update_done_thread,

    // NNUE Evaluation Interface
    input logic eval_valid,
    input ThreadID eval_thread_id,
    input NnueSlot eval_slot,
    input Color eval_turn,
    input PieceCount eval_piece_count,
    input PstEvalPair eval_pst,
    output logic eval_ready,
    output logic result_valid,
    output EvalScore result
);

    // Each output head occupies one weight row per MAC cycle.
    localparam int NNUE_OUTPUT_WEIGHT_ROW_COUNT =
        NNUE_OUTPUT_BUCKET_COUNT * NNUE_OUTPUT_MAC_CYCLES;

    localparam int SIDE_ROWS = NNUE_ACCUMULATOR_COUNT / NNUE_OUTPUT_MAC_LANES;
    localparam int STATE_ROWS = 2 * SIDE_ROWS;
    localparam int WORD_BITS = NNUE_OUTPUT_MAC_LANES * NNUE_ACCUMULATOR_BITS;
    localparam int FEATURE_WORD_BITS = NNUE_OUTPUT_MAC_LANES * NNUE_FEATURE_WEIGHT_BITS;
    localparam int BANK_ROWS = NNUE_FEATURE_BANK_ROW_COUNT * SIDE_ROWS;
    // Both perspectives share one read-only bias vector at the end of the RAM.
    localparam int BIAS_BASE = THREAD_COUNT * STATE_ROWS * NNUE_CACHE_ENTRIES;
    localparam int MEMORY_ROWS = BIAS_BASE + SIDE_ROWS;
    localparam int WEIGHT_BITS = NNUE_OUTPUT_MAC_LANES * NNUE_OUTPUT_WEIGHT_BITS;
    localparam int PRODUCT_GROUPS = (NNUE_OUTPUT_MAC_LANES + 7) / 8;
    localparam int TREE_LEAVES = 1 << $clog2(PRODUCT_GROUPS);
    typedef logic [$clog2(MEMORY_ROWS)-1:0] StateAddress;
    typedef logic signed [10:0] ProductGroupSum;
    typedef logic signed [$clog2(NNUE_OUTPUT_MAC_LANES)+7:0] PartialSum;
    typedef logic signed [3:0] FeatureSum;

    // One simple-dual-port BRAM: evaluation owns the shared synchronous read
    // port whenever it has a row to issue. Slots use the low address bits.
    (* ramstyle = "M10K", ram_style = "block" *)
    logic [WORD_BITS-1:0] accumulator_memory[MEMORY_ROWS];
    StateAddress state_read_address, state_write_address;
    logic [WORD_BITS-1:0] state_read_q, state_write_data;
    logic state_write_enable;
`ifdef FPGA_CHESS_PROFILE
    longint unsigned profile_accumulator_wrap_lanes;
`endif

    // Disjoint transformer banks, each with two registered ROM ports.
    // Pawn end-rank rows (row zero in each bank) are the idle zero vectors.
    (* ramstyle = "M10K", ram_style = "block" *)
    logic [FEATURE_WORD_BITS-1:0] feature_bank0[BANK_ROWS];
    (* ramstyle = "M10K", ram_style = "block" *)
    logic [FEATURE_WORD_BITS-1:0] feature_bank1[BANK_ROWS];
    logic [$clog2(BANK_ROWS)-1:0] feature_address[4];
    logic [FEATURE_WORD_BITS-1:0] feature_q[4];
    logic [3:0] feature_add_q;
    FeatureSum feature_sum_q[NNUE_OUTPUT_MAC_LANES];

    // Canonical model arrays are initialization sources, not additional RAM
    // copies in the synthesized datapath.
    logic [NNUE_FEATURE_ROW_BITS-1:0] feature_rom[NNUE_FEATURE_COUNT];
    logic signed [NNUE_ACCUMULATOR_BIAS_BITS-1:0] accumulator_bias[NNUE_ACCUMULATOR_COUNT];
    logic [7:0] output_bias[NNUE_OUTPUT_BUCKET_COUNT];
    (* ramstyle = "M10K", ram_style = "block" *)
    logic [WEIGHT_BITS-1:0] output_weight_rows[NNUE_OUTPUT_WEIGHT_ROW_COUNT];
    logic [WEIGHT_BITS-1:0] output_weight_read_q, output_weight_q;
    logic [$clog2(NNUE_OUTPUT_WEIGHT_ROW_COUNT)-1:0] output_weight_address;

    initial begin
        $readmemh(evaluation_config::FEATURE_TRANSFORMER_FILE, feature_rom);
        $readmemh(evaluation_config::ACCUMULATOR_BIAS_FILE, accumulator_bias);
        $readmemh(evaluation_config::OUTPUT_WEIGHTS_FILE, output_weight_rows);
        $readmemh(evaluation_config::OUTPUT_BIAS_FILE, output_bias);
        for (int row = 0; row < BANK_ROWS; row++) begin
            feature_bank0[row] = '0;
            feature_bank1[row] = '0;
        end
        for (int feature = 0; feature < NNUE_FEATURE_COUNT; feature++)
            // Never initialize the reserved zero vector from model contents.
            if (nnue_feature_bank_row(NnueFeatureIndex'(feature)) != NNUE_ZERO_FEATURE_ROW)
            for (int row = 0; row < SIDE_ROWS; row++) begin
                case (nnue_feature_bank(NnueFeatureIndex'(feature)))
                    0: feature_bank0[nnue_feature_bank_row(NnueFeatureIndex'(feature))*SIDE_ROWS+row]
                        = feature_rom[feature][row*FEATURE_WORD_BITS +: FEATURE_WORD_BITS];
                    1: feature_bank1[nnue_feature_bank_row(NnueFeatureIndex'(feature))*SIDE_ROWS+row]
                        = feature_rom[feature][row*FEATURE_WORD_BITS +: FEATURE_WORD_BITS];
                endcase
            end
        for (int row = 0; row < SIDE_ROWS; row++)
            for (int lane = 0; lane < NNUE_OUTPUT_MAC_LANES; lane++)
                accumulator_memory[BIAS_BASE+row][lane*NNUE_ACCUMULATOR_BITS +: NNUE_ACCUMULATOR_BITS]
                    = NNUE_ACCUMULATOR_BITS'(accumulator_bias[row*NNUE_OUTPUT_MAC_LANES+lane]);
        for (int thread = 0; thread < THREAD_COUNT; thread++)
            for (int slot = 0; slot < NNUE_CACHE_ENTRIES; slot++)
                for (int row = 0; row < STATE_ROWS; row++)
                    for (int lane = 0; lane < NNUE_OUTPUT_MAC_LANES; lane++)
                        accumulator_memory[(thread*STATE_ROWS+row)*NNUE_CACHE_ENTRIES+slot][lane*NNUE_ACCUMULATOR_BITS +: NNUE_ACCUMULATOR_BITS]
                            = NNUE_ACCUMULATOR_BITS'(accumulator_bias[(row%SIDE_ROWS)*NNUE_OUTPUT_MAC_LANES+lane]);
    end

    // Full four-bit SCReLU, with a lookup instead of a squaring multiplier.
    function automatic logic [3:0] screlu(input NnueAccumulator accumulator);
        if (accumulator < 0) return 4'd0;
        if (accumulator >= 11) return 4'd15;
        case (accumulator)
            3: return 4'd1;
            4: return 4'd2;
            5: return 4'd3;
            6: return 4'd4;
            7: return 4'd6;
            8: return 4'd8;
            9: return 4'd10;
            10: return 4'd12;
            default: return 4'd0;
        endcase
    endfunction

    // Capture a complete move in its bank slots before updating either side.
    // Root replay uses one-row transactions; move requests combine until complete.
    NnueUpdateRequest active_update;
    // One elastic request register separates search feature encoding from bank
    // decoding and can hold the next transaction while the current one writes.
    // Keep recovery/source selection separate from transformer bank decoding.
    (* dont_retime, dont_touch = "true" *)
    NnueUpdateRequest queued_update;
    logic queued_update_valid;
    logic collecting;
    logic [3:0] occupied[2], add_ports[2];
    logic [8:0] bank_rows[2][4];
    logic update_busy, update_issue_done, update_rom_valid, update_write_valid;
    logic [$clog2(STATE_ROWS)-1:0] update_row, update_rom_row, update_write_row;
    logic update_read_issue, update_rom_issue;
    // Ready permits a new feature even while an earlier update is writing.
    // Empty also rules out queued features and partially collected moves.
    assign update_ready = !queued_update_valid || !update_busy;
    assign update_pipeline_empty = !update_busy && !collecting && !queued_update_valid;
    // A single held ROM row absorbs read-port backpressure. Once the port is
    // available, transformer, sum/read and write stages advance one row per cycle.
    assign update_rom_issue = update_busy && !update_issue_done
        && (!update_rom_valid || update_read_issue);

    // Read rows of successive evaluations without a drain bubble. Metadata
    // travels with each row so the reduction of one request can overlap another.
    logic eval_read_busy;
    logic [$clog2(STATE_ROWS)-1:0] eval_row;
    ThreadID active_eval_thread;
    NnueSlot active_eval_slot;
    Color active_eval_turn;
    NnueOutputBucket active_eval_bucket;
    PstEvalPair active_eval_pst;
    PieceCount active_eval_piece_count;
    logic eval_read_issue, eval_accept;
    logic [$clog2(STATE_ROWS)-1:0] issue_row;
    ThreadID issue_thread;
    Color issue_turn;
    NnueOutputBucket issue_bucket;
    PstEvalPair issue_pst;
    PieceCount issue_piece_count;
    typedef struct packed {
        logic valid;
        logic first;
        logic last;
        Color turn;
        logic [NNUE_OUTPUT_BIAS_BITS-1:0] bias;
    } RowTag;
    RowTag read_tag, activation_tag, product_tag, sum_tag;
    logic [NNUE_OUTPUT_MAC_LANES*NNUE_ACTIVATION_BITS-1:0] activations_q;
    ProductGroupSum products_q[PRODUCT_GROUPS];
    PartialSum sum_tree[2*TREE_LEAVES];
    PartialSum partial_sum_q;
    NnueCorrection running_sum;

    // Capture blend inputs beside the RAM read before doing arithmetic. This
    // keeps board selection/phase decoding out of the blend multiplier path.
    // The result still aligns with the NNUE sum and truncates toward zero.
    localparam int PST_BITS = $bits(PstEvalScore) + 5;
    localparam int RECIP_SHIFT = $bits(PstEvalScore) + 9;
    localparam int RECIP_BITS = RECIP_SHIFT - 4;
    localparam logic [RECIP_BITS-1:0] RECIP =
        RECIP_BITS'(((64'd1 << RECIP_SHIFT) + 29) / 30);
    PstEvalPair pst_input_q;
    logic [4:0] pst_phase_q, pst_endgame_phase_q;
    logic signed [PST_BITS-1:0] pst_numerator;
    logic [PST_BITS-1:0] pst_magnitude;
    logic [PST_BITS+RECIP_BITS-1:0] pst_product;
    logic pst_negative;
    PstEvalScore product_pst;

    // Keep the final addition after the existing output registers.
    NnueCorrection correction_q;
    PstEvalScore pov_pst_q;
    // Clamp the combined score to the finite evaluation range.
    function automatic EvalScore add_nnue_correction(
        input PstEvalScore material_pst,
        input NnueCorrection correction
    );
        // One carry bit preserves cancellation before finite-score saturation.
        localparam int SUM_BITS = 1 + (($bits(PstEvalScore) > $bits(NnueCorrection))
            ? $bits(PstEvalScore) : $bits(NnueCorrection));
        automatic logic signed [SUM_BITS-1:0] total =
            SUM_BITS'(material_pst) + SUM_BITS'(correction);
        if (total > SUM_BITS'(MAX_NON_MATE_EVAL_SCORE))
            return MAX_NON_MATE_EVAL_SCORE;
        if (total < SUM_BITS'(-MAX_NON_MATE_EVAL_SCORE))
            return -MAX_NON_MATE_EVAL_SCORE;
        return EvalScore'(total);
    endfunction : add_nnue_correction

    assign result = add_nnue_correction(pov_pst_q, correction_q);

    assign eval_ready = !eval_read_busy;
    assign eval_accept = eval_valid && eval_ready;
    assign eval_read_issue = eval_read_busy || eval_accept;
    always_comb begin
        issue_row = eval_read_busy ? eval_row : '0;
        issue_thread = eval_read_busy ? active_eval_thread : eval_thread_id;
        issue_turn = eval_read_busy ? active_eval_turn : eval_turn;
        issue_bucket = eval_read_busy ? active_eval_bucket : nnue_output_bucket(eval_piece_count);
        issue_pst = eval_read_busy ? active_eval_pst : eval_pst;
        issue_piece_count = eval_read_busy ? active_eval_piece_count : eval_piece_count;
        output_weight_address = $clog2(NNUE_OUTPUT_WEIGHT_ROW_COUNT)'(
            int'(issue_bucket)*STATE_ROWS + ((int'(issue_row)
                + (issue_turn == BLACK ? SIDE_ROWS : 0)) % STATE_ROWS));
        update_read_issue = update_rom_valid && !eval_read_issue;
        state_read_address = eval_read_issue
            ? StateAddress'((int'(issue_thread)*STATE_ROWS + int'(issue_row))*NNUE_CACHE_ENTRIES
                + int'(eval_read_busy ? active_eval_slot : eval_slot))
            : active_update.root_copy
                ? (active_update.thread_id == 0
                    ? StateAddress'(BIAS_BASE + int'(update_rom_row)%SIDE_ROWS)
                    : StateAddress'(int'(update_rom_row)*NNUE_CACHE_ENTRIES))
            : StateAddress'((int'(active_update.thread_id)*STATE_ROWS + int'(update_rom_row))*NNUE_CACHE_ENTRIES
                + int'(active_update.source_slot));
        state_write_address = StateAddress'((int'(active_update.thread_id)*STATE_ROWS + int'(update_write_row))*NNUE_CACHE_ENTRIES
            + int'(active_update.destination_slot));
        state_write_enable = rst_n && update_write_valid && active_update.apply;
        for (int lane = 0; lane < NNUE_OUTPUT_MAC_LANES; lane++)
            state_write_data[lane*NNUE_ACCUMULATOR_BITS +: NNUE_ACCUMULATOR_BITS]
                = NnueAccumulator'(state_read_q[lane*NNUE_ACCUMULATOR_BITS +: NNUE_ACCUMULATOR_BITS])
                    + NnueAccumulator'(feature_sum_q[lane]);
        for (int port_index = 0; port_index < 4; port_index++)
            feature_address[port_index] = $clog2(BANK_ROWS)'(
                int'(bank_rows[int'(update_row)/SIDE_ROWS][port_index])*SIDE_ROWS
                    + int'(update_row)%SIDE_ROWS);
    end

    // RAM output registers deliberately have no reset or combinational read.
    always_ff @(posedge clk) begin
        if (eval_read_issue || update_read_issue)
            state_read_q <= accumulator_memory[state_read_address];
        if (state_write_enable)
            accumulator_memory[state_write_address] <= state_write_data;
        output_weight_read_q <= output_weight_rows[output_weight_address];
        if (update_rom_issue) begin
            feature_q[0] <= feature_bank0[feature_address[0]];
            feature_q[1] <= feature_bank0[feature_address[1]];
            feature_q[2] <= feature_bank1[feature_address[2]];
            feature_q[3] <= feature_bank1[feature_address[3]];
        end
    end

    // Each vector produces registered sums aligned with product_tag.
    nnue_multiplier_vector #(.LANES(NNUE_OUTPUT_MAC_LANES)) multiplier (
        .clk,
        .activations(activations_q),
        .weights(output_weight_q),
        .partial_sums(products_q)
    );

    // A balanced tree terminates at one registered partial sum per vector.
    always_comb begin
        sum_tree[0] = '0;
        for (int lane = 0; lane < TREE_LEAVES; lane++)
            sum_tree[TREE_LEAVES+lane] = lane < PRODUCT_GROUPS
                ? PartialSum'(products_q[lane]) : PartialSum'(0);
        for (int node = TREE_LEAVES-1; node > 0; node--)
            sum_tree[node] = sum_tree[node*2] + sum_tree[node*2+1];
    end

    always_ff @(posedge clk) begin
        if (!rst_n) begin
`ifdef FPGA_CHESS_PROFILE
            profile_accumulator_wrap_lanes <= 0;
`endif
            update_busy <= 1'b0;
            update_issue_done <= 1'b0;
            update_rom_valid <= 1'b0;
            update_write_valid <= 1'b0;
            collecting <= 1'b0;
            active_update <= '0;
            queued_update_valid <= 1'b0;
            update_row <= '0;
            update_done_valid <= 1'b0;
            update_done_thread <= '0;
            for (int perspective = 0; perspective < 2; perspective++) begin
                occupied[perspective] <= '0;
                add_ports[perspective] <= '0;
                for (int port_index = 0; port_index < 4; port_index++)
                    bank_rows[perspective][port_index] <= 9'(NNUE_ZERO_FEATURE_ROW);
            end
            eval_read_busy <= 1'b0;
            eval_row <= '0;
            read_tag <= '0;
            activation_tag <= '0;
            product_tag <= '0;
            sum_tag <= '0;
            result_valid <= 1'b0;
            correction_q <= '0;
            pov_pst_q <= '0;
            running_sum <= '0;
        end else begin
            update_done_valid <= 1'b0;
`ifdef FPGA_CHESS_PROFILE
            if (state_write_enable) begin
                automatic int wraps = 0;
                for (int lane = 0; lane < NNUE_OUTPUT_MAC_LANES; lane++) begin
                    automatic int exact_sum = int'($signed(state_read_q[lane*NNUE_ACCUMULATOR_BITS +: NNUE_ACCUMULATOR_BITS]))
                        + int'(feature_sum_q[lane]);
                    if (exact_sum < -(1 << (NNUE_ACCUMULATOR_BITS-1))
                            || exact_sum >= (1 << (NNUE_ACCUMULATOR_BITS-1))) wraps++;
                end
                profile_accumulator_wrap_lanes <= profile_accumulator_wrap_lanes + 64'(wraps);
            end
`endif
            if (update_ready) begin
                queued_update_valid <= update_valid;
                if (update_valid) queued_update <= update_req;
            end
            if (queued_update_valid && !update_busy) begin
                active_update <= queued_update;
                for (int perspective = 0; perspective < 2; perspective++) begin
                    automatic NnueFeatureIndex feature = perspective == 0
                        ? queued_update.white_feature : queued_update.black_feature;
                    automatic int bank = nnue_feature_bank(feature);
                    automatic logic [3:0] used = collecting ? occupied[perspective] : 4'b0;
                    automatic int slot = bank*2 + int'(used[bank*2]);
                    automatic logic insert = queued_update.apply && !queued_update.copy;
                    automatic logic [8:0] row = 9'(nnue_feature_bank_row(feature));
                    if (insert) begin
`ifndef SYNTHESIS
                        assert (!used[slot]) else $fatal(1, "NNUE transformer bank conflict: thread=%0d feature=%0d bank=%0d used=%b complete=%b", queued_update.thread_id, feature, bank, used, queued_update.complete);
`endif
                        used[slot] = 1'b1;
                    end
                    // Select insertion or clearing before writing each port register.
                    for (int port_index = 0; port_index < 4; port_index++) begin
                        if (insert && port_index == slot) begin
                            bank_rows[perspective][port_index] <= row;
                            add_ports[perspective][port_index] <= queued_update.add;
                        end else if (!collecting) begin
                            bank_rows[perspective][port_index] <= 9'(NNUE_ZERO_FEATURE_ROW);
                            add_ports[perspective][port_index] <= 1'b0;
                        end
                    end
                    occupied[perspective] <= used;
                end
                collecting <= queued_update.combine && !queued_update.complete;
                if (!queued_update.combine || queued_update.complete) begin
                    update_row <= '0;
                    update_issue_done <= 1'b0;
                    if (queued_update.apply) update_busy <= 1'b1;
                    else if (queued_update.complete) begin
                        update_done_valid <= 1'b1;
                        update_done_thread <= queued_update.thread_id;
                    end
                end
            end
            if (update_rom_issue) begin
                feature_add_q <= add_ports[int'(update_row)/SIDE_ROWS];
                update_rom_row <= update_row;
                if (update_row == STATE_ROWS-1) update_issue_done <= 1'b1;
                else update_row <= update_row + 1'b1;
            end
            if (update_rom_issue || update_read_issue)
                update_rom_valid <= update_rom_issue;
            update_write_valid <= update_read_issue;
            // Register the four signed ROM contributions alongside the accumulator read.
            if (update_read_issue) begin
                update_write_row <= update_rom_row;
                for (int lane = 0; lane < NNUE_OUTPUT_MAC_LANES; lane++) begin
                    automatic FeatureSum sum = '0;
`ifndef SYNTHESIS
                    automatic int exact_delta = 0;
`endif
                    for (int port_index = 0; port_index < 4; port_index++) begin
                        automatic FeatureSum weight = FeatureSum'($signed(feature_q[port_index][lane*2 +: 2]));
                        sum += feature_add_q[port_index] ? weight : -weight;
`ifndef SYNTHESIS
                        if (feature_add_q[port_index]) exact_delta += weight;
                        else exact_delta -= weight;
`endif
                    end
`ifndef SYNTHESIS
                    assert (exact_delta >= -8 && exact_delta <= 7)
                        else $fatal(1, "Feature transaction exceeds signed four-bit delta");
`endif
                    feature_sum_q[lane] <= sum;
                end
            end
            if (update_write_valid && update_write_row == STATE_ROWS-1) begin
                update_busy <= 1'b0;
                if (active_update.complete) begin
                    update_done_valid <= 1'b1;
                    update_done_thread <= active_update.thread_id;
                end
            end

            if (eval_accept) begin
                active_eval_thread <= eval_thread_id;
                active_eval_slot <= eval_slot;
                active_eval_turn <= eval_turn;
                active_eval_bucket <= nnue_output_bucket(eval_piece_count);
                active_eval_pst <= eval_pst;
                active_eval_piece_count <= eval_piece_count;
                eval_read_busy <= 1'b1;
                eval_row <= 1;
            end else if (eval_read_busy) begin
                if (eval_row == STATE_ROWS-1) eval_read_busy <= 1'b0;
                else eval_row <= eval_row + 1'b1;
            end
            read_tag <= '{valid: eval_read_issue, first: issue_row == 0,
                last: issue_row == STATE_ROWS-1, turn: issue_turn,
                bias: output_bias[issue_bucket][NNUE_OUTPUT_BIAS_BITS-1:0]};
            activation_tag <= read_tag;
            product_tag <= activation_tag;
            sum_tag <= product_tag;
            for (int lane = 0; lane < NNUE_OUTPUT_MAC_LANES; lane++) begin
                activations_q[lane*NNUE_ACTIVATION_BITS +: NNUE_ACTIVATION_BITS] <= screlu(NnueAccumulator'(
                    state_read_q[lane*NNUE_ACCUMULATOR_BITS +: NNUE_ACCUMULATOR_BITS]));
            end
            output_weight_q <= output_weight_read_q;
            partial_sum_q <= sum_tree[1];
            begin
                automatic int phase = issue_piece_count <= 2 ? 0
                    : issue_piece_count >= 32 ? 30 : int'(issue_piece_count)-2;
                pst_phase_q <= 5'(phase);
                pst_endgame_phase_q <= 5'(30-phase);
                pst_input_q <= issue_pst;
            end
            pst_numerator <= PST_BITS'(int'(pst_input_q.first)*int'(pst_phase_q)
                + int'(pst_input_q.endgame)*int'(pst_endgame_phase_q));
            pst_product <= pst_magnitude * RECIP;
            pst_negative <= pst_numerator < 0;
            // Apply the side-to-move sign to the magnitude after interpolation.
            product_pst <= (pst_negative ^ (product_tag.turn == BLACK)) ? -(PstEvalScore'(pst_product >> RECIP_SHIFT))
                : PstEvalScore'(pst_product >> RECIP_SHIFT);
            result_valid <= sum_tag.valid && sum_tag.last;
            if (sum_tag.valid) begin
                automatic NnueCorrection total = (sum_tag.first ? NnueCorrection'(0) : running_sum)
                    + NnueCorrection'(partial_sum_q);
                running_sum <= total;
                if (sum_tag.last) begin
                    correction_q <= total + NnueCorrection'({1'b0, sum_tag.bias});
                    pov_pst_q <= product_pst;
                end
            end
        end
    end
    assign pst_magnitude = pst_numerator < 0 ? PST_BITS'(-pst_numerator) : PST_BITS'(pst_numerator);

`ifndef SYNTHESIS
    // Test hooks update the actual banked storage and canonical reference data.
    task automatic load_feature(input int feature, input logic [NNUE_FEATURE_ROW_BITS-1:0] value);
        feature_rom[feature] = value;
        if (nnue_feature_bank_row(NnueFeatureIndex'(feature)) != NNUE_ZERO_FEATURE_ROW)
        for (int row = 0; row < SIDE_ROWS; row++)
            case (nnue_feature_bank(NnueFeatureIndex'(feature)))
                0: feature_bank0[nnue_feature_bank_row(NnueFeatureIndex'(feature))*SIDE_ROWS+row] = value[row*FEATURE_WORD_BITS +: FEATURE_WORD_BITS];
                1: feature_bank1[nnue_feature_bank_row(NnueFeatureIndex'(feature))*SIDE_ROWS+row] = value[row*FEATURE_WORD_BITS +: FEATURE_WORD_BITS];
            endcase
    endtask
    // Configuration-only hook: replacing the model also reinitializes its RAM images.
    task automatic load_bias(input int lane, input logic signed [NNUE_ACCUMULATOR_BIAS_BITS-1:0] value);
        accumulator_bias[lane] = value;
        accumulator_memory[BIAS_BASE+lane/NNUE_OUTPUT_MAC_LANES]
            [(lane%NNUE_OUTPUT_MAC_LANES)*NNUE_ACCUMULATOR_BITS +: NNUE_ACCUMULATOR_BITS]
            = NNUE_ACCUMULATOR_BITS'(value);
        for (int thread = 0; thread < THREAD_COUNT; thread++)
            for (int slot = 0; slot < NNUE_CACHE_ENTRIES; slot++)
                for (int perspective = 0; perspective < 2; perspective++)
                    accumulator_memory[(thread*STATE_ROWS+perspective*SIDE_ROWS+lane/NNUE_OUTPUT_MAC_LANES)*NNUE_CACHE_ENTRIES+slot][(lane%NNUE_OUTPUT_MAC_LANES)*NNUE_ACCUMULATOR_BITS +: NNUE_ACCUMULATOR_BITS]
                        = NNUE_ACCUMULATOR_BITS'(value);
    endtask
    function automatic logic [NNUE_STATE_VALUE_COUNT*NNUE_ACCUMULATOR_BITS-1:0] read_state(input int thread, input NnueSlot slot);
        for (int row = 0; row < STATE_ROWS; row++)
            read_state[row*WORD_BITS +: WORD_BITS] = accumulator_memory[(thread*STATE_ROWS+row)*NNUE_CACHE_ENTRIES+slot];
    endfunction
    // No read-during-write behavior is assumed from either FPGA vendor.
    always_ff @(posedge clk) if (rst_n) begin
        if (state_write_enable && (eval_read_issue || update_read_issue))
            assert (state_read_address != state_write_address)
                else $fatal(1, "NNUE snapshot read/write collision");

    end
    initial begin
        assert (NNUE_CACHE_ENTRIES >= 2 && (NNUE_CACHE_ENTRIES & (NNUE_CACHE_ENTRIES-1)) == 0)
            else $fatal(1, "NNUE cache size must be a power of two of at least two");
        assert (NNUE_ACCUMULATOR_COUNT >= NNUE_OUTPUT_MAC_LANES
            && NNUE_ACCUMULATOR_COUNT % NNUE_OUTPUT_MAC_LANES == 0)
            else $fatal(1, "NNUE node count must be a multiple of vector width");
        assert (THREAD_COUNT >= 1 && THREAD_COUNT <= engine_config::THREAD_COUNT)
            else $fatal(1, "NNUE thread count is outside the ThreadID domain");
    end
`endif
endmodule
