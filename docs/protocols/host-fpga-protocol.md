# Host-FPGA Protocol

The host communicates with the FPGA as a single in-order byte stream. The host is responsible for UCI parsing, chess legality of incoming position and move commands, command serialization, and avoiding FIFO overflow.

Each command has an opcode and a fixed-size payload. Packets contain no request ID, payload length, or checksum. The host must serialize synchronous commands until completion or cancellation with Kill.

## UART Configuration

| Setting | Value |
| ------- | ----- |
| Baud rate | 2,000,000 |
| Data bits | 8 |
| Parity | None |
| Stop bits | 1 |
| Byte order | Little-endian for multi-byte scalar fields |

## Command Stream Rules

Every command starts with one opcode byte. Payload bytes immediately follow the opcode and have the fixed size shown in the command table.

At the [engine interface](../rtl/engine/README.md), a command or payload byte transfers on `rx_valid && rx_ready`. The transport holds `rx_data` and `rx_valid` while stalled. During payload reception, `rx_ready` accepts the next payload byte. Between bytes the parser keeps its position.

The host should send no normal command while the engine is searching. The expected mid-search communication is the in-band Kill command, UART BREAK for remote reset, or output-flow control.

The host validates an entire UCI position command before changing hardware state. Position synchronization is complete only after all required operations are acknowledged.

Kill stops an active search and produces one Status response after the controller retires. A Kill byte received while no search is active is ignored without a response; this prevents a late or repeated UCI `stop` from leaving a stale packet ahead of the next synchronous response.

## Commands

| Opcode | Command | Payload | Response |
| ------ | ------- | ------- | -------- |
| `0x00` | Get status | None | Status response. |
| `0x01` | Set board | `FullBoard` payload, 36 bytes | Ack/status response. |
| `0x02` | Make move | `Move`, 2 bytes | Ack/status response. |
| `0x04` | New game | None | Ack/status response. |
| `0x10` | Search depth | Depth, 1 byte | Search result when complete. |
| `0x11` | Search fixed time | `movetime`, `move_overhead`; two `TimeType` values, 6 bytes total | Search result when complete. |
| `0x12` | Search on clock | Side-to-move remaining time and increment, unsigned 16-bit `movestogo`, and `move_overhead`; 11 bytes total | Search result when complete. |
| `0x13` | Search nodes | `NodeCountType`, 5 bytes | Search result when complete. |
| `0x14` | Perft | Depth, 1 byte | Perft result when complete. |
| `0x1f` | Kill | None | Status response after search is stopped. |
| `0x20` | Get search result | None | Most recent search result. |
| `0x21` | Get debug statistic | Statistic address, 1 byte | Debug statistic response. |
| `0x22` | Get build information | None | Build information response. |

The command payload encodings are defined in [binary-encoding.md](binary-encoding.md).

Perft is a supported hardware command in the engine/controller protocol and is enabled in every RTL target.

`Set board` replaces the active position atomically.

`New game` follows UCI `ucinewgame` semantics. It clears search state, TT contents, repetition and move-ordering history, latched errors, and the cached result. It also resets the active board to the normal chess starting position. Commands remain serialized; New Game does not flush transport FIFOs.

Ack responses for Set Board, Make Move, and New Game are emitted only after the controller reports operation completion, not merely after request capture.

UART BREAK, defined as RX held low for at least 20 bit times, is the out-of-band reset signal. It holds the RX FIFO, engine, memory path, and transmitter in reset for the full interval.

The host must leave RX high for at least two bit times after BREAK before transmitting another byte and must wait for board memory to initialize. Normal command bytes, including `0x1f` Kill, remain in the byte stream because the same values may appear inside payloads.

Reset initializes the normal chess starting position before accepting controller work and emits no unsolicited response. Metadata queries can complete during initialization; board and search commands wait for initialization to finish.

Every Python host connection clears queued output, sends BREAK, waits for board initialization, drains delayed input from the interrupted session, verifies idle status, and starts a new game. A failed reset sequence is retried as a complete unit.

Because packets have no request ID, length field, or checksum, a timeout, partial response, malformed response, or response of the wrong type makes the byte-stream position unknowable. The host marks that connection unusable, closes it, and requires the next connection to complete the BREAK sequence before sending normal commands. It never retries an ambiguous command in place. Repeated UCI `stop` commands produce at most one in-band Kill byte for a search.

