
// Capacity-dependent identifiers and counters shared by the engine subsystems.
package engine_types;
    import engine_config::THREAD_COUNT;
    import engine_config::STACK_DEPTH;

    // A single thread or ply still needs a one-bit index.
    typedef logic [(THREAD_COUNT <= 1 ? 1 : $clog2(THREAD_COUNT))-1:0] ThreadID;
    typedef logic [(STACK_DEPTH <= 1 ? 1 : $clog2(STACK_DEPTH))-1:0] PlyIndex;

    // Time in milliseconds and node counts occupy whole bytes in host commands.
    typedef logic [23:0] TimeType;
    typedef logic [39:0] NodeCountType;

    // The clock share plus increment needs two extra bits before budget scaling.
    typedef logic [$bits(TimeType)+1:0] SearchTimeBase;

endpackage : engine_types
