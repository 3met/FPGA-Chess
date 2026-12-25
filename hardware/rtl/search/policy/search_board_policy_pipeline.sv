// One policy lane shares the board pipeline tags and fixed latency.
import chess_defs::*;
import chess_helpers::*;
import board_update_pipeline_defs::*;
import engine_defs::*;
import search_defs::*;
import move_generator_defs::*;
import nnue_defs::*;
import tt_defs::*;
import search_policy_defs::*;

module search_board_policy_pipeline #(
    parameter int SEARCH_THREAD_COUNT = THREAD_COUNT,
    parameter int SEARCH_STACK_DEPTH = MAX_PLY_COUNT,
    parameter int unsigned LMR_A_Q8 = 192,
    parameter int unsigned LMR_B_Q8 = 614,
    parameter int LMR_MINIMUM_DEPTH = 3,
    parameter int LMR_MINIMUM_MOVE_NUMBER = 3,
    parameter int NULL_MINIMUM_DEPTH = 3,
    parameter int NULL_DEEP_DEPTH_THRESHOLD = 7,
    parameter int NULL_SHALLOW_REDUCTION = 2,
    parameter int NULL_DEEP_REDUCTION = 3,
    parameter int FUTILITY_BASE_MARGIN = 192,
    parameter int FUTILITY_MARGIN_PER_DEPTH = 192,
    parameter int FUTILITY_MAXIMUM_DEPTH = 3,
    parameter int QDELTA_MARGIN = 384
) (
    input SearchControllerState state,
    input logic search_tt_validation_pending[0:SEARCH_THREAD_COUNT-1],
    input ThreadID search_board_tag_pipe[0:SEARCH_BOARD_TAG_PIPE_LEN-1],
    input BoardOp search_board_op_tag_pipe[0:SEARCH_BOARD_TAG_PIPE_LEN-1],
    input PlyIndex search_board_ply_tag_pipe[0:SEARCH_BOARD_TAG_PIPE_LEN-1],
    input logic search_board_tag_valid_pipe[0:SEARCH_BOARD_TAG_PIPE_LEN-1],
    input Move search_pending_move[0:SEARCH_THREAD_COUNT-1],
    input MoveBucketIndex search_pending_move_bucket[0:SEARCH_THREAD_COUNT-1],
    input FullBoard search_board[0:SEARCH_THREAD_COUNT-1],
    input logic search_board_in_check[0:SEARCH_THREAD_COUNT-1],
    input SearchStackEntry search_stack_top[0:SEARCH_THREAD_COUNT-1],
    input PlyIndex search_ply[0:SEARCH_THREAD_COUNT-1],
    input EvalScore search_return_score[0:SEARCH_THREAD_COUNT-1],
    input logic search_pvs_research[0:SEARCH_THREAD_COUNT-1],
    input FullBoard board_update_out,
    input logic board_update_mover_in_check,
    input logic board_update_side_in_check,
    input NnueSlot nnue_cached_reverses[SEARCH_THREAD_COUNT],
    input logic perft_reverse,
    input logic core_rst_n,
    input SearchStackEntry stack_parent,
    input logic board_complete,
    input logic clk,
    output logic parent_futility_eligible_q,
    output logic parent_futility_prunes_q,
    output logic parent_qdelta_prunes_q,
    output BoardPolicyResult board_result,
    output ReturnPolicy return_decision
);

    localparam int SEARCH_DEPTH_BITS = (SEARCH_STACK_DEPTH <= 2) ? 1 : $clog2(SEARCH_STACK_DEPTH);
    localparam int LMR_LN2_Q8 = 177;
    localparam int LMR_MAX_REMAINING_DEPTH = SEARCH_STACK_DEPTH - 1;
    // Only floor-log2 buckets reachable by a legal configured search depth exist.
    localparam int LMR_DEPTH_BUCKETS = (LMR_MAX_REMAINING_DEPTH <= 1)
        ? 1 : $clog2(LMR_MAX_REMAINING_DEPTH + 1);
    // Even depth-zero requests select a root move; only descendants enter quiescence.
    function automatic logic search_in_qsearch(input ThreadID thread);
        return search_ply[thread] != PlyIndex'(0)
            && search_stack_top[thread].remaining_depth == SearchDepth'(0);
    endfunction : search_in_qsearch

    // Constant-folded Q8 approximation used to populate the small LMR ROM.
    function automatic logic [7:0] lmr_table_value_for_params(
        input longint unsigned a_q8,
        input longint unsigned b_q8,
        input int depth_bucket,
        input int move_bucket
    );
        automatic longint unsigned numerator;
        automatic longint unsigned reduction_q8;
        automatic longint unsigned rounded;
        numerator = longint'(LMR_LN2_Q8) * longint'(LMR_LN2_Q8)
            * longint'(depth_bucket) * longint'(move_bucket);
        // Round the complete rational expression once, rather than rounding
        // the logarithmic term separately before adding A.
        if (b_q8 == 0) return 8'd0;
        reduction_q8 = a_q8 * b_q8 + numerator;
        rounded = (reduction_q8 + (longint'(128) * b_q8)) / (longint'(256) * b_q8);
        return rounded > 255 ? 8'hff : 8'(rounded);
    endfunction : lmr_table_value_for_params

    function automatic logic [7:0] lmr_table_value(input int depth_bucket, input int move_bucket);
        return lmr_table_value_for_params(LMR_A_Q8, LMR_B_Q8, depth_bucket, move_bucket);
    endfunction : lmr_table_value

    function automatic logic [2:0] floor_log2_8(input logic [7:0] value);
        for (int bit_index = 7; bit_index >= 0; bit_index--)
            if (value[bit_index]) return 3'(bit_index);
        return 3'd0;
    endfunction : floor_log2_8

    function automatic logic [7:0] max_raw_lmr_table_value();
        automatic logic [7:0] maximum;
        maximum = 8'd0;
        for (int depth_bucket = 0; depth_bucket < LMR_DEPTH_BUCKETS; depth_bucket++)
            for (int move_bucket = 0; move_bucket < 8; move_bucket++)
                if (lmr_table_value(depth_bucket, move_bucket) > maximum)
                    maximum = lmr_table_value(depth_bucket, move_bucket);
        return maximum;
    endfunction : max_raw_lmr_table_value

    localparam logic [7:0] LMR_TABLE_MAX_VALUE = max_raw_lmr_table_value();
    localparam int LMR_TABLE_VALUE_BITS = (LMR_TABLE_MAX_VALUE <= 1)
        ? 1 : $clog2(LMR_TABLE_MAX_VALUE + 1);
    // A case lookup gives every simulator and synthesis tool the same
    // constant-folded table without runtime logarithms, multiplication, or
    // division. Depth buckets above five are unreachable with MAX_PLY_COUNT=64.
    function automatic SearchDepth lmr_reduction(
        input logic [2:0] depth_bucket,
        input logic [2:0] move_bucket
    );
        // Reduction-table addresses are distinct; default retains zero reduction.
        unique case ({depth_bucket, move_bucket})
            6'o00: return SearchDepth'(lmr_table_value(0, 0));
            6'o01: return SearchDepth'(lmr_table_value(0, 1));
            6'o02: return SearchDepth'(lmr_table_value(0, 2));
            6'o03: return SearchDepth'(lmr_table_value(0, 3));
            6'o04: return SearchDepth'(lmr_table_value(0, 4));
            6'o05: return SearchDepth'(lmr_table_value(0, 5));
            6'o06: return SearchDepth'(lmr_table_value(0, 6));
            6'o07: return SearchDepth'(lmr_table_value(0, 7));
            6'o10: return SearchDepth'(lmr_table_value(1, 0));
            6'o11: return SearchDepth'(lmr_table_value(1, 1));
            6'o12: return SearchDepth'(lmr_table_value(1, 2));
            6'o13: return SearchDepth'(lmr_table_value(1, 3));
            6'o14: return SearchDepth'(lmr_table_value(1, 4));
            6'o15: return SearchDepth'(lmr_table_value(1, 5));
            6'o16: return SearchDepth'(lmr_table_value(1, 6));
            6'o17: return SearchDepth'(lmr_table_value(1, 7));
            6'o20: return SearchDepth'(lmr_table_value(2, 0));
            6'o21: return SearchDepth'(lmr_table_value(2, 1));
            6'o22: return SearchDepth'(lmr_table_value(2, 2));
            6'o23: return SearchDepth'(lmr_table_value(2, 3));
            6'o24: return SearchDepth'(lmr_table_value(2, 4));
            6'o25: return SearchDepth'(lmr_table_value(2, 5));
            6'o26: return SearchDepth'(lmr_table_value(2, 6));
            6'o27: return SearchDepth'(lmr_table_value(2, 7));
            6'o30: return SearchDepth'(lmr_table_value(3, 0));
            6'o31: return SearchDepth'(lmr_table_value(3, 1));
            6'o32: return SearchDepth'(lmr_table_value(3, 2));
            6'o33: return SearchDepth'(lmr_table_value(3, 3));
            6'o34: return SearchDepth'(lmr_table_value(3, 4));
            6'o35: return SearchDepth'(lmr_table_value(3, 5));
            6'o36: return SearchDepth'(lmr_table_value(3, 6));
            6'o37: return SearchDepth'(lmr_table_value(3, 7));
            6'o40: return SearchDepth'(lmr_table_value(4, 0));
            6'o41: return SearchDepth'(lmr_table_value(4, 1));
            6'o42: return SearchDepth'(lmr_table_value(4, 2));
            6'o43: return SearchDepth'(lmr_table_value(4, 3));
            6'o44: return SearchDepth'(lmr_table_value(4, 4));
            6'o45: return SearchDepth'(lmr_table_value(4, 5));
            6'o46: return SearchDepth'(lmr_table_value(4, 6));
            6'o47: return SearchDepth'(lmr_table_value(4, 7));
            6'o50: return SearchDepth'(lmr_table_value(5, 0));
            6'o51: return SearchDepth'(lmr_table_value(5, 1));
            6'o52: return SearchDepth'(lmr_table_value(5, 2));
            6'o53: return SearchDepth'(lmr_table_value(5, 3));
            6'o54: return SearchDepth'(lmr_table_value(5, 4));
            6'o55: return SearchDepth'(lmr_table_value(5, 5));
            6'o56: return SearchDepth'(lmr_table_value(5, 6));
            6'o57: return SearchDepth'(lmr_table_value(5, 7));
            default: return SearchDepth'(0);
        endcase
    endfunction : lmr_reduction
    generate
        if (LMR_B_Q8 == 0) begin : gen_invalid_lmr_denominator
            initial $fatal(1, "LMR_B_Q8 must be nonzero");
        end
        if (LMR_TABLE_VALUE_BITS > SEARCH_DEPTH_BITS) begin : gen_oversized_lmr_table_value
            initial $fatal(1, "LMR table value does not fit SearchDepth");
        end
    endgenerate

    // Protect high-confidence moves without amplifying weak negative history.
    function automatic SearchDepth lmr_bucket_reduction(
        input SearchDepth base_reduction,
        input SearchDepth depth,
        input MoveBucketIndex bucket
    );
        automatic logic [SEARCH_DEPTH_BITS:0] adjusted = {1'b0, base_reduction};
        // Bucket groups are disjoint; default retains the unadjusted reduction.
        unique case (bucket)
            GOOD_NOISY_HIGH_BUCKET, GOOD_NOISY_LOW_BUCKET, QUIET_HIGHEST_BUCKET:
                if (adjusted != 0) adjusted = adjusted - 1'b1;
            default: begin end
        endcase
        if (depth == SearchDepth'(0)) return SearchDepth'(0);
        if (adjusted >= {1'b0, depth}) return depth - SearchDepth'(1);
        return SearchDepth'(adjusted);
    endfunction : lmr_bucket_reduction

    function automatic SearchDepth lmr_child_depth(
        input ThreadID thread,
        input MoveBucketIndex bucket
    );
        automatic SearchDepth depth;
        automatic logic [7:0] move_index;
        automatic SearchDepth reduction;
        automatic logic [2:0] depth_bucket;
        depth = search_stack_top[thread].remaining_depth;
        move_index = search_stack_top[thread].legal_move_count == 8'hff
            ? 8'hff : search_stack_top[thread].legal_move_count + 8'd1;
        depth_bucket = floor_log2_8(depth);
        reduction = lmr_reduction(depth_bucket, floor_log2_8(move_index));
        reduction = lmr_bucket_reduction(reduction, depth, bucket);
        return depth - SearchDepth'(1) - reduction;
    endfunction : lmr_child_depth

    // Bucket confidence changes reduction size, not main-search eligibility.
    function automatic logic lmr_eligible(
        input PlyIndex ply,
        input SearchDepth remaining_depth,
        input logic [7:0] legal_move_count,
        input logic is_research
    );
        return ply != PlyIndex'(0) && remaining_depth >= SearchDepth'(LMR_MINIMUM_DEPTH)
            && legal_move_count >= 8'(LMR_MINIMUM_MOVE_NUMBER - 1) && !is_research;
    endfunction : lmr_eligible

    // Ordinary-node futility uses the depth that the move would actually
    // receive after LMR, rather than the parent's raw remaining depth.
    function automatic logic futility_move_eligible(
        input PlyIndex ply,
        input SearchDepth predicted_depth,
        input logic in_check,
        input logic gives_check,
        input logic quiet,
        input logic promotion,
        input logic direct_move,
        input logic has_searched_move,
        input logic is_research
    );
        return ply != PlyIndex'(0)
            && int'(predicted_depth) <= FUTILITY_MAXIMUM_DEPTH
            && !in_check
            && !gives_check
            && quiet
            && !promotion
            && !direct_move
            && has_searched_move
            && !is_research;
    endfunction : futility_move_eligible

    // Widen both scores before adding the configured depth-scaled margin.
    function automatic logic futility_prunes(
        input EvalScore static_eval,
        input EvalScore alpha,
        input SearchDepth predicted_depth
    );
        automatic logic signed [31:0] static_eval_wide =
            $signed({{(32-$bits(EvalScore)){static_eval[$bits(EvalScore)-1]}}, static_eval});
        automatic logic signed [31:0] alpha_wide =
            $signed({{(32-$bits(EvalScore)){alpha[$bits(EvalScore)-1]}}, alpha});
        automatic logic signed [31:0] margin = FUTILITY_BASE_MARGIN
            + FUTILITY_MARGIN_PER_DEPTH * int'(predicted_depth);
        return static_eval_wide + margin <= alpha_wide;
    endfunction : futility_prunes

    // Prune a non-checking qsearch capture whose optimistic material gain
    // cannot raise alpha. Callers separately restrict this to qsearch nodes.
    function automatic logic qdelta_prunes(
        input EvalScore static_eval,
        input EvalScore alpha,
        input PieceType victim,
        input logic in_check,
        input logic gives_check,
        input logic promotion,
        input logic capture,
        input logic immediate_recapture
    );
        automatic logic signed [31:0] static_eval_wide =
            $signed({{(32-$bits(EvalScore)){static_eval[$bits(EvalScore)-1]}}, static_eval});
        automatic logic signed [31:0] alpha_wide =
            $signed({{(32-$bits(EvalScore)){alpha[$bits(EvalScore)-1]}}, alpha});
        automatic logic signed [31:0] victim_value = PIECE_VALS_128[victim];
        return !in_check
            && !gives_check
            && !promotion
            && capture
            && !immediate_recapture
            && static_eval_wide + victim_value + QDELTA_MARGIN <= alpha_wide;
    endfunction : qdelta_prunes

    // Decode capture, promotion, en-passant, and recapture properties from the
    // unchanged parent board after the speculative move has proved legal.
    function automatic logic qdelta_move_prunes(
        input FullBoard board,
        input Move previous_move,
        input Move move,
        input EvalScore static_eval,
        input EvalScore alpha,
        input logic in_check,
        input logic gives_check
    );
        automatic Tile mover = board.tiles[move.from_pos];
        automatic Tile destination = board.tiles[move.to_pos];
        automatic logic en_passant_capture = mover.piece_type == PAWN
            && move.from_pos[2:0] != move.to_pos[2:0]
            && destination.piece_type == NULL_PIECE;
        automatic logic promotion = mover.piece_type == PAWN
            && (move.to_pos[5:3] == BoardRank'(0)
                || move.to_pos[5:3] == BoardRank'(7));
        automatic PieceType victim = en_passant_capture
            ? PAWN : destination.piece_type;
        return qdelta_prunes(
            static_eval,
            alpha,
            victim,
            in_check,
            gives_check,
            promotion,
            destination.piece_type != NULL_PIECE || en_passant_capture,
            !is_null_move(previous_move) && move.to_pos == previous_move.to_pos
        );
    endfunction : qdelta_move_prunes

    // Two/three-ply adaptive reduction uses only a depth comparator and mux.
    function automatic SearchDepth null_child_depth(input ThreadID thread);
        automatic SearchDepth depth = search_stack_top[thread].remaining_depth;
        automatic SearchDepth reduction = depth < SearchDepth'(NULL_DEEP_DEPTH_THRESHOLD)
            ? SearchDepth'(NULL_SHALLOW_REDUCTION) : SearchDepth'(NULL_DEEP_REDUCTION);
        return depth < SearchDepth'(NULL_MINIMUM_DEPTH)
            ? SearchDepth'(0)
            : depth - SearchDepth'(1) - reduction;
    endfunction : null_child_depth

    // The first tag register isolates selection from the LMR lookup. A bypass
    // has written its bucket into the owner by the time we read that context.
    SearchDepth depth_d, depth_q;
    always_comb begin
        automatic ThreadID tid = search_board_tag_pipe[0];
        automatic SearchStackEntry parent = search_stack_top[tid];
        depth_d = parent.remaining_depth == 0 ? '0 : parent.remaining_depth - SearchDepth'(1);
        if (search_board_op_tag_pipe[0] == BOARD_PUSH_NULL_OP)
            depth_d = null_child_depth(tid);
        else if (lmr_eligible(search_ply[tid], parent.remaining_depth,
                    parent.legal_move_count, search_pvs_research[tid]))
            depth_d = lmr_child_depth(tid, search_pending_move_bucket[tid]);
    end

    // Align the single synchronous RAM output and decision operands with
    // the same three-stage board transaction, including back-to-back reversals.
    SearchStackEntry parent_q, restored;
    EvalScore child_alpha, child_beta;
    logic scout, unit_window;
    SearchDepth child_depth;
    always_ff @(posedge clk) begin
        automatic ThreadID tid = search_board_tag_pipe[1];
        automatic SearchStackEntry parent = search_stack_top[tid];
        automatic logic is_null = search_board_op_tag_pipe[1] == BOARD_PUSH_NULL_OP;
        automatic logic narrow = !search_pvs_research[tid] && parent.has_legal && !search_in_qsearch(tid);
        depth_q <= depth_d;
        child_depth <= depth_q;
        scout <= is_null || narrow;
        unit_window <= is_null || narrow || parent.unit_window;
        child_alpha <= narrow && !is_null ? -score_successor(parent.alpha) : -parent.beta;
        child_beta <= is_null ? score_successor(-parent.beta) : -parent.alpha;
        parent_q <= stack_parent;
        restored <= parent_q;
    end

    // Classify the unchanged parent one stage before the board result arrives.
    // Only the child's check flag remains to be applied at commitment, keeping
    // move decoding and margin arithmetic off the child-state write path.
    // Accepted board tags still need classification while cancellation drains.
    always_ff @(posedge clk) begin
        if (!core_rst_n) begin
            parent_futility_eligible_q <= 1'b0;
            parent_futility_prunes_q <= 1'b0;
            parent_qdelta_prunes_q <= 1'b0;
        end else if ((state == CTRL_SEARCH_RUN || state == CTRL_SEARCH_DRAIN)
                && search_board_tag_valid_pipe[SEARCH_BOARD_TAG_PIPE_LEN - 2]) begin
            automatic ThreadID thread_id =
                search_board_tag_pipe[SEARCH_BOARD_TAG_PIPE_LEN - 2];
            parent_futility_eligible_q <= futility_move_eligible(
                search_ply[thread_id], depth_q,
                search_board_in_check[thread_id], 1'b0,
                is_quiet_move(search_board[thread_id], search_pending_move[thread_id]),
                is_promotion_move(search_board[thread_id], search_pending_move[thread_id]),
                search_stack_top[thread_id].has_tt_move
                    && search_pending_move[thread_id] == search_stack_top[thread_id].tt_move,
                search_stack_top[thread_id].has_legal, search_pvs_research[thread_id]);
            parent_futility_prunes_q <= futility_prunes(
                search_stack_top[thread_id].static_eval,
                search_stack_top[thread_id].alpha, depth_q);
            parent_qdelta_prunes_q <= search_in_qsearch(thread_id) && qdelta_move_prunes(
                search_board[thread_id], search_stack_top[thread_id].move,
                search_pending_move[thread_id], search_stack_top[thread_id].static_eval,
                search_stack_top[thread_id].alpha, search_board_in_check[thread_id], 1'b0);
        end
    end

    // Form one reversible feature transaction from the frozen parent.
    function automatic SearchNnuePlan child_plan(input FullBoard board, input Move candidate,
            input PlyIndex child_ply);
        SearchNnuePlan plan;
        automatic Tile delta_mover =
            board.tiles[
                candidate.from_pos];
        automatic Tile delta_capture =
            board.tiles[
                candidate.to_pos];
        automatic Tile delta_placed = delta_mover;
        automatic Position delta_capture_pos =
            candidate.to_pos;
        automatic logic delta_capture_valid =
            delta_capture.piece_type != NULL_PIECE;
        automatic logic delta_is_ep =
            delta_mover.piece_type == PAWN
            && candidate.from_pos[2:0]
                != candidate.to_pos[2:0]
            && !delta_capture_valid;
        if (delta_is_ep) begin
            delta_capture_pos = {
                candidate.from_pos[5:3],
                candidate.to_pos[2:0]
            };
            // A legal en-passant capture always removes an
            // opposing pawn; no third board read is needed.
            delta_capture = '{piece_type: PAWN,
                piece_color: Color'(~delta_mover.piece_color)};
            delta_capture_valid = 1'b1;
        end
        // Legal moves retain the mover's tile except on
        // promotion, whose result is encoded in the move.
        if (delta_mover.piece_type == PAWN
                && (candidate.to_pos[5:3] == BoardRank'(0)
                    || candidate.to_pos[5:3] == BoardRank'(7))) begin
            unique case (candidate.promo_piece)
                PROMO_QUEEN: delta_placed.piece_type = QUEEN;
                PROMO_KNIGHT: delta_placed.piece_type = KNIGHT;
                PROMO_ROOK: delta_placed.piece_type = ROOK;
                PROMO_BISHOP: delta_placed.piece_type = BISHOP;
            endcase
        end

        plan = '0;
        plan.child_ply = child_ply;
        plan.from_pos = candidate.from_pos;
        plan.to_pos = candidate.to_pos;
        plan.capture_pos = delta_capture_pos;
        plan.mover = delta_mover;
        plan.placed = delta_placed;
        plan.capture = delta_capture;
        plan.capture_valid = delta_capture_valid;
        plan.real_move = 1'b1;
        return plan;
    endfunction

    // Compare the child against its frozen parent in parallel with board undo.
    always_ff @(posedge clk) begin
        automatic ThreadID tid = search_board_tag_pipe[1];
        automatic SearchStackEntry child = search_stack_top[tid];
        automatic EvalScore score = -search_return_score[tid];
        automatic logic reduced = child.remaining_depth + SearchDepth'(1) < parent_q.remaining_depth;
        return_decision.score <= score;
        return_decision.research <= !child.entered_by_null && search_needs_research(child.scout_search, reduced,
            score, parent_q.alpha, parent_q.beta);
        return_decision.better <= !parent_q.has_legal || score > parent_q.best_score;
        return_decision.raises <= score > parent_q.alpha;
        return_decision.unit_window <= parent_q.beta == score_successor(score);
        return_decision.cutoff <= score >= parent_q.beta;
        return_decision.exact <= tt_bound_for_score(score, parent_q.initial_alpha, parent_q.beta) == TT_BOUND_EXACT;
        return_decision.quiet <= child.nnue_undo.capture_kind == NULL_PIECE
            && !(child.nnue_undo.mover == PAWN && (child.move.to_pos[5:3] == 0 || child.move.to_pos[5:3] == 7));
    end

    // Resolve legality last. Every path consumes the same thread and ply tag.
    always_comb begin
        automatic ThreadID tid = search_board_tag_pipe[2];
        automatic PlyIndex ply = search_board_ply_tag_pipe[2];
        automatic PlyIndex child_ply = ply + PlyIndex'(1);
        automatic BoardOp op = search_board_op_tag_pipe[2];
        automatic SearchStackEntry top = search_stack_top[tid];
        automatic Move candidate = search_pending_move[tid];
        automatic logic is_null = op == BOARD_PUSH_NULL_OP;
        automatic logic futility = parent_futility_eligible_q && !board_update_side_in_check;
        board_result = '0;
        board_result.tid = tid;
        board_result.ply = ply;
        board_result.repetition_start = committed_move_is_irreversible(search_board[tid], board_update_out, candidate)
            ? child_ply : top.repetition_start;
        board_result.node = empty_search_stack_entry();
        board_result.node.move = is_null ? NULL_MOVE : candidate;
        board_result.node.alpha = child_alpha;
        board_result.node.initial_alpha = child_alpha;
        board_result.node.beta = child_beta;
        board_result.node.remaining_depth = child_depth;
        board_result.node.count_move_on_return = !is_null && !search_pvs_research[tid];
        board_result.node.repetition_start = is_null ? child_ply + PlyIndex'(1) : board_result.repetition_start;
        board_result.node.stand_pat_done = board_update_side_in_check;
        board_result.node.node_in_check = board_update_side_in_check;
        board_result.node.scout_search = scout;
        board_result.node.unit_window = unit_window;
        board_result.node.zero_window_node = unit_window;
        board_result.node.entered_by_null = is_null;
        board_result.plan = child_plan(search_board[tid], candidate, child_ply);
        board_result.node.nnue_undo.mover = board_result.plan.mover.piece_type;
        board_result.node.nnue_undo.capture_kind = board_result.plan.capture_pos != candidate.to_pos
            ? NNUE_CAPTURE_EP : board_result.plan.capture.piece_type;
        if (op == BOARD_REVERSE_MOVE_OP || perft_reverse) begin
            board_result.action = BOARD_RESTORE;
            board_result.node = restored;
            board_result.reduced = top.remaining_depth + SearchDepth'(1) < restored.remaining_depth;
            if (!top.entered_by_null && top.count_move_on_return && restored.legal_move_count != 8'hff)
                board_result.node.legal_move_count = restored.legal_move_count + 8'd1;
            board_result.plan = nnue_undo_plan(top.move, top.nnue_undo, board_update_out.turn, ply - PlyIndex'(1));
            if (top.entered_by_null) begin
                board_result.plan = '0;
                board_result.plan.reverse = 1'b1;
                board_result.plan.copy = 1'b1;
                board_result.plan.child_ply = ply - PlyIndex'(1);
            end
            board_result.refresh = nnue_cached_reverses[tid] == 0;
        end else if (is_null) begin
            board_result.action = BOARD_NULL;
            board_result.plan = '0;
            board_result.plan.copy = 1'b1;
            board_result.plan.child_ply = child_ply;
            board_result.refresh = 1'b1;
        end else if (board_update_mover_in_check) begin
            board_result.action = BOARD_IGNORE;
        end else if (search_tt_validation_pending[tid]) begin
            board_result.action = board_update_out.halfmove_clock >= HalfmoveClock'(100) ? BOARD_REPLAY : BOARD_VALIDATE;
        end else if (ply != 0 && search_board[tid].halfmove_clock >= HalfmoveClock'(100)) begin
            board_result.action = BOARD_DRAW_PROOF;
        end else if (parent_qdelta_prunes_q && !board_update_side_in_check) begin
            board_result.action = BOARD_QDELTA;
        end else if (futility && !top.static_eval_valid) begin
            board_result.action = BOARD_FUTILITY_EVAL;
        end else if (futility && parent_futility_prunes_q) begin
            board_result.action = BOARD_PRUNE;
        end else begin
            board_result.action = BOARD_ENTER;
            board_result.refresh = 1'b1;
        end
    end

`ifndef SYNTHESIS
    // Verify child feature decoding against the independently updated board.
    always_ff @(posedge clk) begin
        if (board_complete && board_result.action == BOARD_ENTER) begin
            assert (board_result.plan.placed == board_update_out.tiles[board_result.plan.to_pos]);
            if (board_result.plan.capture_valid)
                assert (board_result.plan.capture == search_board[board_result.tid].tiles[board_result.plan.capture_pos]);
        end
    end
`endif

endmodule : search_board_policy_pipeline
