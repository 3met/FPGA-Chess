# Engine (`engine`)

The engine accepts host commands over a ready/valid byte stream and returns responses over a second stream. The command layer uses `engine_protocol_defs` for the wire format and `engine_defs` for typed requests to search. [Host protocol](../../protocols/host-fpga-protocol.md)

| Module | Responsibility |
| --- | --- |
| [engine.sv](../../../hardware/rtl/engine/engine.sv) | Connects the transport byte streams, command layer, search, and external TT memory interface. |
| [engine_command_layer.sv](../../../hardware/rtl/engine/engine_command_layer.sv) | Parses bytes into typed requests and serializes responses. |
| [search.sv](../../../hardware/rtl/engine/search/search.sv) | Applies board commands and coordinates search, perft, and the shared pipelines. |

The [search controller](search/README.md) owns the active position and the [shared pipelines](pipelines/README.md) execute work for its threads.

## Byte streams

Each rising edge of `clk` transfers one byte in a direction when both its `valid` and `ready` are high. The producer asserts `valid` independently of `ready` and holds both the byte and `valid` until acceptance. A response may have gaps between bytes. Reset suppresses `rx_ready` and `tx_valid` and discards any pending response.

The [command layer](../../../hardware/rtl/engine/engine_command_layer.sv) advances its response index only on an accepted byte. It captures a debug statistic once per response so a stalled transfer cannot mix counter samples.

## Commands

The engine command byte and payload formats are defined in [host-fpga-protocol.md](../../protocols/host-fpga-protocol.md). The engine assumes command payloads are legal chess commands because the Python host validates UCI input before encoding FPGA commands.

The command layer runs on the engine clock and uses byte RAM for payloads and cached results, with shared scalar operand storage. `Set board` validates the complete payload before replaying board-update operations. Reset discards the current transaction and invalidates the cached result; scratch RAM and transaction metadata are overwritten before use rather than cleared.

## New Game Semantics

The New Game command follows UCI `ucinewgame` semantics. It clears active search state, the TT, repetition and move-ordering history, latched errors, and the cached result. It also resets the active board to the normal chess starting position and restarts shared search arbitration from fixed priorities. The host serializes commands; New Game does not flush transport FIFOs.

Reset uses the same serial starting-position setup before the controller accepts work, without emitting an unsolicited response. Metadata commands can be answered while initialization runs; board and search requests wait for the controller. Bulk storage is initialized serially or protected by reset validity state to avoid wide reset networks on search datapaths.
