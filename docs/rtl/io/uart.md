# UART host adapter (`uart`)

The [UART adapter](../../../hardware/rtl/io/uart/uart.sv) connects the [engine byte streams](../engine/README.md#byte-streams) to the serial pins through two asynchronous FIFOs. The [receiver](../../../hardware/rtl/io/uart/uart_receiver.sv) samples incoming frames and detects BREAK. The [transmitter](../../../hardware/rtl/io/uart/uart_transmitter.sv) serializes accepted bytes. The engine interprets [commands](../../protocols/host-fpga-protocol.md), including Kill.

## Interfaces

| Signals | Purpose |
| --- | --- |
| `clk`, `uart_clk` | Engine and serial clocks. |
| `engine_rst_n`, `uart_rst_n` | Engine-side and UART-side startup resets for reception and status synchronization. |
| `tx_engine_rst_n`, `tx_uart_rst_n` | Operational resets for the two sides of the transmit FIFO and transmitter. |
| `uart_rx`, `uart_tx` | Physical serial input and output. |
| `rx_data`, `rx_valid`, `rx_ready` | The adapter presents the oldest received byte until the engine accepts it. |
| `tx_data`, `tx_valid`, `tx_ready` | The adapter accepts a response byte when the transmit FIFO has room and its write side is out of reset. |
| `remote_reset`, `error` | Engine-clock BREAK level and latched receive fault. |

`UART_CLOCK_FREQ` and `BAUD_RATE` set the serial timing. `FIFO_DEPTH` sizes each FIFO. `BREAK_BIT_COUNT` sets the low interval that qualifies as BREAK.

## Recovery

Serial reception cannot backpressure the physical sender. A bad stop bit or an incoming byte at a full FIFO latches an error. The [board](../boards/de1-soc.md) holds the engine inactive until BREAK restores a known byte boundary.

BREAK detection stays active even when the FIFO is full. BREAK clears the receive FIFO and fault latch. The board uses `remote_reset` to reset the engine, memory path, and transmit path while the receiver continues monitoring the line for release.
