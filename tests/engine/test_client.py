"""Check UART reset, transaction ordering, and recovery from partial replies."""

import unittest
from unittest import mock

from software.engine.client import (
    FPGAClient,
    FPGACommunicationError,
    INITIALIZATION_ATTEMPTS,
    INITIAL_STATUS_TIMEOUT_SECONDS,
    RESET_RECOVERY_SECONDS,
    SEARCH_TIMEOUT_SECONDS,
)
from software.engine.protocol import (
    AckResponse,
    EngineError,
    StatusResponse,
    cmd_get_status,
    cmd_new_game,
    cmd_search_depth,
)
from software.engine.transport import SerialTimeoutError


class FPGAClientTests(unittest.TestCase):
    def test_remote_reset_waits_for_board_reinitialization(self):
        transport = mock.Mock()
        client = FPGAClient(transport)

        with mock.patch("software.engine.client.time.sleep") as sleep:
            operations = mock.Mock()
            operations.attach_mock(transport, "transport")
            operations.attach_mock(sleep, "sleep")
            client._remote_reset()

        self.assertEqual(
            operations.mock_calls,
            [
                mock.call.transport.reset_output_buffer(),
                mock.call.transport.reset_input_buffer(),
                mock.call.transport.send_break(),
                mock.call.sleep(RESET_RECOVERY_SECONDS),
                mock.call.transport.reset_input_buffer(),
            ],
        )

    def test_initialize_always_breaks_then_verifies_status_and_new_game(self):
        transport = mock.Mock()
        client = FPGAClient(transport)
        client._exchange = mock.Mock(
            side_effect=[
                StatusResponse(status=0x01, error=EngineError.NONE, active_operation=0),
                AckResponse(status=0x01),
            ]
        )
        client._remote_reset = mock.Mock()

        client.initialize()

        self.assertEqual(
            client._exchange.call_args_list,
            [
                mock.call(cmd_get_status(), max(INITIAL_STATUS_TIMEOUT_SECONDS, client.response_timeout)),
                mock.call(cmd_new_game(), client.response_timeout),
            ],
        )
        client._remote_reset.assert_called_once_with()
        self.assertTrue(client.synchronized)

    def test_initialize_retries_the_full_reset_sequence_after_failed_verification(self):
        transport = mock.Mock()
        client = FPGAClient(transport)
        client._exchange = mock.Mock(
            side_effect=[
                SerialTimeoutError("no status"),
                StatusResponse(status=0x01, error=EngineError.NONE, active_operation=0),
                AckResponse(status=0x01),
            ]
        )
        client._remote_reset = mock.Mock()

        client.initialize()

        self.assertEqual(client._remote_reset.call_count, 2)
        self.assertEqual(
            client._exchange.call_args_list,
            [
                mock.call(cmd_get_status(), max(INITIAL_STATUS_TIMEOUT_SECONDS, client.response_timeout)),
                mock.call(cmd_get_status(), max(INITIAL_STATUS_TIMEOUT_SECONDS, client.response_timeout)),
                mock.call(cmd_new_game(), client.response_timeout),
            ],
        )
        self.assertTrue(client.synchronized)

    def test_initialize_reports_after_all_reset_attempts_fail(self):
        transport = mock.Mock()
        client = FPGAClient(transport)
        client._exchange = mock.Mock(side_effect=SerialTimeoutError("no status"))
        client._remote_reset = mock.Mock()

        with self.assertRaisesRegex(RuntimeError, f"after {INITIALIZATION_ATTEMPTS} reset attempts"):
            client.initialize()

        self.assertEqual(client._remote_reset.call_count, INITIALIZATION_ATTEMPTS)
        self.assertFalse(client.synchronized)

    def test_partial_response_poisons_stream_until_reinitialized(self):
        transport = mock.Mock()
        transport.read_exact.side_effect = [bytes([0x80]), SerialTimeoutError("partial status")]
        client = FPGAClient(transport)
        client._synchronized = True

        with self.assertRaisesRegex(FPGACommunicationError, "byte-stream position is unknown"):
            client.request(cmd_get_status())
        self.assertFalse(client.synchronized)
        with self.assertRaisesRegex(FPGACommunicationError, "needs reset synchronization"):
            client.request(cmd_get_status())
        transport.write.assert_called_once_with(cmd_get_status())

    def test_unexpected_response_type_poisons_stream(self):
        transport = mock.Mock()
        client = FPGAClient(transport)
        client._synchronized = True

        transport.read_exact.side_effect = [b"\x81", b"\x01"]
        with self.assertRaisesRegex(FPGACommunicationError, "unexpected AckResponse"):
            client.request(cmd_get_status())
        self.assertFalse(client.synchronized)

    def test_search_wait_ends_at_header_even_for_a_truncated_packet(self):
        """A missing payload must not leave stop waiting for another search deadline."""
        transport = mock.Mock()
        client = FPGAClient(transport)
        client._synchronized = True
        transport.read_exact.side_effect = [b"\x82", SerialTimeoutError("truncated")]
        with self.assertRaises(FPGACommunicationError):
            client.search_request(cmd_search_depth(1), command_sent=transport.sent)
        self.assertEqual(transport.mock_calls, [
            mock.call.write(cmd_search_depth(1)),
            mock.call.sent(),
            mock.call.read_exact(1, SEARCH_TIMEOUT_SECONDS),
            mock.call.read_exact(13, client.response_timeout),
        ])
        self.assertFalse(client.synchronized)
