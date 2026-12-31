// One live context. Shared completions are qualified once for both register banks.
import chess_defs::*;
import chess_helpers::*;
import engine_types::*;
import engine_defs::*;
import search_defs::*;
import search_helpers::*;
import search_config::*;
import thread_defs::*;
import move_generation_defs::*;

module search_thread #(
    parameter int THREAD_ID = 0
) (
    input logic clk,
    input logic core_rst_n,
    input SearchControllerState state,
    input logic search_running,
    input logic initialize_search,
    input logic req_valid,
    input EngineControllerRequest req,

    // Root and iteration control
    input ThreadPosition root,
    input logic root_in_check,
    input Move completed_best_move,
    input IterationResult iteration,
    output ThreadWindow window,

    // Local requests and accepted work
    output ThreadActions actions,
    input ThreadAccepts accepts,
    input ThreadIssue issue,
    input logic node_ready,
    input logic update_accepted,
    input logic history_accepted,
    output HistoryUpdate history,

    // Tagged completions broadcast to every thread
    input BoardPipelineResult board,
    input MoveValidationResult validation,
    input MoveGenerationResult noisy,
    input MoveGenerationResult quiet,
    input MoveHead move_head,
    input logic storage_busy,
    input TTProbeResult probe,
    input RepetitionResult repetition,
    input logic [REPETITION_EPOCH_BITS-1:0] repetition_epoch,
    input NnueUpdateResult update,
    input EvaluationResult evaluation,
    input TerminalResult terminal,

    output ThreadSearchState ctrl,
    output ThreadWorkingData data
);
    localparam ThreadID ID = ThreadID'(THREAD_ID);

    ThreadEvents events;
    ThreadSearchState next_state;
    SearchStackEntry root_entry;
    logic child_ready, child_draw, qsearch;

    // The master initializes all threads together. Retries select one owner.
    assign events.clear = !core_rst_n || initialize_search || (state == CTRL_IDLE && req_valid
        && (req.operation == ENGINE_CTRL_NEW_GAME || req.operation == ENGINE_CTRL_KILL));
    assign events.running = search_running;
    assign events.finish = state == CTRL_SEARCH_RESULT;
    assign events.root_start = state == CTRL_SEARCH_ITER_START;
    assign events.restart = iteration.restart && iteration.tid == ID;
    assign events.node_request = actions.init_node;
    assign events.node_ready = node_ready;
    assign events.update_accepted = update_accepted;
    assign events.history_accepted = history_accepted;

    // Match responses by thread, plus ply or epoch for overlapping operations.
    assign events.board = board.valid && board.policy.tid == ID;
    assign events.direct = validation.valid && validation.tid == ID && validation.ply == ctrl.ply;
    assign events.generation_done = (noisy.valid && noisy.tid == ID && noisy.ply == ctrl.generation_ply)
        || (quiet.valid && quiet.tid == ID && quiet.ply == ctrl.generation_ply);
    assign events.moves_exhausted = actions.pop
        && (move_head.status == MOVE_NEED_QUIET || move_head.status == MOVE_EXHAUSTED);
    assign events.tt = probe.valid && probe.response.thread_id == ID
        && ctrl.state == SEARCH_STATE_TT_WAIT;
    assign events.repetition = repetition.valid && repetition.tid == ID
        && repetition.epoch == repetition_epoch && ctrl.repetition_pending;
    assign events.update = update.valid && update.tid == ID;
    assign events.eval = evaluation.valid && evaluation.tid == ID;
    assign events.terminal = terminal.valid && terminal.tid == ID;

    // Construct one root entry before splitting its control and working fields.
    always_comb begin
        root_entry = empty_search_stack_entry();
        root_entry.remaining_depth = events.restart ? iteration.depth : window.target_depth;
        root_entry.alpha = events.restart ? iteration.alpha : window.root_alpha;
        root_entry.initial_alpha = root_entry.alpha;
        root_entry.beta = events.restart ? iteration.beta : window.root_beta;
        root_entry.unit_window = events.restart && iteration.unit_window;
        root_entry.zero_window_node = root_entry.unit_window;
        root_entry.stand_pat_done = root_in_check;
        root_entry.node_in_check = root_in_check;
    end

    // Dispatch sees only registered control and the completed root hint.
    search_thread_actions #(.THREAD_ID(THREAD_ID)) decode (
        .search_running, .ctrl, .storage_busy, .completed_best_move, .actions
    );

    search_thread_next_state #(.THREAD_ID(THREAD_ID)) transitions (
        .ctrl, .events, .accepts, .issue, .iteration,
        .root_node(node_control(root_entry)), .root_halfmove_clock(root.board.halfmove_clock),
        .plan(data.nnue_plan), .fold(data.saved_return), .retained_tt(data.tt_response),
        .board, .validation, .repetition, .evaluation,
        .next_state, .child_ready, .child_draw, .qsearch
    );

    // Commit traversal control and keep iteration bounds stable between retries.
    always @(posedge clk) begin
        ctrl <= next_state;
        if (events.clear) begin
            window.target_depth <= initialize_search && !(req.operation == ENGINE_CTRL_SEARCH_DEPTH
                && req.depth_limit == 0) ? SearchDepth'(1) : '0;
            window.root_alpha <= -MAX_EVAL_SCORE;
            window.root_beta <= MAX_EVAL_SCORE;
            window.aspiration_delta <= AspirationDelta'(ASPIRATION_STARTING_DELTA + THREAD_ID % 8);
            window.aspiration_active <= 1'b0;
        end else if (events.restart) begin
            window.target_depth <= iteration.depth;
            window.root_alpha <= iteration.alpha;
            window.root_beta <= iteration.beta;
            window.aspiration_delta <= iteration.delta;
            window.aspiration_active <= 1'b1;
        end
    end

    // Wide data and history update independently of the traversal FSM.
    search_thread_writeback writeback (
        .clk, .core_rst_n, .ctrl, .events, .accepts, .issue, .root, .root_data(node_data(root_entry)),
        .board, .validation, .move_head, .probe, .repetition, .evaluation, .terminal,
        .child_ready, .child_draw, .qsearch, .data, .history
    );

`ifndef SYNTHESIS
    // Verify cached control facts and exclusive generation ownership.
    always_ff @(posedge clk) begin
        if (core_rst_n && search_running) begin
            assert (ctrl.node.unit_window == (data.node.beta == score_successor(data.node.alpha)));
            if (ctrl.state == SEARCH_STATE_READY && qsearch && ctrl.node.in_check)
                assert (ctrl.node.stand_pat_done);
            if (noisy.valid && noisy.tid == ID && quiet.valid) assert (quiet.tid != ID);
            if (events.update) assert (ctrl.nnue_plan_pending && ctrl.nnue_plan_inflight);
            if (accepts.fold && !ctrl.return_was_null)
                assert (data.saved_return.quiet == is_quiet_move(
                    full_board(data.board, ctrl.halfmove_clock), data.return_move));
        end
    end
`endif
endmodule : search_thread
