
// Keep per-thread root results in a shared RAM continuously publish the best candidate move
import chess_defs::*;
import engine_types::*;
import search_defs::*;
import search_helpers::*;

module search_result_tracker (
    input logic clk,
    input logic rst_n,
    input logic search_start,

    // The two sources are independently serialized by fold and iteration arbitration.
    input logic partial_valid,
    input ThreadID partial_tid,
    input SearchResultEntry partial_entry,
    input logic completed_valid,
    input ThreadID completed_tid,
    input SearchResultEntry completed_entry,
    input logic [engine_config::THREAD_COUNT-1:0] invalidate_partial,

    // The stop policy can change while a scan is in progress.
    input logic allow_partial,
    output logic result_busy,
    output logic result_valid,
    output SearchResultEntry result
);
    localparam int WORDS = 2 * engine_config::THREAD_COUNT;
    typedef logic [$clog2(WORDS)-1:0] Address;

    // Never stall search. A simultaneous completed pass wins over a partial improvement.
    SearchResultWrite write_data;
    logic write_valid;
    Address wr, rd;
    assign write_valid = completed_valid || partial_valid;
    assign write_data.completed = completed_valid;
    assign write_data.tid = completed_valid ? completed_tid : partial_tid;
    assign write_data.entry = completed_valid ? completed_entry : partial_entry;
    assign wr = Address'({write_data.tid, write_data.completed});

    // Only validity needs clearing. Publication also retires the partial slot.
    logic [WORDS-1:0] valid;
    logic [WORDS-1:0] clear_slots;
    logic updated;
    genvar t;
    generate
        for (t = 0; t < engine_config::THREAD_COUNT; t++) begin : slot_clear
            assign clear_slots[2*t] = invalidate_partial[t] || (completed_valid && completed_tid == ThreadID'(t));
            assign clear_slots[2*t+1] = 1'b0;
        end
    endgenerate
    assign updated = write_valid || |(clear_slots & valid);
    always_ff @(posedge clk) begin
        if (!rst_n || search_start) valid <= '0;
        else begin
            valid <= valid & ~clear_slots;
            if (write_valid) valid[wr] <= 1'b1;
        end
    end

    // Align the validity bit and address with the registered memory output.
    logic scan_active, read_pending, read_valid;
    Address read_addr;
    SearchResultEntry read_entry;
    sync_read_simple_dual_port_ram #(
        .NUM_WORDS(WORDS), .WORD_SIZE($bits(SearchResultEntry))
    ) memory (
        .clock(clk), .wren(write_valid), .wraddress(wr), .data(write_data.entry),
        .rden(scan_active), .rdaddress(rd), .q(read_entry)
    );
    always_ff @(posedge clk) begin
        read_pending <= rst_n && !search_start && scan_active;
        if (scan_active) begin
            read_addr <= rd;
            // Mixed-port read data is undefined on a collision. Retry it next pass.
            read_valid <= valid[rd] && !(write_valid && wr == rd);
        end
    end

    // Descending addresses pair each completed pass with its own partial candidate.
    SearchResultEntry completed, candidate, winner;
    logic have_completed, use_partial, winner_valid, take_candidate;
    always_comb begin
        use_partial = allow_partial && partial_root_result_eligible(
            have_completed ? completed.depth : SearchDepth'(0), completed.score,
            read_valid, read_entry.best_move, read_entry.score);
        candidate = use_partial ? read_entry : completed;
        candidate.depth = have_completed ? completed.depth : SearchDepth'(0);
        // Lower thread IDs arrive later and win ties, including thread zero.
        take_candidate = (have_completed || use_partial)
            && (!winner_valid || candidate.depth >= winner.depth);
    end

    // Coalesce updates into one follow-up pass without delaying publication.
    logic scan_pending, previous_allow_partial, update_event;
    assign update_event = updated || allow_partial != previous_allow_partial;
    assign result_busy = scan_active || read_pending || update_event;
    always_ff @(posedge clk) begin
        previous_allow_partial <= allow_partial;
        if (!rst_n || search_start) begin
            scan_active <= 1'b0;
            scan_pending <= 1'b0;
            result_valid <= 1'b0;
        end else if (scan_active) begin
            if (update_event) scan_pending <= 1'b1;
            if (rd == 0) scan_active <= 1'b0;
            else rd <= rd - 1'b1;
            if (read_pending && read_addr[0]) begin
                completed <= read_entry;
                have_completed <= read_valid;
            end else if (read_pending && take_candidate) begin
                winner <= candidate;
                winner_valid <= 1'b1;
            end
        end else begin
            // The last synchronous read returns as the next scan can start.
            if (read_pending) begin
                result_valid <= winner_valid || take_candidate;
                result <= take_candidate ? candidate : winner;
            end
            if (scan_pending || update_event) begin
                scan_active <= 1'b1;
                winner_valid <= 1'b0;
                rd <= Address'(WORDS - 1);
                scan_pending <= 1'b0;
            end
        end
    end
endmodule : search_result_tracker
