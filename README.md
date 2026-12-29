# FPGA Chess

FPGA Chess is an experimental chess engine implemented primarily in SystemVerilog. The FPGA performs move generation, board updates, evaluation, iterative-deepening search, and transposition-table access; a Python host exposes the engine through UCI and translates commands to the FPGA byte protocol.

The complete board target is the Intel/Altera DE1-SoC, where the FPGA-side SDR SDRAM stores the transposition table. The portable RTL also has generic Xilinx Vivado synthesis targets for compatibility and resource checks.

## Repository Layout

| Path | Purpose |
| ---- | ------- |
| [`docs/`](docs/README.md) | RTL hierarchy, design, protocols, usage, and development guides. |
| [`hardware/rtl/engine/`](hardware/rtl/engine/) | Chess engine, host commands, search, evaluation, and transposition table. |
| [`hardware/rtl/io/`](hardware/rtl/io/) | Host transports and their byte-stream adapters. |
| [`hardware/rtl/boards/`](hardware/rtl/boards/) | Board top levels with matching pin and timing constraints under `hardware/constraints/`. |
| [`hardware/rtl/common/`](hardware/rtl/common/) | Shared memory, SDRAM, and clocking components. |
| `hardware/tb/` | SystemVerilog testbenches. |
| [`hardware/config/`](docs/development/build-test-synthesis.md#select-engine-settings) | Board clocks, engine resources, search policies, and standalone simulation profiles. |
| `hardware/build/manifest.json` | Source sets, tests, generated data, and synthesis targets. |
| `hardware/data/` | Zobrist network specification and quantized evaluation models. |
| `software/engine/` | UCI host, protocol encoding, FEN handling, and serial transport. |
| `tests/` | Python tests, including opt-in checks against a connected FPGA. |
| `tools/hardware_build/` | Build, simulation, profiling, synthesis, and programming CLI. |
| `tools/tuning/` | Evaluation training and parameter export. |
| `tools/search_tuning/` | Search policy tuning and match orchestration. |
| `tools/stockfish_benchmark.py` | Benchmark matches against Stockfish. |

The [documentation index](docs/README.md) links to the [RTL hierarchy](docs/rtl/README.md), design notes, and [build and test commands](docs/development/build-test-synthesis.md).

## Quick Start

List and validate the build manifest:

```text
python -m tools.hardware_build list
python -m tools.hardware_build validate
```

Install the move verification dependency and run generated-data checks, Python tests, and all RTL simulations.

```text
python -m pip install python-chess
python -m tools.hardware_build check
```

Add `--tuning` to include the optional evaluation-tuning suite, which requires `requirements-tuning.txt`.

Compile only the portable RTL:

```text
python -m tools.hardware_build compile --set portable-rtl
```

Run a specific RTL test:

```text
python -m tools.hardware_build test --name <test-name>
```

Python 3.10 or newer is required. RTL tests use Verilator or ModelSim/Questa; `compile` requires ModelSim/Questa. The build CLI supports Windows and Linux. The [simulation-only perft bench](docs/development/build-test-synthesis.md#verify-move-generation) uses python-chess. See [tool requirements and options](docs/development/build-test-synthesis.md) for setup.

## Synthesis and Hardware

Build the DE1-SoC target with Quartus:

```text
python -m tools.hardware_build synth --target quartus-de1-soc
```

Program the volatile `.sof` over JTAG:

```text
python -m tools.hardware_build flash --target quartus-de1-soc
```

Generate a generic Xilinx synthesis project by supplying a device:

```text
python -m tools.hardware_build synth --target vivado-generic --part <xilinx-part>
```

Generated projects, simulator output, logs, and reports are written below the ignored `work/build/` directory.

## UCI Host

Install the host runtime dependencies:

```text
python -m pip install python-chess pyserial
```

Run the engine:

```text
python -m software.engine --port <serial-port>
```

When `--port` is omitted, the host uses `FPGA_CHESS_PORT` or attempts to identify an unambiguous USB-UART adapter. See [DE1-SoC and UCI Host Setup](docs/usage/de1-soc-uci.md) for wiring, port selection, connection behavior, and pondering. The FPGA command and response format is specified in [Host-FPGA Protocol](docs/protocols/host-fpga-protocol.md).

## Profiling, Tuning, and Live FPGA Checks

See [Engine Runtime Profiling](docs/development/engine-profiling.md) for simulation measurements, [Evaluation Tuning](docs/development/evaluation-tuning.md) for training and parameter export, [Stockfish Benchmark](docs/development/stockfish-benchmark.md) for hardware matches, and [Search-Parameter Tuning](docs/development/search-parameter-tuning.md) for automated policy experiments.

`python -m tests.live_fpga` runs timing, repetition, and fifty-move rule checks against a connected FPGA. This hardware-dependent command is not part of the normal `check` workflow. It accepts `--port <serial-port>`; when it is omitted, the host uses `FPGA_CHESS_PORT` or USB-UART auto-detection.
