"""Serialize FPGA transactions and recover the UART stream with BREAK."""

import threading
import time
from collections.abc import Callable

from software.engine.protocol import (
    AckResponse,
    BuildInfoResponse,
    Command,
    DebugStatResponse,
    ErrorResponse,
    PerftResultResponse,
    SearchResultResponse,
    StatusResponse,
    cmd_get_status,
    cmd_kill,
    cmd_new_game,
    decode_response,
    response_payload_length,
)
from software.engine.transport import SerialByteTransport

SEARCH_TIMEOUT_SECONDS = 24 * 60 * 60
# BREAK restarts the DE1 SDRAM path. Startup time is negligible beside search
# time, so wait for board initialization instead of queuing across reset.
RESET_RECOVERY_SECONDS = 1.0
INITIAL_STATUS_TIMEOUT_SECONDS = 1.0
INITIALIZATION_ATTEMPTS = 3


class HostError(RuntimeError):
    """Raised for UCI-host-level errors."""


class FPGACommunicationError(HostError):
    """Raised when a transaction leaves the unframed byte stream at an unknown position."""


class FPGAClient:
    """Synchronous command/response client for the FPGA protocol."""

    def __init__(self, transport: SerialByteTransport, response_timeout: float = 10.0) -> None:
        """Start with an unsynchronized stream until initialize succeeds."""
        self.transport = transport
        self.response_timeout = response_timeout
        self._normal_command_lock = threading.Lock()
        self._synchronized = False

    @property
    def synchronized(self) -> bool:
        """Whether the next command can safely start on this byte stream."""
        return self._synchronized

    def close(self) -> None:
        """Invalidate the session before releasing the port."""
        self._synchronized = False
        self.transport.close()

    def _require_synchronized(self) -> None:
        """Reject commands after a failed or incomplete transaction."""
        if not self._synchronized:
            raise FPGACommunicationError("FPGA byte stream needs reset synchronization")

    def request(self, command: bytes):
        """Serialize an ordinary command and its reply."""
        with self._normal_command_lock:
            self._require_synchronized()
            return self._exchange(command, self.response_timeout)

    def search_request(self, command: bytes, command_sent: Callable[[], None] | None = None):
        """Notify the host when an in-flight search can accept Kill."""
        with self._normal_command_lock:
            self._require_synchronized()
            return self._exchange(command, SEARCH_TIMEOUT_SECONDS, search=True, command_sent=command_sent)

    def kill(self) -> None:
        """Interrupt the locked search transaction, which consumes the status reply."""
        self._require_synchronized()
        try:
            self.transport.write(cmd_kill())
        except Exception as exc:
            self._synchronized = False
            raise FPGACommunicationError(f"Could not send FPGA Kill command: {exc}") from exc

    @staticmethod
    def _expected_response(command: bytes, search: bool = False) -> tuple[type, ...]:
        """Return the only response classes valid for a completed command."""
        if not command:
            raise ValueError("FPGA command cannot be empty")
        try:
            opcode = Command(command[0])
        except ValueError as exc:
            raise ValueError(f"Unknown FPGA command opcode 0x{command[0]:02x}") from exc

        if opcode == Command.GET_STATUS or opcode == Command.KILL:
            expected = (StatusResponse,)
        elif opcode in {Command.SET_BOARD, Command.MAKE_MOVE, Command.NEW_GAME}:
            expected = (AckResponse,)
        elif opcode in {
            Command.SEARCH_DEPTH,
            Command.SEARCH_FIXED_TIME,
            Command.SEARCH_ON_CLOCK,
            Command.SEARCH_NODES,
        }:
            expected = (SearchResultResponse, StatusResponse) if search else (SearchResultResponse,)
        elif opcode == Command.PERFT:
            expected = (PerftResultResponse, StatusResponse) if search else (PerftResultResponse,)
        elif opcode == Command.GET_SEARCH_RESULT:
            expected = (SearchResultResponse,)
        elif opcode == Command.GET_DEBUG_STAT:
            expected = (DebugStatResponse,)
        elif opcode == Command.GET_BUILD_INFO:
            expected = (BuildInfoResponse,)
        else:
            raise ValueError(f"No response contract for FPGA opcode 0x{opcode:02x}")
        return (*expected, ErrorResponse)

    def _exchange(
        self,
        command: bytes,
        timeout: float,
        search: bool = False,
        command_sent: Callable[[], None] | None = None,
    ):
        """Perform one transaction and poison the stream after any ambiguous failure."""
        expected = self._expected_response(command, search=search)
        try:
            self.transport.write(command)
            if command_sent is not None:
                command_sent()
            # Only the header can take a full search. Once it arrives, a
            # truncated payload must fail on the normal serial deadline.
            header = self.transport.read_exact(1, timeout)
            length = response_payload_length(header[0])
            payload = self.transport.read_exact(length, self.response_timeout if search else timeout)
            response = decode_response(header + payload)
        except Exception as exc:
            self._synchronized = False
            raise FPGACommunicationError(
                f"FPGA transaction 0x{command[0]:02x} failed; byte-stream position is unknown: {exc}"
            ) from exc
        if not isinstance(response, expected):
            self._synchronized = False
            raise FPGACommunicationError(
                f"FPGA command 0x{command[0]:02x} returned unexpected {type(response).__name__}"
            )
        return response

    def _remote_reset(self) -> None:
        """Clear queued host bytes, hold FPGA reset with BREAK, and discard the interrupted reply."""
        self._synchronized = False
        self.transport.reset_output_buffer()
        self.transport.reset_input_buffer()
        self.transport.send_break()
        time.sleep(RESET_RECOVERY_SECONDS)
        # Drain interrupted replies after recovery, including bytes that were
        # still in the USB/serial receive path when BREAK finished.
        self.transport.reset_input_buffer()

    def initialize(self) -> None:
        """Deterministically reset, verify, and initialize the FPGA command stream."""
        last_error: Exception | None = None
        with self._normal_command_lock:
            for _attempt in range(INITIALIZATION_ATTEMPTS):
                try:
                    self._remote_reset()
                    # The command is deliberately queued only after the recovery
                    # delay, when SDRAM and every reset domain should be ready.
                    startup_timeout = max(INITIAL_STATUS_TIMEOUT_SECONDS, self.response_timeout)
                    status = self._exchange(cmd_get_status(), startup_timeout)
                    if (
                        not isinstance(status, StatusResponse)
                        or status.status != 0x01
                        or status.error != 0
                        or status.active_operation != 0
                    ):
                        raise FPGACommunicationError(f"FPGA reset verification returned unhealthy status: {status}")
                    response = self._exchange(cmd_new_game(), self.response_timeout)
                    if not isinstance(response, AckResponse):
                        raise FPGACommunicationError(f"FPGA New Game returned unexpected response: {response}")
                    self._synchronized = True
                    return
                except Exception as exc:
                    self._synchronized = False
                    last_error = exc
        raise HostError(
            f"Could not initialize FPGA after {INITIALIZATION_ATTEMPTS} reset attempts: {last_error}"
        ) from last_error
