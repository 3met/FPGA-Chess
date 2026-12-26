// Primary preference, rotating helpers and stable ownership through backpressure.
import engine_types::*;

module search_arbiter #(
    parameter int COUNT = engine_config::THREAD_COUNT,
    parameter bit PRIMARY_FIRST = 1'b1
) (
    input logic clk, clear,
    input logic [COUNT-1:0] requests,
    input logic valid, ready,
    output ThreadID selected,
    output ThreadID cursor
);
    logic held;
    ThreadID owner;
    logic [COUNT-1:0] after_cursor;
    logic [COUNT-1:0] candidates;

    // Two fixed scans avoid a variable rotation of every request bit.
    always_comb begin
        for (int i = 0; i < COUNT; i++)
            after_cursor[i] = requests[i] && (i >= int'(cursor));
        candidates = |after_cursor ? after_cursor : requests;
        selected = '0;
        for (int i = COUNT-1; i >= 0; i--)
            if (candidates[i]) selected = ThreadID'(i);
        if (PRIMARY_FIRST && requests[0]) selected = '0;
        if (held) selected = owner;
    end

    // The requester retains the payload. Primary grants preserve helper rotation.
    always_ff @(posedge clk) begin
        if (clear) begin
            cursor <= '0;
            held <= 1'b0;
        end else begin
            held <= valid && !ready;
            if (valid && !ready) owner <= selected;
            if (valid && ready && (!PRIMARY_FIRST || selected != 0))
                cursor <= int'(selected) == COUNT-1 ? '0 : selected + ThreadID'(1);
        end
    end
endmodule : search_arbiter
