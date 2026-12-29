"""UCI host process for the FPGA Chess engine."""

from __future__ import annotations

import argparse
import logging
import math
import os
import sys
import threading
import time
from collections.abc import Iterable
from pathlib import Path
from typing import Any

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from software.engine.client import FPGAClient, FPGACommunicationError, HostError
from software.engine.protocol import (
    BAUD_RATE,
    MATE_SCORE,
    MATE_THRESHOLD,
    TIME_MAX_MS,
    AckResponse,
    BuildInfoResponse,
    DebugStatAddress,
    DebugStatResponse,
    ErrorResponse,
    PerftResultResponse,
    SearchResultResponse,
    StatusResponse,
    cmd_get_build_info,
    cmd_get_debug_stat,
    cmd_get_search_result,
    cmd_get_status,
    cmd_make_move,
    cmd_new_game,
    cmd_perft,
    cmd_set_board,
    move_to_uci,
)
from software.engine.search_metadata import SEARCH_STAT_PHASES
from software.engine.transport import (
    SerialByteTransport,
    SerialDependencyError,
    SerialTimeoutError,
    describe_serial_ports,
    list_serial_ports,
)
from software.engine.uci_commands import (
    DEFAULT_MOVE_OVERHEAD_MS,
    ParsedGoCommand,
    parse_go_command,
    parse_position_args,
    split_command_line,
)


