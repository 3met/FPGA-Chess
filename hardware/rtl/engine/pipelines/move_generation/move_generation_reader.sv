// Four independently draining buffers feed one two-ended move RAM per thread.
import chess_defs::*;
import engine_types::*;
import move_generation_defs::*;

module move_generation_reader #(
    parameter int THREAD_COUNT = engine_config::THREAD_COUNT,
    parameter int STACK_DEPTH = engine_config::STACK_DEPTH,
    parameter int MEMORY_ENTRIES = engine_config::MOVE_MEMORY_ENTRIES
) (
    input logic clk, rst_n, clear, flush,
    input logic node_init_valid[THREAD_COUNT], output logic node_init_ready[THREAD_COUNT],
    input PlyIndex node_init_ply[THREAD_COUNT],
    input logic pop[THREAD_COUNT],
    output MoveHead head[THREAD_COUNT],
    output logic storage_busy[THREAD_COUNT],
    input logic restore_valid, input ThreadID restore_tid, input PlyIndex restore_child_ply,
    input logic start[2], finish[2],
    output logic ready[2],
    input ThreadID request_tid[2], input PlyIndex request_ply[2],
    input logic write_valid[2], input Move write_move[2],
    input MoveBucketIndex write_bucket[2], output MoveBucketCount write_occupancy[2],
    output logic overflow_sticky
);
    localparam int SLOTS = 4;
    localparam int FRAME_COUNT = THREAD_COUNT * STACK_DEPTH;
    typedef logic [(FRAME_COUNT <= 1 ? 1 : $clog2(FRAME_COUNT))-1:0] FrameAddress;
    typedef logic [(THREAD_COUNT <= 1 ? 1 : $clog2(THREAD_COUNT))-1:0] ThreadIndex;
    logic cancel, preferred[2], choice[2];
    logic free[SLOTS], filling[SLOTS], forward[SLOTS], buffer_overflow[SLOTS];
    logic drain_valid[SLOTS], drain_last[SLOTS];
    Move drain_move[SLOTS];
    ThreadID owner[SLOTS];
    MoveBucketCounts counts[SLOTS];
    LaneCount total[SLOTS];
    logic early_room[THREAD_COUNT], stack_busy[THREAD_COUNT], stack_overflow[THREAD_COUNT];
    PlyIndex live_ply[THREAD_COUNT];
    logic initialize[THREAD_COUNT], start_noisy[THREAD_COUNT], start_quiet[THREAD_COUNT];
    logic release_child[THREAD_COUNT], restoring[THREAD_COUNT];
    logic quiet[THREAD_COUNT];
    PackedCounts saved_counts[THREAD_COUNT];

    assign cancel = !rst_n || clear || flush;

    // Prefer the other slot on the next job, but reuse a free slot when its
    // partner still has work. The lane may complete and restart on one edge.
    genvar lane, slot;
    generate
    for (lane = 0; lane < 2; lane++) begin : gen_lane
        localparam int FIRST = lane * 2;
        ThreadIndex tid;
        MoveBucketCount previous;
        assign tid = ThreadIndex'(request_tid[lane]);
        assign choice[lane] = preferred[lane] ? free[FIRST+1] : !free[FIRST];
        assign ready[lane] = !cancel && (free[FIRST] || free[FIRST+1])
            && !storage_busy[tid]
            && (lane == 0 || (live_ply[tid] == request_ply[lane]
                && head[tid].status == MOVE_NEED_QUIET));
        always_ff @(posedge clk) begin
            if (cancel) preferred[lane] <= 0;
            else if (start[lane]) preferred[lane] <= !choice[lane];
        end
        // A directly forwarded candidate does not increase buffer occupancy.
        assign previous = filling[FIRST] ? counts[FIRST][write_bucket[lane]]
            : counts[FIRST+1][write_bucket[lane]];
        assign write_occupancy[lane] = previous + MoveBucketCount'(!(forward[FIRST] || forward[FIRST+1]
            || buffer_overflow[FIRST] || buffer_overflow[FIRST+1]));
        for (slot = 0; slot < 2; slot++) begin : gen_slot
            localparam int S = FIRST + slot;
            move_generation_buffer #(.QUIET(lane == 1)) buffer_ram (
                .clk, .cancel, .start(start[lane] && choice[lane] == slot),
                .start_tid(request_tid[lane]), .finish(finish[lane]),
                .write_valid(write_valid[lane]), .write_move(write_move[lane]),
                .write_bucket(write_bucket[lane]), .early_room(early_room[ThreadIndex'(owner[S])]),
                .free(free[S]), .filling(filling[S]), .owner(owner[S]),
                .forward(forward[S]), .overflow(buffer_overflow[S]),
                .counts(counts[S]), .total(total[S]),
                .drain_valid(drain_valid[S]), .drain_last(drain_last[S]), .drain_move(drain_move[S])
            );
        end
    end
    endgenerate

    // Save only when a child first needs storage. Until then its parent may
    // still be generating, and a TT cutoff can return without a frame access.
    logic save, load;
    ThreadIndex save_tid;
    logic restored_quiet;
    PackedCounts restored_counts;
    MoveBucketCounts parent_counts;
    LaneCount parent_noisy, parent_quiet;
    FrameAddress save_address, load_address;

    // Rebuild totals only on restore. Ordinary pops decrement one live total.
    function automatic LaneCount sum_counts(input MoveBucketCounts values, input MoveBucketMask mask);
        automatic LaneCount sum = '0;
        for (int i = 0; i < MOVE_BUCKET_COUNT; i++)
            if (mask[i]) sum += LaneCount'(values[i]);
        return sum;
    endfunction

    // A single read port supplies one set of reconstructed totals to all owners.
    assign parent_counts = unpack_counts(restored_counts);
    assign parent_noisy = sum_counts(parent_counts, ~QUIET_BUCKET_MASK);
    assign parent_quiet = sum_counts(parent_counts, QUIET_BUCKET_MASK);

    // Noisy admission has first use of the single shared frame write port.
    // Explicit initialization covers direct ordering moves and null children.
    always_comb begin
        save = 0;
        save_tid = '0;
        for (int t = 0; t < THREAD_COUNT; t++) begin
            start_noisy[t] = start[0] && request_tid[0] == ThreadID'(t);
            start_quiet[t] = start[1] && request_tid[1] == ThreadID'(t);
            initialize[t] = start_noisy[t];
            if (start_noisy[t] && request_ply[0] != 0 && live_ply[t] != request_ply[0]) begin
                save = 1;
                save_tid = ThreadIndex'(t);
            end
        end
        for (int t = 0; t < THREAD_COUNT; t++) begin
            node_init_ready[t] = !cancel && !storage_busy[t] && !start_noisy[t] && !start_quiet[t]
                && (node_init_ply[t] == 0 || !save);
            if (node_init_valid[t] && node_init_ready[t]) begin
                initialize[t] = 1;
                if (node_init_ply[t] != 0) begin
                    save = 1;
                    save_tid = ThreadIndex'(t);
                end
            end
        end
    end

    // Address frozen parents by thread and parent ply, alongside board undo.
    assign load = restore_valid && !cancel && live_ply[ThreadIndex'(restore_tid)] == restore_child_ply;
    assign save_address = FrameAddress'(int'(save_tid)*STACK_DEPTH + int'(live_ply[save_tid]));
    assign load_address = FrameAddress'(int'(restore_tid)*STACK_DEPTH + int'(restore_child_ply)-1);
    sync_read_simple_dual_port_ram #(.NUM_WORDS(FRAME_COUNT), .WORD_SIZE(FRAME_BITS+1))
        frames (.clock(clk), .wren(save), .wraddress(save_address),
            .data({quiet[save_tid],saved_counts[save_tid]}), .rden(load),
            .rdaddress(load_address), .q({restored_quiet,restored_counts}));

    genvar thread_index;
    generate
    for (thread_index = 0; thread_index < THREAD_COUNT; thread_index++) begin : gen_thread
        logic early_write, reserve, write, last;
        Move early_move, data;
        LaneCount allocation;
        MoveBucketCounts allocated_counts;
        PlyIndex new_ply;
        assign new_ply = start_noisy[thread_index] ? request_ply[0] : node_init_ply[thread_index];
        assign release_child[thread_index] = load && restore_tid == ThreadID'(thread_index);
        assign storage_busy[thread_index] = stack_busy[thread_index] || restoring[thread_index];

        // Reversal of an unallocated child leaves its parent's head intact.
        always_ff @(posedge clk) begin
            restoring[thread_index] <= release_child[thread_index];
            if (cancel) live_ply[thread_index] <= '0;
            else if (initialize[thread_index]) live_ply[thread_index] <= new_ply;
            else if (release_child[thread_index]) live_ply[thread_index] <= restore_child_ply - PlyIndex'(1);
        end

        // Only the filling slot reserves a span. Drains carry their own
        // registered owner and can all write different thread RAMs together.
        always_comb begin
            early_write = 0;
            early_move = NULL_MOVE;
            reserve = 0;
            allocated_counts = '0;
            allocation = '0;
            write = 0;
            last = 0;
            data = NULL_MOVE;
            for (int s = 0; s < SLOTS; s++) begin
                if (owner[s] == ThreadID'(thread_index)) begin
                    if (forward[s]) begin
                        early_write = 1;
                        early_move = write_move[s/2];
                    end
                    if (filling[s] && finish[s/2]) begin
                        reserve = 1;
                        allocated_counts = counts[s];
                        allocation = total[s];
                    end
                    if (drain_valid[s]) begin
                        write = 1;
                        last = drain_last[s];
                        data = drain_move[s];
                    end
                end
            end
        end

        move_generation_stack #(.ENTRIES(MEMORY_ENTRIES)) stack (
            .clk, .cancel, .initialize(initialize[thread_index]), .root(new_ply == 0),
            .start_noisy(start_noisy[thread_index]), .start_quiet(start_quiet[thread_index]),
            .release_child(release_child[thread_index]), .restore(restoring[thread_index]),
            .parent_counts, .parent_noisy, .parent_quiet, .restored_quiet,
            .saved_counts(saved_counts[thread_index]), .quiet(quiet[thread_index]),
            .early_write, .early_move, .early_room(early_room[thread_index]),
            .reserve, .allocation, .allocated_counts, .drain_valid(write),
            .drain_last(last), .drain_move(data), .pop(pop[thread_index]), .head(head[thread_index]),
            .busy(stack_busy[thread_index]), .overflow(stack_overflow[thread_index])
        );
    end
    endgenerate

    // Both a full sorting partition and colliding stack reservations are OOM.
    always_ff @(posedge clk) begin
        if (!rst_n || clear) overflow_sticky <= 0;
        else if (!flush) begin
            for (int s = 0; s < SLOTS; s++)
                if (buffer_overflow[s]) overflow_sticky <= 1;
            for (int t = 0; t < THREAD_COUNT; t++)
                if (stack_overflow[t]) overflow_sticky <= 1;
        end
    end

`ifndef SYNTHESIS
    // Ownership prevents write collisions without a drain arbiter.
    always_ff @(posedge clk) if (!cancel) begin
        for (int s = 0; s < SLOTS; s++)
            for (int j = s+1; j < SLOTS; j++)
                if (drain_valid[s] && drain_valid[j]) assert (owner[s] != owner[j]);
        if (save && load) assert (save_address != load_address);
        if (restore_valid) assert (restore_child_ply != 0 && !storage_busy[ThreadIndex'(restore_tid)]);
        for (int t = 0; t < THREAD_COUNT; t++) begin
            if (initialize[t]) begin
                automatic PlyIndex ply = start_noisy[t] ? request_ply[0] : node_init_ply[t];
                assert (ply == 0 || ply == live_ply[t]+PlyIndex'(1)
                    || (start_noisy[t] && ply == live_ply[t]));
            end
        end
    end
`endif
endmodule
