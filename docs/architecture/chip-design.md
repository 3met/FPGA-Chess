# Chip Design

The chip is a hardware chess engine controlled by a minimal host-side Python program. The host exposes UCI, validates and parses incoming positions and moves, logs activity, and translates UCI commands into a compact FPGA protocol. FPGA commands are assumed valid after host parsing.

The FPGA maintains the active game/search state between commands and performs the search work. Once a search command begins, the FPGA does not require further host communication until it finishes, except for in-band kill, UART BREAK remote reset, or output backpressure.

The internal design passes explicit board-state values through shared pipelines. A board position is represented as `FullBoard` plus side data such as a Zobrist key, two incremental material/PST scores, material information, search stack records, transposition-table metadata, and per-thread control state.

The number of search threads and search stack depth are build parameters. Perft, Zobrist hashing, the transposition table, and incremental evaluation use the same core datapaths as normal search.

## RTL boundaries

The [board top level](../../hardware/rtl/boards/de1_soc/de1_soc.sv) selects a host transport, memory controller, clocks, and reset policy. The [engine](../modules/engine.md) accepts an ordered command byte stream and returns an ordered response byte stream. Both use ready/valid on the engine clock. Command parsing stays in the engine, so a transport adapter in `hardware/rtl/io/` only needs to preserve byte order, buffer stalls, and expose transport faults and reset requests to the board.

Shared RAMs, FIFOs, clocking helpers, and the SDRAM controller live in `hardware/rtl/common/`. The TT clock-domain bridge lives with its request and response types in `hardware/rtl/engine/pipelines/tt/`.

## Major Blocks

| Block                      | Role                                                                                                                                        |
| -------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------- |
| Host Python process        | Implements UCI, validates/parses positions and moves, logs activity, and communicates with the FPGA.                                        |
| [UART](../modules/uart.md) | Buffers both byte streams across clock domains, serializes responses, and detects BREAK and receive errors. |
| Engine                     | Contains the command layer and search controller, receives host commands, maintains engine/search state, and returns results.               |
| Search controller          | Owns search threads, search stacks, alpha/beta state, pipeline dispatch, and result routing.                                                |
| Board update pipeline      | Applies push move, commit move, reverse move, and board setup operations.                                                                   |
| Move generation pipeline   | Produces ordered pseudo-legal candidates for later king-safety validation.                                                                  |
| NNUE evaluator             | Maintains per-thread incremental accumulators and computes a learned evaluation correction.                                               |
| TT lookup pipeline         | Probes the two engine-clock cache banks and queues complete external-entry reads on misses.                                                |
| TT store pipeline          | Selects replacements through one shared datapath and publishes best-effort single-way writes.                                              |
| External RAM interface     | Provides storage for the transposition table through a vendor-neutral wrapper around the selected SDRAM, DDR, or board memory interface.    |
| FPGA platform wrappers     | Isolate device clocks, pins, constraints, and memory connections while Intel/Altera and Xilinx flows share portable inferred RTL.            |

## Search Pipelines

The major search datapaths handle board update, NNUE evaluation, ordered move generation, TT lookup, and TT store. Shared policy logic runs alongside board updates and classifies node-entry results. A separate controller handles completed iterations.

Board update and move generation are shared across search threads. Move generation has independent noisy/direct and quiet paths, while NNUE serializes feature updates through one shared path. Each search thread has at most one in-flight request in each major component.

Pipeline parallelism means different threads can occupy different stages of a pipeline at the same time, and different threads can concurrently use the noisy and quiet move-generation pipelines. It does not mean a single thread issues multiple simultaneous board updates, evaluations, or move-generation requests for the same active position.

The main pipelines are designed for throughput, subject to their ready/valid interfaces and downstream stalls. TT throughput is limited by external-memory bandwidth.

## State Ownership

The FPGA maintains active game state between commands. The host can send setup, make-move, new-game, perft, and search commands; the Python host is responsible for parsing and validating UCI inputs before encoding those commands.

Search owns per-thread state. Each thread holds its current board and top node in registers. Frozen parents share a stack RAM, and move records support reverse traversal. The board update pipeline transforms board states and move records but does not own the engine position.

Zobrist hashes and both material/PST scores are maintained incrementally by board update. NNUE root state is built once per thread and child states are maintained through reversible feature deltas.

The incremental material/PST totals are White-relative. The NNUE evaluator converts their blended score to the side to move’s perspective before adding the NNUE correction, which already uses that perspective.

## Transposition Table

The transposition table shares search results between Lazy SMP threads. The DE1-SoC target uses external SDR SDRAM with an on-chip cache. Other targets may connect another memory controller through the same interface with a burst-memory model used for simulation.

TT lookups are more latency-sensitive than stores and receive priority when memory bandwidth conflicts. Stores are best-effort and may be dropped under pressure so publication never blocks search.

## Vendor Support

The portable RTL isolates vendor-specific resources behind wrappers or generated modules with stable interfaces. The repository provides a complete Intel/Altera DE1-SoC target and generic Xilinx synthesis targets for portable subsystems.
