// Optional search and pipeline counters for the host debug interface.
import chess_defs::*;
import chess_helpers::*;
import board_update_pipeline_defs::*;
import engine_defs::*;
import search_defs::*;
import move_generator_defs::*;
import nnue_defs::*;
import tt_defs::*;
import search_policy_defs::*;

module search_statistics #(
    parameter int SEARCH_THREAD_COUNT = THREAD_COUNT,
    parameter bit ENABLE_SEARCH_STATS = 1'b0
) (
    input SearchControllerState state,
    input PstEvalPair active_pst_eval,
    input logic search_tt_lookup_inflight[0:SEARCH_THREAD_COUNT-1],
    input SearchThreadPhase search_thread_phase[0:SEARCH_THREAD_COUNT-1],
    input logic move_overflow_sticky,
    input logic [39:0] move_stat_noisy_count,
    input logic [39:0] move_stat_quiet_count,
    input logic [39:0] move_stat_destination_count,
    input logic [39:0] move_stat_candidate_count,
    input logic [39:0] move_stat_history_lookup_count,
    input logic [39:0] move_stat_generation_cycles,
    input logic [39:0] move_stat_bucket_count[MOVE_BUCKET_COUNT],
    input MoveBucketTop move_stat_bucket_high_water[MOVE_BUCKET_COUNT],
    input logic tt_lookup_resp_valid,
    input TTLookupResponse tt_lookup_resp,
    input logic tt_cache_access,
    input logic tt_cache_hit,
    input logic core_rst_n,
    input logic clk,
    input logic req_valid,
    input EngineControllerRequest req,
    input logic [7:0] debug_stat_address,
    output logic [39:0] debug_stat_value
);

    logic [39:0] stat_tt_lookups;
    logic [39:0] stat_tt_hits;
    logic [39:0] stat_cache_lookups;
    logic [39:0] stat_cache_hits;
    logic [39:0] stat_phase_cycles[0:SEARCH_THREAD_COUNT-1][0:ENGINE_STAT_PHASE_COUNT_VALUE-1];
    logic [39:0] stat_search_cycle;

    generate
        if (ENABLE_SEARCH_STATS) begin : gen_search_stats
            always_ff @(posedge clk) begin
                // Clear all counters together at reset or the start of a search.
                if (!core_rst_n || (state == CTRL_IDLE && req_valid
                        && (req.operation == ENGINE_CTRL_SEARCH_DEPTH
                            || req.operation == ENGINE_CTRL_SEARCH_FIXED_TIME
                            || req.operation == ENGINE_CTRL_SEARCH_ON_CLOCK
                            || req.operation == ENGINE_CTRL_SEARCH_NODES))) begin
                    stat_tt_lookups <= 40'd0;
                    stat_tt_hits <= 40'd0;
                    stat_cache_lookups <= 40'd0;
                    stat_cache_hits <= 40'd0;
                    stat_search_cycle <= 40'd0;
                    for (int tid = 0; tid < SEARCH_THREAD_COUNT; tid++) begin
                        for (int phase = 0; phase < ENGINE_STAT_PHASE_COUNT_VALUE; phase++) begin
                            stat_phase_cycles[tid][phase] <= 40'd0;
                        end
                    end
                end else begin
                    if (tt_lookup_resp_valid
                            && search_tt_lookup_inflight[tt_lookup_resp.thread_id]
                            && search_thread_phase[tt_lookup_resp.thread_id] == SEARCH_PHASE_TT_WAIT) begin
                        stat_tt_lookups <= stat_tt_lookups + 40'd1;
                        if (tt_lookup_resp.hit) stat_tt_hits <= stat_tt_hits + 40'd1;
                    end
                    // Cache rate describes lookup probes; store probes are excluded.
                    if (tt_cache_access) begin
                        stat_cache_lookups <= stat_cache_lookups + 40'd1;
                        if (tt_cache_hit) stat_cache_hits <= stat_cache_hits + 40'd1;
                    end
                    if (state == CTRL_SEARCH_RUN) begin
                        stat_search_cycle <= stat_search_cycle + 40'd1;
                        for (int tid = 0; tid < SEARCH_THREAD_COUNT; tid++) begin
                            if (search_thread_phase[tid] >= SEARCH_PHASE_READY
                                    && search_thread_phase[tid] <= SEARCH_PHASE_DONE) begin
                                stat_phase_cycles[tid][search_thread_phase[tid] - SEARCH_PHASE_READY]
                                    <= stat_phase_cycles[tid][search_thread_phase[tid] - SEARCH_PHASE_READY] + 40'd1;
                            end else if (search_thread_phase[tid] >= SEARCH_PHASE_TIME_SCALE
                                    && search_thread_phase[tid] <= SEARCH_PHASE_TIME_CHECK) begin
                                stat_phase_cycles[tid][SEARCH_PHASE_DONE - SEARCH_PHASE_READY]
                                    <= stat_phase_cycles[tid][SEARCH_PHASE_DONE - SEARCH_PHASE_READY] + 40'd1;
                            end
                        end
                    end
                end
            end
        end else begin : gen_no_search_stats
            always_comb begin
                stat_tt_lookups = 40'd0;
                stat_tt_hits = 40'd0;
                stat_cache_lookups = 40'd0;
                stat_cache_hits = 40'd0;
                stat_search_cycle = 40'd0;
                for (int tid = 0; tid < SEARCH_THREAD_COUNT; tid++) begin
                    for (int phase = 0; phase < ENGINE_STAT_PHASE_COUNT_VALUE; phase++) begin
                        stat_phase_cycles[tid][phase] = 40'd0;
                    end
                end
            end
        end
    endgenerate

    // Debug reads are intentionally a slow combinational mux used only between searches.
    always_comb begin
        debug_stat_value = 40'd0;
        // Explicit statistic addresses are distinct; default retains indexed statistics.
        unique case (debug_stat_address)
            ENGINE_STAT_ENABLED:          debug_stat_value = {39'd0, ENABLE_SEARCH_STATS};
            ENGINE_STAT_THREAD_COUNT:     debug_stat_value = 40'(SEARCH_THREAD_COUNT);
            ENGINE_STAT_PHASE_COUNT:      debug_stat_value = 40'(ENGINE_STAT_PHASE_COUNT_VALUE);
            ENGINE_STAT_TT_LOOKUPS:       debug_stat_value = stat_tt_lookups;
            ENGINE_STAT_TT_HITS:          debug_stat_value = stat_tt_hits;
            ENGINE_STAT_TT_CACHE_LOOKUPS: debug_stat_value = stat_cache_lookups;
            ENGINE_STAT_TT_CACHE_HITS:    debug_stat_value = stat_cache_hits;
            ENGINE_STAT_MOVE_NOISY:       debug_stat_value = move_stat_noisy_count;
            ENGINE_STAT_MOVE_QUIET:       debug_stat_value = move_stat_quiet_count;
            ENGINE_STAT_MOVE_DESTINATIONS: debug_stat_value = move_stat_destination_count;
            ENGINE_STAT_MOVE_CANDIDATES:  debug_stat_value = move_stat_candidate_count;
            ENGINE_STAT_HISTORY_LOOKUPS:  debug_stat_value = move_stat_history_lookup_count;
            ENGINE_STAT_MOVE_GEN_CYCLES:  debug_stat_value = move_stat_generation_cycles;
            ENGINE_STAT_MOVE_OVERFLOW:   debug_stat_value = 40'(move_overflow_sticky);
            ENGINE_STAT_ACTIVE_PST_FIRST: debug_stat_value = {24'd0, active_pst_eval.first};
            ENGINE_STAT_ACTIVE_PST_ENDGAME: debug_stat_value = {24'd0, active_pst_eval.endgame};
            default: begin
                for (int tid = 0; tid < SEARCH_THREAD_COUNT; tid++) begin
                    for (int phase = 0; phase < ENGINE_STAT_PHASE_COUNT_VALUE; phase++) begin
                        if (debug_stat_address == ENGINE_STAT_PHASE_BASE
                                + 8'(tid * ENGINE_STAT_PHASE_COUNT_VALUE + phase)) begin
                            debug_stat_value = stat_phase_cycles[tid][phase];
                        end
                    end
                end
                for (int bucket = 0; bucket < MOVE_BUCKET_COUNT; bucket++) begin
                    if (debug_stat_address == ENGINE_STAT_BUCKET_COUNT_BASE + 8'(bucket))
                        debug_stat_value = move_stat_bucket_count[bucket];
                    if (debug_stat_address == ENGINE_STAT_BUCKET_HIGH_BASE + 8'(bucket))
                        debug_stat_value = 40'(move_stat_bucket_high_water[bucket]);
                end
            end
        endcase
    end

endmodule : search_statistics
