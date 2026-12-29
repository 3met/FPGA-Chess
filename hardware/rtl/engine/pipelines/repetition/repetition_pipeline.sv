// Shared full-key threefold-repetition history and lookup pipeline.
import chess_defs::*;
import engine_types::*;
import repetition_defs::*;

module repetition_pipeline #(
    parameter int THREAD_COUNT = engine_config::THREAD_COUNT,
    parameter int STACK_DEPTH = engine_config::STACK_DEPTH,
    parameter int STATIC_TABLE_SIZE = 256,
    parameter int EPOCH_BITS = 4
) (
    // Clock, reset and lookup cancellation
    input logic clk,
    input logic rst_n,
    input logic flush,

    // Reset replaces game history with history_key. Append extends it.
    input logic history_reset,
    input logic history_append,
    input ZobristKey history_key,

    // Build the lookup table before search.
    input logic init_start,
    output logic init_done,

    // Record a committed child on its search line.
    input logic line_write_valid,
    input ThreadID line_write_tid,
    input PlyIndex line_write_ply,
    input ZobristKey line_write_key,

    // Lookup within the reversible range of a search line.
    input logic req_valid,
    input ThreadID req_tid,
    input PlyIndex req_ply,
    input PlyIndex req_start_ply,
    input logic [EPOCH_BITS-1:0] req_epoch,
    input ZobristKey req_key,

    // Tagged result with the previous occurrence count saturated at two.
    output logic resp_valid,
    output ThreadID resp_tid,
    output logic [EPOCH_BITS-1:0] resp_epoch,
    output logic [1:0] resp_previous_count,
    output logic resp_is_draw
);

    // Only child plies occupy line RAM. Each bank holds an odd/even pair.
    localparam int LINE_BANK_COUNT = STACK_DEPTH < 2 ? 1 : STACK_DEPTH / 2;
    localparam int LINE_ADDR_WORDS = 2 * THREAD_COUNT;
    localparam int LINE_ADDR_BITS = (LINE_ADDR_WORDS <= 1) ? 1 : $clog2(LINE_ADDR_WORDS);
    localparam int TABLE_BITS = $clog2(STATIC_TABLE_SIZE);
    localparam int STATIC_ADDR_BITS = TABLE_BITS + 1;
    localparam int STATIC_WORD_COUNT = 2 * STATIC_TABLE_SIZE;

    // Keep the root and reversible predecessors up to the draw boundary.
    localparam int ACTIVE_HISTORY_DEPTH = FIFTY_MOVE_PLIES;
    localparam int HISTORY_COUNT_BITS = $clog2(ACTIVE_HISTORY_DEPTH + 1);
    localparam int HISTORY_ADDR_BITS = $clog2(ACTIVE_HISTORY_DEPTH);

    typedef struct packed {
        logic valid;
        ZobristKey key;
        logic [1:0] count;
    } StaticEntry;
    localparam int STATIC_ENTRY_BITS = $bits(StaticEntry);

    // Initialization walks the game history once per hash seed.
    RepetitionInitState init_state;
    logic [15:0] init_seed;
    logic [STATIC_ADDR_BITS-1:0] init_clear_index;
    logic [HISTORY_COUNT_BITS-1:0] init_history_index;
    logic init_odd_parity;

    // Game history, static table and per-thread search line RAM ports.
    logic [HISTORY_COUNT_BITS-1:0] active_history_count;
    logic active_history_rden, active_history_wren;
    logic [HISTORY_ADDR_BITS-1:0] active_history_rdaddr, active_history_wraddr;
    ZobristKey active_history_q;

    logic static_rden;
    logic [STATIC_ADDR_BITS-1:0] static_rdaddr, static_wraddr;
    logic static_wren;
    logic [STATIC_ENTRY_BITS-1:0] static_write_data, static_q_bits;
    StaticEntry static_q;

    logic [63:0] line_read_data [0:LINE_BANK_COUNT-1];
    logic [LINE_BANK_COUNT-1:0] line_wren;
    logic [LINE_ADDR_BITS-1:0] line_rdaddr, line_wraddr;

    // Both paths share the first lookup stage and its line matches.
    logic cancel_lookups;
    logic stage_valid [0:1];
    ThreadID stage_tid [0:1];
    logic [EPOCH_BITS-1:0] stage_epoch [0:1];
    ZobristKey req_key_q;
    logic [LINE_BANK_COUNT-1:0] line_bank_mask_q;
    logic skip_history_q;
    logic [1:0] line_count, static_count, line_matches;
    logic req_odd_parity_q;

    // A history outside the programmable hash family is still searchable. Keep
    // one pending lookup per search thread and scan the existing history RAM.
    logic history_scan_mode;
    logic history_scan_pending [THREAD_COUNT];
    ZobristKey history_scan_key [THREAD_COUNT];
    logic [1:0] history_scan_line_count [THREAD_COUNT];
    logic [EPOCH_BITS-1:0] history_scan_epoch [THREAD_COUNT];
    logic history_scan_skip [THREAD_COUNT];
    logic history_scan_odd_parity [THREAD_COUNT];
    typedef enum logic [1:0] {SCAN_IDLE, SCAN_READ, SCAN_CHECK} ScanState;
    ScanState history_scan_state;
    ThreadID history_scan_tid;
    logic [HISTORY_COUNT_BITS-1:0] history_scan_index;
    logic [1:0] history_scan_count;

    logic history_scan_resp_valid;
    ThreadID history_scan_resp_tid;
    logic [EPOCH_BITS-1:0] history_scan_resp_epoch;
    logic [1:0] history_scan_resp_count;

    // Four fixed rotations per byte provide a cheap programmable index fold;
    // full-key comparison remains authoritative.
    function automatic logic [TABLE_BITS-1:0] hash_key(input ZobristKey key, input logic [15:0] seed);
        logic [7:0] rotated [0:7];
        for (int byte_index = 0; byte_index < 8; byte_index++) begin
            automatic logic [7:0] value;
            value = key[byte_index*8 +: 8];
            // Rotation selectors are disjoint; default supplies the fourth rotation.
            unique case (seed[byte_index*2 +: 2])
                2'd0: rotated[byte_index] = value;
                2'd1: rotated[byte_index] = {value[0], value[7:1]};
                2'd2: rotated[byte_index] = {value[1:0], value[7:2]};
                default: rotated[byte_index] = {value[2:0], value[7:3]};
            endcase
        end
        return TABLE_BITS'(rotated[0] ^ rotated[1] ^ rotated[2] ^ rotated[3]
            ^ rotated[4] ^ rotated[5] ^ rotated[6] ^ rotated[7]);
    endfunction

    // Two previous occurrences are enough to establish a draw.
    function automatic logic [1:0] sat_add(input logic [1:0] lhs, input logic [1:0] rhs);
        if (lhs >= 2 || rhs >= 2 || (lhs == 1 && rhs == 1)) return 2;
        return lhs + rhs;
    endfunction

    assign static_q = StaticEntry'(static_q_bits);
    assign init_odd_parity = ~(active_history_count[0] ^ init_history_index[0]);
    assign init_done = init_state == REP_INIT_READY;
    assign resp_valid = history_scan_mode ? history_scan_resp_valid : stage_valid[1];
    assign resp_tid = history_scan_mode ? history_scan_resp_tid : stage_tid[1];
    assign resp_epoch = history_scan_mode ? history_scan_resp_epoch : stage_epoch[1];
    assign resp_previous_count = history_scan_mode ? history_scan_resp_count : sat_add(line_count, static_count);
    assign resp_is_draw = resp_previous_count >= 2;
    // Both lookup paths discard work when the history snapshot is replaced.
    assign cancel_lookups = flush || history_reset || history_append || init_start;

    // Both lookup paths count the same earlier plies in the active line.
    always_comb begin
        line_matches = 2'd0;
        for (int bank = 0; bank < LINE_BANK_COUNT; bank++)
            if (line_bank_mask_q[bank] && line_read_data[bank] == req_key_q)
                line_matches = sat_add(line_matches, 2'd1);
    end

    // Select RAM ports for table construction and search probes.
    always_comb begin
        automatic StaticEntry entry = static_q;
        active_history_rden = init_state == REP_INIT_HISTORY_READ
            && init_history_index < active_history_count;
        active_history_rdaddr = HISTORY_ADDR_BITS'(init_history_index);
        if (history_scan_mode && init_done) begin
            active_history_rden = history_scan_state == SCAN_READ
                && !history_scan_skip[history_scan_tid]
                && history_scan_count < 2 && history_scan_index < active_history_count;
            active_history_rdaddr = HISTORY_ADDR_BITS'(history_scan_index);
        end
        active_history_wren = history_reset || (history_append && active_history_count < ACTIVE_HISTORY_DEPTH);
        active_history_wraddr = history_reset ? '0 : HISTORY_ADDR_BITS'(active_history_count);

        static_rden = (init_state == REP_INIT_STATIC_READ) || (req_valid && init_done);
        static_rdaddr = (init_state == REP_INIT_STATIC_READ || init_state == REP_INIT_STATIC_CHECK)
            ? {init_odd_parity, hash_key(active_history_q, init_seed)}
            : {req_ply[0], hash_key(req_key, init_seed)};
        static_wraddr = (init_state == REP_INIT_CLEAR) ? init_clear_index : static_rdaddr;
        static_wren = init_state == REP_INIT_CLEAR;
        static_write_data = '0;
        if (init_state == REP_INIT_STATIC_CHECK) begin
            if (!entry.valid) begin
                entry.valid = 1'b1;
                entry.key = active_history_q;
                entry.count = 2'd1;
                static_wren = 1'b1;
                static_write_data = entry;
            end else if (entry.key == active_history_q && entry.count < 2) begin
                entry.count = entry.count + 1'b1;
                static_wren = 1'b1;
                static_write_data = entry;
            end
        end

        line_rdaddr = LINE_ADDR_BITS'({req_tid, ~req_ply[0]});
        line_wraddr = LINE_ADDR_BITS'({line_write_tid, ~line_write_ply[0]});
        line_wren = '0;
        if (line_write_valid && line_write_ply != 0)
            line_wren[(line_write_ply - 1'b1) >> 1] = 1'b1;
    end

    sync_read_simple_dual_port_ram #(.NUM_WORDS(ACTIVE_HISTORY_DEPTH), .WORD_SIZE(64)) active_history_ram (
        .clock(clk), .data(history_key), .rdaddress(active_history_rdaddr), .rden(active_history_rden),
        .wraddress(active_history_wraddr), .wren(active_history_wren), .q(active_history_q)
    );
    sync_read_simple_dual_port_ram #(.NUM_WORDS(STATIC_WORD_COUNT), .WORD_SIZE(STATIC_ENTRY_BITS)) static_history_ram (
        .clock(clk), .data(static_write_data), .rdaddress(static_rdaddr), .rden(static_rden),
        .wraddress(static_wraddr), .wren(static_wren), .q(static_q_bits)
    );

    genvar bank_gen;
    generate
        for (bank_gen = 0; bank_gen < LINE_BANK_COUNT; bank_gen = bank_gen + 1) begin : gen_line_bank
            sync_read_simple_dual_port_ram #(.NUM_WORDS(LINE_ADDR_WORDS), .WORD_SIZE(64)) line_ram (
                .clock(clk), .data(line_write_key), .rdaddress(line_rdaddr), .rden(req_valid),
                .wraddress(line_wraddr), .wren(line_wren[bank_gen]), .q(line_read_data[bank_gen])
            );
        end
    endgenerate

    // The fast table retains its two-cycle pipeline. Only seed exhaustion uses
    // this bounded, same-parity RAM scan; full keys and line counts remain exact.
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            history_scan_state <= SCAN_IDLE;
            history_scan_resp_valid <= 1'b0;
            for (int tid = 0; tid < THREAD_COUNT; tid++)
                history_scan_pending[tid] <= 1'b0;
        end else begin
            history_scan_resp_valid <= 1'b0;
            if (history_scan_mode && init_done) begin
                if (stage_valid[0]) begin
                    history_scan_pending[stage_tid[0]] <= 1'b1;
                    history_scan_key[stage_tid[0]] <= req_key_q;
                    history_scan_line_count[stage_tid[0]] <= line_matches;
                    history_scan_epoch[stage_tid[0]] <= stage_epoch[0];
                    history_scan_skip[stage_tid[0]] <= skip_history_q;
                    history_scan_odd_parity[stage_tid[0]] <= req_odd_parity_q;
