`timescale 1ns/1ns

import tt_defs::*;

module tb_sdr_sdram_controller #(
    parameter int TEST_CAS_LATENCY = 2
);

    logic clk = 1'b0;
    logic rst_n = 1'b0;
    logic ready;
    logic error;
    logic req_valid;
    logic req_ready;
    logic req_write;
    TTWordAddress req_address;
    TTBurstLength req_length;
    logic write_valid;
    logic write_ready;
    logic write_last;
    logic [15:0] write_data;
    logic read_valid;
    logic read_ready;
    logic read_last;
    logic [15:0] read_data;
    logic done_valid;
    logic done_ready;
    logic done_error;
    logic [12:0] dram_addr;
    logic [1:0] dram_ba;
    logic dram_cas_n;
    logic dram_cke;
    logic dram_cs_n;
    logic dram_ldqm;
    logic dram_ras_n;
    logic dram_udqm;
    logic dram_we_n;
    wire [15:0] dram_dq;

    logic dq_drive_enable;
    logic [15:0] dq_drive_data;
    int read_delay;
    int read_drive_count;
    int precharge_count;
    int single_precharge_count;
    int refresh_count;
    int mode_count;
    int write_count;
    int completion_count = 0;
    logic [12:0] mode_address;
    logic [9:0] write_columns[0:15];
    logic physical_write_active;
    int physical_write_words;
    logic [15:0] physical_write_data[0:7];
    int pass_count = 0;
    int fail_count = 0;

    always #5 clk = ~clk;

    assign dram_dq = dq_drive_enable ? dq_drive_data : 16'hzzzz;

    sdr_sdram_controller #(
        .CLOCK_FREQ(133_333_333),
        .ENTRY_COUNT(2),
        .WORDS_PER_ENTRY(TT_WORDS_PER_ENTRY), .BURST_BITS(TT_BURST_BITS),
        .CAS_LATENCY(TEST_CAS_LATENCY)
    ) dut (
        .clk,
        .read_capture_clk(clk),
        .rst_n,
        .ready,
        .error,
        .req_valid,
        .req_ready,
        .req_write,
        .req_address,
        .req_length,
        .write_valid,
        .write_ready,
        .write_data,
        .write_last,
        .read_valid,
        .read_ready,
        .read_data,
        .read_last,
        .done_valid,
        .done_ready,
        .done_error,
        .dram_addr,
        .dram_ba,
        .dram_cas_n,
        .dram_cke,
        .dram_cs_n,
        .dram_dq,
        .dram_ldqm,
        .dram_ras_n,
        .dram_udqm,
        .dram_we_n
    );

    // Count terminal handshakes independently of the physical close state.
    always @(posedge clk)
        if (rst_n && done_valid && done_ready) completion_count++;

    // Observe physical commands and provide a minimal two-word read response.
    always @(posedge clk) begin
        if (!dram_cs_n && dram_cke) begin
            case ({dram_ras_n, dram_cas_n, dram_we_n})
                3'b010: begin
                    precharge_count++;
                    if (!dram_addr[10]) single_precharge_count++;
                end
                3'b001: refresh_count++;
                3'b000: begin
                    mode_count++;
                    mode_address <= dram_addr;
                end
                3'b100: begin
                    write_columns[write_count] <= dram_addr[9:0];
                    write_count++;
                end
                default: begin end
            endcase

            if ({dram_ras_n, dram_cas_n, dram_we_n} == 3'b100) begin
                physical_write_active <= 1'b1;
                physical_write_words <= 1;
                physical_write_data[0] <= dram_dq;
            end else if (physical_write_active) begin
                if ({dram_ras_n, dram_cas_n, dram_we_n} == 3'b110) begin
                    physical_write_active <= 1'b0;
                end else begin
                    physical_write_data[physical_write_words] <= dram_dq;
                    physical_write_words <= physical_write_words + 1;
                end
            end

            if ({dram_ras_n, dram_cas_n, dram_we_n} == 3'b101) begin
                read_delay <= TEST_CAS_LATENCY - 1;
                read_drive_count <= 0;
            end
        end

        if (read_delay > 0) begin
            read_delay <= read_delay - 1;
            if (read_delay == 1) begin
                dq_drive_enable <= 1'b1;
                dq_drive_data <= 16'h9abc;
                read_drive_count <= 1;
            end
        end else if (dq_drive_enable) begin
            if (read_drive_count == 1) begin
                dq_drive_data <= 16'hdef0;
                read_drive_count <= 2;
            end else begin
                dq_drive_enable <= 1'b0;
            end
        end
    end

    task automatic check(input logic condition, input string label);
        if (condition) begin
            pass_count += 1;
        end else begin
            fail_count += 1;
            $error("[FAIL] %s", label);
        end
    endtask : check

    task automatic reset_dut();
        req_valid = 1'b0;
        req_write = 1'b0;
        req_address = '0;
        req_length = '0;
        write_valid = 1'b0;
        write_data = '0;
        write_last = 1'b0;
        read_ready = 1'b1;
        done_ready = 1'b1;
        precharge_count = 0;
        single_precharge_count = 0;
        refresh_count = 0;
        mode_count = 0;
        write_count = 0;
        dq_drive_enable = 1'b0;
        dq_drive_data = '0;
        read_delay = 0;
        read_drive_count = 0;
        physical_write_active = 1'b0;
        physical_write_words = 0;
        repeat (3) @(negedge clk);
        rst_n = 1'b1;
    endtask : reset_dut

    task automatic issue_request(
        input logic is_write,
        input TTWordAddress address,
        input logic [3:0] length
    );
        @(negedge clk);
        while (!req_ready) @(negedge clk);
        req_write = is_write;
        req_address = address;
        req_length = length;
        req_valid = 1'b1;
        @(negedge clk);
        req_valid = 1'b0;
    endtask : issue_request

    task automatic send_write_word(
        input logic [15:0] data,
        input logic last,
        input int gap_cycles = 0
    );
        repeat (gap_cycles) @(negedge clk);
        while (!write_ready) @(negedge clk);
        write_data = data;
        write_last = last;
        write_valid = 1'b1;
        @(negedge clk);
        write_valid = 1'b0;
        write_last = 1'b0;
    endtask : send_write_word

    task automatic wait_for_completion();
        while (!done_valid) @(negedge clk);
    endtask : wait_for_completion

    // Hold a command valid while the controller finishes an earlier request.
    task automatic queue_request(
        input logic is_write,
        input TTWordAddress address,
        input logic [3:0] length
    );
        @(negedge clk);
        req_write = is_write;
        req_address = address;
        req_length = length;
        req_valid = 1'b1;
        while (!req_ready) @(negedge clk);
        @(negedge clk);
        req_valid = 1'b0;
    endtask : queue_request

    task automatic test_initialization();
        while (!ready) @(negedge clk);
        check(!error, "initialization completed without error");
        check(precharge_count >= 1, "initialization precharged SDRAM");
        check(refresh_count >= 2, "initialization issued refreshes");
        check(mode_count == 1, "mode register programmed once");
        check(mode_address == 13'((TEST_CAS_LATENCY << 4) | 7),
            "mode register selected the configured CAS latency");
        check(write_count >= 2, "metadata sweep invalidated every test entry");
    endtask : test_initialization

    task automatic test_buffered_write();
        int single_precharge_base;

        while (!req_ready) @(negedge clk);
        single_precharge_base = single_precharge_count;
        physical_write_words = 0;
        issue_request(1'b1, TTWordAddress'(20), 4'd2);
        send_write_word(16'h1234, 1'b0, 3);
        send_write_word(16'h5678, 1'b1, 3);
        wait_for_completion();
        check(!done_error, "runtime burst completed");
        check(write_count >= 3, "runtime write command issued");
        check(physical_write_words == 2, "gapped input produced exactly two physical beats");
        check(physical_write_data[0] == 16'h1234
                && physical_write_data[1] == 16'h5678,
            "gapped input retained consecutive physical write data");
        while (!req_ready) @(negedge clk);
        check(single_precharge_count == single_precharge_base + 1,
            "terminal write closed its bank before accepting another request");
    endtask : test_buffered_write

    task automatic test_read_backpressure();
        automatic bit first_word_stable = 1'b1;
        int single_precharge_base;

        while (!req_ready) @(negedge clk);
        single_precharge_base = single_precharge_count;
        read_ready = 1'b0;
        issue_request(1'b0, TTWordAddress'(20), 4'd2);
        while (!read_valid) @(negedge clk);
        check(read_data == 16'h9abc && !read_last,
            "first read word captured on safe edge");
        repeat (3) begin
            @(negedge clk);
            first_word_stable &= read_valid && read_data == 16'h9abc && !read_last;
        end
        check(first_word_stable, "staged read data remained stable under backpressure");
        while (single_precharge_count == single_precharge_base) @(negedge clk);
        check(read_valid && read_data == 16'h9abc && !done_valid,
            "read row closed while buffered response remained stalled");
        read_ready = 1'b1;
        @(negedge clk);
        check(read_valid && read_data == 16'hdef0 && read_last,
            "second read word completed burst");
        wait_for_completion();
    endtask : test_read_backpressure

    // A ready receiver drains early words while the remaining burst is captured.
    task automatic test_overlapped_read();
        int completion_base;
        while (!req_ready) @(negedge clk);
        completion_base = completion_count;
        read_ready = 1'b1;
        issue_request(1'b0, TTWordAddress'(20), 4'd2);
        while (!read_valid) @(negedge clk);
        check(dut.read_capture_count < dut.transaction_length,
            "first word is available before the complete burst is captured");
        check(read_data == 16'h9abc && !read_last && !done_valid,
            "streamed first word has data and no premature completion");
        @(negedge clk);
        check(read_valid && read_data == 16'hdef0 && read_last,
            "streamed second word follows without a delivery gap");
        @(negedge clk);
        check(!read_valid, "each captured word is delivered exactly once");
        wait_for_completion();
        check(dut.remaining == 0 && !done_error,
            "streaming completion follows physical burst completion");
        check(!req_ready, "completion overlaps bank precharge recovery");
        while (!req_ready) @(negedge clk);
        check(completion_count == completion_base + 1,
            "early completion is acknowledged exactly once");
    endtask : test_overlapped_read

    // Pending same-row requests must not suppress the closed-row policy.
    task automatic test_queued_request_closes_row();
        int single_precharge_base;

        while (!req_ready) @(negedge clk);
        single_precharge_base = single_precharge_count;
        issue_request(1'b1, TTWordAddress'(40), 4'd2);
        send_write_word(16'h1111, 1'b0);
        send_write_word(16'h2222, 1'b1);
        fork
            queue_request(1'b0, TTWordAddress'(60), 4'd2);
            wait_for_completion();
        join
        check(single_precharge_count == single_precharge_base + 1,
            "queued same-row traffic still closed the preceding write bank");
        wait_for_completion();
    endtask : test_queued_request_closes_row

    task automatic test_row_crossing_write();
        automatic int crossing_write_base = write_count;
        int single_precharge_base;

        while (!req_ready) @(negedge clk);
        single_precharge_base = single_precharge_count;
        issue_request(1'b1, TTWordAddress'(1022), 4'd5);
        for (int word = 0; word < 5; word++) begin
            send_write_word(16'(16'h8000 + word), word == 4);
        end
        wait_for_completion();
        while (!req_ready) @(negedge clk);
        check(single_precharge_count == single_precharge_base + 2,
            "row-crossing write closed both physical segments");
        check(write_count == crossing_write_base + 2,
            "row-crossing write split into two physical bursts");
        check(write_columns[crossing_write_base] == 10'd1022
                && write_columns[crossing_write_base + 1] == 10'd0,
            "row-crossing write restarted at column zero of the next row");
    endtask : test_row_crossing_write

    // Buffered read data must survive closing and reopening across a row boundary.
    task automatic test_row_crossing_read();
        int single_precharge_base;
        bit data_matches;
        while (!req_ready) @(negedge clk);
        single_precharge_base = single_precharge_count;
        read_ready = 1'b0;
        issue_request(1'b0, TTWordAddress'(1022), 4'd4);
        while (dut.read_capture_count != 4 || single_precharge_count < single_precharge_base + 2)
            @(negedge clk);
        check(!done_valid && !dut.open_valid[0],
            "row-crossing read closed both segments before stalled delivery");
        data_matches = 1'b1;
        read_ready = 1'b1;
        for (int word = 0; word < 4; word++) begin
            data_matches &= read_valid && read_data == (word[0] ? 16'hdef0 : 16'h9abc)
                && read_last == (word == 3);
            @(negedge clk);
        end
        check(data_matches, "row-crossing read delivered all buffered words in order");
        wait_for_completion();
    endtask : test_row_crossing_read

    // A segment ending at a bank boundary must close the bank it actually used.
    task automatic test_bank_crossing_write();
        int single_precharge_base;
        while (!req_ready) @(negedge clk);
        single_precharge_base = single_precharge_count;
        issue_request(1'b1, TTWordAddress'((1 << 23) - 1), 4'd2);
        send_write_word(16'h5555, 1'b0);
        send_write_word(16'haaaa, 1'b1);
        wait_for_completion();
        while (!req_ready) @(negedge clk);
        check(single_precharge_count == single_precharge_base + 2,
            "bank-crossing write closed each physical segment");
        check(!dut.open_valid[0] && !dut.open_valid[1],
            "both banks were closed after a bank-crossing write");
    endtask : test_bank_crossing_write

    task automatic test_invalid_length();
        issue_request(1'b0, TTWordAddress'(0), 4'd0);
        wait_for_completion();
        check(error && done_error, "zero-length request reports a persistent protocol error");
    endtask : test_invalid_length

    // A stalled protocol channel must not prevent periodic physical refresh.
    task automatic test_refresh_during_stalls();
        int refresh_base;
        bit completion_stable;

        issue_request(1'b1, TTWordAddress'(80), 4'd2);
        refresh_base = refresh_count;
        repeat (2 * dut.REFRESH_CYCLES) @(negedge clk);
        check(refresh_count > refresh_base, "refresh continued while collecting write data");
        send_write_word(16'h3333, 1'b0);
        send_write_word(16'h4444, 1'b1);
        wait_for_completion();
        while (!req_ready) @(negedge clk);

        read_ready = 1'b0;
        issue_request(1'b0, TTWordAddress'(80), 4'd2);
        while (!read_valid) @(negedge clk);
        refresh_base = refresh_count;
        repeat (2 * dut.REFRESH_CYCLES) @(negedge clk);
        check(refresh_count > refresh_base, "refresh continued during read backpressure");
        check(read_valid && read_data == 16'h9abc && !read_last,
            "first read word survived refresh without a handshake");
        while (!dut.refreshing) @(negedge clk);
        read_ready = 1'b1;
        @(negedge clk);
        check(read_valid && read_data == 16'hdef0 && read_last,
            "read handshake advanced during refresh");
        wait_for_completion();
        while (!req_ready) @(negedge clk);

        done_ready = 1'b0;
        issue_request(1'b0, TTWordAddress'(80), 4'd1);
        while (!done_valid) @(negedge clk);
        // Completion must remain asserted as closing transitions to the stalled response.
        completion_stable = 1'b1;
        repeat (dut.TRP + dut.TRAS + 4) begin
            @(negedge clk);
            completion_stable &= done_valid && !done_error;
        end
        check(completion_stable, "stalled completion remained valid through bank closing");
        refresh_base = refresh_count;
        repeat (2 * dut.REFRESH_CYCLES) @(negedge clk);
        check(refresh_count > refresh_base, "refresh continued during completion backpressure");
        check(done_valid && !done_error, "completion remained valid across refresh");
        while (!dut.refreshing) @(negedge clk);
        done_ready = 1'b1;
        while (!req_ready) @(negedge clk);
    endtask : test_refresh_during_stalls

    initial begin
        reset_dut();
        test_initialization();
        test_buffered_write();
        test_read_backpressure();
        test_overlapped_read();
        test_queued_request_closes_row();
        test_row_crossing_write();
        test_row_crossing_read();
        test_bank_crossing_write();
        test_refresh_during_stalls();
        repeat (20) @(posedge clk);
        check(refresh_count >= 3, "distributed refresh continued after initialization");
        test_invalid_length();

        $display("Pass Count: %0d", pass_count);
        $display("Fail Count: %0d", fail_count);
        if (fail_count != 0) $fatal(1, "SDRAM controller test failed");
        $finish;
    end

    initial begin
        #1_000_000;
        $fatal(1, "SDRAM controller testbench timed out");
    end

endmodule : tb_sdr_sdram_controller

// Reuse the transaction suite with the other supported SDRAM CAS setting.
module tb_sdr_sdram_controller_cas3;
    tb_sdr_sdram_controller #(.TEST_CAS_LATENCY(3)) test();
endmodule : tb_sdr_sdram_controller_cas3
