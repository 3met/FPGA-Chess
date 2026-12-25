# Time Management

[Search](../../hardware/rtl/engine/search/search.sv) instantiates the elapsed timer and budget allocator separately. The master FSM controls both and enforces the hard deadline. The iteration controller decides whether to start the next depth using the [time policy](../architecture/time-management.md).

## Elapsed timer

The [timer](../../hardware/rtl/engine/search/master/time_management/timer.sv) counts enabled clock cycles while `run` is high. Pausing preserves partial milliseconds. Synchronous `rst` clears both counters. The `time_ms` output saturates at the maximum `TimeType` value.

`CLOCK_FREQ` is the engine frequency in hertz, at least 1 MHz. Rounding cycles per millisecond to the nearest integer at elaboration gives exact ticks for clocks divisible by 1 kHz and at most half a cycle of error per tick otherwise.

## Budget allocator

The master pulses either `setup_start` or `adaptive_start` for one cycle with its inputs and waits for `done` before issuing another request. The [allocator](../../hardware/rtl/engine/search/master/time_management/search_time_allocator.sv) shares one iterative divider across requests. It has no queue. Reset or cancellation aborts outstanding arithmetic without a completion and leaves the timer independent.

| Signal | Purpose |
| --- | --- |
| `clk`, `rst_n`, `cancel` | Clock, synchronous active-low reset, and cancellation. |
| `setup_start` | Compute the initial budgets from the search mode, clock inputs, and move overhead. |
| `adaptive_start` | Recompute the next-depth threshold from the base budget, hard limit, adaptive factor, and single-move flag. |
| `done` | One-cycle pulse marking valid results. Fixed-time and untimed setup can complete on the request edge. |
| `base_ms`, `hard_ms`, `next_depth_ms` | Registered base budget, hard deadline, and next-depth threshold. |
