// Shared backing store for frozen parents. Active nodes live in the threads.
import engine_types::*;
import search_defs::*;

module search_stack #(
    parameter int THREAD_COUNT = engine_config::THREAD_COUNT,
    parameter int STACK_DEPTH = engine_config::STACK_DEPTH
) (
    input logic clk,

    // A reversal reads the frozen parent one ply above the child.
    input logic read_valid,
    input ThreadID read_tid,
    input PlyIndex read_child_ply,
    output SearchStackEntry read_entry,

    // A committed descent saves the current parent at its own ply.
    input logic write_valid,
    input ThreadID write_tid,
    input PlyIndex write_parent_ply,
    input SearchStackEntry write_entry
);

    localparam int ENTRY_COUNT = THREAD_COUNT * STACK_DEPTH;
    typedef logic [(ENTRY_COUNT <= 1 ? 1 : $clog2(ENTRY_COUNT))-1:0] StackAddress;
    StackAddress read_address, write_address;

    // A constant stride also packs non-power-of-two depth configurations.
    function automatic StackAddress stack_address(input ThreadID tid, input PlyIndex ply);
        return StackAddress'(int'(tid) * STACK_DEPTH + int'(ply));
    endfunction

    // An earlier descent can commit during the synchronous parent read.
    assign read_address = stack_address(read_tid, read_child_ply - 1'b1);
    assign write_address = stack_address(write_tid, write_parent_ply);

    sync_read_simple_dual_port_ram #(
        .NUM_WORDS(ENTRY_COUNT), .WORD_SIZE($bits(SearchStackEntry))
    ) memory (
        .clock(clk),
        .rden(read_valid), .rdaddress(read_address), .q(read_entry),
        .wren(write_valid), .wraddress(write_address), .data(write_entry)
    );

`ifndef SYNTHESIS
    // Avoid relying on vendor-specific mixed-port read-during-write behavior.
    always_ff @(posedge clk) begin
        if (read_valid) begin
            assert (read_child_ply != 0);
            assert (!write_valid || read_address != write_address);
        end
    end
`endif

endmodule : search_stack
