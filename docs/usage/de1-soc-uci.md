# DE1-SoC and UCI Host Setup

The DE1-SoC target communicates with the Python UCI host through an external 3.3-V USB-UART adapter. Run all commands from the repository root with Python 3.10 or newer.

## Hardware Connection

Connect the adapter with power removed from the board and adapter.

| USB-UART adapter | DE1-SoC GPIO | Role |
| ---------------- | ------------ | ---- |
| RX | `GPIO_0[7]` | FPGA transmit output |
| TX | `GPIO_0[9]` | FPGA receive input |
| GND | GPIO ground | Common signal reference |

Use a 3.3-V TTL adapter that supports 2,000,000 baud. Do not connect an RS-232-level or 5-V serial interface, and do not connect the adapter's supply output to the board.

## Build and Program

Build and program the volatile DE1-SoC image with Quartus:

```text
python -m tools.hardware_build synth --target quartus-de1-soc
python -m tools.hardware_build flash --target quartus-de1-soc
```

The FPGA image is lost when the board is powered off and must be programmed again after the next power-up.

## Run the UCI Host

Install the host dependencies:

```text
python -m pip install python-chess pyserial
```

List the serial ports visible to the host:

```text
python -m software.engine --list-ports
```

Start the engine with an explicit port:

```text
python -m software.engine --port <serial-port>
```

Typical port names are `COM5` on Windows and `/dev/ttyUSB0`, `/dev/ttyACM0`, or a `/dev/serial/by-id/` path on Linux. Linux users may need to grant their account access to the serial device through the distribution's serial-port group.

The port may instead be set through `FPGA_CHESS_PORT`. When neither an argument nor the environment variable is supplied, the host waits briefly for one clearly identifiable USB-UART adapter and refuses to guess when multiple candidates are similarly plausible.

## Connection Behavior

`position fen` accepts four through six fields. Omitted halfmove and fullmove counters default to `0` and `1`. The host validates FEN syntax, board legality, and supplied moves before changing the position.

The `uci` handshake is hardware-independent and advertises `Ponder` and `Move Overhead`. Overhead is subtracted from fixed-time and clock-search deadlines. The first `isready` connects, resets the protocol, waits for initialization, and starts a new game. Connection settings use `--port`, `FPGA_CHESS_PORT`, and `--baud`.

The host reads the search stack depth from the connected FPGA. The root occupies one slot, so the maximum `go depth` is the reported capacity minus one. The host handles the first ply of `go perft` locally, allowing one more ply. After perft, a reset, or a reconnect, the host restores the position and move history before the next search. Use `debug sync` to force a full replay.

`go ponder` searches the speculative position to the hardware depth ceiling without spending the normal clock budget. A `ponderhit` restarts an active search with the saved limit and a warm transposition table, or releases an already completed result. Stopping speculation before a legal result exists produces an empty completion. Completed searches select legal moves even when the root qualifies for a draw.

Immutable synthesized properties are available through `debug build`. `debug stats` always reports whether move memory has overflowed since the last new game or reset, even when detailed search statistics are disabled. To measure serial command turnaround, use `debug latency` for 100 status transactions or `debug latency <count>` for 100–1000 transactions; the host reports minimum, median, and p95 round-trip latency.

The UART byte protocol, reset sequence, and error behavior are specified in [Host-FPGA Protocol](../protocols/host-fpga-protocol.md).

## Troubleshooting

- If no port appears, check the USB-UART driver, cable, and operating-system serial permissions.
- If auto-detection reports multiple candidates, pass `--port` or set `FPGA_CHESS_PORT` explicitly.
- If the connection times out, confirm that adapter TX connects to `GPIO_0[9]`, adapter RX connects to `GPIO_0[7]`, both sides share ground, and the adapter supports 2,000,000 baud.
- Reconnect the host after reprogramming or resetting the FPGA so the normal BREAK and initialization sequence runs again.
