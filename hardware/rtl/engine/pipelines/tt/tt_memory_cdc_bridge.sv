// Five-FIFO TT transport and memory-domain scheduler. Cache policy stays upstream.
import tt_defs::*;

module tt_memory_cdc_bridge #(
    parameter int WAY_BITS = TT_PHYSICAL_ENTRY_BITS,
    parameter int ENTRY_COUNT = TT_EXTERNAL_ENTRY_COUNT,
    parameter int ENTRY_INDEX_BITS = $clog2(ENTRY_COUNT+1),
    parameter int READ_FIFO_DEPTH = 8,
    parameter int WRITE_FIFO_DEPTH = 8,
    parameter int RESPONSE_FIFO_DEPTH = 64
) (
    // Clock domains and independent resets
    input logic engine_clk,
    input logic engine_rst_n,
    input logic mem_clk,
    input logic mem_rst_n,

    // Engine-domain clear handshake and drain status
    input logic clear_req_toggle,
    output logic clear_ack_toggle,
    output logic idle,

    // Engine probe reads and returning words
    input logic probe_req_valid,
    output logic probe_req_ready,
    input logic [ENTRY_INDEX_BITS-1:0] probe_req_entry_index,
    output logic probe_resp_valid,
    input logic probe_resp_ready,
    output logic [TT_WORD_BITS-1:0] probe_resp_data,

    // Engine store reads for replacement and returning words
    input logic store_req_valid,
    output logic store_req_ready,
    input logic [ENTRY_INDEX_BITS-1:0] store_req_entry_index,
    output logic store_resp_valid,
    input logic store_resp_ready,
    output logic [TT_WORD_BITS-1:0] store_resp_data,

    // Engine writeback of one selected way
    input logic writeback_valid,
    output logic writeback_ready,
    input logic [ENTRY_INDEX_BITS-1:0] writeback_entry_index,
    input logic [$clog2(TT_WAYS)-1:0] writeback_way_index,
    input logic [WAY_BITS-1:0] writeback_way,

    // Memory-domain burst request
    output logic mem_req_valid,
    input logic mem_req_ready,
    output logic mem_req_write,
    output TTWordAddress mem_req_address,
    output TTBurstLength mem_req_length,

    // Write data
    output logic mem_write_valid,
    input logic mem_write_ready,
    output logic [TT_WORD_BITS-1:0] mem_write_data,
    output logic mem_write_last,

    // Read data
    input logic mem_read_valid,
    output logic mem_read_ready,
    input logic [TT_WORD_BITS-1:0] mem_read_data,
    input logic mem_read_last,

    // Burst completion
    input logic mem_done_valid,
    output logic mem_done_ready,
    input logic mem_done_error
);

    localparam int WAY_WORDS = WAY_BITS / TT_WORD_BITS;
    localparam int ENTRY_WORDS = TT_WAYS * WAY_WORDS;
    typedef logic [ENTRY_INDEX_BITS-1:0] EntryIndex;
    typedef logic [$clog2(TT_WAYS)-1:0] WayIndex;
    typedef struct packed {
        EntryIndex entry_index;
        WayIndex way_index;
        logic [WAY_BITS-1:0] data;
    } Writeback;

    typedef enum logic [3:0] {
        S_IDLE, S_READ, S_READ_DONE, S_READ_PAD, S_WRITE, S_WRITE_DONE,
        S_CLEAR_REQ, S_CLEAR_DATA, S_CLEAR_DONE, S_REQUEST
    } MemState;

    // Engine side of the request and writeback FIFOs
    logic probe_req_full, store_req_full, writeback_full;
    logic probe_req_wr_empty, store_req_wr_empty, writeback_wr_empty;

    // Memory side of the same FIFOs
    logic probe_req_empty, probe_req_pop;
    logic store_req_empty, store_req_pop;
    logic writeback_empty, writeback_pop;
    EntryIndex probe_req_head, store_req_head;
    Writeback writeback_head;

    // Response words flow from memory to the engine.
    logic [TT_WORD_BITS-1:0] resp_word;
    logic probe_resp_full, probe_resp_push, probe_resp_empty;
    logic store_resp_full, store_resp_push, store_resp_empty;
    logic [$clog2(RESPONSE_FIFO_DEPTH):0] probe_resp_free, store_resp_free;
    logic probe_resp_has_space, store_resp_has_space;

    // Memory-domain arbitration and address selection
    logic selected_probe, selected_store, selected_writeback;
    EntryIndex selected_entry_index;
    WayIndex selected_way_index;

    // Registered burst in progress
    MemState state;
    logic active_is_probe, active_is_writeback;
    TTWordAddress active_address;
    logic [WAY_BITS-1:0] active_write_data;
    logic [$clog2(ENTRY_WORDS + 1)-1:0] burst_word_index;

    // Clear request crosses to memory. Acknowledgement and idle return to the engine.
    TTWordAddress clear_address;
    logic clear_done_toggle, mem_idle;
    (* ASYNC_REG = "TRUE", altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED" *)
    logic clear_req_meta, clear_req_sync, clear_ack_meta, mem_idle_meta;
    logic mem_idle_sync;

    // Requests carry logical indices; physical word addresses are formed after CDC.
    async_fifo #(.DATA_WIDTH(ENTRY_INDEX_BITS), .DEPTH(READ_FIFO_DEPTH)) probe_read_fifo (
        .wr_clk(engine_clk), .wr_rst_n(engine_rst_n), .wr_en(probe_req_valid && probe_req_ready),
        .wr_data(probe_req_entry_index), .full(probe_req_full), .wr_empty(probe_req_wr_empty), .wr_free(),
        .rd_clk(mem_clk), .rd_rst_n(mem_rst_n), .rd_en(probe_req_pop), .rd_data(probe_req_head), .empty(probe_req_empty));
    async_fifo #(.DATA_WIDTH(ENTRY_INDEX_BITS), .DEPTH(READ_FIFO_DEPTH)) store_read_fifo (
        .wr_clk(engine_clk), .wr_rst_n(engine_rst_n), .wr_en(store_req_valid && store_req_ready),
        .wr_data(store_req_entry_index), .full(store_req_full), .wr_empty(store_req_wr_empty), .wr_free(),
        .rd_clk(mem_clk), .rd_rst_n(mem_rst_n), .rd_en(store_req_pop), .rd_data(store_req_head), .empty(store_req_empty));
    async_fifo #(.DATA_WIDTH($bits(Writeback)), .DEPTH(WRITE_FIFO_DEPTH)) way_write_fifo (
        .wr_clk(engine_clk), .wr_rst_n(engine_rst_n), .wr_en(writeback_valid && writeback_ready),
        .wr_data({writeback_entry_index, writeback_way_index, writeback_way}), .full(writeback_full), .wr_empty(writeback_wr_empty), .wr_free(),
        .rd_clk(mem_clk), .rd_rst_n(mem_rst_n), .rd_en(writeback_pop), .rd_data(writeback_head), .empty(writeback_empty));

    // These two FIFOs contain exactly one external memory word per transfer.
    async_fifo #(.DATA_WIDTH(TT_WORD_BITS), .DEPTH(RESPONSE_FIFO_DEPTH)) probe_response_fifo (
        .wr_clk(mem_clk), .wr_rst_n(mem_rst_n), .wr_en(probe_resp_push),
        .wr_data(resp_word), .full(probe_resp_full), .wr_empty(), .wr_free(probe_resp_free),
        .rd_clk(engine_clk), .rd_rst_n(engine_rst_n), .rd_en(probe_resp_valid && probe_resp_ready),
        .rd_data(probe_resp_data), .empty(probe_resp_empty));
    async_fifo #(.DATA_WIDTH(TT_WORD_BITS), .DEPTH(RESPONSE_FIFO_DEPTH)) store_response_fifo (
        .wr_clk(mem_clk), .wr_rst_n(mem_rst_n), .wr_en(store_resp_push),
        .wr_data(resp_word), .full(store_resp_full), .wr_empty(), .wr_free(store_resp_free),
        .rd_clk(engine_clk), .rd_rst_n(engine_rst_n), .rd_en(store_resp_valid && store_resp_ready),
        .rd_data(store_resp_data), .empty(store_resp_empty));

    assign probe_req_ready = !probe_req_full;
    assign store_req_ready = !store_req_full;
    assign writeback_ready = !writeback_full;
    assign probe_resp_valid = !probe_resp_empty;
    assign store_resp_valid = !store_resp_empty;

    // A synchronized idle indication alone can lag a newly queued request.
    assign idle = mem_idle_sync && probe_req_wr_empty && store_req_wr_empty && writeback_wr_empty;
    assign mem_idle = state == S_IDLE && probe_req_empty && store_req_empty && writeback_empty;

    // Reserve the entire response before issuing a read, using conservative CDC space.
    always_comb begin
        selected_probe = !probe_req_empty && probe_resp_has_space;
        selected_store = !selected_probe && !store_req_empty && store_resp_has_space;
        selected_writeback = !selected_probe && !selected_store && !writeback_empty;
        // Select before translation so all three request classes share address logic.
        selected_entry_index = selected_probe ? probe_req_head : selected_store ? store_req_head : writeback_head.entry_index;
        selected_way_index = selected_writeback ? writeback_head.way_index : WayIndex'(0);
        mem_req_valid = state == S_CLEAR_REQ || state == S_REQUEST;
        mem_req_write = state == S_CLEAR_REQ || active_is_writeback;
        mem_req_address = state == S_CLEAR_REQ ? clear_address : active_address;
        mem_req_length = state == S_CLEAR_REQ ? TTBurstLength'(1)
            : active_is_writeback ? TTBurstLength'(WAY_WORDS) : TTBurstLength'(ENTRY_WORDS);
        probe_req_pop = state == S_IDLE && mem_req_ready && selected_probe;
        store_req_pop = state == S_IDLE && mem_req_ready && selected_store;
        writeback_pop = state == S_IDLE && mem_req_ready && selected_writeback;
        mem_write_valid = state == S_WRITE || state == S_CLEAR_DATA;
        mem_write_data = state == S_CLEAR_DATA ? '0 : active_write_data[burst_word_index*TT_WORD_BITS +: TT_WORD_BITS];
        mem_write_last = state == S_CLEAR_DATA || int'(burst_word_index) == WAY_WORDS - 1;
        // Whole-burst reservation guarantees room; retain ready/valid at the interface.
        mem_read_ready = state == S_READ
            && !(active_is_probe ? probe_resp_full : store_resp_full);
        resp_word = state == S_READ_PAD || (mem_done_valid && mem_done_error)
            ? TT_WORD_BITS'(0) : mem_read_data;
        mem_done_ready = state == S_READ || state == S_READ_DONE
            || state == S_WRITE || state == S_WRITE_DONE
            || state == S_CLEAR_DONE;
        probe_resp_push = active_is_probe && !probe_resp_full
            && (state == S_READ_PAD || (state == S_READ && mem_read_valid));
        store_resp_push = !active_is_probe && !store_resp_full
            && (state == S_READ_PAD || (state == S_READ && mem_read_valid));
    end

    // Pipeline capacity decoding before arbitration and FIFO pointer advancement.
    // Include this edge's response push so the registered flag never overstates space.
    always_ff @(posedge mem_clk) begin
        if (!mem_rst_n) begin
            probe_resp_has_space <= 1'b0;
            store_resp_has_space <= 1'b0;
        end else begin
            probe_resp_has_space <= probe_resp_push
                ? int'(probe_resp_free) > ENTRY_WORDS : int'(probe_resp_free) >= ENTRY_WORDS;
            store_resp_has_space <= store_resp_push
                ? int'(store_resp_free) > ENTRY_WORDS : int'(store_resp_free) >= ENTRY_WORDS;
        end
    end

    // Stream captured words immediately; short completions pad the reserved response.
    always_ff @(posedge mem_clk) begin
        if (!mem_rst_n) begin
            state <= S_IDLE; burst_word_index <= '0;
            clear_req_meta <= 1'b0;
            clear_req_sync <= 1'b0;
            clear_done_toggle <= 1'b0;
            clear_address <= '0;
            active_is_probe <= 1'b0;
            active_is_writeback <= 1'b0;
            active_address <= '0;
        end else begin
            clear_req_meta <= clear_req_toggle;
            clear_req_sync <= clear_req_meta;
            // FSM state encodings are mutually exclusive; default retains recovery/idle behavior.
            unique case (state)
                S_IDLE: begin
                    if (clear_req_sync != clear_done_toggle && mem_idle) begin
                        clear_address <= '0; state <= S_CLEAR_REQ;
                    end else if (probe_req_pop || store_req_pop || writeback_pop) begin
                        // Register scheduling before driving the SDRAM controller.
                        burst_word_index <= '0; active_is_probe <= selected_probe;
                        active_is_writeback <= selected_writeback;
                        active_address <= TTWordAddress'(selected_entry_index * ENTRY_WORDS)
                            + TTWordAddress'(selected_way_index * WAY_WORDS);
                        active_write_data <= writeback_head.data;
                        state <= S_REQUEST;
                    end
                end
                S_REQUEST: if (mem_req_valid && mem_req_ready)
                    state <= active_is_writeback ? S_WRITE : S_READ;
                S_READ: begin
                    if (mem_read_valid && mem_read_ready) begin
                        burst_word_index <= burst_word_index + 1'b1;
                        if (mem_read_last || int'(burst_word_index) == ENTRY_WORDS-1)
                            state <= S_READ_DONE;
                    end
                    // Published words cannot be withdrawn. Pad only missing words so
                    // even a prematurely completed backend cannot strand engine metadata.
                    if (mem_done_valid) begin
                        if (mem_read_valid && mem_read_ready
                                && int'(burst_word_index) == ENTRY_WORDS-1) state <= S_IDLE;
                        else state <= S_READ_PAD;
                    end
                end
                S_READ_DONE: if (mem_done_valid)
                    state <= int'(burst_word_index) == ENTRY_WORDS ? S_IDLE : S_READ_PAD;
                S_READ_PAD: if (probe_resp_push || store_resp_push) begin
                    if (int'(burst_word_index) == ENTRY_WORDS-1) state <= S_IDLE;
                    else burst_word_index <= burst_word_index + 1'b1;
                end
                S_WRITE: begin
                    if (mem_write_valid && mem_write_ready) begin
                        if (mem_write_last) state <= S_WRITE_DONE;
                        else burst_word_index <= burst_word_index + 1'b1;
                    end
                    if (mem_done_valid) state <= S_IDLE;
                end
                S_WRITE_DONE: if (mem_done_valid) state <= S_IDLE;
                S_CLEAR_REQ: if (mem_req_valid && mem_req_ready) state <= S_CLEAR_DATA;
                S_CLEAR_DATA: if (mem_write_valid && mem_write_ready) state <= S_CLEAR_DONE;
                S_CLEAR_DONE: if (mem_done_valid) begin
                    if (clear_address == TTWordAddress'((ENTRY_COUNT*TT_WAYS-1)*WAY_WORDS)) begin
                        clear_done_toggle <= clear_req_sync; state <= S_IDLE;
                    end else begin
                        clear_address <= clear_address + TTWordAddress'(WAY_WORDS); state <= S_CLEAR_REQ;
                    end
                end
                default: state <= S_IDLE;
            endcase
        end
    end

    // New Game uses a slow toggle handshake after all engine metadata has drained.
    always_ff @(posedge engine_clk) begin
        if (!engine_rst_n) begin
            clear_ack_meta <= 1'b0;
            clear_ack_toggle <= 1'b0;
            mem_idle_meta <= 1'b0;
            mem_idle_sync <= 1'b0;
        end else begin
            clear_ack_meta <= clear_done_toggle;
            clear_ack_toggle <= clear_ack_meta;
            mem_idle_meta <= mem_idle;
            mem_idle_sync <= mem_idle_meta;
        end
    end
`ifndef SYNTHESIS
    initial begin
        if (WAY_BITS % TT_WORD_BITS != 0 || RESPONSE_FIFO_DEPTH < ENTRY_WORDS)
            $fatal(1, "TT transport requires aligned ways and whole-response FIFO capacity");
    end
`endif
endmodule : tt_memory_cdc_bridge
