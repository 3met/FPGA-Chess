# Time Management

A clock search is selected when either side's remaining time is supplied. The UCI host sends the side-to-move clock, increment, `movestogo`, and `Move Overhead` to the FPGA. Missing side-to-move time or increment is treated as zero. Fixed `movetime` searches also use overhead; depth, node, and perft limits do not use time management.

Host time values and deadlines use `TimeType` in milliseconds. The allocator and search controller share the wider `SearchTimeBase` for intermediate budgets. The engine's [search profile](../development/build-test-synthesis.md#select-engine-settings) selects the allocation policy.

## Initial Budgets

Clock allocation reserves move overhead and derives a base budget from usable time, increment, and moves to go. A zero `movestogo` selects sudden-death allocation. The hard budget is capped by usable time and shared by all search threads.

A hard timeout interrupts active search and returns the deepest completed iteration across threads. If no iteration has finished, hardware first proves a legal root move or establishes a terminal root, then returns without waiting for child evaluation. Fixed `movetime` bypasses adaptive allocation and uses the requested duration minus overhead, clamped at zero.

## Adaptive Stopping

After a completed primary iteration, the soft budget adjusts according to the best move's share of root nodes, move stability, and score drops. A single legal root move receives a shorter soft budget. The soft budget never exceeds the hard deadline.

After each completed iteration, the primary thread starts another depth only if elapsed time is below the configured fraction of the capped soft budget. Helpers can supply the final result but do not control this decision.

The [timer and budget allocator](../modules/time-management.md) operate independently. The [search controller](../modules/search-controller.md) enforces stopping and selects the result.