## Responses

Every response starts with a response-type byte followed by a fixed-size payload determined by the response type.

| Response Type | Name | Payload |
| ------------- | ---- | ------- |
| `0x80` | Status | Status byte, error byte, active operation byte. |
| `0x81` | Ack | Status byte. |
| `0x82` | Search result | Best move, score, node count, completed depth, end reason, and predicted reply. |
| `0x83` | Perft result | Node count and completed depth. |
| `0x84` | Debug statistic | Requested address followed by an unsigned 40-bit little-endian value. |
| `0x85` | Build information | Build ID, search-thread count, engine clock frequency, and search stack depth. |
| `0xff` | Error | Error byte and status byte. |

Build information payload:

| Field | Size | Encoding |
| ----- | ---- | -------- |
| Build ID | 8 bytes | Unsigned 64-bit little-endian fingerprint of the resolved synthesis target and its repository inputs. Identical inputs produce the same ID. |
| Search-thread count | 1 byte | Number of search contexts synthesized into the engine. |
| Engine clock frequency | 4 bytes | Unsigned little-endian frequency in hertz. |
| Search stack depth | 1 byte | Number of plies allocated per search thread. |

Debug statistic address ranges are:

| Addresses | Meaning |
| --------- | ------- |
| `0..2` | Statistics enablement, search-thread count, and phase count. |
| `3..6` | TT lookups, TT hits, cache probes, and cache hits. |
| `16..175` | Phase-cycle counts in thread-major order, starting at `16 + thread × phase_count`. |
| `176..181` | Noisy and quiet moves stored, destinations examined, candidates, history lookups, and generation cycles. |
| `182` | Sticky move-memory overflow flag. |
| `200..207` | Moves stored per bucket. |
| `208..215` | High-water mark per bucket. |
| `240..241` | Active board’s first-phase and endgame material/PST totals in the low `PstEvalScore` bits. |

Thread and TT counters reset when a search begins. Move-generation counters and overflow accumulate until New Game or reset. With detailed statistics disabled, configuration metadata, overflow, and the active material/PST totals remain available.

Search result payload:

| Field | Size | Encoding |
| ----- | ---- | -------- |
| Best move | 2 bytes | `Move`. |
| Score | 2 bytes | Signed little-endian `EvalScore`, side-to-move point-of-view at the searched root. |
| Node count | 5 bytes | `NodeCountType`. |
| Completed depth | 1 byte | Unsigned depth. |
| End reason | 1 byte | `0` normal, `1` depth limit, `2` time limit, `3` node limit, `4` killed, `5` error. |
| Ponder move | 2 bytes | `Move` containing the second move of the completed primary-thread PV, or the null move when unavailable. |

Search and perft both replace the cached result. Board setup, make-move, and metadata commands preserve it. Reset and New Game clear it.

Kill retains the best completed iteration and any associated predicted reply in the cached search result. If no iteration completed, it may retain a legal root move from partial work and omits the predicted reply when none is safely associated with that move.

Status byte bits:

| Bit | Meaning |
| --- | ------- |
| `0` | Engine ready for a new command. |
| `1` | Search active. |
| `2` | Output response pending. |
| `3` | Error latched. |
| `7:4` | Reserved zero. |

Error byte values:

| Value | Meaning |
| ----- | ------- |
| `0` | No error. |
| `1` | Unknown opcode. |
| `2` | Malformed payload or reserved bits were nonzero. |
| `3` | Reserved for RX overflow. The DE1-SoC handles this fault at board level. |
| `4` | Reserved for UART framing errors. The DE1-SoC handles this fault at board level. |
| `5` | Internal engine error. |

## Backpressure

The engine presents each response byte on `tx_data` with `tx_valid` high, even when `tx_ready` is low. A byte transfers only on `tx_valid && tx_ready`. The transport forwards the bytes in order. The host uses the response length to identify the end of a response because gaps between valid bytes are allowed.

If the RX FIFO is full, normal incoming bytes may be dropped and RX overflow is latched. A board-level framing or overflow error holds the engine inactive until BREAK because the command boundary can no longer be trusted. The host avoids overflow by serializing synchronous commands and not streaming commands faster than the FPGA can accept them. UART BREAK is still recognized when the FIFO is full.
