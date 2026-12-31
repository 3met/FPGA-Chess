# Build, Test, and Synthesis

Run `python -m tools.hardware_build` from the repository root with Python 3.10 or newer. The CLI supports Windows and Linux. Generated projects, simulator output, logs, and reports live under `work/build/`.

## Requirements

| Task | Required tools |
| ---- | -------------- |
| List or validate build metadata; generate data | Python |
| Compile RTL source sets | ModelSim/Questa: `vlib`, `vlog`, and `vsim` on `PATH` |
| Run RTL tests or profiles | Verilator with a C++ build toolchain, or ModelSim/Questa, on `PATH` |
| Run the perft bench or the full check | python-chess |
| Synthesize Intel/Altera targets; program the DE1-SoC | Quartus tools on `PATH` |
| Synthesize Xilinx targets | Vivado on `PATH` |

## Inspect and Validate

```text
python -m tools.hardware_build list
python -m tools.hardware_build validate
```

`list` shows source sets, tests, generated data, and targets from [`hardware/build/manifest.json`](../../hardware/build/manifest.json). `validate` checks the manifest and referenced files. Use `python -m tools.hardware_build <command> --help` for a command's options.

Run `validate` after editing [board, engine, or simulation settings](#select-engine-settings). It also checks referenced search policies and [evaluation models](../architecture/evaluation-file.md). Paths in these files are relative to the repository root.

## Run Tests

Run generated-data checks, core Python tests, and all RTL tests:

```text
python -m pip install python-chess
python -m tools.hardware_build check
```

For a focused change, run the affected Python module (for example, `python -m unittest tests.engine.test_protocol`) or select the relevant RTL benches by name from `list`. Use `check` for changes that span subsystems or before merging.

Run all RTL tests or one named bench:

```text
python -m tools.hardware_build test
python -m tools.hardware_build test --name <test-name> --simulator verilator
```

Repeat `--name` to select multiple tests. Both `test` and `check` accept these options:

| Option | Use |
| ------ | --- |
| `--simulator auto\|verilator\|modelsim\|both` | `auto` prefers Verilator; `both` runs every selected bench in both simulators. |
| `--jobs <count>` | Set the number of concurrent RTL tests. |
| `--timeout <seconds>` | Set the wall-clock limit per RTL simulation. |

Verilator caches test executables. ModelSim recompiles each selected bench. Both keep logs under `work/build/sim/`.

`check` includes host, build-tool, benchmark, search-tuning, and mocked live-FPGA Python tests. To include evaluation-tuning tests, install `requirements-tuning.txt` and run `check --tuning`.

With the host and tuning dependencies installed, run all Python tests without invoking RTL tools or connected hardware:

```text
python -m unittest discover
```

### Verify move generation

Run `python -m tools.hardware_build test --name perft` for the routine regression included in `check`. The [simulation bench](../../hardware/tb/pipelines/tb_perft.sv) drives move generation, bucket reads, king safety and board reversal. It compares legal root moves against python-chess on directed positions and reproducible random game prefixes, checks leaf counts up to depth two, and verifies that each reversal restores the parent board.

Use `--perft-full` with a [case name](../../tools/hardware_build/perft.py) to run its stored reference depth. Omit the name to run all reference trees. The full suite can take hours, so increase the simulation timeout as needed.

```text
python -m tools.hardware_build test --perft-full castling
python -m tools.hardware_build test --perft-full --timeout 86400
```

### Verify NNUE multipliers

The `nnue-multiplier-vector` bench checks registered eight-product sums against scalar arithmetic for every combination of two adjacent lanes. To check the Cyclone V implementation against ModelSim's installed `cyclonev_ver` library, run from the repository root:

```text
vlib work/build/nnue-cyclone-v
vlog -sv -work work/build/nnue-cyclone-v +define+FPGA_CHESS_CYCLONE_V hardware/rtl/engine/pipelines/nnue/nnue_multiplier_vector.sv hardware/tb/pipelines/nnue/tb_nnue_multiplier_vector.sv
vsim -c -lib work/build/nnue-cyclone-v -L cyclonev_ver tb_nnue_multiplier_vector -do "run -all; quit -f"
```

## Compile source sets

Compile source sets without running a testbench:

```text
python -m tools.hardware_build compile --set portable-rtl
```

This command requires ModelSim/Questa. Repeat `--set` to select more source sets. The `engine` and `uart` sets compile independently. The `portable-rtl` set also covers shared clocking and SDRAM. The `quartus-de1-soc` target combines these with its board wrapper. The profiler uses `engine` and `sdram` without UART.

Run `uart-primitives`, `uart-rx`, `uart-tx`, and `host-link` to check the serial link. The `engine` bench exercises command parsing and byte-stream backpressure with a simulated search controller.

## Generate Hardware Data

```text
python -m tools.hardware_build gen-data
```

The command runs the manifest's deterministic generators and fails if their outputs differ from tracked files. Use `gen-data --update` to keep intentional changes. Synthesis checks generated data before invoking vendor tools; `synth --update-generated-data` keeps regenerated changes as part of that build.

## Synthesize and Inspect Results

```text
python -m tools.hardware_build synth --target quartus-de1-soc
python -m tools.hardware_build synth-report --target quartus-de1-soc
python -m tools.hardware_build timing-paths --target quartus-de1-soc
```

Quartus reuses valid build results. Use `--clean` to delete the target build directory and force a full build, `--jobs <count>` to limit parallel processors, `--seed <seed>` to choose a fitter seed, or `--stream-logs` to show vendor output while building.

`synth-report` shows utilization and timing from an existing result; omit `--target` to select the most recently modified result. Add `--verbose` for the complete component hierarchy. `timing-paths` reads an existing Quartus fit and reports failing setup paths, or the tightest passing paths when timing is met; `--limit <count>` controls the number shown.

The DE1-SoC constraints time internal engine paths against the configured PLL clock period, including clock skew and uncertainty, without an additional setup guard. All reported setup, hold, recovery, and removal checks must pass before the build retains a programming image.

Generic Xilinx targets require a device part:

```text
python -m tools.hardware_build synth --target vivado-generic --part <xilinx-part>
python -m tools.hardware_build synth --target vivado-nnue --part <xilinx-part>
```

`vivado-generic` synthesizes the board-update pipeline with clock-only constraints. `vivado-nnue` isolates the NNUE evaluator. These targets do not provide a complete Xilinx board build.

## Program the FPGA

After a successful DE1-SoC build:

```text
python -m tools.hardware_build flash --target quartus-de1-soc
```

This programs the volatile `.sof` image over JTAG. Automatic detection selects both the cable and the device position for a unique matching ID. Use `--dry-run` to inspect the programmer command, `--file <path>` to select an image, `--cable <name-or-number>` to select a cable, or `--device-index <index>` to override JTAG device detection. See [DE1-SoC setup](../usage/de1-soc-uci.md) for wiring and host connection.

## Select Engine Settings

Start with the synthesis target in the [manifest](../../hardware/build/manifest.json). It selects the board profile and specifies the device, reference clock, vendor template, constraints, and fitter settings. Quartus targets can select vendor wrappers with `verilog_macros`.

| Edit | Controls |
| ---- | -------- |
| [Board profile](../../hardware/config/boards/de1-soc.json) | Operating clocks and the engine profile used by synthesis and [profiling](engine-profiling.md). |
| [Engine profile](../../hardware/config/engine/default.json) | Thread and stack capacities, memory, caches, instrumentation, and which search policy and evaluation model to use. |
| [Search policy](../../hardware/config/search/default.json) | Search pruning, reductions, aspiration windows, move ordering, and time management. |
| [Standalone profile](../../hardware/config/simulation/standalone.json) | Engine settings for ModelSim, Verilator, and isolated Vivado targets. It selects a [test policy](../../hardware/config/simulation/search.json) so tuning the board does not change directed tests. |

The build scans RTL sources and included headers for package references and compiles each required package before its consumers. `engine_config.sv` supplies hardware capacities, `search_config.sv` supplies policy, `evaluation_config.sv` supplies model constants and ROM paths, and `board_config.sv` supplies clocks and the build ID. Each build writes only the ROMs it references under `rom/`. Edit the profiles or model to change these generated files.

Search controller tests merge the manifest’s `simulator.controller` defaults with each test’s `controller` settings before generating the standalone packages. This keeps thread and ply widths consistent across the controller and its testbench. The TT and burst-memory model share the test entry count. Hardware uses the full usable SDRAM capacity.

The `engine.nnue_cache_entries` field selects a power-of-two snapshot count of at least two per thread; slot and reverse-counter widths derive from it. Cache depth must fit the accumulator BRAM budget. The `history_heuristic` object selects the history table entry count and signed entry width. History reset priors and the three ascending quiet-bucket boundaries may be negative. The prior and positive reward must fit the configured signed entry width.

`move_memory.entries_per_thread` sizes the RAM shared by a thread’s two move stacks. `move_memory.buffer_capacities_descending` lists the eight sorting partition capacities from highest to lowest priority. Each of the two buffers in a lane contains that lane’s four partitions. The build reverses the list so `engine_config::MOVE_BUFFER_CAPACITIES` is indexed by bucket number.

Thread count and stack depth must each fit a byte in the build information response. Detailed search statistics reserve ten debug addresses per thread and support up to 16 threads. The build checks score margins, helper-thread aspiration offsets, and time-budget arithmetic before invoking the synthesis tools.

Use `--engine-config` with synthesis or profiling to change the engine while retaining the board clocks.

```text
python -m tools.hardware_build synth --target quartus-de1-soc --engine-config <path>
```

## Check a Connected FPGA

Install the host dependencies and program the board as described in [DE1-SoC setup](../usage/de1-soc-uci.md), then run:

```text
python -m tests.live_fpga --port <serial-port>
```

This runs timing, repetition, and fifty-move rule checks against hardware. If `--port` is omitted, it uses `FPGA_CHESS_PORT` or USB-UART auto-detection. Use `--startup-timeout`, `--search-timeout`, and `--verbose` to diagnose connection or search failures. `--depth` controls the repetition search depth, subject to the suite's minimum. These hardware checks are separate from `check`.

## Add a Test or Target

Register RTL tests in the manifest with the smallest complete source set, testbench files, and top module. Include `hardware/tb/checks.svh` inside the testbench module, call `check(condition, label)` for each expected result, and call `finish_test()` at completion. Only a known true condition passes. Benches with custom reporting must print a positive `Pass Count` and zero `Fail Count`. Use deterministic scenarios, explicit fixture policies, shared enum names, and a bench-level timeout. Place Python tests under the matching subsystem in `tests/`.

Register new synthesis targets with their source set, top module, device, constraints, and vendor settings. Keep vendor-specific IP in target source sets or behind wrappers so portable RTL remains usable by Intel/Altera and Xilinx.
