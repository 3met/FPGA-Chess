
// Generates and stores moves

import chess_defs::*;
import engine_types::*;
import move_generation_defs::*;

module move_generation_pipeline #(
    parameter int THREAD_COUNT = engine_config::THREAD_COUNT,
    parameter int STACK_DEPTH = engine_config::STACK_DEPTH,
    parameter int MOVE_MEMORY_ENTRIES = engine_config::MOVE_MEMORY_ENTRIES,
    parameter int HISTORY_ENTRY_BITS = engine_config::HISTORY_ENTRY_BITS,
    parameter int HISTORY_DEFAULT_SCORE = search_config::HISTORY_DEFAULT_SCORE,
    parameter int HISTORY_REWARD_PER_DEPTH = search_config::HISTORY_REWARD_PER_DEPTH,
    parameter int HISTORY_MAXIMUM_REWARD = search_config::HISTORY_MAXIMUM_REWARD,
    parameter int HISTORY_MALUS_DIVISOR = search_config::HISTORY_MALUS_DIVISOR,
    parameter int QUIET_THRESHOLD_1 = search_config::QUIET_THRESHOLD_1,
    parameter int QUIET_THRESHOLD_2 = search_config::QUIET_THRESHOLD_2,
    parameter int QUIET_THRESHOLD_3 = search_config::QUIET_THRESHOLD_3,
    parameter int CASTLING_HISTORY_BONUS = search_config::CASTLING_HISTORY_BONUS,
    parameter bit EXCLUSIVE_THREAD_ISSUE = 1'b0,
    parameter bit ENABLE_STATS = 1'b0
) (
    // Clock, new-game initialization and search cancellation
    input logic clk,
    input logic rst_n,
    input logic clear_start,
    input logic flush,
    output logic init_busy,

    // Noisy generation
    input logic noisy_req_valid,
    output logic noisy_req_ready,
    input ThreadID noisy_req_tid,
    input PlyIndex noisy_req_ply,
    input FullBoard noisy_req_board,
    input logic noisy_req_in_check,
    input logic noisy_req_suppress_valid,
    input Move noisy_req_suppress_move,

    // Noisy completion
    output logic noisy_resp_valid,
    output ThreadID noisy_resp_tid,
    output PlyIndex noisy_resp_ply,

    // Quiet generation
    input logic quiet_req_valid,
    output logic quiet_req_ready,
    input ThreadID quiet_req_tid,
    input PlyIndex quiet_req_ply,
    input FullBoard quiet_req_board,
    input logic quiet_req_in_check,
    input logic quiet_req_suppress_valid,
    input Move quiet_req_suppress_move,

    // Quiet completion
    output logic quiet_resp_valid,
    output ThreadID quiet_resp_tid,
    output PlyIndex quiet_resp_ply,

    // Per-thread bucket initialization
    input logic node_init_valid[THREAD_COUNT],
    output logic node_init_ready[THREAD_COUNT],
    input PlyIndex node_init_ply[THREAD_COUNT],

    // One locally held candidate and independent pop per thread
    input logic pop[THREAD_COUNT],
    output MoveHead head[THREAD_COUNT],
    output logic storage_busy[THREAD_COUNT],
    input logic restore_valid,
    input ThreadID restore_tid,
    input PlyIndex restore_child_ply,

    // Quiet history reward and failed-move penalties
    input logic history_update_valid,
    output logic history_update_ready,
    input ThreadID history_update_tid,
    input Color history_update_color,
    input Position history_update_from,
    input Position history_update_to,
    input PlyIndex history_update_depth,
    input logic [11:0] history_update_failed0,
    input logic [11:0] history_update_failed1,
    input logic [11:0] history_update_failed2,
    input logic [1:0] history_update_failed_count,

    // Storage status
    output logic overflow_sticky,

    // Optional generation statistics
    output logic [39:0] stat_noisy_count,
    output logic [39:0] stat_quiet_count,
    output logic [39:0] stat_destination_count,
    output logic [39:0] stat_candidate_count,
    output logic [39:0] stat_history_lookup_count,
    output logic [39:0] stat_generation_cycles,
    output logic [39:0] stat_bucket_count [MOVE_BUCKET_COUNT],
    output MoveBucketCount stat_bucket_high_water [MOVE_BUCKET_COUNT]
);

    localparam MoveBucketMask NOISY_BUCKET_MASK = GOOD_NOISY_BUCKET_MASK | BAD_NOISY_BUCKET_MASK;

    localparam int NOISY_LANE = 0;
    localparam int QUIET_LANE = 1;

    // Lane initialization and request admission
    logic noisy_init_busy, quiet_init_busy, history_init_busy;
    logic noisy_lane_ready, quiet_lane_ready;
    logic noisy_admit, quiet_admit;

    // Reservation and completion are independent of background writeback.
    logic gen_req_ready[2], gen_req_accepted[2];

    // Active lane owners and generated move writes
    logic lane_active[2];
    ThreadID lane_tid[2];
    PlyIndex lane_ply[2];
    logic write_valid[2];
    Move write_move[2];
    MoveBucketIndex write_bucket[2];
    MoveBucketCount write_occupancy[2];

    // Quiet lane history lookup
    logic history_lookup_valid;
    ThreadID history_lookup_tid;
    Color history_lookup_color;
    Position history_lookup_from, history_lookup_to;
    logic signed [HISTORY_ENTRY_BITS-1:0] history_lookup_value;

    // Per-lane statistics
    logic [39:0] lane_stat_destination_count[2];
    logic [39:0] lane_stat_candidate_count[2];
    logic [39:0] lane_stat_history_lookup_count[2];
    logic [39:0] lane_stat_generation_cycles[2];
    logic [39:0] noisy_stat_bucket_count[MOVE_BUCKET_COUNT];
    logic [39:0] quiet_stat_bucket_count[MOVE_BUCKET_COUNT];
    MoveBucketCount noisy_stat_bucket_high_water[MOVE_BUCKET_COUNT];
    MoveBucketCount quiet_stat_bucket_high_water[MOVE_BUCKET_COUNT];

    assign init_busy = noisy_init_busy || quiet_init_busy || history_init_busy;
    // A thread owns at most one generator or drain, across both lanes.
    assign noisy_admit = !init_busy && gen_req_ready[NOISY_LANE];
    assign noisy_req_ready = noisy_lane_ready && noisy_admit;
    assign quiet_admit = !init_busy && gen_req_ready[QUIET_LANE]
        && (EXCLUSIVE_THREAD_ISSUE
            || !(noisy_req_valid && noisy_req_ready && noisy_req_tid == quiet_req_tid));
    assign quiet_req_ready = quiet_lane_ready && quiet_admit;
    assign gen_req_accepted[NOISY_LANE] = noisy_req_valid && noisy_req_ready;
    assign gen_req_accepted[QUIET_LANE] = quiet_req_valid && quiet_req_ready;

    move_generation_reader #(
        .THREAD_COUNT(THREAD_COUNT), .STACK_DEPTH(STACK_DEPTH), .MEMORY_ENTRIES(MOVE_MEMORY_ENTRIES)
    ) reader (
        .clk, .rst_n, .clear(clear_start), .flush, .pop, .head, .storage_busy,
        .restore_valid, .restore_tid, .restore_child_ply,
        .node_init_valid, .node_init_ready, .node_init_ply,
        .start(gen_req_accepted), .ready(gen_req_ready),
        .finish('{noisy_resp_valid, quiet_resp_valid}),
        .request_tid('{noisy_req_tid, quiet_req_tid}), .request_ply('{noisy_req_ply, quiet_req_ply}),
        .write_valid, .write_move, .write_bucket, .write_occupancy, .overflow_sticky
    );

    // History owns one shared RAM and a private best-effort update pipeline;
    // the quiet generator's synchronous lookups always take read priority.
    move_generation_quiet_history #(
        .HISTORY_ENTRY_BITS(HISTORY_ENTRY_BITS),
        .DEFAULT_SCORE(HISTORY_DEFAULT_SCORE),
        .REWARD_PER_DEPTH(HISTORY_REWARD_PER_DEPTH),
        .MAXIMUM_REWARD(HISTORY_MAXIMUM_REWARD),
        .MALUS_DIVISOR(HISTORY_MALUS_DIVISOR)
    ) quiet_history (
        .clk, .rst_n, .clear(clear_start), .init_busy(history_init_busy),
        .lookup_valid(history_lookup_valid),
        .lookup_thread(history_lookup_tid),
        .lookup_color(history_lookup_color),
        .lookup_from(history_lookup_from),
        .lookup_to(history_lookup_to),
        .lookup_value(history_lookup_value),
        .update_valid(history_update_valid), .update_ready(history_update_ready),
        .update_thread(history_update_tid), .update_color(history_update_color),
        .update_from(history_update_from), .update_to(history_update_to),
        .update_depth(history_update_depth),
        .update_failed0(history_update_failed0), .update_failed1(history_update_failed1),
        .update_failed2(history_update_failed2),
        .update_failed_count(history_update_failed_count)
    );

    // Each lane reports its own move count. Sum shared metrics and select each bucket from its owner.
    assign stat_destination_count =
        lane_stat_destination_count[NOISY_LANE] + lane_stat_destination_count[QUIET_LANE];
    assign stat_candidate_count = lane_stat_candidate_count[NOISY_LANE] + lane_stat_candidate_count[QUIET_LANE];
    assign stat_history_lookup_count =
        lane_stat_history_lookup_count[NOISY_LANE] + lane_stat_history_lookup_count[QUIET_LANE];
    assign stat_generation_cycles =
        lane_stat_generation_cycles[NOISY_LANE] + lane_stat_generation_cycles[QUIET_LANE];
    always_comb begin
        for (int bucket = 0; bucket < MOVE_BUCKET_COUNT; bucket++) begin
            stat_bucket_count[bucket] = NOISY_BUCKET_MASK[bucket]
                ? noisy_stat_bucket_count[bucket] : quiet_stat_bucket_count[bucket];
            stat_bucket_high_water[bucket] = NOISY_BUCKET_MASK[bucket]
                ? noisy_stat_bucket_high_water[bucket] : quiet_stat_bucket_high_water[bucket];
        end
    end

    // Noisy moves use capture and promotion buckets.
    move_generation_lane #(
        .GENERATION_CLASS(NOISY_MOVES),
        .ENABLE_STATS(ENABLE_STATS)
    ) noisy_lane (
        .clk, .rst_n, .clear(clear_start), .flush, .init_busy(noisy_init_busy),
        .cmd_valid(noisy_req_valid && noisy_admit), .cmd_ready(noisy_lane_ready),
        .cmd_thread(noisy_req_tid), .cmd_ply(noisy_req_ply), .cmd_board(noisy_req_board),
        .cmd_in_check(noisy_req_in_check),
        .cmd_suppress_valid(noisy_req_suppress_valid),
        .cmd_suppress_move(noisy_req_suppress_move),
        .cmd_resp_valid(noisy_resp_valid), .cmd_resp_thread(noisy_resp_tid),
        .cmd_resp_ply(noisy_resp_ply),
        .live_active(lane_active[NOISY_LANE]), .live_thread(lane_tid[NOISY_LANE]),
        .live_ply(lane_ply[NOISY_LANE]),
        .write_valid(write_valid[NOISY_LANE]), .write_move(write_move[NOISY_LANE]),
        .write_bucket(write_bucket[NOISY_LANE]), .write_occupancy(write_occupancy[NOISY_LANE]),
        .history_lookup_valid(), .history_lookup_thread(), .history_lookup_color(),
        .history_lookup_from(), .history_lookup_to(),
        .history_lookup_value('0),
        .stat_move_count(stat_noisy_count),
        .stat_destination_count(lane_stat_destination_count[NOISY_LANE]),
        .stat_candidate_count(lane_stat_candidate_count[NOISY_LANE]),
        .stat_history_lookup_count(lane_stat_history_lookup_count[NOISY_LANE]),
        .stat_generation_cycles(lane_stat_generation_cycles[NOISY_LANE]),
        .stat_bucket_count(noisy_stat_bucket_count),
        .stat_bucket_high_water(noisy_stat_bucket_high_water)
    );

    // Quiet moves use history scores to select their buckets.
    move_generation_lane #(
        .GENERATION_CLASS(QUIET_MOVES),
        .HISTORY_ENTRY_BITS(HISTORY_ENTRY_BITS),
        .QUIET_THRESHOLD_1(QUIET_THRESHOLD_1), .QUIET_THRESHOLD_2(QUIET_THRESHOLD_2),
        .QUIET_THRESHOLD_3(QUIET_THRESHOLD_3),
        .CASTLING_HISTORY_BONUS(CASTLING_HISTORY_BONUS),
        .ENABLE_STATS(ENABLE_STATS)
    ) quiet_lane (
        .clk, .rst_n, .clear(clear_start), .flush, .init_busy(quiet_init_busy),
        .cmd_valid(quiet_req_valid && quiet_admit), .cmd_ready(quiet_lane_ready),
        .cmd_thread(quiet_req_tid), .cmd_ply(quiet_req_ply), .cmd_board(quiet_req_board),
        .cmd_in_check(quiet_req_in_check),
        .cmd_suppress_valid(quiet_req_suppress_valid),
        .cmd_suppress_move(quiet_req_suppress_move),
        .cmd_resp_valid(quiet_resp_valid), .cmd_resp_thread(quiet_resp_tid),
        .cmd_resp_ply(quiet_resp_ply),
        .live_active(lane_active[QUIET_LANE]), .live_thread(lane_tid[QUIET_LANE]),
        .live_ply(lane_ply[QUIET_LANE]),
        .write_valid(write_valid[QUIET_LANE]), .write_move(write_move[QUIET_LANE]),
        .write_bucket(write_bucket[QUIET_LANE]), .write_occupancy(write_occupancy[QUIET_LANE]),
        .history_lookup_valid(history_lookup_valid),
        .history_lookup_thread(history_lookup_tid),
        .history_lookup_color(history_lookup_color),
        .history_lookup_from(history_lookup_from),
        .history_lookup_to(history_lookup_to),
        .history_lookup_value(history_lookup_value),
        .stat_move_count(stat_quiet_count),
        .stat_destination_count(lane_stat_destination_count[QUIET_LANE]),
        .stat_candidate_count(lane_stat_candidate_count[QUIET_LANE]),
        .stat_history_lookup_count(lane_stat_history_lookup_count[QUIET_LANE]),
        .stat_generation_cycles(lane_stat_generation_cycles[QUIET_LANE]),
        .stat_bucket_count(quiet_stat_bucket_count),
        .stat_bucket_high_water(quiet_stat_bucket_high_water)
    );

`ifndef SYNTHESIS
    // A smaller instance must still fit the shared thread identifiers.
    initial begin
        if (THREAD_COUNT < 1 || THREAD_COUNT > engine_config::THREAD_COUNT)
            $fatal(1, "move_generation_pipeline THREAD_COUNT exceeds ThreadID capacity");
    end

    generate
    if (EXCLUSIVE_THREAD_ISSUE) begin : check_exclusive_thread_issue
        always @(posedge clk) begin
            if (rst_n && !clear_start && !flush) begin
                assert (!(noisy_req_valid && quiet_req_valid && noisy_req_tid == quiet_req_tid))
                    else $fatal(1, "exclusive thread issued noisy and quiet commands together");
            end
        end
    end
    endgenerate
`endif

endmodule : move_generation_pipeline
