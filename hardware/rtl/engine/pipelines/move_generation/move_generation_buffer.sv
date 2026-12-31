// One physical sorting RAM. Its input and drain are mutually exclusive.
import chess_defs::*;
import engine_types::*;
import move_generation_defs::*;

module move_generation_buffer #(
    parameter bit QUIET = 0
) (
    input logic clk, cancel,
    input logic start, finish,
    input ThreadID start_tid,
    input logic write_valid, early_room,
    input MoveBucketIndex write_bucket,
    input Move write_move,
    output logic free, filling, forward, overflow,
    output ThreadID owner,
    output MoveBucketCounts counts,
    output LaneCount total,
    output logic drain_valid, drain_last,
    output Move drain_move
);
    // Partition only this lane's four buckets, in descending search priority.
    localparam int ORDER[4] = '{QUIET ? 5 : 7, QUIET ? 4 : 6, QUIET ? 3 : 2, QUIET ? 0 : 1};
    localparam int BASE[4] = '{0, BUFFER_CAPACITY[ORDER[0]],
        BUFFER_CAPACITY[ORDER[0]] + BUFFER_CAPACITY[ORDER[1]],
        BUFFER_CAPACITY[ORDER[0]] + BUFFER_CAPACITY[ORDER[1]] + BUFFER_CAPACITY[ORDER[2]]};
    localparam int WORDS = BASE[3] + BUFFER_CAPACITY[ORDER[3]];
    typedef logic [$clog2(WORDS)-1:0] Address;
    typedef enum logic [1:0] {FREE, FILL, DRAIN} State;
    State state;
    logic append, issue, last_word, full;
    logic [3:0] pending;
    logic [1:0] selected;
    MoveBucketCount cursor;
    Address address;

    assign free = state == FREE;
    assign filling = state == FILL;
    // Never skip an older buffered move, even when the output becomes empty.
    assign forward = filling && write_valid && early_room
        && write_bucket == MoveBucketIndex'(ORDER[0]) && counts[ORDER[0]] == 0;
    // Decode only this lane's four partitions.
    always_comb begin
        full = 0;
        for (int i = 0; i < 4; i++)
            if (write_bucket == MoveBucketIndex'(ORDER[i]))
                full = counts[ORDER[i]] == MoveBucketCount'(BUFFER_CAPACITY[ORDER[i]]);
    end
    assign overflow = filling && write_valid && !forward && full;
    assign append = filling && write_valid && !forward && !overflow;

    // The first read coincides with reservation. The last read frees the RAM
    // while its registered output still belongs to the previous owner.
    always_comb begin
        selected = '0;
        for (int i = 3; i >= 0; i--) begin
            pending[i] = counts[ORDER[i]] != 0;
            if (pending[i]) selected = 2'(i);
        end
        issue = (state == DRAIN || (filling && finish)) && |pending;
        last_word = cursor + MoveBucketCount'(1) == counts[ORDER[selected]];
        address = Address'(BASE[selected]) + Address'(cursor);
        if (append)
            for (int i = 0; i < 4; i++)
                if (write_bucket == MoveBucketIndex'(ORDER[i]))
                    address = Address'(BASE[i]) + Address'(counts[ORDER[i]]);
    end

    // Shared address and disjoint enables infer single-port storage.
    (* ramstyle = "M10K" *) (* ram_style = "block" *)
    Move memory[0:WORDS-1];
    always_ff @(posedge clk) begin
        if (append) memory[address] <= write_move;
        else if (issue) drain_move <= memory[address];
    end

    // Counts are sampled by the owner at finish, before draining clears them.
    always_ff @(posedge clk) begin
        drain_valid <= issue;
        drain_last <= issue && total == LaneCount'(1);
        if (cancel) begin
            state <= FREE;
            drain_valid <= 0;
            owner <= '0;
            counts <= '0;
            total <= '0;
            cursor <= '0;
        end else if (start) begin
            state <= FILL;
            owner <= start_tid;
            counts <= '0;
            total <= '0;
            cursor <= '0;
        end else if (append) begin
            for (int i = 0; i < 4; i++)
                if (write_bucket == MoveBucketIndex'(ORDER[i]))
                    counts[ORDER[i]] <= counts[ORDER[i]] + MoveBucketCount'(1);
            total <= total + LaneCount'(1);
        end else if (issue) begin
            total <= total - LaneCount'(1);
            state <= total == LaneCount'(1) ? FREE : DRAIN;
            if (last_word) begin
                cursor <= '0;
                for (int i = 0; i < 4; i++)
                    if (selected == 2'(i)) counts[ORDER[i]] <= '0;
            end else cursor <= cursor + MoveBucketCount'(1);
        end else if (filling && finish) state <= FREE;
    end
endmodule
