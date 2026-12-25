// Shared backing store for frozen parents. Active nodes live in the threads.
import engine_types::*;
import board_update_pipeline_defs::*;
import search_defs::*;

module search_stack #(
    parameter int SEARCH_THREAD_COUNT = THREAD_COUNT,
    parameter int SEARCH_STACK_DEPTH = MAX_PLY_COUNT
) (
    input BoardOp board_update_op,
    input ThreadID board_update_thread_id,
    input PlyIndex board_update_ply,
    input logic stack_write,
    input ThreadID stack_tid,
    input PlyIndex stack_ply,
    input SearchStackEntry stack_data,
    input logic clk,
    output SearchStackEntry stack_parent
);

    localparam int WORDS = SEARCH_THREAD_COUNT * SEARCH_STACK_DEPTH;
    typedef logic [(WORDS <= 1 ? 1 : $clog2(WORDS))-1:0] Address;

    // A constant stride also packs non-power-of-two depth configurations.
    function automatic Address address(input ThreadID tid, input PlyIndex ply);
        return Address'(int'(tid) * SEARCH_STACK_DEPTH + int'(ply));
    endfunction

    // The board lane serializes pushes and reversals. A reverse starts the
    // synchronous parent read while an earlier push can still commit.
    wire read_parent = board_update_op == BOARD_REVERSE_MOVE_OP;
    Address rd, wr;
    assign rd = address(board_update_thread_id, board_update_ply - 1'b1);
    assign wr = address(stack_tid, stack_ply);
    sync_read_simple_dual_port_ram #(
        .NUM_WORDS(WORDS), .WORD_SIZE($bits(SearchStackEntry))
    ) memory (
        .clock(clk), .rden(read_parent), .rdaddress(rd), .q(stack_parent),
        .wren(stack_write), .wraddress(wr), .data(stack_data)
    );

`ifndef SYNTHESIS
    // Avoid relying on vendor-specific mixed-port read-during-write behavior.
    always_ff @(posedge clk) begin
        if (read_parent) begin
            assert (board_update_ply != 0);
            assert (!stack_write || rd != wr);
        end
    end
`endif

endmodule : search_stack
