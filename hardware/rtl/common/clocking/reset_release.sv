// Assert reset asynchronously and release it through the minimum safe local-clock synchronizer.
module reset_release #(
    parameter int SYNC_STAGES = 2
) (
    input logic clk,
    input logic async_reset_n,
    output logic reset_n
);

    (* ASYNC_REG = "TRUE", altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED" *)
    logic [SYNC_STAGES-1:0] release_pipe = '0;

    initial begin
        if (SYNC_STAGES < 2) begin
            $error("reset_release SYNC_STAGES must be at least two");
        end
    end

    always_ff @(posedge clk or negedge async_reset_n) begin
        if (!async_reset_n) begin
            release_pipe <= '0;
        end else begin
            release_pipe <= {release_pipe[SYNC_STAGES-2:0], 1'b1};
        end
    end

    assign reset_n = release_pipe[SYNC_STAGES-1];

endmodule : reset_release
