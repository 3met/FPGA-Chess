# Time management

The master FSM enforces the hard deadline. The iteration controller uses the next-depth threshold to decide whether the primary thread should start another depth. Both use milliseconds.

## Budgets

Clock search sets a base budget from remaining time after move overhead, increment, and moves to go. Zero moves to go selects sudden-death allocation. The hard deadline is capped by usable time and shared by all threads. Fixed `movetime` uses the requested duration less overhead, with a floor of zero.

After a completed primary iteration, the allocator adjusts the soft budget using the best move's share of root nodes, move stability, and score drops. A single legal root move shortens the soft budget. The next depth starts only while elapsed time is below the threshold derived from the capped soft budget. The hard deadline still applies while the allocator is working. [Search configuration](../../../development/build-test-synthesis.md#select-engine-settings)

## RTL

- `timer` counts enabled engine clock cycles and emits elapsed milliseconds. Pausing retains partial milliseconds. The counter saturates and uses the nearest whole number of cycles per millisecond. [timer.sv](../../../../hardware/rtl/engine/search/master/time_management/timer.sv)
- `search_time_allocator` uses one iterative divider for initial and adaptive budgets. The master pulses either `setup_start` or `adaptive_start` and waits for `done` before issuing another request. Cancellation aborts the calculation. [search_time_allocator.sv](../../../../hardware/rtl/engine/search/master/time_management/search_time_allocator.sv)
