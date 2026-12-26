`timescale 1ns/1ps
module tb_nnue_multiplier_vector;
    // Exercise both a complete group and a final group with one padded lane.
    localparam int LANES = 15;
    localparam int GROUPS = (LANES + 7) / 8;
    logic clk = 0;
    logic [LANES*4-1:0] activations, weights;
    wire signed [10:0] partial_sums[GROUPS];
    int pass_count = 0;
    int fail_count = 0;
    nnue_multiplier_vector #(.LANES(LANES)) dut (.*);

    // Check each registered result against scalar arithmetic after changing the inputs.
    task automatic check_vector;
        int expected[GROUPS];
        for (int i = 0; i < GROUPS; i++) expected[i] = 0;
        for (int lane = 0; lane < LANES; lane++)
            expected[lane/8] += int'(activations[lane*4 +: 4]) * int'($signed(weights[lane*4 +: 4]));
        #1 clk = 1;
        #1 clk = 0;
        activations = '0;
        #1;
        for (int i = 0; i < GROUPS; i++) begin
            if (int'(partial_sums[i]) === expected[i]) pass_count++;
            else begin
                fail_count++;
                $error("group %0d: expected %0d, got %0d", i, expected[i], partial_sums[i]);
            end
        end
    endtask

    // Check both sum extrema, then sweep every input combination for adjacent pairs.
    initial begin
        activations = '1;
        weights = {LANES{4'h8}};
        check_vector();
        activations = '1;
        weights = {LANES{4'h7}};
        check_vector();
        for (int a = 0; a < 16; a++)
            for (int b = 0; b < 16; b++)
                for (int wa = 0; wa < 16; wa++)
                    for (int wb = 0; wb < 16; wb++) begin
                        for (int lane = 0; lane < LANES; lane++) begin
                            activations[lane*4 +: 4] = 4'((lane%2 == 0 ? a : b) + lane);
                            weights[lane*4 +: 4] = 4'((lane%2 == 0 ? wa : wb) + 3*lane);
                        end
                        check_vector();
                    end
        $display("Pass Count: %0d", pass_count);
        $display("Fail Count: %0d", fail_count);
        if (fail_count != 0) $fatal(1, "NNUE multiplier vector failed");
        $finish;
    end
endmodule