`ifndef SYNTHESIS
                    assert (!history_scan_pending[stage_tid[0]])
                        else $fatal(1, "repetition scan received overlapping requests for one thread");
`endif
                end
                // Scan state encodings are disjoint; default retains idle recovery.
                unique case (history_scan_state)
                    SCAN_IDLE: begin
                        for (int tid = THREAD_COUNT-1; tid >= 0; tid--) begin
                            if (history_scan_pending[tid]) begin
                                history_scan_tid <= ThreadID'(tid);
                                history_scan_index <= active_history_count[0] == history_scan_odd_parity[tid]
                                    ? HISTORY_COUNT_BITS'(1) : '0;
                                history_scan_count <= history_scan_line_count[tid];
                                history_scan_state <= SCAN_READ;
                            end
                        end
                    end
                    SCAN_READ: begin
                        if (history_scan_skip[history_scan_tid]
                                || history_scan_count >= 2
                                || history_scan_index >= active_history_count) begin
                            history_scan_resp_valid <= 1'b1;
                            history_scan_resp_tid <= history_scan_tid;
                            history_scan_resp_epoch <= history_scan_epoch[history_scan_tid];
                            history_scan_resp_count <= history_scan_count;
                            history_scan_pending[history_scan_tid] <= 1'b0;
                            history_scan_state <= SCAN_IDLE;
                        end else history_scan_state <= SCAN_CHECK;
                    end
                    SCAN_CHECK: begin
                        automatic logic [1:0] next_count;
                        next_count = sat_add(history_scan_count,
                            active_history_q == history_scan_key[history_scan_tid] ? 2'd1 : 2'd0);
                        if (history_scan_index + HISTORY_COUNT_BITS'(2) >= active_history_count
                                || next_count >= 2) begin
                            history_scan_resp_valid <= 1'b1;
                            history_scan_resp_tid <= history_scan_tid;
                            history_scan_resp_epoch <= history_scan_epoch[history_scan_tid];
                            history_scan_resp_count <= next_count;
                            history_scan_pending[history_scan_tid] <= 1'b0;
                            history_scan_state <= SCAN_IDLE;
                        end else begin
                            history_scan_count <= next_count;
                            history_scan_index <= history_scan_index + HISTORY_COUNT_BITS'(2);
                            history_scan_state <= SCAN_READ;
                        end
                    end
                    default: history_scan_state <= SCAN_IDLE;
                endcase
            end
            if (cancel_lookups) begin
                history_scan_state <= SCAN_IDLE;
                history_scan_resp_valid <= 1'b0;
                for (int tid = 0; tid < THREAD_COUNT; tid++)
                    history_scan_pending[tid] <= 1'b0;
            end
        end
    end

    // Maintain game history, initialize the table and advance lookup tags.
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            active_history_count <= '0;
            init_state <= REP_INIT_IDLE;
            init_seed <= 16'h1;
            history_scan_mode <= 1'b0;
            init_clear_index <= '0;
            init_history_index <= '0;
            for (int stage = 0; stage < 2; stage++) begin
                stage_valid[stage] <= 1'b0;
            end
            line_count <= 2'd0;
            static_count <= 2'd0;
        end else begin
            if (history_reset) active_history_count <= 1;
            else if (history_append && active_history_count < ACTIVE_HISTORY_DEPTH)
                active_history_count <= active_history_count + 1'b1;

            // A new search rebuilds the table from the latest game history.
            unique case (init_state)
                REP_INIT_IDLE, REP_INIT_READY: if (init_start) begin
                    init_clear_index <= '0;
                    init_seed <= 16'h1;
                    history_scan_mode <= 1'b0;
                    init_state <= REP_INIT_CLEAR;
                end
                REP_INIT_CLEAR: begin
                    if (init_clear_index == STATIC_WORD_COUNT-1) begin
                        init_history_index <= '0;
                        init_state <= REP_INIT_HISTORY_READ;
                    end else init_clear_index <= init_clear_index + 1'b1;
                end
                REP_INIT_HISTORY_READ:
                    if (init_history_index == active_history_count) init_state <= REP_INIT_READY;
                    else init_state <= REP_INIT_STATIC_READ;
                REP_INIT_STATIC_READ: begin
                    init_state <= REP_INIT_STATIC_CHECK;
                end
                REP_INIT_STATIC_CHECK: begin
                    automatic StaticEntry entry;
                    entry = static_q;
                    if (!entry.valid || entry.key == active_history_q) begin
                        init_history_index <= init_history_index + 1'b1;
                        init_state <= REP_INIT_HISTORY_READ;
                    end else init_state <= REP_INIT_RETRY;
                end
                REP_INIT_RETRY: begin
                    if (init_seed == 16'hffff) begin
                        // Exhausting hash seeds cannot invalidate a legal game.
                        history_scan_mode <= 1'b1;
                        init_state <= REP_INIT_READY;
                    end
                    else begin
                        init_seed <= init_seed + 1'b1;
                        init_clear_index <= '0;
                        init_state <= REP_INIT_CLEAR;
                    end
                end
                default: init_state <= REP_INIT_IDLE;
            endcase
            if (history_reset || history_append) init_state <= REP_INIT_IDLE;

            stage_valid[0] <= req_valid && init_done;
            stage_tid[0] <= req_tid;
            stage_epoch[0] <= req_epoch;
            req_key_q <= req_key;
            skip_history_q <= req_start_ply != 0;
            req_odd_parity_q <= req_ply[0];
            line_bank_mask_q <= '0;
            if (req_valid && req_ply != 0) begin
                automatic PlyIndex current_bank = (req_ply - PlyIndex'(1)) >> 1;
                automatic PlyIndex first_ply = req_start_ply;
                if (first_ply < PlyIndex'(1)) first_ply = PlyIndex'(1);
                if (first_ply[0] != req_ply[0]) first_ply++;
                for (int bank = 0; bank < LINE_BANK_COUNT; bank++)
                    line_bank_mask_q[bank] <= PlyIndex'(bank) >= ((first_ply - PlyIndex'(1)) >> 1)
                        && PlyIndex'(bank) < current_bank;
            end

            stage_valid[1] <= stage_valid[0];
            stage_tid[1] <= stage_tid[0];
            stage_epoch[1] <= stage_epoch[0];
            line_count <= line_matches;
            static_count <= stage_valid[0] && !skip_history_q
                && static_q.valid && static_q.key == req_key_q ? static_q.count : 2'd0;
            if (cancel_lookups) for (int stage = 0; stage < 2; stage++) stage_valid[stage] <= 1'b0;

`ifndef SYNTHESIS
            if (req_valid) begin
                assert (int'(req_tid) < THREAD_COUNT);
                assert (req_ply != 0 && int'(req_ply) < STACK_DEPTH);
            end
            assert ($onehot0(line_wren));
`endif
        end
    end
endmodule : repetition_pipeline
