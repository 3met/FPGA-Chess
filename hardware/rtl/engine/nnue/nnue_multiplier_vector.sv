// Multiply unsigned activations by signed weights and register one sum per eight lanes.
module nnue_multiplier_vector #(
    parameter int LANES = 8
) (
    input logic clk,
    input logic [LANES*4-1:0] activations,
    input logic [LANES*4-1:0] weights,
    output logic signed [10:0] partial_sums[(LANES+7)/8]
);
    localparam int GROUPS = (LANES + 7) / 8;
    typedef logic signed [7:0] Product;
    typedef logic signed [9:0] QuadSum;

    // Zero-extend the final group so both implementations use the same balanced tree.
    wire [GROUPS*32-1:0] a = (GROUPS*32)'(activations);
    wire [GROUPS*32-1:0] w = (GROUPS*32)'(weights);
    Product products[GROUPS*8];
    QuadSum quad_sums[GROUPS*2];

    genvar quad, pair_index, lane;
    generate
`ifdef FPGA_CHESS_CYCLONE_V
        // Each DSP computes four products using two unsigned 18x18 multipliers.
        for (quad = 0; quad < GROUPS*2; quad = quad + 1) begin : gen_dsp
            wire [35:0] packed_activations, packed_magnitudes;
            wire [71:0] magnitude_products;

            // Base 256 keeps the cross term (at most 2*15*8 = 240) out of the high product.
            for (pair_index = 0; pair_index < 2; pair_index = pair_index + 1) begin : gen_pair
                localparam int LANE = quad*4 + pair_index*2;
                wire signed [3:0] weight_a = w[LANE*4 +: 4];
                wire signed [3:0] weight_b = w[LANE*4+4 +: 4];
                wire [3:0] magnitude_a = weight_a < 0 ? 4'(-weight_a) : 4'(weight_a);
                wire [3:0] magnitude_b = weight_b < 0 ? 4'(-weight_b) : 4'(weight_b);
                wire signed [7:0] product_a = magnitude_products[pair_index*36 +: 8];
                wire signed [7:0] product_b = magnitude_products[pair_index*36+16 +: 8];
                assign packed_activations[pair_index*18 +: 18] = {6'b0, a[LANE*4+4 +: 4], 4'b0, a[LANE*4 +: 4]};
                assign packed_magnitudes[pair_index*18 +: 18] = {6'b0, magnitude_b, 4'b0, magnitude_a};
                assign products[LANE] = weight_a < 0 ? -product_a : product_a;
                assign products[LANE+1] = weight_b < 0 ? -product_b : product_b;
            end

            // A whole-block primitive prevents the fitter from spreading independent
            // 18x18 operations across spare DSPs. Unused primitive ports stay disconnected.
            cyclonev_mac #(
                .operation_mode("m18x18_full"),
                .ax_width(18),
                .ay_scan_in_width(18),
                .bx_width(18), .by_width(18),
                .result_a_width(36), .result_b_width(36)
            ) dsp (
                .ax(packed_activations[17:0]),
                .ay(packed_magnitudes[17:0]),
                .bx(packed_activations[35:18]), .by(packed_magnitudes[35:18]),
                .resulta(magnitude_products[35:0]), .resultb(magnitude_products[71:36]),
                .az(), .bz(), .coefsela(), .coefselb(),
                .scanin(), .chainin(), .loadconst(), .accumulate(), .negate(), .sub(),
                .clk(), .ena(), .aclr(), .scanout(), .chainout(), .dftout()
            );
        end
`else
        // Keep the unsigned activation positive when inferring a signed multiply.
        for (lane = 0; lane < GROUPS*8; lane = lane + 1) begin : gen_multiply
            wire signed [4:0] activation = {1'b0, a[lane*4 +: 4]};
            wire signed [3:0] weight = w[lane*4 +: 4];
            assign products[lane] = activation * weight;
        end
`endif

        // Reduce four products locally, then register the sum of two adjacent quads.
        for (quad = 0; quad < GROUPS*2; quad = quad + 1) begin : gen_quad
            localparam int BASE = quad*4;
            assign quad_sums[quad] = (QuadSum'(products[BASE]) + QuadSum'(products[BASE+1]))
                + (QuadSum'(products[BASE+2]) + QuadSum'(products[BASE+3]));
        end
    endgenerate

    always_ff @(posedge clk) begin
        for (int group_id = 0; group_id < GROUPS; group_id++)
            partial_sums[group_id] <= quad_sums[group_id*2] + quad_sums[group_id*2+1];
    end
endmodule
