// Capacity-dependent identifiers and counters shared by the engine subsystems.
package engine_types;

    // Single-thread and single-ply builds still need a one-bit index.
    localparam int THREAD_COUNT = rtl_config::THREAD_CAPACITY;
    localparam int THREAD_ID_BITS = (THREAD_COUNT <= 1) ? 1 : $clog2(THREAD_COUNT);
    typedef logic [THREAD_ID_BITS-1:0] ThreadID;

    localparam int MAX_PLY_COUNT = rtl_config::SEARCH_STACK_CAPACITY;
    localparam int PLY_INDEX_BITS = (MAX_PLY_COUNT <= 1) ? 1 : $clog2(MAX_PLY_COUNT);
    typedef logic [PLY_INDEX_BITS-1:0] PlyIndex;

    // Time in milliseconds and node counts occupy whole bytes in host commands.
    localparam int TIME_BITS = 24;
    localparam int NODE_COUNT_BITS = 40;
    typedef logic [TIME_BITS-1:0] TimeType;
    typedef logic [NODE_COUNT_BITS-1:0] NodeCountType;

endpackage : engine_types
