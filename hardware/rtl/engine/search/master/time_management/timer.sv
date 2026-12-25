// By Emet Behrendt

import engine_types::*;

module timer #(
    parameter int CLOCK_FREQ = 100_000_000
) (
    input logic clk,
    input logic rst,
    input logic run,
    output TimeType time_ms
);

    // Round to the nearest whole cycle. Engine clocks are at least 1 MHz.
    localparam int CLKS_PER_MS = (CLOCK_FREQ + 500) / 1000;
    localparam int COUNTER_BITS = $clog2(CLKS_PER_MS);

    logic [COUNTER_BITS-1:0] clk_count;

    // Preserve the sub-millisecond remainder while paused and saturate elapsed time.
    always_ff @(posedge clk) begin
        if (rst) begin
            clk_count <= '0;
            time_ms <= '0;
        end else if (run) begin
            if (clk_count == COUNTER_BITS'(CLKS_PER_MS - 1)) begin
                clk_count <= '0;
                if (time_ms != '1)
                    time_ms <= time_ms + 1'b1;
            end else begin
                clk_count <= clk_count + 1'b1;
            end
        end
    end

endmodule : timer
