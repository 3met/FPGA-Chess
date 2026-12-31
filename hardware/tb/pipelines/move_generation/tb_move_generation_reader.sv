import chess_defs::*;
import engine_types::*;
import move_generation_defs::*;

// Drive the real sorting buffers, drains and per-thread readers cycle by cycle.
module tb_move_generation_reader;
    localparam int THREADS = 4;
    logic clk = 0, rst_n = 0, clear = 0, flush = 0, overflow_sticky;
    logic node_init_valid[THREADS], node_init_ready[THREADS], pop[THREADS], storage_busy[THREADS];
    PlyIndex node_init_ply[THREADS];
    MoveHead head[THREADS];
    logic restore_valid = 0;
    ThreadID restore_tid = 0;
    PlyIndex restore_child_ply = 1;
    logic start[2], finish[2], ready[2], write_valid[2];
    ThreadID request_tid[2];
    PlyIndex request_ply[2];
    Move write_move[2];
    MoveBucketIndex write_bucket[2];
    MoveBucketCount write_occupancy[2];
    `include "hardware/tb/checks.svh"

    move_generation_reader #(.THREAD_COUNT(THREADS), .MEMORY_ENTRIES(32)) dut (.*);

    // Sample only after synchronous outputs settle.
    task automatic tick();
        clk = 0; #5; clk = 1; #5;
    endtask

    // Submit one accepted lane job.
    task automatic launch(input int lane, tid, ply);
        request_tid[lane] = ThreadID'(tid);
        request_ply[lane] = PlyIndex'(ply);
        #1;
        check(ready[lane], "lane admits free thread");
        start[lane] = 1;
        tick();
        start[lane] = 0;
    endtask

    // Emit one candidate in traversal order.
    task automatic emit_move(input int lane, bucket, value);
        write_valid[lane] = 1;
        write_bucket[lane] = MoveBucketIndex'(bucket);
        write_move[lane] = Move'(value);
        tick();
        write_valid[lane] = 0;
    endtask

    // Generation ends independently of background RAM writes.
    task automatic seal(input int lane);
        finish[lane] = 1;
        tick();
        finish[lane] = 0;
    endtask

    // Check payload and bucket before consuming the local output.
    task automatic take(input int tid, bucket, value);
        for (int i = 0; i < 40 && head[tid].status == MOVE_WAITING; i++) tick();
        check(head[tid].status == MOVE_AVAILABLE && head[tid].move == Move'(value)
            && head[tid].bucket == MoveBucketIndex'(bucket),
            $sformatf("thread %0d expected bucket %0d move %0d, got %p", tid, bucket, value, head[tid]));
        pop[tid] = 1;
        tick();
        pop[tid] = 0;
    endtask

    initial begin
        for (int t = 0; t < THREADS; t++) begin
            pop[t] = 0;
            node_init_valid[t] = 0;
            node_init_ply[t] = 0;
        end
        for (int l = 0; l < 2; l++) begin
            start[l] = 0;
            finish[l] = 0;
            write_valid[l] = 0;
            request_tid[l] = 0;
            request_ply[l] = 0;
            write_bucket[l] = 0;
            write_move[l] = '0;
        end
        tick();
        rst_n = 1;
        // Prime two quiet contexts, then overlap both drains of both lanes.
        for (int t = 2; t < 4; t++) begin
            launch(0,t,0);
            seal(0);
            check(head[t].status == MOVE_NEED_QUIET, "empty noisy phase");
        end
        launch(0,0,0);
        launch(1,2,0);
        for (int i = 0; i < 12; i++) begin
            write_valid[0] = 1; write_bucket[0] = 6; write_move[0] = Move'(100+i);
            write_valid[1] = 1; write_bucket[1] = 4; write_move[1] = Move'(200+i);
            tick();
        end
        write_valid[0] = 0;
        write_valid[1] = 0;
        seal(0);
        seal(1);
        launch(0,1,0);
        launch(1,3,0);
        emit_move(0,6,301);
        emit_move(0,6,302);
        emit_move(1,3,401);
        seal(0);
        seal(1);
        check(dut.drain_valid[0] && dut.drain_valid[1] && dut.drain_valid[2] && dut.drain_valid[3],
            "all four buffers drain on the same cycle");
        take(3,3,401);
        take(1,6,301);
        take(1,6,302);
        for (int i = 0; i < 12; i++) begin
            take(0,6,100+i);
            take(2,4,200+i);
        end

        // A held early candidate must not let later arrivals jump the queue.
        launch(0,0,0);
        emit_move(0,1,501);
        check(head[0].status == MOVE_WAITING, "unfinished high bucket blocks lower moves");
        emit_move(0,7,502);
        emit_move(0,7,503);
        take(0,7,502);
        emit_move(0,7,504);
        emit_move(0,2,505);
        seal(0);
        take(0,7,503);
        take(0,7,504);
        while (storage_busy[0]) tick();
        check(head[0].status == MOVE_NEED_QUIET, "bad captures wait for quiet");
        launch(1,0,0);
        emit_move(1,0,601);
        emit_move(1,3,602);
        emit_move(1,5,603);
        seal(1);
        take(0,5,603);
        take(0,3,602);
        while (storage_busy[0]) tick();

        // Reserve above the partially consumed parent, then abandon a child.
        launch(0,0,1);
        emit_move(0,6,701);
        emit_move(0,6,702);
        seal(0);
        take(0,6,701);
        while (storage_busy[0]) tick();
        restore_valid = 1;
        tick();
        restore_valid = 0;
        take(0,2,505);
        take(0,1,501);
        take(0,0,601);
        check(head[0].status == MOVE_EXHAUSTED && !overflow_sticky, "both stacks exhausted");
        check(dut.gen_thread[0].stack.noisy_sp == 0 && dut.gen_thread[0].stack.quiet_sp == 0,
            "cutoff and pops reclaimed every entry");

        // Cancellation must invalidate in-flight drain data without clearing RAM.
        launch(0,0,0);
        emit_move(0,6,801);
        seal(0);
        flush = 1;
        tick();
        flush = 0;
        tick();
        check(head[0].status == MOVE_WAITING && !storage_busy[0], "flush retires the drain");
        launch(0,0,0);
        for (int i = 0; i <= BUFFER_CAPACITY[2]; i++) emit_move(0,2,901+i);
        check(overflow_sticky, "sorting partition overflow is sticky");
        clear = 1;
        tick();
        check(!overflow_sticky, "clear retires overflow");
        finish_test();
    end
endmodule
