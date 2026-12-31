// One thread's two opposing stacks and independent held move output.
import chess_defs::*;
import move_generation_defs::*;

module move_generation_stack #(
    parameter int ENTRIES = engine_config::MOVE_MEMORY_ENTRIES
) (
    input logic clk, cancel,
    input logic initialize, root, start_noisy, start_quiet,
    input logic release_child, restore,
    input MoveBucketCounts parent_counts,
    input LaneCount parent_noisy, parent_quiet,
    input logic restored_quiet,
    output PackedCounts saved_counts,
    output logic quiet,
    input logic early_write,
    input Move early_move,
    output logic early_room,
    input logic reserve,
    input LaneCount allocation,
    input MoveBucketCounts allocated_counts,
    input logic drain_valid, drain_last,
    input Move drain_move,
    input logic pop,
    output MoveHead head,
    output logic busy, overflow
);
    // Both pointers count used entries from their own end, including ancestors.
    localparam int WIDTH = $clog2(ENTRIES + 1);
    typedef logic [WIDTH-1:0] Pointer;
    typedef logic [$clog2(ENTRIES)-1:0] Address;
    typedef logic [(WIDTH > $bits(LaneCount) ? WIDTH : $bits(LaneCount))+1:0] Sum;
    Pointer noisy_sp, quiet_sp, write_sp;
    LaneCount noisy_left, quiet_left;
    MoveBucketCounts counts;
    logic generating, draining, initialized;
    logic early_valid, cached, forwarded;
    Move ram_move, forwarded_move;
    MoveBucketIndex cached_bucket;
    logic read_ram, fetch, bypass, consume, consume_quiet;
    MoveBucketMask eligible;
    MoveBucketIndex selected;
    Pointer top;
    Address read_address, write_address;
    logic read_quiet;

    // Translate a one-based logical top into a physical word at either end.
    function automatic Address address(input logic from_high, input Pointer position);
        return from_high ? Address'(ENTRIES) - Address'(position)
            : Address'(position) - Address'(1);
    endfunction

    assign saved_counts = pack_counts(counts);
    assign busy = generating || draining;
    assign overflow = reserve && Sum'(noisy_sp) + Sum'(quiet_sp) + Sum'(allocation) > Sum'(ENTRIES);
    assign early_room = !early_valid;
    assign consume = pop && cached;
    assign consume_quiet = QUIET_BUCKET_MASK[cached_bucket];

    // Reserve the complete span once. A pop can reclaim a written word
    // while the drain continues towards lower-priority entries.
    always_ff @(posedge clk) begin
        if (cancel || initialize) begin
            initialized <= !cancel && start_noisy;
            quiet <= 0;
            generating <= !cancel && start_noisy;
            draining <= 0;
            counts <= '0;
            noisy_left <= '0;
            quiet_left <= '0;
            if (cancel || root) begin
                noisy_sp <= '0;
                quiet_sp <= '0;
            end
        end else if (release_child) begin
            noisy_sp <= noisy_sp - Pointer'(noisy_left);
            quiet_sp <= quiet_sp - Pointer'(quiet_left);
            initialized <= 0;
        end else if (restore) begin
            counts <= parent_counts;
            noisy_left <= parent_noisy;
            quiet_left <= parent_quiet;
            quiet <= restored_quiet;
            initialized <= 1;
        end else if (start_quiet) begin
            quiet <= 1;
            generating <= 1;
        end else if (reserve) begin
            generating <= 0;
            draining <= allocation != 0;
            for (int i = 0; i < MOVE_BUCKET_COUNT; i++)
                if (QUIET_BUCKET_MASK[i] == quiet) counts[i] <= allocated_counts[i];
            if (quiet) begin
                quiet_sp <= quiet_sp + Pointer'(allocation);
                write_sp <= quiet_sp + Pointer'(allocation);
                quiet_left <= allocation;
            end else begin
                noisy_sp <= noisy_sp + Pointer'(allocation);
                write_sp <= noisy_sp + Pointer'(allocation);
                noisy_left <= allocation;
            end
        end else begin
            if (drain_valid) begin
                write_sp <= write_sp - Pointer'(1);
                if (drain_last) draining <= 0;
            end
            if (consume) begin
                counts[cached_bucket] <= counts[cached_bucket] - MoveBucketCount'(1);
                if (consume_quiet) begin
                    quiet_sp <= quiet_sp - Pointer'(1);
                    quiet_left <= quiet_left - LaneCount'(1);
                end else begin
                    noisy_sp <= noisy_sp - Pointer'(1);
                    noisy_left <= noisy_left - LaneCount'(1);
                end
            end
        end
    end

    // A generated top move lives only in the output. A forwarded drain word
    // represents an allocated entry and must be popped exactly like a RAM hit.
    always_comb begin
        eligible = '0;
        selected = '0;
        for (int i = 0; i < MOVE_BUCKET_COUNT; i++) begin
            eligible[i] = counts[i] != 0 && (quiet || GOOD_NOISY_BUCKET_MASK[i]);
            if (eligible[i]) selected = MoveBucketIndex'(i);
        end
        head.move = forwarded ? forwarded_move : ram_move;
        head.bucket = cached_bucket;
        head.status = MOVE_WAITING;
        if (!cancel) begin
            if (early_valid || cached) head.status = MOVE_AVAILABLE;
            else if (initialized && !generating && !(|eligible))
                head.status = quiet ? MOVE_EXHAUSTED : MOVE_NEED_QUIET;
        end
    end

    // Prefetch locally. Suppress mixed-port collisions on both RAM vendors.
    assign read_quiet = QUIET_BUCKET_MASK[selected];
    assign top = read_quiet ? quiet_sp : noisy_sp;
    assign read_address = address(read_quiet, top);
    assign write_address = address(quiet, write_sp);
    assign bypass = draining && read_quiet == quiet && top == write_sp;
    assign fetch = !cancel && initialized && !generating && !cached && !early_valid
        && |eligible && (!draining || read_quiet != quiet || top > write_sp || (bypass && drain_valid));
    assign read_ram = fetch && !bypass;

    sync_read_simple_dual_port_ram #(.NUM_WORDS(ENTRIES), .WORD_SIZE($bits(Move))) moves (
        .clock(clk), .wren(drain_valid && !cancel), .wraddress(write_address), .data(drain_move),
        .rden(read_ram), .rdaddress(read_address), .q(ram_move)
    );

    // The synchronous RAM holds its own output until the next prefetch.
    always_ff @(posedge clk) begin
        if (cancel || initialize || release_child || start_quiet) begin
            early_valid <= 0;
            cached <= 0;
        end else if (early_write) begin
            early_valid <= 1;
            forwarded <= 1;
            forwarded_move <= early_move;
            cached_bucket <= quiet ? QUIET_HIGHEST_BUCKET : GOOD_NOISY_HIGH_BUCKET;
        end else if (fetch) begin
            cached <= 1;
            forwarded <= bypass;
            forwarded_move <= drain_move;
            cached_bucket <= selected;
        end else if (pop) begin
            early_valid <= 0;
            cached <= 0;
        end
    end

`ifndef SYNTHESIS
    // Only an accepted, visible move may change the stack boundary.
    always_ff @(posedge clk) if (!cancel) begin
        if (pop) assert (head.status == MOVE_AVAILABLE);
        if (release_child || initialize || start_quiet) assert (!busy);
        if (drain_valid) assert (draining);
        if (consume) assert (counts[cached_bucket] != 0);
    end
`endif
endmodule
