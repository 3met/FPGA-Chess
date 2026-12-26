# Engine (`engine`)

The [engine](../../hardware/rtl/engine/engine.sv) connects to the host transport through two independent byte streams. It contains an `engine_command_layer` that parses fixed-size command payloads and streams responses, and a `search` module that owns board and search state.

[engine_defs](../../hardware/rtl/engine/engine_defs.sv) defines the command FSM state `EngineCommandState` and the internal `EngineControllerRequest` and `EngineControllerResponse` interface. [engine_protocol_defs](../../hardware/rtl/engine/engine_protocol_defs.sv) defines the byte encodings used by the host. Board wrappers only handle the transport streams.

## Ports

| Direction | Port Name | Size | Description |
| --------- | --------- | ---- | ----------- |
| Input | `clk` | 1 | Engine clock. |
| Input | `rst_n` | 1 | Synchronous active-low reset. |
| Input | `rx_data`, `rx_valid` | 8, 1 | Command or payload byte and its validity. |
| Output | `rx_ready` | 1 | The command layer can accept the next input byte. |
| Output | `tx_data`, `tx_valid` | 8, 1 | Response byte and its validity. |
| Input | `tx_ready` | 1 | The transport can accept the response byte. |
| Output | `error_flag` | 1 | Protocol or engine error. |
| Input | `tt_memory_clk`, `tt_memory_rst_n` | 1 each | Memory-side clock and synchronous active-low reset. |
| Input | `tt_memory_ready`, `tt_memory_error` | 1 each | Status of the selected TT memory backend. |
| Request/response | `tt_mem_*` | See `tt_defs.sv` | Vendor-neutral TT memory command, write-data, read-data, and completion channels. |

[Engine profiles](../development/build-test-synthesis.md#select-engine-settings) configure hardware resources and instrumentation and select the search policy and evaluation model. The board profile supplies operating clocks. The build validates that the selected policy fits the hardware configuration.

## Byte streams

Each rising edge of `clk` transfers one byte in a direction when both its `valid` and `ready` are high. The producer asserts `valid` independently of `ready` and holds both the byte and `valid` until acceptance. A response may have gaps between bytes. Reset suppresses `rx_ready` and `tx_valid` and discards any pending response.

The [command layer](../../hardware/rtl/engine/engine_command_layer.sv) advances its response index only on an accepted byte. It captures a debug statistic once per response so a stalled transfer cannot mix counter samples.

## Commands

The engine command byte and payload formats are defined in [host-fpga-protocol.md](../protocols/host-fpga-protocol.md). The engine assumes command payloads are legal chess commands because the Python host validates UCI input before encoding FPGA commands.

The command layer runs on the engine clock and uses byte RAM for payloads and cached results, with shared scalar operand storage. `Set board` validates the complete payload before replaying board-update operations. Reset discards the current transaction and invalidates the cached result; scratch RAM and transaction metadata are overwritten before use rather than cleared.

## New Game Semantics

The New Game command follows UCI `ucinewgame` semantics. It clears active search state, the TT, repetition and move-ordering history, latched errors, and the cached result. It also resets the active board to the normal chess starting position and restarts shared search arbitration from fixed priorities. The host serializes commands; New Game does not flush transport FIFOs.

Reset uses the same serial starting-position setup before the controller accepts work, without emitting an unsolicited response. Metadata commands can be answered while initialization runs; board and search requests wait for the controller. Bulk storage is initialized serially or protected by reset validity state to avoid wide reset networks on search datapaths.

## Child Modules

- `engine_command_layer`
- [`search`](search-controller.md)
