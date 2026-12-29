
// Command admission, game position, time limits and cancellation.
import chess_defs::*;
import engine_types::*;
import chess_helpers::*;
import board_defs::*;
import engine_defs::*;
import search_defs::*;
import search_config::*;
import tt_defs::*;
import search_helpers::*;

module search_master_fsm #(
    parameter int CLOCK_FREQ = 100_000_000
) (
    // Clock and reset
    input logic clk,
    input logic rst_n,

    // Command and response
    input logic req_valid,
    output logic req_ready,
    input EngineControllerRequest req,
    output logic resp_valid,
    input logic resp_ready,
    output EngineControllerResponse resp,

    // Operation lifecycle
    output SearchControllerState state,
    output EngineControllerRequest active_req,
    output logic initialize_search,
    output logic interrupt_search,

    // Active position and board updates
    output FullBoard active_board,
    output logic active_board_in_check,
    output ZobristKey active_zobrist_key,
    output PstEvalPair active_pst_eval,
    output PieceCount active_piece_count,
    output logic [6:0] new_setup_index,
    input FullBoard board_update_out,
    input ZobristKey board_update_zobrist_out,
    input PstEvalPair board_update_pst_out,
    input PieceCount board_update_piece_count_out,
    input logic board_update_mover_in_check,
    input logic board_update_side_in_check,
    input logic board_complete,
    input BoardPolicyResult board_result,

    // Primary thread and perft
    input PlyIndex primary_ply,
    input logic primary_pvs_research,
    input logic primary_root_improved,
    input logic primary_single_legal_move,
    input logic perft_moves_done,
    input logic perft_move_request_accepted,
    input logic perft_move_response_valid,
    input logic perft_move_found,
    output logic perft_push,
    output logic perft_reverse,

    // Iteration and time management
    input IterationResult iteration,
    input SearchResultEntry completed_entry,
    output SearchDepth search_max_depth,
    output Move search_completed_best_move,
    output logic soft_limit_reached,
    output logic time_management_done,

    // Result selection
    output logic allow_partial,
    input logic result_busy,
    input logic result_valid,
    input SearchResultEntry result,

    // Startup, cache and accumulator control
    input logic move_init_busy,
    output logic tt_clear,
    input logic tt_clear_busy,
    output TTAge tt_age,
    input logic root_setup_complete,

    // Repetition history
    output logic [REPETITION_EPOCH_BITS-1:0] repetition_epoch,
    output logic repetition_init_start,
    input logic repetition_init_done,
    output logic repetition_history_reset,
    output logic repetition_history_write,
    output ZobristKey repetition_history_key
);

    // The countdown includes the full board pipeline latency and zero.
    typedef logic [$clog2(BOARD_UPDATE_PIPELINE_STAGE_CNT+1)-1:0] BoardWaitCount;

    EngineControllerResponse resp_reg;
    BoardWaitCount board_wait_count;
    logic search_node_stop_q;
    logic search_time_stop_q;
    NodeCountType current_root_move_start_nodes;
    logic startup_active;
    logic search_stopping, accept_kill;

    NodeCountType search_nodes;
    SearchDepth search_completed_depth;
    EvalScore search_completed_score;
    logic [7:0] best_move_stable_depths;
    NodeCountType total_root_nodes;
    NodeCountType current_best_move_root_nodes;
    logic timed_search;
    logic [7:0] next_stable_depths;

    // Budget requests and results stay local to the operation that owns them.
    logic timer_rst;
    logic timer_run;
    TimeType elapsed_ms;
    SearchTimeBase search_base_ms;
    TimeType search_next_depth_ms;
    TimeType search_hard_ms;
    logic time_management_cancel;
    logic time_setup_start;
    logic time_adaptive_start;
    SearchTimeBase allocated_base_ms;
    TimeType allocated_next_depth_ms;
    TimeType allocated_hard_ms;
    logic [3:0] pending_soft_factor;
    logic pending_single_legal_move;

    // Select the adaptive scale separately from the budget arithmetic so root
    // node counters never feed the next iteration's board-register enables.
    function automatic logic [3:0] adaptive_soft_factor(
        input Move best_move,
        input EvalScore score,
        input logic [7:0] stable_depths,
        input NodeCountType root_nodes,
        input NodeCountType best_nodes
    );
        automatic integer factor;
        automatic logic [40:0] twice_best;
        automatic logic [41:0] four_best;
        automatic logic [41:0] three_total;
        automatic logic signed [16:0] score_wide;
        automatic logic signed [16:0] previous_wide;

        factor = SOFT_FACTOR_DEFAULT;
        twice_best = {1'b0, best_nodes} * 2;
        four_best = {2'b00, best_nodes} * 4;
        three_total = {2'b00, root_nodes} * 3;
        if (twice_best < {1'b0, root_nodes})
            factor = factor + 1;
        else if (four_best > three_total)
            factor = factor - 1;
        if (best_move != search_completed_best_move)
            factor = factor + 1;
        else if (stable_depths >= STABLE_DEPTH_THRESHOLD)
            factor = factor - 1;
        score_wide = score;
        previous_wide = search_completed_score;
        if (search_completed_depth != SearchDepth'(0)
                && score_wide < previous_wide - SCORE_DROP_THRESHOLD)
            factor = factor + 2;
        if (factor < SOFT_FACTOR_MINIMUM)
            factor = SOFT_FACTOR_MINIMUM;
        else if (factor > SOFT_FACTOR_MAXIMUM)
            factor = SOFT_FACTOR_MAXIMUM;
        return 4'(factor);
    endfunction : adaptive_soft_factor

    // Compare with the previous primary pass before publishing its replacement.
    assign next_stable_depths = completed_entry.best_move == search_completed_best_move
        ? best_move_stable_depths + 8'd1 : 8'd1;
    assign timed_search = active_req.operation == ENGINE_CTRL_SEARCH_FIXED_TIME
        || active_req.operation == ENGINE_CTRL_SEARCH_ON_CLOCK;
    assign soft_limit_reached = elapsed_ms >= search_next_depth_ms;

    // Elapsed time can continue advancing while budget arithmetic runs or is canceled.
    timer #(
        .CLOCK_FREQ(CLOCK_FREQ)
    ) elapsed_timer (
        .clk(clk),
        .rst(timer_rst),
        .run(timer_run),
        .time_ms(elapsed_ms)
    );

    // The master sequences all budget requests and samples the results on done.
    search_time_allocator time_allocator (
        .clk(clk),
        .rst_n(rst_n),
        .cancel(time_management_cancel),
        .setup_start(time_setup_start),
        .setup_fixed_time(active_req.operation == ENGINE_CTRL_SEARCH_FIXED_TIME),
        .setup_clock_time(active_req.operation == ENGINE_CTRL_SEARCH_ON_CLOCK),
        .time_limit(active_req.time_limit),
        .move_overhead(active_req.move_overhead),
        .remaining_time(active_req.remaining_time),
        .clock_increment(active_req.increment),
        .moves_to_go(active_req.moves_to_go),
        .adaptive_start(time_adaptive_start),
        .adaptive_base_ms(search_base_ms),
        .adaptive_hard_ms(search_hard_ms),
        .adaptive_factor(pending_soft_factor),
        .adaptive_single_legal_move(pending_single_legal_move),
        .done(time_management_done),
        .base_ms(allocated_base_ms),
        .next_depth_ms(allocated_next_depth_ms),
        .hard_ms(allocated_hard_ms)
    );

    assign resp = resp_reg;
    // Completed operations retain their response until the command sequencer consumes it.
    assign resp_valid = rst_n
        && (state == CTRL_DIRECT_DONE || state == CTRL_RESPOND || state == CTRL_FLUSH_RESPOND);
    assign req_ready = rst_n && !startup_active
        && (state == CTRL_IDLE || (req_valid && req.operation == ENGINE_CTRL_KILL && !resp_valid
            && !(state == CTRL_SEARCH_RESULT && resp_reg.end_reason == ENGINE_END_KILLED)));
    // Reset work is infrequent: register the clear pulse rather than routing
    // the controller's wide state decoder into cache-bank read controls.
    always_ff @(posedge clk) begin
        if (!rst_n) tt_clear <= 1'b0;
        else tt_clear <= state == CTRL_NEW_CLEAR_START;
    end
    // Budget comparators have their own register boundary instead of gating
    // every search-state update. A reached budget is observed one clock later.
    always_ff @(posedge clk) begin
        if (!rst_n || state != CTRL_SEARCH_RUN) begin
            search_node_stop_q <= 1'b0;
            search_time_stop_q <= 1'b0;
        end else begin
            search_node_stop_q <= active_req.operation == ENGINE_CTRL_SEARCH_NODES
                && search_nodes >= active_req.node_limit;
            // Timed searches publish only completed passes, including terminal roots.
            search_time_stop_q <= timed_search && elapsed_ms >= search_hard_ms && result_valid;
        end
    end

    // Reserve a stack slot beyond the deepest requested ply.
    function automatic logic [7:0] requested_search_depth(input EngineControllerRequest request);
        if (request.operation == ENGINE_CTRL_SEARCH_DEPTH) begin
            return request.depth_limit;
        end
        return 8'(engine_config::STACK_DEPTH - 1);
    endfunction : requested_search_depth

    // Operation timers depend only on the controller lifecycle state.
    always_comb begin
        timer_rst = (state == CTRL_IDLE);
        timer_run = ((state == CTRL_PERFT_GEN_ISSUE)
            || (state == CTRL_PERFT_GEN_WAIT)
            || (state == CTRL_PERFT_PUSH_WAIT)
            || (state == CTRL_PERFT_REVERSE_ISSUE)
            || (state == CTRL_PERFT_REVERSE_WAIT))
            || (state == CTRL_SEARCH_ITER_START)
            || (state == CTRL_SEARCH_ROOT_INIT)
            || (state == CTRL_SEARCH_RUN);
        time_management_cancel = state != CTRL_SEARCH_TIME_SETUP
            && state != CTRL_SEARCH_TIME_WAIT
            && state != CTRL_SEARCH_RUN;
    end

    assign search_stopping = search_node_stop_q || search_time_stop_q;
    assign initialize_search = state == CTRL_IDLE && req_valid && is_search_operation(req.operation)
        && requested_search_depth(req) < 8'(engine_config::STACK_DEPTH);
    assign accept_kill = req_valid && req_ready && req.operation == ENGINE_CTRL_KILL && state != CTRL_IDLE;
    assign interrupt_search = state == CTRL_SEARCH_RUN && (search_stopping || accept_kill);
    // Keep partial entries available for a Kill, which triggers a new tracker scan.
    assign allow_partial = !timed_search
        || (state == CTRL_SEARCH_RESULT && resp_reg.end_reason == ENGINE_END_KILLED);
    assign perft_push = state == CTRL_PERFT_PUSH_WAIT && board_wait_count == 0
        && !board_update_mover_in_check && int'(primary_ply) + 1 < int'(active_req.depth_limit);
    assign perft_reverse = state == CTRL_PERFT_REVERSE_WAIT && board_wait_count == 0;

    // Coordinate commands, perft traversal and the selected search response.
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state <= CTRL_NEW_CLEAR_START;
            startup_active <= 1'b1;
            active_req <= EngineControllerRequest'('0);
            active_req.operation <= ENGINE_CTRL_NEW_GAME;
            resp_reg <= EngineControllerResponse'('0);
            board_wait_count <= BoardWaitCount'(0);
            active_board <= FullBoard'('0);
            active_board_in_check <= 1'b0;
            active_zobrist_key <= ZobristKey'(0);
            active_pst_eval <= PstEvalPair'('0);
            active_piece_count <= PieceCount'(0);
            repetition_epoch <= '0;
            repetition_init_start <= 1'b0;
            repetition_history_reset <= 1'b0;
            repetition_history_write <= 1'b0;
            repetition_history_key <= '0;
            new_setup_index <= 7'd0;
            search_nodes <= NodeCountType'(0);
            search_max_depth <= SearchDepth'(0);
            search_completed_depth <= SearchDepth'(0);
            search_completed_best_move <= NULL_MOVE;
            search_completed_score <= EvalScore'(0);
            search_base_ms <= SearchTimeBase'(0);
            search_next_depth_ms <= TimeType'(0);
            search_hard_ms <= TimeType'(0);
            time_setup_start <= 1'b0;
            time_adaptive_start <= 1'b0;
            pending_soft_factor <= 4'(SOFT_FACTOR_DEFAULT);
            pending_single_legal_move <= 1'b0;
            best_move_stable_depths <= 8'd0;
            total_root_nodes <= NodeCountType'(0);
            current_best_move_root_nodes <= NodeCountType'(0);
            current_root_move_start_nodes <= NodeCountType'(0);
            tt_age <= TTAge'(0);
        end else begin
            time_setup_start <= 1'b0;
            time_adaptive_start <= 1'b0;
            repetition_init_start <= 1'b0;
            repetition_history_reset <= 1'b0;
            repetition_history_write <= 1'b0;
            // FSM state encodings are mutually exclusive; default retains recovery/idle behavior.
            unique case (state)
                CTRL_IDLE: begin
                    if (req_valid) begin
                        active_req <= req;
                        // Controller operation encodings are disjoint, including grouped search operations.
                        unique case (req.operation)
                            ENGINE_CTRL_BOARD_UPDATE: begin
                                if (req.board_op == BOARD_REVERSE_MOVE_OP) begin
                                    resp_reg <= EngineControllerResponse'('0);
                                    resp_reg.error <= 1'b1;
                                    resp_reg.end_reason <= ENGINE_END_ERROR;
                                    state <= CTRL_DIRECT_DONE;
                                end else begin
                                    state <= CTRL_BOARD_ISSUE;
                                end
                            end

                            ENGINE_CTRL_NEW_GAME: begin
                                repetition_epoch <= repetition_epoch + 1'b1;
                                search_nodes <= NodeCountType'(0);
                                tt_age <= TTAge'(0);
                                state <= CTRL_NEW_CLEAR_START;
                            end

                            ENGINE_CTRL_PERFT: begin
                                if (req.depth_limit >= 8'(engine_config::STACK_DEPTH)) begin
                                    resp_reg <= EngineControllerResponse'('0);
                                    resp_reg.error <= 1'b1;
                                    resp_reg.end_reason <= ENGINE_END_ERROR;
                                    state <= CTRL_RESPOND;
                                end else begin
                                    // Perft borrows the idle first search context and leaves the game board intact.
                                    search_nodes <= (req.depth_limit == 8'd0) ? NodeCountType'(1) : NodeCountType'(0);
                                    if (req.depth_limit == 8'd0) begin
                                        resp_reg <= EngineControllerResponse'('0);
                                        resp_reg.nodes_count <= NodeCountType'(1);
                                        resp_reg.completed_depth <= 8'd0;
                                        resp_reg.end_reason <= ENGINE_END_DEPTH_LIMIT;
                                        state <= CTRL_RESPOND;
                                    end else begin
                                        state <= CTRL_PERFT_GEN_ISSUE;
                                    end
                                end
                            end

                            ENGINE_CTRL_SEARCH_DEPTH,
                            ENGINE_CTRL_SEARCH_FIXED_TIME,
                            ENGINE_CTRL_SEARCH_ON_CLOCK,
                            ENGINE_CTRL_SEARCH_NODES: begin
                                if (requested_search_depth(req) >= 8'(engine_config::STACK_DEPTH)) begin
                                    resp_reg <= EngineControllerResponse'('0);
                                    resp_reg.error <= 1'b1;
                                    resp_reg.end_reason <= ENGINE_END_ERROR;
                                    state <= CTRL_RESPOND;
                                end else begin
                                    search_max_depth <= SearchDepth'(requested_search_depth(req));
                                    search_completed_depth <= SearchDepth'(0);
                                    search_completed_best_move <= NULL_MOVE;
                                    search_completed_score <= EvalScore'(0);
                                    search_nodes <= NodeCountType'(0);
                                    tt_age <= tt_age + TTAge'(1);
                                    pending_soft_factor <= 4'(SOFT_FACTOR_DEFAULT);
                                    pending_single_legal_move <= 1'b0;
                                    best_move_stable_depths <= 8'd0;
                                    total_root_nodes <= NodeCountType'(0);
                                    current_best_move_root_nodes <= NodeCountType'(0);
                                    current_root_move_start_nodes <= NodeCountType'(0);
                                    repetition_epoch <= repetition_epoch + 1'b1;
                                    // Time arithmetic starts from the registered request so the
                                    // command handshake cannot feed the timing-register muxes.
                                    state <= CTRL_SEARCH_TIME_SETUP;
                                end
                            end

                            ENGINE_CTRL_KILL: begin
                                repetition_epoch <= repetition_epoch + 1'b1;
                                resp_reg <= EngineControllerResponse'('0);
                                resp_reg.end_reason <= ENGINE_END_KILLED;
                                state <= CTRL_FLUSH_RESPOND;
                            end

                            default: begin
                                resp_reg <= EngineControllerResponse'('0);
                                resp_reg.error <= 1'b1;
                                resp_reg.end_reason <= ENGINE_END_ERROR;
                                state <= CTRL_RESPOND;
                            end
                        endcase
                    end
                end

                CTRL_BOARD_ISSUE: begin
                    board_wait_count <= BoardWaitCount'(BOARD_UPDATE_PIPELINE_STAGE_CNT - 1);
                    state <= CTRL_BOARD_WAIT;
                end

                CTRL_BOARD_WAIT: begin
                    if (board_wait_count == BoardWaitCount'(0)) begin
                        active_board <= board_update_out;
                        active_board_in_check <= board_update_side_in_check;
                        active_zobrist_key <= board_update_zobrist_out;
                        active_pst_eval <= board_update_pst_out;
                        active_piece_count <= board_update_piece_count_out;
                        // Setup advances only after the shared pipeline result is committed.
                        if (active_req.operation == ENGINE_CTRL_NEW_GAME) begin
                            if (new_setup_index == 7'd67) begin
                                repetition_history_reset <= 1'b1;
                                repetition_history_key <= board_update_zobrist_out;
                                resp_reg <= EngineControllerResponse'('0);
                                // Power-up uses the normal serial setup without a response.
                                state <= startup_active ? CTRL_IDLE : CTRL_DIRECT_DONE;
                                startup_active <= 1'b0;
                            end else begin
                                new_setup_index <= new_setup_index + 7'd1;
                                state <= CTRL_BOARD_ISSUE;
                            end
                        end else begin
                            if (active_req.board_op == BOARD_COMMIT_MOVE_OP) begin
                                if (committed_move_is_irreversible(active_board, board_update_out, active_req.move)) begin
                                    repetition_history_reset <= 1'b1;
                                    repetition_history_key <= board_update_zobrist_out;
                                end else begin
                                    repetition_history_write <= 1'b1;
                                    repetition_history_key <= board_update_zobrist_out;
                                end
                            end else if (is_setup_op(active_req.board_op)) begin
                                repetition_history_reset <= 1'b1;
                                repetition_history_key <= board_update_zobrist_out;
                            end
                            resp_reg <= EngineControllerResponse'('0);
                            state <= CTRL_DIRECT_DONE;
                        end
                    end else begin
                        board_wait_count <= board_wait_count - BoardWaitCount'(1);
                    end
                end

                CTRL_DIRECT_DONE: begin
                    if (resp_ready) state <= CTRL_IDLE;
                end

                CTRL_NEW_CLEAR_START: begin
                    state <= CTRL_NEW_CLEAR_WAIT;
                end

                CTRL_NEW_CLEAR_WAIT: begin
                    if (!tt_clear_busy && !move_init_busy) begin
                        new_setup_index <= 7'd0;
                        state <= CTRL_BOARD_ISSUE;
                    end
                end

                CTRL_PERFT_GEN_ISSUE: begin
                    if (perft_moves_done) begin
                        if (primary_ply == PlyIndex'(0)) begin
                            resp_reg <= EngineControllerResponse'('0);
                            resp_reg.nodes_count <= search_nodes;
                            resp_reg.completed_depth <= active_req.depth_limit;
                            resp_reg.end_reason <= ENGINE_END_DEPTH_LIMIT;
                            state <= CTRL_RESPOND;
                        end else begin
                            state <= CTRL_PERFT_REVERSE_ISSUE;
                        end
                    end else if (perft_move_request_accepted) begin
                        state <= CTRL_PERFT_GEN_WAIT;
                    end
                end

                // The scheduler issues a found move directly to the board pipeline.
                CTRL_PERFT_GEN_WAIT: if (perft_move_response_valid) begin
                    if (perft_move_found) begin
                        board_wait_count <= BoardWaitCount'(BOARD_UPDATE_PIPELINE_STAGE_CNT - 1);
                        state <= CTRL_PERFT_PUSH_WAIT;
                    end else begin
                        state <= CTRL_PERFT_GEN_ISSUE;
                    end
                end

                CTRL_PERFT_PUSH_WAIT: begin
                    if (board_wait_count == BoardWaitCount'(0)) begin
                        if (board_update_mover_in_check) begin
                            state <= CTRL_PERFT_GEN_ISSUE;
                        end else if (int'(primary_ply) + 1 >= int'(active_req.depth_limit)) begin
                            search_nodes <= search_nodes + NodeCountType'(1);
                            state <= CTRL_PERFT_GEN_ISSUE;
                        end else begin
                            state <= CTRL_PERFT_GEN_ISSUE;
                        end
                    end else begin
                        board_wait_count <= board_wait_count - BoardWaitCount'(1);
                    end
                end

                CTRL_PERFT_REVERSE_ISSUE: begin
                    board_wait_count <= BoardWaitCount'(BOARD_UPDATE_PIPELINE_STAGE_CNT - 1);
                    state <= CTRL_PERFT_REVERSE_WAIT;
                end

                CTRL_PERFT_REVERSE_WAIT: begin
                    if (board_wait_count == BoardWaitCount'(0)) begin
                        state <= CTRL_PERFT_GEN_ISSUE;
                    end else begin
                        board_wait_count <= board_wait_count - BoardWaitCount'(1);
                    end
                end

                // Time policy arithmetic is owned by the dedicated control-plane module.
                CTRL_SEARCH_TIME_SETUP: begin
                    time_setup_start <= 1'b1;
                    state <= CTRL_SEARCH_TIME_WAIT;
                end

                CTRL_SEARCH_TIME_WAIT: begin
                    if (time_management_done) begin
                        search_base_ms <= allocated_base_ms;
                        search_next_depth_ms <= allocated_next_depth_ms;
                        search_hard_ms <= allocated_hard_ms;
                        repetition_init_start <= 1'b1;
                        state <= CTRL_REPETITION_INIT;
                    end
                end

                CTRL_REPETITION_INIT: begin
                    // Wait until the checker consumes start, since done may
                    // still reflect an earlier search. Only descendants probe.
                    if (repetition_init_done && !repetition_init_start)
                        state <= CTRL_SEARCH_ROOT_INIT;
                end

                CTRL_SEARCH_ROOT_INIT: if (root_setup_complete) state <= CTRL_SEARCH_ITER_START;
                CTRL_SEARCH_ITER_START: begin
                    total_root_nodes <= '0;
                    current_best_move_root_nodes <= '0;
                    current_root_move_start_nodes <= '0;
                    state <= CTRL_SEARCH_RUN;
                end

                // Keep the primary PV and timing inputs available without waiting for a scan.
                CTRL_SEARCH_RUN: begin
                    time_adaptive_start <= iteration.start_timer;
                    if (iteration.timer_done) search_next_depth_ms <= allocated_next_depth_ms;
                    if (iteration.tid == 0) begin
                        if (iteration.publish) begin
                            search_completed_depth <= completed_entry.depth;
                            search_completed_best_move <= completed_entry.best_move;
                            search_completed_score <= completed_entry.score;
                            best_move_stable_depths <= next_stable_depths;
                            pending_soft_factor <= adaptive_soft_factor(completed_entry.best_move,
                                completed_entry.score, next_stable_depths, total_root_nodes,
                                current_best_move_root_nodes);
                            pending_single_legal_move <= primary_single_legal_move;
                        end
                        if (iteration.restart) begin
                            total_root_nodes <= '0;
                            current_best_move_root_nodes <= '0;
                            current_root_move_start_nodes <= '0;
                        end
                        if (iteration.finish || iteration.timeout) begin
                            resp_reg <= '0;
                            resp_reg.nodes_count <= search_nodes;
                            resp_reg.end_reason <= iteration.finish ? ENGINE_END_DEPTH_LIMIT : ENGINE_END_TIME_LIMIT;
                            state <= CTRL_SEARCH_RESULT;
                        end
                    end

                    if (board_complete && board_result.action == BOARD_ENTER) begin
                        if (!interrupt_search) search_nodes <= search_nodes + NodeCountType'(1);
                        if (board_result.tid == 0) begin
                            total_root_nodes <= total_root_nodes + NodeCountType'(1);
                            if (board_result.ply == 0 && !primary_pvs_research)
                                current_root_move_start_nodes <= total_root_nodes;
                        end
                    end
                    if (primary_root_improved)
                        current_best_move_root_nodes <= total_root_nodes - current_root_move_start_nodes;
                    if (search_stopping) begin
                        resp_reg <= '0;
                        resp_reg.nodes_count <= search_nodes;
                        resp_reg.end_reason <= search_node_stop_q ? ENGINE_END_NODE_LIMIT : ENGINE_END_TIME_LIMIT;
                        state <= CTRL_SEARCH_RESULT;
                    end
                end

                // Only the result scan survives cancellation. It may have no candidate.
                CTRL_SEARCH_RESULT: if (!result_busy) begin
                    if (is_search_operation(active_req.operation) && result_valid) begin
                        resp_reg.best_move <= result.best_move;
                        resp_reg.ponder_move <= result.ponder_move;
                        resp_reg.score <= result.score;
                        resp_reg.completed_depth <= 8'(result.depth);
                    end
                    state <= CTRL_FLUSH_RESPOND;
                end

                CTRL_RESPOND: begin
                    if (resp_ready) state <= CTRL_IDLE;
                end

                CTRL_FLUSH_RESPOND: begin
                    if (resp_ready) state <= CTRL_IDLE;
                end

                default: begin
                    resp_reg <= EngineControllerResponse'('0);
                    resp_reg.error <= 1'b1;
                    resp_reg.end_reason <= ENGINE_END_ERROR;
                    state <= CTRL_RESPOND;
                end
            endcase
            if (accept_kill) begin
                repetition_epoch <= repetition_epoch + 1'b1;
                resp_reg <= '0;
                resp_reg.end_reason <= ENGINE_END_KILLED;
                if (is_search_operation(active_req.operation)) resp_reg.nodes_count <= search_nodes;
                state <= CTRL_SEARCH_RESULT;
            end
        end
    end

endmodule : search_master_fsm
