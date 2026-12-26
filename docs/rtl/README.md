# RTL hierarchy

The Python host translates UCI commands into the FPGA byte protocol. The board top level connects the host transport and external memory to the engine. The engine parses commands and performs the search on the FPGA.

| Source directory | Responsibility | Documentation |
| --- | --- | --- |
| `boards/` | Integrates the engine, transport, clocks, resets, and memory controller for a device. | [DE1-SoC](boards/de1-soc.md) |
| `io/` | Adapts the physical host connection to the engine's byte streams. | [UART](io/uart.md) |
| `engine/` | Parses host commands and connects search and chess datapaths. | [Engine](engine/README.md) |
| `engine/search/` | Owns search state, chooses work, and routes completions. | [Search controller](engine/search/README.md) |
| `engine/pipelines/` | Executes shared operations on behalf of search threads. | [Pipeline entry points](engine/pipelines/README.md) |
| `common/` | Provides RAM, FIFOs, clocking, and memory-controller primitives. | [SDR SDRAM controller](common/sdr-sdram-controller.md) |

These paths are relative to [hardware/rtl](../../hardware/rtl/). The board connects UART and engine over ready/valid byte streams. The engine sends TT memory requests over a vendor-neutral interface. Inside the TT pipeline, the memory bridge crosses from the engine clock to the memory clock.

The complete board target is the DE1-SoC. Generic Xilinx targets cover portable subsystems. The build manifest records source sets, synthesis targets, and benches. [Build configuration](../development/build-test-synthesis.md)
