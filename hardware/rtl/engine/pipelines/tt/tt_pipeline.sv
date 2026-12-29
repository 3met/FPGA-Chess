// Engine-domain two-way cache of individual TT ways, metadata, and response assembly.
import chess_defs::*;
import tt_defs::*;
module tt_pipeline #(
    parameter int CACHE_INDEX_BITS = engine_config::TT_CACHE_INDEX_BITS,
    parameter int TAG_BITS = engine_config::TT_TAG_BITS,
    parameter int ENTRY_COUNT = tt_entry_count(TAG_BITS),
    parameter int STORE_FIFO_DEPTH = engine_config::TT_STORE_FIFO_DEPTH,
    parameter int OUTSTANDING_DEPTH = engine_config::TT_OUTSTANDING_DEPTH,
    parameter int RESPONSE_FIFO_DEPTH = engine_config::TT_RESPONSE_FIFO_DEPTH,
    parameter int WRITEBACK_FIFO_DEPTH = engine_config::TT_WRITEBACK_FIFO_DEPTH
) (
    // Engine clock and table clear
    input logic clk,
    input logic rst_n,
    input logic clear_start,
    output logic clear_busy,

    // Lookup requests and tagged responses
    input logic lookup_req_valid,
    output logic lookup_req_ready,
    input TTLookupRequest lookup_req,
    output logic lookup_resp_valid,
    output TTLookupResponse lookup_resp,

    // Stores are best-effort even after acceptance.
    input logic store_req_valid,
    output logic store_req_ready,
    input TTStoreRequest store_req,

    // A blocked store hints which bank the next lookup should avoid.
    output logic store_bank_hint_valid,
    output logic store_bank_hint,

    // Lookup cache activity for search statistics and profiling
    output logic cache_lookup_access,
    output logic cache_lookup_hit,

    // Memory clock and controller status
    input logic mem_clk,
    input logic mem_rst_n,
    input logic mem_ready,
    input logic mem_error,

    // Burst request
    output logic mem_req_valid,
    input logic mem_req_ready,
    output logic mem_req_write,
    output TTWordAddress mem_req_address,
    output TTBurstLength mem_req_length,

    // Write stream
    output logic mem_write_valid,
    input logic mem_write_ready,
    output logic [TT_WORD_BITS-1:0] mem_write_data,
    output logic mem_write_last,

    // Read stream
    input logic mem_read_valid,
    output logic mem_read_ready,
    input logic [TT_WORD_BITS-1:0] mem_read_data,
    input logic mem_read_last,

    // Burst completion
    input logic mem_done_valid,
    output logic mem_done_ready,
    input logic mem_done_error
);
    localparam int BANK_INDEX_BITS = CACHE_INDEX_BITS-1;
    localparam int BANK_SET_COUNT = 1 << BANK_INDEX_BITS;
    localparam int CACHE_SET_COUNT = 1 << CACHE_INDEX_BITS;
    localparam int CACHE_TAG_COUNT = (ENTRY_COUNT+CACHE_SET_COUNT-1)/CACHE_SET_COUNT;
    localparam int ENTRY_INDEX_BITS = $clog2(ENTRY_COUNT+1);
    localparam int WAY_PAYLOAD_BITS = TAG_BITS + TT_ENTRY_PAYLOAD_BITS;
    localparam int WAY_BITS = ((WAY_PAYLOAD_BITS+TT_WORD_BITS-1)/TT_WORD_BITS)*TT_WORD_BITS;
    localparam int WAY_WORDS = WAY_BITS/TT_WORD_BITS;
    localparam int ENTRY_WORDS = TT_WAYS*WAY_WORDS;
    typedef logic [ENTRY_INDEX_BITS-1:0] EntryIndex;
    typedef logic [BANK_INDEX_BITS-1:0] CacheIndex;
    typedef logic [(CACHE_TAG_COUNT <= 1 ? 1 : $clog2(CACHE_TAG_COUNT))-1:0] CacheTag;
    typedef logic [WAY_BITS-1:0] PhysicalWay;
    typedef logic [TT_WAYS*WAY_BITS-1:0] PhysicalEntry;
    typedef struct packed {
        TTAge age;
        TTDepth depth;
        EvalScore score;
        TTMoveBits best_move_bits;
        logic [TAG_BITS-1:0] tag;
        TTBoundType bound_type;
    } Way;
    typedef logic [$clog2(TT_WAYS)-1:0] MemoryWayIndex;
    typedef struct packed { CacheTag entry_tag; MemoryWayIndex memory_way; Way data; } CacheWay;
    typedef CacheWay [1:0] CacheSet;
    typedef struct packed { logic hit; logic slot; CacheWay way; } CacheMatch;
    typedef struct packed { EntryIndex index; CacheWay way; logic store; } CacheFill;
    typedef struct packed { TTLookupRequest req; EntryIndex index; } ProbeTarget;
    typedef struct packed { TTStoreRequest req; EntryIndex index; } StoreTarget;

    // Request admission and clear handshake
    TTFrontendState state;
    logic accepting_requests;
    CacheIndex clear_index;
    logic clear_slot;
    logic clear_req_toggle, clear_ack_toggle, transport_idle;
    logic clear_start_q;

    // Lookup buffer and best-effort store FIFO
    logic probe_buffer_valid, lookup_req_accepted;
    TTLookupRequest probe_buffer;
    TTStoreRequest store_fifo_data;
    logic store_fifo_valid, store_fifo_push_ready, store_fifo_pop, store_req_accepted;
    logic [$clog2(STORE_FIFO_DEPTH+1)-1:0] store_fifo_count;
    logic store_buffer_valid;
    StoreTarget store_buffer;

    // Cache read arbitration and registered comparison targets
    logic probe_issue, store_issue;
    EntryIndex probe_index, store_index;
    logic probe_cache_pending, store_cache_pending;
    ProbeTarget probe_cache_stage;
    StoreTarget store_cache_stage;
    CacheMatch probe_match, store_match;

    // Bank data and LRU ports
    CacheSet bank_read[2];
    logic [1:0] bank_read_enable, bank_write_enable, bank_write_slot;
    CacheIndex bank_read_index[2], bank_write_index[2];
    CacheWay bank_write_way[2];
    logic [1:0] bank_read_lru, bank_lru_write_enable, bank_lru_write_value;
    CacheIndex bank_lru_write_index[2];

    // Cache fills from memory probes and store publications
    logic probe_fill_valid, probe_fill_issue;
    EntryIndex probe_fill_index;
    CacheWay probe_fill_way;
    logic store_fill_valid, store_fill_issue;
    EntryIndex store_fill_index;
    CacheWay store_fill_way;
    logic [1:0] bank_fill_issue, bank_fill_pending, bank_fill_write;
    CacheFill bank_fill_input[2], bank_fill_stage[2];
    CacheMatch bank_fill_match[2];
    logic [1:0] bank_fill_slot;

    // Miss requests and engine-clock metadata queues
    logic probe_enqueue, store_enqueue;
    logic probe_transport_ready, store_transport_ready;
    logic probe_meta_ready, store_meta_ready, probe_meta_valid, store_meta_valid;
    ProbeTarget probe_meta;
    StoreTarget store_meta;
    logic [$clog2(OUTSTANDING_DEPTH+1)-1:0] probe_meta_count, store_meta_count;
    logic probe_meta_pop, store_meta_pop;

    // Memory response streams and entry assembly
    logic probe_word_valid, store_word_valid, probe_word_ready, store_word_ready;
    logic [TT_WORD_BITS-1:0] probe_word, store_word;
    logic [$clog2(ENTRY_WORDS + 1)-1:0] probe_word_count, store_word_count;
    logic probe_entry_complete, store_entry_complete;
    PhysicalEntry store_entry;

    // A probe can respond before the remaining ways drain.
    PhysicalWay probe_way_buffer;
    PhysicalWay probe_next_way;
    logic [$clog2(WAY_WORDS+1)-1:0] probe_way_word_count;
    MemoryWayIndex probe_way_index;
    logic probe_last_word_in_way, probe_resp_sent;
    TTLookupResponse probe_way_resp;

    // Cache-hit stores have priority at the shared replacement stage.
    logic cache_store_valid;
    StoreTarget cache_store_target;
    CacheWay cache_store_way;
    logic cache_store_slot;
    logic replacement_valid, replacement_from_cache, replacement_write;
    logic [$clog2(TT_WAYS)-1:0] replacement_way;
    PhysicalEntry replacement_old_entry;
    PhysicalWay replacement_new_way, replacement_updated_way;
    StoreTarget replacement_target;

    // Publish the selected way to memory and update a matching cache slot.
    logic commit_valid;
    StoreTarget commit_target;
    logic commit_to_cache_slot, commit_slot;
    PhysicalWay commit_way;
    logic [$clog2(TT_WAYS)-1:0] commit_way_index;
    logic writeback_ready;

    // Both banks read two candidates together and write only one individual way.
    genvar bank;
    generate for (bank = 0; bank < 2; bank++) begin : cache_banks
        tt_cache_bank #(.WAY_BITS($bits(CacheWay)), .INDEX_BITS(BANK_INDEX_BITS)) cache_bank (
            .clk(clk), .read_enable(bank_read_enable[bank]), .read_index(bank_read_index[bank]), .read_set(bank_read[bank]),
            .read_lru(bank_read_lru[bank]), .write_enable(bank_write_enable[bank]), .write_index(bank_write_index[bank]),
            .write_slot(bank_write_slot[bank]), .write_way(bank_write_way[bank]),
            .lru_write_enable(bank_lru_write_enable[bank]), .lru_write_index(bank_lru_write_index[bank]),
            .lru_write_value(bank_lru_write_value[bank]));
    end endgenerate

    // Split the external entry space evenly; bit 63 exclusively chooses the bank.
    function automatic EntryIndex entry_index(input ZobristKey key);
        logic [TT_HASH_BITS+ENTRY_INDEX_BITS-1:0] product;
        ZobristKey index_key;
        index_key = key; index_key[$bits(ZobristKey)-1] = 1'b0;
        product = tt_index_hash(index_key, TAG_BITS) * (ENTRY_COUNT/2);
        return (EntryIndex'(product >> TT_HASH_BITS) << 1) | EntryIndex'(key[$bits(ZobristKey)-1]);
    endfunction
    // Derive the cache set from the external index; positions in a group share a set.
    function automatic CacheIndex cache_index(input EntryIndex index);
        return CacheIndex'(index >> 1);
    endfunction
    // Bank and set already identify the low external-entry index bits.
    function automatic CacheTag cache_tag(input EntryIndex index);
        return CacheTag'(index >> CACHE_INDEX_BITS);
    endfunction
    // Both the external-entry identity and position tag must match a cache candidate.
    function automatic CacheMatch cache_match(input CacheSet candidates, input EntryIndex index,
        input logic [TAG_BITS-1:0] position_tag);
        CacheMatch result;
        result = '0;
        for (int slot = 0; slot < 2; slot++) begin
            if (!result.hit && candidates[slot].data.bound_type != TT_BOUND_INVALID
                    && candidates[slot].entry_tag == cache_tag(index) && candidates[slot].data.tag == position_tag) begin
                result.hit = 1'b1; result.slot = 1'(slot); result.way = candidates[slot];
            end
        end
        return result;
    endfunction
    // The search producer already omits underpromotion moves using its board.
    function automatic PhysicalWay make_way(input TTStoreRequest req);
        Way way;
        way.age = req.age; way.depth = req.depth;
        way.score = tt_normalize_mate_score(req.score, req.ply);
        way.best_move_bits = tt_encode_move(req.best_move);
        way.tag = TAG_BITS'(req.zobrist_key); way.bound_type = req.bound_type;
        return PhysicalWay'(way);
    endfunction
    // A streaming probe uses this single-way comparison and payload decoder.
    function automatic TTLookupResponse way_response(input TTLookupRequest req, input PhysicalWay physical_way);
        TTLookupResponse result;
        Way way;
        result = '0; result.thread_id = req.thread_id; result.best_move = NULL_MOVE;
        way = Way'(physical_way);
        if (way.bound_type != TT_BOUND_INVALID && way.tag == TAG_BITS'(req.zobrist_key)) begin
            result.hit = 1'b1; result.score = tt_restore_mate_score(way.score, req.ply);
            result.bound_type = way.bound_type; result.depth = way.depth;
            result.best_move = tt_decode_move(way.best_move_bits);
        end
        return result;
    endfunction
    // Arbitrate cache reads, miss responses and replacement writes across both banks.
    always_comb begin
        accepting_requests = state == TT_FRONTEND_IDLE && !clear_start && mem_ready && !mem_error;
        clear_busy = state != TT_FRONTEND_IDLE || clear_start;
        probe_index = entry_index(probe_buffer.zobrist_key);
        store_index = store_buffer.index;
        probe_match = cache_match(bank_read[probe_cache_stage.index[0]], probe_cache_stage.index, TAG_BITS'(probe_cache_stage.req.zobrist_key));
        store_match = cache_match(bank_read[store_cache_stage.index[0]], store_cache_stage.index, TAG_BITS'(store_cache_stage.req.zobrist_key));
        // Include the arriving final word so a way can respond on its acceptance edge.
        probe_next_way = {probe_word, probe_way_buffer[WAY_BITS-1:TT_WORD_BITS]};
        probe_last_word_in_way = int'(probe_way_word_count) == WAY_WORDS-1;
        probe_way_resp = way_response(probe_meta.req, probe_next_way);
        // Register thread selection before address hashing and the bank RAM.
        // Accepted probes also drain during New Game before memory is cleared.
        probe_issue = (state == TT_FRONTEND_IDLE || state == TT_FRONTEND_DRAIN)
            && mem_ready && !mem_error && probe_buffer_valid && !probe_entry_complete
            // Let the previous cache read retire, then give the stream a response slot.
            && !(probe_word_valid && probe_last_word_in_way && !probe_resp_sent);
        lookup_req_ready = accepting_requests && (!probe_buffer_valid || probe_issue);
        lookup_req_accepted = lookup_req_valid && lookup_req_ready;
        store_req_ready = accepting_requests;
        store_req_accepted = store_req_valid && store_req_ready;
        store_fifo_pop = accepting_requests && !store_buffer_valid && store_fifo_valid;
        // Advertise a store held by the current probe: it will still need a
        // read when the newly selected probe reaches the registered bank input.
        store_bank_hint_valid = accepting_requests && store_buffer_valid && probe_issue
            && probe_index[0] == store_index[0];
        store_bank_hint = store_index[0];
        store_issue = accepting_requests && store_buffer_valid && (!probe_issue || probe_index[0] != store_index[0]);
        probe_enqueue = probe_cache_pending && !probe_match.hit && probe_transport_ready && probe_meta_ready;
        store_enqueue = store_cache_pending && !store_match.hit && store_transport_ready && store_meta_ready;
        probe_meta_pop = probe_entry_complete && !probe_cache_pending && probe_meta_valid;
        replacement_from_cache = cache_store_valid;
        replacement_valid = replacement_from_cache || (store_entry_complete && store_meta_valid);
        replacement_target = replacement_from_cache ? cache_store_target : store_meta;
        // A cache hit supplies only its matching way; external misses supply all three.
        replacement_old_entry = replacement_from_cache ? PhysicalEntry'(PhysicalWay'(cache_store_way.data)) : store_entry;
        replacement_new_way = make_way(replacement_target.req);
        store_meta_pop = replacement_valid && !replacement_from_cache;
        // Cache results own the response port; hold only an unanswered way boundary.
        probe_word_ready = !probe_entry_complete && probe_meta_valid
            && (probe_resp_sent || !probe_last_word_in_way || !probe_cache_pending);
        store_word_ready = !store_entry_complete;
        bank_read_enable = '0; bank_write_enable = '0; bank_write_slot = '0;
        bank_fill_issue = '0; bank_fill_write = '0;
        bank_lru_write_enable = '0; bank_lru_write_value = '0;
        probe_fill_issue = 1'b0; store_fill_issue = 1'b0;
        for (int b = 0; b < 2; b++) begin
            bank_read_index[b] = cache_index(store_index);
            bank_write_index[b] = cache_index(bank_fill_stage[b].index);
            bank_write_way[b] = bank_fill_stage[b].way;
            bank_lru_write_index[b] = cache_index(bank_fill_stage[b].index);
            bank_fill_input[b] = '0;
            // Admission reads never steal an engine probe/store read slot.
            if (store_issue && store_index[0] == b) bank_read_enable[b] = 1'b1;
            if (probe_issue && probe_index[0] == b) begin
                bank_read_enable[b] = 1'b1; bank_read_index[b] = cache_index(probe_index);
            end
            if (!bank_read_enable[b] && store_fill_valid && store_fill_index[0] == b) begin
                bank_read_enable[b] = 1'b1; bank_read_index[b] = cache_index(store_fill_index);
                bank_fill_issue[b] = 1'b1; store_fill_issue = 1'b1;
                bank_fill_input[b] = CacheFill'({store_fill_index, store_fill_way, 1'b1});
            end else if (!bank_read_enable[b] && probe_fill_valid && probe_fill_index[0] == b) begin
                bank_read_enable[b] = 1'b1; bank_read_index[b] = cache_index(probe_fill_index);
                bank_fill_issue[b] = 1'b1; probe_fill_issue = 1'b1;
                bank_fill_input[b] = CacheFill'({probe_fill_index, probe_fill_way, 1'b0});
            end
            // Update an existing position, otherwise prefer empty slots before the LRU.
            bank_fill_match[b] = cache_match(bank_read[b], bank_fill_stage[b].index, bank_fill_stage[b].way.data.tag);
            bank_fill_slot[b] = bank_fill_match[b].hit ? bank_fill_match[b].slot
                : bank_read[b][0].data.bound_type == TT_BOUND_INVALID ? 1'b0
                : bank_read[b][1].data.bound_type == TT_BOUND_INVALID ? 1'b1 : bank_read_lru[b];
            // Cache-hit stores own publication; blocked admissions are best-effort.
            bank_fill_write[b] = bank_fill_pending[b]
                && !(commit_valid && commit_to_cache_slot && (bank_fill_stage[b].store || commit_target.index[0] == b));
            if (bank_fill_write[b]) begin
                bank_write_enable[b] = 1'b1; bank_write_slot[b] = bank_fill_slot[b];
                bank_lru_write_enable[b] = 1'b1; bank_lru_write_value[b] = !bank_fill_slot[b];
            end
            if (commit_valid && commit_to_cache_slot && commit_target.index[0] == b) begin
                bank_write_enable[b] = 1'b1; bank_write_index[b] = cache_index(commit_target.index);
                bank_write_slot[b] = commit_slot;
                bank_write_way[b] = CacheWay'({cache_tag(commit_target.index), commit_way_index, Way'(commit_way)});
            end
            // Only one read retires per bank, so touches need no second LRU write port.
            if (probe_cache_pending && probe_cache_stage.index[0] == b && probe_match.hit) begin
                bank_lru_write_enable[b] = 1'b1; bank_lru_write_index[b] = cache_index(probe_cache_stage.index);
                bank_lru_write_value[b] = !probe_match.slot;
            end
            if (store_cache_pending && store_cache_stage.index[0] == b && store_match.hit) begin
                bank_lru_write_enable[b] = 1'b1; bank_lru_write_index[b] = cache_index(store_cache_stage.index);
                bank_lru_write_value[b] = !store_match.slot;
            end
            if (state == TT_FRONTEND_CACHE_CLEAR) begin
                bank_write_enable[b] = 1'b1; bank_write_index[b] = clear_index;
                bank_write_slot[b] = clear_slot; bank_write_way[b] = '0;
                bank_lru_write_enable[b] = 1'b1; bank_lru_write_index[b] = clear_index; bank_lru_write_value[b] = 1'b0;
            end
        end
    end

    tt_replacement #(.TAG_BITS(TAG_BITS), .WAY_BITS(WAY_BITS)) replacement (
        .old_entry(replacement_old_entry), .new_way(replacement_new_way),
        .replace(replacement_write), .selected_way(replacement_way), .updated_way(replacement_updated_way));

    // Metadata never leaves the engine clock domain and is queued with each miss.
    synchronous_fifo #(.DATA_WIDTH($bits(ProbeTarget)), .DEPTH(OUTSTANDING_DEPTH)) probe_targets (
        .clk(clk), .rst_n(rst_n), .clear(1'b0), .push_valid(probe_enqueue), .push_ready(probe_meta_ready),
        .push_data(probe_cache_stage), .pop_valid(probe_meta_valid), .pop_ready(probe_meta_pop), .pop_data(probe_meta), .count(probe_meta_count));
    synchronous_fifo #(.DATA_WIDTH($bits(StoreTarget)), .DEPTH(OUTSTANDING_DEPTH)) store_targets (
        .clk(clk), .rst_n(rst_n), .clear(1'b0), .push_valid(store_enqueue), .push_ready(store_meta_ready),
        .push_data(store_cache_stage), .pop_valid(store_meta_valid), .pop_ready(store_meta_pop), .pop_data(store_meta), .count(store_meta_count));
    synchronous_fifo #(.DATA_WIDTH($bits(TTStoreRequest)), .DEPTH(STORE_FIFO_DEPTH)) stores (
        .clk(clk), .rst_n(rst_n), .clear(clear_start), .push_valid(store_req_accepted), .push_ready(store_fifo_push_ready),
        .push_data(store_req), .pop_valid(store_fifo_valid), .pop_ready(store_fifo_pop), .pop_data(store_fifo_data), .count(store_fifo_count));

    tt_memory_cdc_bridge #(.WAY_BITS(WAY_BITS), .ENTRY_COUNT(ENTRY_COUNT),
        .READ_FIFO_DEPTH(OUTSTANDING_DEPTH), .WRITE_FIFO_DEPTH(WRITEBACK_FIFO_DEPTH),
        .RESPONSE_FIFO_DEPTH(RESPONSE_FIFO_DEPTH)) transport (
        .engine_clk(clk), .engine_rst_n(rst_n), .mem_clk, .mem_rst_n,

        .clear_req_toggle, .clear_ack_toggle, .idle(transport_idle),

        .probe_req_valid(probe_enqueue), .probe_req_ready(probe_transport_ready),
        .probe_req_entry_index(probe_cache_stage.index), .probe_resp_valid(probe_word_valid),
        .probe_resp_ready(probe_word_ready), .probe_resp_data(probe_word),

        .store_req_valid(store_enqueue), .store_req_ready(store_transport_ready),
        .store_req_entry_index(store_cache_stage.index), .store_resp_valid(store_word_valid),
        .store_resp_ready(store_word_ready), .store_resp_data(store_word),

        .writeback_valid(commit_valid), .writeback_ready, .writeback_entry_index(commit_target.index),
        .writeback_way_index(commit_way_index), .writeback_way(commit_way),

        .mem_req_valid, .mem_req_ready, .mem_req_write, .mem_req_address, .mem_req_length,

        .mem_write_valid, .mem_write_ready, .mem_write_data, .mem_write_last,

        .mem_read_valid, .mem_read_ready, .mem_read_data, .mem_read_last,

        .mem_done_valid, .mem_done_ready, .mem_done_error
    );

    // Cache reads retire every cycle; full miss queues return/drop without stalling.
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            cache_store_valid <= 1'b0; commit_valid <= 1'b0;
            state <= TT_FRONTEND_CACHE_CLEAR; clear_index <= '0; clear_slot <= 1'b0; clear_req_toggle <= 1'b0; clear_start_q <= 1'b0;
            // Payloads are overwritten before their valid bit is published; only
            // control needs reset, keeping reset off the wide request/response buses.
            probe_buffer_valid <= 1'b0;
            probe_cache_pending <= 1'b0; store_cache_pending <= 1'b0; store_buffer_valid <= 1'b0;
            probe_entry_complete <= 1'b0; store_entry_complete <= 1'b0;
            probe_way_word_count <= '0; probe_resp_sent <= 1'b0; probe_way_index <= '0;
            probe_word_count <= '0; store_word_count <= '0; probe_fill_valid <= 1'b0;
            store_fill_valid <= 1'b0; bank_fill_pending <= '0;
            lookup_resp_valid <= 1'b0;
            cache_lookup_access <= 1'b0; cache_lookup_hit <= 1'b0;
        end else begin
            cache_store_valid <= store_cache_pending && store_match.hit;
            if (store_cache_pending && store_match.hit) begin
                cache_store_target <= store_cache_stage;
                cache_store_way <= store_match.way; cache_store_slot <= store_match.slot;
            end
            commit_valid <= replacement_valid && replacement_write;
            if (replacement_valid && replacement_write) begin
                commit_target <= replacement_target; commit_to_cache_slot <= replacement_from_cache;
                commit_slot <= cache_store_slot; commit_way <= replacement_updated_way;
                commit_way_index <= replacement_from_cache ? cache_store_way.memory_way : replacement_way;
            end
            clear_start_q <= clear_start;
            lookup_resp_valid <= 1'b0; cache_lookup_access <= 1'b0; cache_lookup_hit <= 1'b0;
            probe_cache_pending <= probe_issue; store_cache_pending <= store_issue;
            if (store_fifo_pop) begin
                store_buffer.req <= store_fifo_data; store_buffer.index <= entry_index(store_fifo_data.zobrist_key);
                store_buffer_valid <= 1'b1;
            end
            if (store_issue) begin store_cache_stage <= store_buffer; store_buffer_valid <= 1'b0; end
            if (probe_issue) probe_buffer_valid <= 1'b0;
            if (lookup_req_accepted) begin probe_buffer <= lookup_req; probe_buffer_valid <= 1'b1; end
            if (probe_issue) begin probe_cache_stage.req <= probe_buffer; probe_cache_stage.index <= probe_index; end
            if (clear_start) store_buffer_valid <= 1'b0;
            if (probe_cache_pending) begin
                cache_lookup_access <= 1'b1; cache_lookup_hit <= probe_match.hit;
                if (probe_match.hit || !probe_enqueue) begin
                    lookup_resp <= way_response(probe_cache_stage.req, probe_match.hit ? PhysicalWay'(probe_match.way.data) : PhysicalWay'(0));
                    lookup_resp_valid <= 1'b1;
                end
            end
            // Retry a preempted admission unless a newer buffered fill supersedes it.
            if (probe_fill_issue) probe_fill_valid <= 1'b0;
            if (store_fill_issue) store_fill_valid <= 1'b0;
            for (int b = 0; b < 2; b++) begin
                if (bank_fill_pending[b] && !bank_fill_write[b]) begin
                    if (bank_fill_stage[b].store && (!store_fill_valid || store_fill_issue)) begin
                        store_fill_valid <= 1'b1; store_fill_index <= bank_fill_stage[b].index;
                        store_fill_way <= bank_fill_stage[b].way;
                    end else if (!bank_fill_stage[b].store && (!probe_fill_valid || probe_fill_issue)) begin
                        probe_fill_valid <= 1'b1; probe_fill_index <= bank_fill_stage[b].index; probe_fill_way <= bank_fill_stage[b].way;
                    end
                end
            end
            if (probe_word_valid && probe_word_ready) begin
                // Low words arrive first; the high slice holds the latest complete way.
                probe_way_buffer <= probe_next_way;
                if (probe_last_word_in_way) begin
                    probe_way_word_count <= '0; probe_way_index <= probe_way_index + 1'b1;
                    if (!probe_resp_sent && (probe_way_resp.hit || int'(probe_word_count) == ENTRY_WORDS-1)) begin
                        lookup_resp <= probe_way_resp; lookup_resp_valid <= 1'b1;
                        probe_resp_sent <= 1'b1;
                        // Cache only the useful complete way, independently of the response tail.
                        if (probe_way_resp.hit) begin
                            probe_fill_valid <= 1'b1; probe_fill_index <= probe_meta.index;
                            probe_fill_way <= CacheWay'({cache_tag(probe_meta.index), probe_way_index, Way'(probe_next_way)});
                        end
                    end
                end else probe_way_word_count <= probe_way_word_count + 1'b1;
                if (int'(probe_word_count) == ENTRY_WORDS-1) begin probe_entry_complete <= 1'b1; probe_word_count <= '0; end
                else probe_word_count <= probe_word_count + 1'b1;
            end
            if (store_word_valid && store_word_ready) begin
                store_entry[store_word_count*TT_WORD_BITS +: TT_WORD_BITS] <= store_word;
                if (int'(store_word_count) == ENTRY_WORDS-1) begin store_entry_complete <= 1'b1; store_word_count <= '0; end
                else store_word_count <= store_word_count + 1'b1;
            end
            if (store_meta_pop) store_entry_complete <= 1'b0;
            // New publications supersede an older buffered or preempted store admission.
            if (commit_valid && !commit_to_cache_slot) begin
                store_fill_valid <= 1'b1; store_fill_index <= commit_target.index;
                store_fill_way <= CacheWay'({cache_tag(commit_target.index), commit_way_index, Way'(commit_way)});
            end
            for (int b = 0; b < 2; b++) begin
                bank_fill_pending[b] <= bank_fill_issue[b];
                if (bank_fill_issue[b]) bank_fill_stage[b] <= bank_fill_input[b];
            end
            if (probe_meta_pop) begin
                // Keep metadata until all words drain, even after an early hit.
                probe_resp_sent <= 1'b0; probe_way_index <= '0; probe_entry_complete <= 1'b0;
            end
            // FSM state encodings are mutually exclusive; default retains recovery/idle behavior.
            unique case (state)
                TT_FRONTEND_IDLE: if (clear_start && !clear_start_q) state <= TT_FRONTEND_DRAIN;
                TT_FRONTEND_DRAIN: if (!probe_buffer_valid && !probe_cache_pending && !store_cache_pending && !cache_store_valid && !commit_valid && probe_meta_count == 0
                        && store_meta_count == 0 && transport_idle && !probe_fill_valid && !store_fill_valid && bank_fill_pending == 0) begin
                    clear_req_toggle <= !clear_req_toggle; state <= TT_FRONTEND_CLEAR_WAIT;
                end
                TT_FRONTEND_CLEAR_WAIT: if (clear_ack_toggle == clear_req_toggle) begin clear_index <= '0; clear_slot <= 1'b0; state <= TT_FRONTEND_CACHE_CLEAR; end
                TT_FRONTEND_CACHE_CLEAR: begin
                    clear_slot <= !clear_slot;
                    if (clear_slot) begin
                        if (int'(clear_index) == BANK_SET_COUNT-1) state <= TT_FRONTEND_IDLE;
                        else clear_index <= clear_index + 1'b1;
                    end
                end
                default: state <= TT_FRONTEND_IDLE;
            endcase
        end
    end
endmodule : tt_pipeline