class FPGAUCIHost:
    def __init__(
        self,
        port: str | None,
        baudrate: int,
        response_timeout: float,
        logger: logging.Logger,
    ) -> None:
        try:
            import chess
        except ImportError as exc:
            raise HostError("Install python-chess to run the UCI host; legality validation is required.") from exc

        self.chess = chess
        self.port = port
        self.baudrate = baudrate
        self.response_timeout = response_timeout
        self.logger = logger
        self.client: FPGAClient | None = None
        self.build_info: BuildInfoResponse | None = None
        self.board = chess.Board()
        self.position_synced = False
        self._result_board = None
        self.ponder_enabled = False
        self.move_overhead_ms = DEFAULT_MOVE_OVERHEAD_MS
        self.debug = False
        self._stdout_lock = threading.Lock()
        self._search_lock = threading.Lock()
        self._search_thread: threading.Thread | None = None
        self._search_active = False
        self._hardware_search_inflight = False
        self._hardware_kill_requested = False
        self._search_is_ponder = False
        self._stop_event = threading.Event()
        self._ponderhit_event = threading.Event()

    def emit(self, line: str) -> None:
        with self._stdout_lock:
            print(line, flush=True)

    def connect(self) -> FPGAClient:
        if self.client is not None and not self.client.synchronized:
            self._invalidate_client()
        if self.client is None:
            transport = SerialByteTransport(
                port=self.port,
                baudrate=self.baudrate,
                interactive_port_select=False,
            )
            client = FPGAClient(transport, response_timeout=self.response_timeout)
            try:
                # Every new OS connection begins from a deterministic BREAK;
                # an unframed stream cannot otherwise prove its byte position.
                client.initialize()
            except Exception:
                client.close()
                raise
            self.client = client
            self.position_synced = False
            self.logger.info("Connected to FPGA serial port %s at %d baud", transport.port, self.baudrate)
        return self.client

    def _position_cache_valid(self) -> bool:
        """Return whether the cached history belongs to the live synchronized client."""
        return self.position_synced and self.client is not None and self.client.synchronized

    def _invalidate_client(self) -> None:
        """Drop an uncertain connection and require a full board resync after reconnect."""
        client = self.client
        self.client = None
        self.build_info = None
        self._result_board = None
        self.position_synced = False
        if client is not None:
            try:
                client.close()
            except Exception:
                self.logger.exception("Failed to close invalid FPGA connection")

    def close(self) -> None:
        self.stop_search(wait=True)
        if self.client is not None:
            self.client.close()
            self.client = None
            self.build_info = None
        self._result_board = None
        self.position_synced = False

    def stop_search(self, wait: bool = False) -> None:
        thread: threading.Thread | None
        with self._search_lock:
            active = self._search_active
            hardware_inflight = self._hardware_search_inflight
            thread = self._search_thread
            kill_needed = active and hardware_inflight and not self._hardware_kill_requested
            if active:
                self._stop_event.set()
            if kill_needed:
                self._hardware_kill_requested = True
        if kill_needed and self.client is not None:
            try:
                self.client.kill()
            except Exception as exc:
                if isinstance(exc, FPGACommunicationError):
                    self._invalidate_client()
                self.emit(f"info string stop failed: {exc}")
                self.logger.exception("Failed to send kill")
        if wait and thread is not None:
            thread.join()

    def handle_line(self, line: str) -> bool:
        stripped = line.strip()
        parsed = split_command_line(line)
        if parsed is None:
            return True
        command, args = parsed
        try:
            if command == "uci":
                self._handle_uci()
            elif command == "help":
                self._handle_help()
            elif command == "debug":
                if args and args[0].lower() in {"on", "off"}:
                    self.debug = args[0].lower() == "on"
                else:
                    self._handle_debug_command(args)
            elif command == "isready":
                self._handle_isready()
            elif command == "setoption":
                self._handle_setoption(args)
            elif command == "register":
                pass
            elif command == "ucinewgame":
                self._handle_ucinewgame()
            elif command == "position":
                self._handle_position(args)
            elif command == "go":
                self._handle_go(args)
            elif command == "stop":
                self.stop_search(wait=False)
            elif command == "ponderhit":
                self._handle_ponderhit()
            elif command == "quit":
                self.close()
                return False
            else:
                self.emit(f"info string unknown command: {command}")
        except FPGACommunicationError as exc:
            self._invalidate_client()
            self.emit(f"info string communication error: {exc}")
            self.logger.exception("UCI command lost FPGA synchronization: %s", stripped)
        except Exception as exc:
            self.emit(f"info string error: {exc}")
            self.logger.exception("UCI command failed: %s", stripped)
        return True

    def _handle_uci(self) -> None:
        self.emit("id name FPGA Chess")
        self.emit("id author Emet Behrendt")
        self.emit("option name Ponder type check default false")
        self.emit(f"option name Move Overhead type spin default {DEFAULT_MOVE_OVERHEAD_MS} min 0 max {TIME_MAX_MS}")
        self.emit("uciok")

    def _handle_help(self) -> None:
        """Print the supported host commands for interactive use."""
        self.emit(
            "info string commands: uci, isready, setoption, ucinewgame, position, "
            "go, stop, ponderhit, quit, debug, help"
        )
        self.emit("info string use 'debug help' for diagnostics")

    def _handle_isready(self) -> None:
        """Report readiness only after a clean FPGA status response."""
        if self._is_search_active():
            self.emit("readyok")
            return
        try:
            client = self.connect()
            response = client.request(cmd_get_status())
            if not isinstance(response, StatusResponse):
                self.emit(f"info string hardware not ready: unexpected status response: {response}")
                return
            if response.error_latched:
                self.emit(f"info string engine error latched: {response.error}")
                return
            if not response.ready or response.search_active or response.output_pending:
                self.emit(f"info string hardware not ready: status=0x{response.status:02x}")
                return
        except Exception as exc:
            if isinstance(exc, FPGACommunicationError):
                self._invalidate_client()
            self.emit(f"info string hardware not ready: {exc}")
            self.logger.exception("Readiness check failed")
            return
        self.emit("readyok")

    def _handle_setoption(self, args: list[str]) -> None:
        lowered = [arg.lower() for arg in args]
        if "name" not in lowered:
            return
        name_idx = lowered.index("name") + 1
        value_idx = lowered.index("value") if "value" in lowered else len(args)
        name = " ".join(args[name_idx:value_idx]).lower()
        value = " ".join(args[value_idx + 1 :]) if value_idx < len(args) else ""

        if name == "ponder":
            if value.lower() not in {"true", "false"}:
                raise HostError("Ponder must be true or false")
            self.ponder_enabled = value.lower() == "true"
        elif name == "move overhead":
            try:
                move_overhead_ms = int(value)
            except ValueError as exc:
                raise HostError("Move Overhead must be an integer") from exc
            if not 0 <= move_overhead_ms <= TIME_MAX_MS:
                raise HostError(f"Move Overhead must be between 0 and {TIME_MAX_MS}")
            self.move_overhead_ms = move_overhead_ms
        elif self.debug:
            self.emit(f"info string unknown option ignored: {name}")

    def _handle_ucinewgame(self) -> None:
        self.stop_search(wait=True)
        self.board = self.chess.Board()
        self.position_synced = False
        self._request_ack(self.connect(), cmd_new_game(), "ucinewgame")
        self._result_board = None
        self.position_synced = True

    def _handle_debug_command(self, args: list[str]) -> None:
        """Handle manual diagnostics requested through the UCI debug command."""
        if not args or args[0].lower() in {"help", "?"}:
            self.emit("info string debug commands: build, status, latency [count], result, stats, board, sync, reset")
            return

        subcommand = args[0].lower()
        if subcommand == "board":
            self._debug_board()
            return
        if subcommand == "reset":
            self._debug_reset()
            return
        if self._is_search_active():
            raise HostError("FPGA diagnostics are unavailable while search is active")
        if subcommand == "sync":
            self._debug_sync()
            return
        if subcommand == "status":
            self._debug_status()
            return
        if subcommand == "build":
            self._debug_build()
            return
        if subcommand == "latency":
            self._debug_latency(args[1:])
            return
        if subcommand == "result":
            self._debug_result()
            return
        if subcommand == "stats":
            self._debug_stats()
            return
        raise HostError(f"unknown debug command '{args[0]}'; use 'debug help'")

    def _debug_board(self) -> None:
        """Print the local board used for legality checking."""
        self.emit("-------------------")
        for rank, row in zip(range(8, 0, -1), str(self.board).splitlines()):
            self.emit(f"{rank} | {row}")
        self.emit("  +----------------")
        self.emit("    a b c d e f g h")
        self.emit(f"FEN: {self.board.fen()}")
        self.emit("-------------------")

    def _debug_reset(self) -> None:
        """Reset the FPGA protocol and require a subsequent position replay."""
        self.stop_search(wait=True)
        self.position_synced = False
        if self.client is None:
            self.connect()
        else:
            self.client.initialize()
        self.build_info = None
        self._result_board = None
        self.emit("info string reset sent")

    def _debug_sync(self) -> None:
        """Replay the complete local position, including repetition history."""
        self.position_synced = False
        self._sync_position(self.board)
        self.emit("info string position synchronized")

    def _debug_status(self) -> None:
        """Print the decoded FPGA status response."""
        response = self.connect().request(cmd_get_status())
        if not isinstance(response, StatusResponse):
            raise HostError(f"status returned unexpected response: {response}")
        self.emit(
            "info string status "
            f"ready={int(response.ready)} search_active={int(response.search_active)} "
            f"output_pending={int(response.output_pending)} error={self._enum_name(response.error)} "
            f"operation={response.active_operation}"
        )

    def _debug_build(self) -> None:
        """Print immutable metadata from the connected FPGA image."""
        response = self._get_build_info()
        self.emit(
            f"info string build id={response.build_id:016x} threads={response.thread_count} "
            f"clock_hz={response.clock_frequency_hz} stack_depth={response.search_stack_depth}"
        )

    def _debug_latency(self, args: list[str]) -> None:
        """Measure end-to-end status transaction latency."""
        count = int(args[0]) if args else 100
        if len(args) > 1 or not 100 <= count <= 1000:
            raise HostError("debug latency count must be between 100 and 1000")
        client = self.connect()
        samples: list[float] = []
        for _ in range(count):
            started = time.perf_counter()
            response = client.request(cmd_get_status())
            samples.append((time.perf_counter() - started) * 1000.0)
            if not isinstance(response, StatusResponse):
                raise HostError(f"latency probe returned unexpected response: {response}")
        ordered = sorted(samples)
        p95 = ordered[math.ceil(0.95 * count) - 1]
        median = (ordered[(count - 1) // 2] + ordered[count // 2]) / 2.0
        self.emit(
            f"info string latency count={count} min_ms={ordered[0]:.3f} "
            f"median_ms={median:.3f} p95_ms={p95:.3f}"
        )

    def _debug_result(self) -> None:
        """Print the FPGA's cached search result."""
        response = self.connect().request(cmd_get_search_result())
        if isinstance(response, SearchResultResponse):
            reason = self._enum_name(response.end_reason)
            # Cached results survive position changes and may be empty after reset.
            move = "0000" if response.best_move.is_null else self._format_bestmove(
                response.best_move, self._result_board
            )
            self.emit(
                f"info string result move={move} score={response.score} nodes={response.nodes} "
                f"depth={response.completed_depth} end={reason}"
            )
            return
        if isinstance(response, ErrorResponse):
            self.emit(f"info string result error={self._enum_name(response.error)}")
            return
        raise HostError(f"result returned unexpected response: {response}")

    def _read_debug_stat(self, address: int) -> int:
        """Read one statistic and verify that the FPGA echoed its address."""
        response = self.connect().request(cmd_get_debug_stat(address))
        if not isinstance(response, DebugStatResponse) or response.address != address:
            raise HostError(f"stat {address} returned unexpected response: {response}")
        return response.value

    def _debug_stats(self) -> None:
        """Print aggregate and per-thread FPGA search statistics."""
        move_overflow = self._read_debug_stat(DebugStatAddress.MOVE_OVERFLOW)
        self.emit(f"info string move memory overflow={move_overflow}")
        if not self._read_debug_stat(DebugStatAddress.ENABLED):
            self.emit("info string search statistics disabled in this FPGA build")
            return
        thread_count = self._read_debug_stat(DebugStatAddress.THREAD_COUNT)
        phase_count = self._read_debug_stat(DebugStatAddress.PHASE_COUNT)
        if phase_count != len(SEARCH_STAT_PHASES):
            raise HostError(f"FPGA reports unsupported search phase count {phase_count}")
        tt_lookups = self._read_debug_stat(DebugStatAddress.TT_LOOKUPS)
        tt_hits = self._read_debug_stat(DebugStatAddress.TT_HITS)
        cache_lookups = self._read_debug_stat(DebugStatAddress.TT_CACHE_LOOKUPS)
        cache_hits = self._read_debug_stat(DebugStatAddress.TT_CACHE_HITS)
        tt_rate = 100.0 * tt_hits / tt_lookups if tt_lookups else 0.0
        cache_rate = 100.0 * cache_hits / cache_lookups if cache_lookups else 0.0
        self.emit(f"info string TT hits={tt_hits} lookups={tt_lookups} hit_rate={tt_rate:.2f}%")
        self.emit(
            f"info string TT cache hits={cache_hits} lookups={cache_lookups} "
            f"hit_rate={cache_rate:.2f}%"
        )
        for thread_id in range(thread_count):
            values = [
                f"{name}={self._read_debug_stat(DebugStatAddress.PHASE_BASE + thread_id * phase_count + phase)}"
                for phase, name in enumerate(SEARCH_STAT_PHASES)
            ]
            self.emit(f"info string search thread={thread_id} cycles " + " ".join(values))

    def _handle_position(self, args: list[str]) -> None:
        if self._is_search_active():
            raise HostError("Cannot change position while search is active")
        board = self._validate_position(args)
        self._sync_position(board)
        self.board = board

    def _sync_position(self, board: Any) -> None:
        """Replay from the root unless the live board is a prefix of this history."""
        base_fen = board.root().fen()
        previous = self.board.move_stack
        extends = (
            self._position_cache_valid()
            and self.board.root().fen() == base_fen
            and board.move_stack[:len(previous)] == previous
        )
        if extends and len(board.move_stack) == len(previous):
            return
        client = self.connect()
        self.position_synced = False
        if not extends:
            self._request_ack(client, cmd_set_board(base_fen), "set board")
        start = len(previous) if extends else 0
        for move in board.move_stack[start:]:
            uci = move.uci()
            self._request_ack(client, cmd_make_move(uci), f"make move {uci}")
        self.position_synced = True

    def _validate_position(self, args: list[str]) -> Any:
        """Build the complete local game history before performing hardware I/O."""
        try:
            base_fen, move_tokens = parse_position_args(args)
            board = self.chess.Board(base_fen)
        except ValueError as exc:
            raise HostError(str(exc)) from exc
        status = board.status()
        if status != self.chess.STATUS_VALID:
            reasons = ", ".join(
                flag.lower().replace("_", " ")
                for flag in self.chess.Status(status).name.split("|")
            )
            raise HostError(f"Invalid FEN: {reasons}")
        for move_token in move_tokens:
            try:
                move = board.parse_uci(move_token)
            except ValueError as exc:
                raise HostError(f"Illegal move in position command: {move_token}") from exc
            if not move:
                raise HostError(f"Illegal move in position command: {move_token}")
            board.push(move)
        return board

    def _handle_go(self, args: list[str]) -> None:
        if self._is_search_active():
            self.emit("info string search already active")
            return
        parsed = self._build_go_command(args)
        if not self._position_cache_valid():
            self._sync_position(self.board)
        board_snapshot = self.board.copy(stack=False)
        self._stop_event.clear()
        self._ponderhit_event.clear()

        target = self._perft_divide_worker if parsed.is_perft else self._search_worker
        worker_args = (
            (parsed.command[1], board_snapshot)
            if parsed.is_perft
            else (
                parsed.command,
                board_snapshot,
                parsed.wait_for_stop,
                parsed.is_ponder,
                parsed.resume_command,
            )
        )
        thread = threading.Thread(
            target=target,
            args=worker_args,
            daemon=True,
        )
        with self._search_lock:
            self._search_active = True
            self._search_is_ponder = parsed.is_ponder
            self._search_thread = thread
        thread.start()

    def _build_go_command(self, args: list[str]) -> ParsedGoCommand:
        """Use the connected image's maximum depth for explicit and ponder searches."""
        max_depth = self._get_build_info().search_stack_depth - 1
        parsed = parse_go_command(args, self.board.turn, max_depth, self.move_overhead_ms)
        if self.debug:
            for warning in parsed.warnings:
                self.emit(f"info string {warning}")
        return parsed

    def _handle_ponderhit(self) -> None:
        """Convert the live speculative search into an ordinary timed search."""
        with self._search_lock:
            if not self._search_active or not self._search_is_ponder or self._stop_event.is_set():
                return
            first_hit = not self._ponderhit_event.is_set()
            self._ponderhit_event.set()
            hardware_inflight = self._hardware_search_inflight
            kill_needed = first_hit and hardware_inflight and not self._hardware_kill_requested
            if kill_needed:
                self._hardware_kill_requested = True
        if kill_needed and self.client is not None:
            try:
                self.client.kill()
            except Exception as exc:
                if isinstance(exc, FPGACommunicationError):
                    self._invalidate_client()
                self.emit(f"info string ponderhit failed: {exc}")
                self.logger.exception("Failed to stop ponder search on ponderhit")

    def _search_worker(
        self,
        command: bytes,
        board_snapshot: Any,
        wait_for_stop: bool,
        is_ponder: bool,
        resume_command: bytes | None,
    ) -> None:
        response = None

        def log_failure(reason: str, *, exc_info: bool = False) -> None:
            """Record failed searches even when the match runner discards UCI diagnostics."""
            self.logger.error(
                "%s fen=%s command=%s response=%r", reason,
                board_snapshot.fen() if board_snapshot is not None else "unavailable",
                command.hex(), response, exc_info=exc_info,
            )

        released = False

        def release_search() -> None:
            """Release this search once, without clearing a successor's state."""
            nonlocal released
            if not released:
                self._clear_search_state()
                released = True

        try:
            client = self.connect()
            search_start = time.monotonic()
            response = client.search_request(
                command,
                command_sent=lambda: self._mark_hardware_search_started(client, honor_ponderhit=is_ponder),
            )
            search_elapsed = time.monotonic() - search_start
            self._mark_hardware_search_finished()

            if is_ponder:
                response, search_elapsed = self._finish_ponder_search(
                    client,
                    response,
                    resume_command,
                    search_elapsed,
                )
            elif wait_for_stop and not self._stop_event.is_set():
                self._stop_event.wait()
            if isinstance(response, StatusResponse):
                response = self._get_killed_search_result()
            if isinstance(response, SearchResultResponse):
                self._result_board = board_snapshot
            # A canceled speculative search may stop before proving any legal move.
            # Its UCI completion is discarded by the consumer, not used as a played move.
            canceled_ponder = is_ponder and self._stop_event.is_set() and not self._ponderhit_event.is_set()
            # UCI consumers may submit a new position as soon as bestmove is printed.
            # The FPGA response is complete here, so release the host search state first.
            release_search()
            if isinstance(response, SearchResultResponse):
                if canceled_ponder and response.best_move.is_null:
                    self.emit("bestmove 0000")
                else:
                    self._emit_search_result(response, board_snapshot, search_elapsed)
            elif response is None:
                log_failure("Missing search result")
                self.emit("bestmove 0000")
            elif isinstance(response, ErrorResponse):
                log_failure("Hardware search error")
                self.emit(f"info string hardware error: {response.error}")
                self.emit("bestmove 0000")
            else:
                log_failure("Unexpected search response")
                self.emit(f"info string unexpected search response: {response}")
                self.emit("bestmove 0000")
        except FPGACommunicationError as exc:
            self._invalidate_client()
            release_search()
            self.emit(f"info string search failed: {exc}")
            log_failure("Search worker lost FPGA synchronization", exc_info=True)
            self.emit("bestmove 0000")
        except Exception as exc:
            release_search()
            self.emit(f"info string search failed: {exc}")
            log_failure("Search worker failed", exc_info=True)
            self.emit("bestmove 0000")
        finally:
            release_search()

    def _finish_ponder_search(
        self,
        client: FPGAClient,
        response: Any,
        resume_command: bytes | None,
        ponder_elapsed: float,
    ) -> tuple[Any, float]:
        """Wait for the ponder decision and restart the saved limit after a hit."""
        if isinstance(response, SearchResultResponse):
            while not self._stop_event.is_set() and not self._ponderhit_event.is_set():
                self._stop_event.wait(0.05)
            return response, ponder_elapsed

        if not isinstance(response, StatusResponse):
            return response, ponder_elapsed
        if self._stop_event.is_set() or not self._ponderhit_event.is_set():
            return response, ponder_elapsed
        if resume_command is None:
            raise HostError("ponder search has no command to resume on ponderhit")

        search_start = time.monotonic()
        resumed = client.search_request(
            resume_command,
            command_sent=lambda: self._mark_hardware_search_started(client, honor_ponderhit=False),
        )
        self._mark_hardware_search_finished()
        return resumed, time.monotonic() - search_start

    def _clear_search_state(self) -> None:
        """Mark a completed host search idle before exposing its terminal UCI output."""
        with self._search_lock:
            self._hardware_search_inflight = False
            self._hardware_kill_requested = False
            self._search_active = False
            self._search_is_ponder = False
            self._search_thread = None

    def _mark_hardware_search_finished(self) -> None:
        """Clear only the in-band search transaction flags."""
        with self._search_lock:
            self._hardware_search_inflight = False
            self._hardware_kill_requested = False

    def _mark_hardware_search_started(self, client: FPGAClient, honor_ponderhit: bool = False) -> None:
        """Publish a completed search write and honor any stop that raced ahead of it."""
        with self._search_lock:
            self._hardware_search_inflight = True
            self._hardware_kill_requested = False
            kill_already_requested = self._stop_event.is_set() or (
                honor_ponderhit and self._ponderhit_event.is_set()
            )
            if kill_already_requested:
                self._hardware_kill_requested = True
        if kill_already_requested:
            client.kill()

    def _perft_divide_worker(self, depth: int, board_snapshot: Any) -> None:
        """Run FPGA perft below each locally generated root move and print a divide table."""
        total_nodes = 1 if depth == 0 else 0
        perft_complete = False
        try:
            client = self.connect()
            if depth > 0:
                self.position_synced = False
                root_moves = sorted(
                    board_snapshot.legal_moves,
                    key=lambda move: self._perft_root_move_key(board_snapshot, move),
                )
                for move in root_moves:
                    if self._stop_event.is_set():
                        break
                    child_board = board_snapshot.copy(stack=False)
                    child_board.push(move)
                    self._request_ack(client, cmd_set_board(child_board.fen()), f"perft setup {move.uci()}")
                    with self._search_lock:
                        if self._stop_event.is_set():
                            break
                    response = client.search_request(
                        cmd_perft(depth - 1),
                        command_sent=lambda: self._mark_hardware_search_started(client),
                    )
                    self._mark_hardware_search_finished()
                    if isinstance(response, StatusResponse) and self._stop_event.is_set():
                        self._raise_for_hardware_error(response, "perft stop")
                        break
                    if not isinstance(response, PerftResultResponse):
                        self._raise_for_hardware_error(response, f"perft {move.uci()}")
                        raise HostError(f"perft {move.uci()} returned unexpected response: {response}")
                    total_nodes += response.nodes
                    self.emit(f"{move.uci()}: {response.nodes}")
            perft_complete = not self._stop_event.is_set()
        except Exception as exc:
            if isinstance(exc, FPGACommunicationError):
                self._invalidate_client()
            self.emit(f"info string perft failed: {exc}")
            self.logger.exception("Perft divide worker failed")
        finally:
            try:
                if depth > 0:
                    self._sync_position(self.board)
            except Exception as exc:
                if isinstance(exc, FPGACommunicationError):
                    self._invalidate_client()
                self.position_synced = False
                self.emit(f"info string perft position restore failed: {exc}")
                self.logger.exception("Failed to restore position after perft divide")
            finally:
                self._clear_search_state()
        # Emit completion only after restoring the position and releasing the search state.
        if perft_complete and self.position_synced:
            self.emit(f"Nodes searched: {total_nodes}")

    def _perft_root_move_key(self, board: Any, move: Any) -> tuple[int, int, int, int, int]:
        """Keep divide output stable, listing pawn pushes before the remaining root moves."""
        piece = board.piece_at(move.from_square)
        if piece is not None and piece.piece_type == self.chess.PAWN:
            distance = abs(move.to_square - move.from_square)
            pawn_group = 0 if distance == 8 else 1 if distance == 16 else 2
            return 0, pawn_group, move.from_square, move.to_square, move.promotion or 0
        return 1, 0, move.from_square, move.to_square, move.promotion or 0

    def _emit_search_result(
        self, response: SearchResultResponse, board_snapshot: Any, elapsed_seconds: float | None = None
    ) -> None:
        """Emit the standard UCI result fields, including host-measured throughput when available."""
        nps = ""
        elapsed = ""
        if elapsed_seconds is not None:
            elapsed = f" time {int(elapsed_seconds * 1000)}"
            nps = f" nps {int(response.nodes / max(elapsed_seconds, 1e-9))}"
        # Preserve the invalid raw value for diagnosis instead of silently
        # presenting the clamped mate distance as an ordinary engine result.
        if abs(response.score) > MATE_SCORE:
            self.emit(f"info string invalid FPGA mate score raw={response.score}; clamping mate distance")
            self.logger.error(
                "Invalid FPGA mate score raw=%d depth=%d nodes=%d move=%s fen=%s",
                response.score, response.completed_depth, response.nodes, response.best_move,
                board_snapshot.fen() if board_snapshot is not None else "unavailable",
            )
        score_kind, score_value = self._eval_score_to_uci(response.score)
        if board_snapshot is not None and board_snapshot.is_checkmate():
            score_kind, score_value = "mate", 0
        self.emit(
            f"info depth {response.completed_depth} score {score_kind} {score_value}{elapsed} nodes {response.nodes}{nps}"
        )
        bestmove = self._format_bestmove(response.best_move, board_snapshot)
        pondermove = self._format_ponder_move(response.ponder_move, bestmove, board_snapshot)
        suffix = f" ponder {pondermove}" if pondermove is not None else ""
        self.emit(f"bestmove {bestmove}{suffix}")

    def _format_ponder_move(self, move: Any, bestmove: str, board_snapshot: Any) -> str | None:
        """Return a legal PV reply for UCI output, or omit an unusable hint."""
        if move.is_null or bestmove == "0000" or board_snapshot is None:
            return None
        try:
            child = board_snapshot.copy(stack=False)
            child.push_uci(bestmove)
            return self._format_bestmove(move, child)
        except (HostError, ValueError, TypeError):
            return None

    @staticmethod
    def _eval_score_to_centipawns(score: int) -> int:
        """Convert the FPGA's signed 1/128-pawn score to rounded UCI centipawns."""
        magnitude = (abs(score) * 100 + 64) // 128
        return magnitude if score >= 0 else -magnitude

    @staticmethod
    def _eval_score_to_uci(score: int) -> tuple[str, int]:
        """Convert an FPGA score to UCI's centipawn or signed mate representation."""
        if abs(score) >= MATE_THRESHOLD:
            # UCI mate values are whole moves, while the hardware stores the
            # distance from the root in plies. Both one and two plies mean mate
            # in one move from the root player's perspective.
            # An out-of-range magnitude has no valid mate distance. Report the
            # minimum nonzero distance without letting subtraction flip its sign.
            moves = 1 if abs(score) > MATE_SCORE else (MATE_SCORE - abs(score) + 2) // 2
            return "mate", moves if score > 0 else -moves
        return "cp", FPGAUCIHost._eval_score_to_centipawns(score)

    def _get_killed_search_result(self) -> SearchResultResponse | None:
        """Fetch the cached result while this search still owns the connection."""
        try:
            response = self.connect().request(cmd_get_search_result())
            if isinstance(response, SearchResultResponse):
                return response
        except Exception as exc:
            if isinstance(exc, FPGACommunicationError):
                self._invalidate_client()
            self.logger.exception("Failed to fetch cached search result after kill")
            self.emit(f"info string cached result unavailable after stop: {exc}")
        return None

    def _format_bestmove(self, move: Any, board_snapshot: Any) -> str:
        """Convert a hardware move and reject any non-null move that is illegal at the root."""
        if move.is_null:
            if board_snapshot is not None and any(board_snapshot.legal_moves):
                raise HostError(f"FPGA returned null bestmove for non-terminal position {board_snapshot.fen()}")
            return "0000"
        if board_snapshot is None:
            raise HostError("FPGA returned a non-null bestmove without a position to validate it")
        promote = False
        piece = board_snapshot.piece_at(move.from_square)
        if piece is not None and piece.piece_type == self.chess.PAWN:
            to_rank = self.chess.square_rank(move.to_square)
            promote = to_rank in (0, 7)
        encoded = move_to_uci(move, promote=promote)
        if self.chess.Move.from_uci(encoded) not in board_snapshot.legal_moves:
            raise HostError(f"FPGA returned illegal bestmove {encoded} for {board_snapshot.fen()}")
        return encoded

    def _raise_for_hardware_error(self, response: Any, context: str) -> None:
        """Convert explicit FPGA error responses into contextual host errors."""
        if isinstance(response, ErrorResponse):
            raise HostError(f"{context} failed with hardware error {response.error}")
        if isinstance(response, StatusResponse) and response.error_latched:
            raise HostError(f"{context} left hardware error latched: {response.error}")

    def _request_ack(self, client: FPGAClient, command: bytes, context: str) -> AckResponse:
        """Run a mutating command and require a successful acknowledgement."""
        response = client.request(command)
        self._raise_for_hardware_error(response, context)
        if not isinstance(response, AckResponse):
            raise HostError(f"{context} returned unexpected response: {response}")
        return response

    def _get_build_info(self) -> BuildInfoResponse:
        """Read and cache immutable metadata for the connected FPGA image."""
        client = self.connect()
        if self.build_info is None:
            response = client.request(cmd_get_build_info())
            if not isinstance(response, BuildInfoResponse):
                raise HostError(f"build information returned unexpected response: {response}")
            self.build_info = response
        return self.build_info

    def _is_search_active(self) -> bool:
        with self._search_lock:
            return self._search_active

    @staticmethod
    def _enum_name(value: Any) -> str:
        """Return a stable lower-case diagnostic name for known protocol enums."""

        name = getattr(value, "name", None)
        return name.lower() if isinstance(name, str) else str(value)


def _configure_logging(log_path: str | None, verbose: bool) -> logging.Logger:
    logger = logging.getLogger("fpga_chess_uci")
    logger.setLevel(logging.DEBUG if verbose else logging.INFO)
    handler: logging.Handler
    if log_path:
        handler = logging.FileHandler(log_path, encoding="utf-8")
    elif verbose:
        handler = logging.StreamHandler(sys.stderr)
    else:
        handler = logging.NullHandler()
    handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(message)s"))
    logger.handlers[:] = [handler]
    return logger


def _input_lines() -> Iterable[str]:
    """Read editable command lines from a terminal while preserving piped UCI input."""
    if not sys.stdin.isatty():
        yield from sys.stdin
        return

    try:
        # Importing readline makes input() provide editing and command history on
        # platforms that expose GNU readline without changing normal UCI pipes.
        import readline  # noqa: F401
    except ImportError:
        pass

    while True:
        try:
            yield input()
        except EOFError:
            return


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Run the FPGA Chess UCI host.")
    parser.add_argument(
        "--port",
        help="Serial port, for example COM5 or /dev/ttyUSB0. Defaults to FPGA_CHESS_PORT or USB UART auto-detection.",
    )
    parser.add_argument("--baud", type=int, default=BAUD_RATE, help=f"Serial baud rate. Default: {BAUD_RATE}.")
    parser.add_argument("--timeout", type=float, default=10.0, help="Non-search response timeout in seconds.")
    parser.add_argument("--list-ports", action="store_true", help="List detected serial ports and exit.")
    parser.add_argument("--log", default=os.environ.get("FPGA_CHESS_LOG"), help="Log file (defaults to FPGA_CHESS_LOG).")
    parser.add_argument("--verbose", action="store_true", help="Enable debug logging to stderr when --log is omitted.")
    args = parser.parse_args(argv)

    logger = _configure_logging(args.log, args.verbose)
    if args.list_ports:
        try:
            ports = list_serial_ports()
        except SerialDependencyError as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 2
        print(describe_serial_ports(ports) if ports else "No serial ports found.")
        return 0

    try:
        host = FPGAUCIHost(args.port, args.baud, args.timeout, logger)
    except HostError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    try:
        for line in _input_lines():
            if not host.handle_line(line):
                break
    except (SerialDependencyError, SerialTimeoutError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    finally:
        host.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
