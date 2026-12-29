import contextlib
import importlib.util
import io
import logging
import unittest
from unittest import mock

from software.engine.protocol import (
    AckResponse,
    BuildInfoResponse,
    DebugStatResponse,
    EndReason,
    EngineError,
    ErrorResponse,
    MATE_SCORE,
    MATE_THRESHOLD,
    Move,
    PerftResultResponse,
    SearchResultResponse,
    StatusResponse,
    cmd_get_status,
    cmd_get_build_info,
    cmd_make_move,
    cmd_set_board,
    cmd_search_depth,
)
from software.engine.client import HostError
from software.engine.host import FPGAUCIHost, _input_lines


@unittest.skipIf(importlib.util.find_spec("chess") is None, "python-chess is required for the UCI host")
class UCIHostSpecTests(unittest.TestCase):
    def make_host(self) -> FPGAUCIHost:
        return FPGAUCIHost(
            port="loop://",
            baudrate=2_000_000,
            response_timeout=0.01,
            logger=logging.getLogger("test_uci_host"),
        )

    def capture_lines(self, host: FPGAUCIHost, command: str) -> list[str]:
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            host.handle_line(command)
        return [line.strip() for line in output.getvalue().splitlines() if line.strip()]

    def test_finishing_search_cannot_clear_a_successor_started_at_bestmove(self):
        """A consumer can submit its next go as soon as it receives bestmove."""
        result = SearchResultResponse(
            Move(12, 28), 0, nodes=1, completed_depth=1, end_reason=EndReason.DEPTH_LIMIT,
        )
        stopped = StatusResponse(status=1, error=EngineError.NONE, active_operation=0)
        for response in (result, stopped, HostError("search failed")):
            with self.subTest(response=response):
                host = self.make_host()
                host.client = mock.Mock()
                host.build_info = BuildInfoResponse(1, 1, 1000, 8)
                host.position_synced = True
                host._search_active = True
                successor = mock.Mock()
                if isinstance(response, Exception):
                    host.client.search_request.side_effect = response
                else:
                    host.client.search_request.return_value = response

                def cached_result(command):
                    """Cached-result I/O must finish before another search is allowed."""
                    self.assertTrue(host._is_search_active())
                    return result

                def next_search(line):
                    """Start the successor at the precise terminal-output boundary."""
                    if line.startswith("bestmove "):
                        host._handle_go(["depth", "1"])

                host.client.request.side_effect = cached_result
                with mock.patch.object(host, "emit", side_effect=next_search), \
                        mock.patch.object(host, "logger"), \
                        mock.patch("software.engine.host.threading.Thread", return_value=successor):
                    host._search_worker(cmd_search_depth(1), host.board.copy(), False, False, None)
                successor.start.assert_called_once_with()
                self.assertTrue(host._is_search_active())
                self.assertIs(host._search_thread, successor)

    def test_input_lines_preserves_piped_uci_input(self):
        stream = io.StringIO("uci\nisready\n")
        with mock.patch("sys.stdin", stream):
            self.assertEqual(list(_input_lines()), ["uci\n", "isready\n"])

    def test_input_lines_uses_editable_input_for_a_terminal(self):
        stream = mock.Mock()
        stream.isatty.return_value = True
        with mock.patch("sys.stdin", stream), mock.patch("builtins.input", side_effect=["uci", EOFError]):
            self.assertEqual(list(_input_lines()), ["uci"])

    def test_later_command_tokens_do_not_turn_malformed_input_into_a_command(self):
        host = self.make_host()
        lines = self.capture_lines(host, "joho debug on")
        self.assertEqual(lines, ["info string unknown command: joho"])
        self.assertFalse(host.debug)

    def test_isready_does_not_query_hardware_while_searching(self):
        host = self.make_host()
        host._search_active = True
        lines = self.capture_lines(host, "isready")
        self.assertEqual(lines, ["readyok"])

    def test_eval_score_uci_representation(self):
        self.assertEqual(FPGAUCIHost._eval_score_to_uci(128), ("cp", 100))
        finite = MATE_THRESHOLD - 1
        self.assertEqual(FPGAUCIHost._eval_score_to_uci(finite),
                         ("cp", FPGAUCIHost._eval_score_to_centipawns(finite)))
        for distance in (1, 2, 3, 100, MATE_SCORE - MATE_THRESHOLD + 1):
            for sign in (-1, 1):
                score = sign * (MATE_SCORE - distance + 1)
                self.assertEqual(FPGAUCIHost._eval_score_to_uci(score),
                                 ("mate", sign * ((distance + 1) // 2)))

    def test_signed_wire_scores_never_reverse_uci_score_sign(self):
        # Exhaust the signed score field; only a zero finite score produces zero
        # without the separate already-checkmated board context.
        for score in range(-(1 << 15), 1 << 15):
            kind, value = FPGAUCIHost._eval_score_to_uci(score)
            self.assertEqual(kind, "mate" if abs(score) >= MATE_THRESHOLD else "cp")
            if score == 0:
                self.assertEqual(value, 0)
            else:
                self.assertGreater(value * score, 0, f"score {score} converted to {kind} {value}")
            if abs(score) > MATE_SCORE:
                self.assertEqual(abs(value), 1)

    def test_out_of_range_mate_score_keeps_legal_bestmove(self):
        host = self.make_host()
        lines: list[str] = []
        host.emit = lines.append
        with self.assertLogs(host.logger, level="ERROR") as logs:
            host._emit_search_result(
                SearchResultResponse(
                    Move(12, 28), -MATE_SCORE - 2, nodes=42, completed_depth=3,
                    end_reason=EndReason.DEPTH_LIMIT,
                ),
                host.chess.Board(),
            )
        self.assertEqual(lines, [
            f"info string invalid FPGA mate score raw={-MATE_SCORE - 2}; clamping mate distance",
            "info depth 3 score mate -1 nodes 42", "bestmove e2e4",
        ])
        self.assertIn(f"raw={-MATE_SCORE - 2}", logs.output[0])
        self.assertIn(host.chess.Board().fen(), logs.output[0])

    def test_search_result_emits_uci_mate_score(self):
        host = self.make_host()
        lines: list[str] = []
        host.emit = lines.append

        host._emit_search_result(
            SearchResultResponse(
                Move(0, 0), MATE_SCORE, nodes=42, completed_depth=3, end_reason=EndReason.DEPTH_LIMIT
            ),
            board_snapshot=None,
        )

        self.assertEqual(lines, ["info depth 3 score mate 1 nodes 42", "bestmove 0000"])

    def test_already_checkmated_root_reports_zero_without_an_infinity_score(self):
        host = self.make_host()
        lines = []
        host.emit = lines.append
        board = host.chess.Board()
        for move in ("f2f3", "e7e5", "g2g4", "d8h4"):
            board.push_uci(move)
        self.assertTrue(board.is_checkmate())
        host._emit_search_result(
            SearchResultResponse(Move(0, 0), -MATE_SCORE, nodes=0,
                                 completed_depth=0, end_reason=EndReason.DEPTH_LIMIT),
            board,
        )
        self.assertEqual(lines, ["info depth 0 score mate 0 nodes 0", "bestmove 0000"])

    def test_search_result_emits_legal_ponder_move(self):
        host = self.make_host()
        lines: list[str] = []
        host.emit = lines.append

        host._emit_search_result(
            SearchResultResponse(
                Move(12, 28), 20, nodes=42, completed_depth=3,
                end_reason=EndReason.DEPTH_LIMIT, ponder_move=Move(52, 36),
            ),
            host.chess.Board(),
        )

        self.assertEqual(lines[-1], "bestmove e2e4 ponder e7e5")

    def test_search_result_omits_illegal_ponder_move(self):
        host = self.make_host()
        lines: list[str] = []
        host.emit = lines.append

        host._emit_search_result(
            SearchResultResponse(
                Move(12, 28), 20, nodes=42, completed_depth=3,
                end_reason=EndReason.DEPTH_LIMIT, ponder_move=Move(8, 16),
            ),
            host.chess.Board(),
        )

        self.assertEqual(lines[-1], "bestmove e2e4")

    def test_position_validates_all_moves_before_sending_anything(self):
        host = self.make_host()
        client = mock.Mock()
        host.connect = lambda: client
        host.position_synced = True
        original_board = host.board

        with self.assertRaisesRegex(HostError, "Illegal move.*e1e3"):
            host._handle_position(["startpos", "moves", "e2e4", "e7e5", "e1e3"])

        client.request.assert_not_called()
        self.assertIs(host.board, original_board)
        self.assertTrue(host.position_synced)

    def test_position_rejects_null_move_before_sending_anything(self):
        host = self.make_host()
        client = mock.Mock()
        host.connect = lambda: client

        with self.assertRaisesRegex(HostError, "Illegal move.*0000"):
            host._handle_position(["startpos", "moves", "0000"])

        client.request.assert_not_called()

    def test_position_fen_counters_survive_validation_and_moves(self):
        host = self.make_host()
        base = "5q2/3N3k/8/8/6r1/7r/K7/8 w - -"
        cases = (("", 0, 1), (" 96", 96, 1), (" 150 42", 150, 42))
        for suffix, clock, fullmove in cases:
            with self.subTest(suffix=suffix):
                board = host._validate_position(
                    ["fen", *(base + suffix).split(), "moves", "d7f6"]
                )
                self.assertEqual(board.root().halfmove_clock, clock)
                self.assertEqual(board.halfmove_clock, clock + 1)
                self.assertEqual(board.fullmove_number, fullmove)

    def test_invalid_fen_reports_reason_without_changing_position_or_contacting_hardware(self):
        host = self.make_host()
        original_board = host.board
        host.connect = mock.Mock()
        cases = (
            ("8/8/8/8/8/8/8/K7 w - -", "no black king"),
            ("8/8/8/8/8/8/8/K6k w K -", "bad castling rights"),
            ("8/8/8/8/8/8/8/K6k w - - 0 nope", "Fullmove number"),
            ("8/8/8/8/8/8/8/K6k w - e3", "side to move"),
        )
        for fen, reason in cases:
            with self.subTest(fen=fen):
                with self.assertRaisesRegex(HostError, reason):
                    host._handle_position(["fen", *fen.split()])
                self.assertIs(host.board, original_board)
                host.connect.assert_not_called()

    def test_position_skips_identical_history_and_sends_only_extensions(self):
        host = self.make_host()
        client = mock.Mock()
        client.synchronized = True
        client.request.return_value = AckResponse(status=0x01)
        host.client = client
        host.connect = lambda: client

        host._handle_position(["startpos", "moves", "e2e4"])
        initial_calls = list(client.request.call_args_list)
        host._handle_position(["startpos", "moves", "e2e4"])
        self.assertEqual(client.request.call_args_list, initial_calls)

        host._handle_position(["startpos", "moves", "e2e4", "e7e5"])
        self.assertEqual(
            client.request.call_args_list[len(initial_calls):],
            [mock.call(cmd_make_move("e7e5"))],
        )
        self.assertTrue(host.position_synced)

    def test_position_does_not_reuse_cache_when_client_lost_synchronization(self):
        host = self.make_host()
        stale_client = mock.Mock()
        stale_client.synchronized = True
        stale_client.request.return_value = AckResponse(status=0x01)
        host.client = stale_client
        host.connect = lambda: stale_client
        host._handle_position(["startpos", "moves", "e2e4"])

        stale_client.synchronized = False
        fresh_client = mock.Mock()
        fresh_client.synchronized = True
        fresh_client.request.return_value = AckResponse(status=0x01)
        host.connect = lambda: fresh_client
        host._handle_position(["startpos", "moves", "e2e4", "e7e5"])

        self.assertEqual(
            fresh_client.request.call_args_list,
            [
                mock.call(cmd_set_board(host.chess.Board().fen())),
                mock.call(cmd_make_move("e2e4")),
                mock.call(cmd_make_move("e7e5")),
            ],
        )

    def test_perft_and_reconnect_restore_repetition_history(self):
        """A final FEN alone loses earlier occurrences of the same position."""
        host = self.make_host()
        host.client = client = mock.Mock()
        client.request.return_value = AckResponse(1)
        client.search_request.return_value = PerftResultResponse(1, 0)
        host.emit = mock.Mock()
        moves = ["g1f3", "g8f6", "f3g1", "f6g8"]
        host._handle_position(["startpos", "moves", *moves])
        replay = [mock.call(cmd_set_board(host.chess.STARTING_FEN))]
        replay.extend(mock.call(cmd_make_move(move)) for move in moves)

        client.request.reset_mock()
        host._perft_divide_worker(1, host.board.copy(stack=False))
        self.assertEqual(client.request.call_args_list[-len(replay):], replay)
        host.emit.assert_called_with("Nodes searched: 20")

        client.request.reset_mock()
        host._invalidate_client()
        host.client = client
        info = BuildInfoResponse(1, 1, 1000, 24)
        client.request.side_effect = [info, *[AckResponse(1)] * len(replay)]
        with mock.patch("software.engine.host.threading.Thread") as worker:
            host._handle_go(["infinite"])
        self.assertEqual(client.request.call_args_list, [mock.call(cmd_get_build_info()), *replay])
        self.assertEqual(worker.call_args.kwargs["args"][0], cmd_search_depth(info.search_stack_depth - 1))

    def test_debug_result_uses_the_searched_root_after_a_position_change(self):
        """A cached move may already have been played on the current board."""
        host = self.make_host()
        host.client = client = mock.Mock()
        client.request.return_value = AckResponse(1)
        result = SearchResultResponse(Move(12, 28), 0, 1, 1, EndReason.DEPTH_LIMIT)
        client.search_request.return_value = result
        with mock.patch.object(host, "emit"):
            host._search_worker(cmd_search_depth(1), host.board.copy(), False, False, None)
        host._handle_position(["startpos", "moves", "e2e4"])
        client.request.return_value = result
        self.assertIn("move=e2e4", self.capture_lines(host, "debug result")[0])

    def test_position_failure_invalidates_sync_and_does_not_commit_local_board(self):
        host = self.make_host()
        original_fen = host.board.fen()
        client = mock.Mock()
        client.request.side_effect = [
            AckResponse(status=0x01),
            AckResponse(status=0x01),
            ErrorResponse(error=EngineError.INTERNAL, status=0x09),
        ]
        host.connect = lambda: client

        with self.assertRaisesRegex(HostError, "make move e7e5 failed"):
            host._handle_position(["startpos", "moves", "e2e4", "e7e5"])

        self.assertFalse(host.position_synced)
        self.assertEqual(host.board.fen(), original_fen)

    def test_position_is_marked_unsynchronized_before_each_hardware_change(self):
        host = self.make_host()
        client = mock.Mock()

        def acknowledge(_command):
            self.assertFalse(host.position_synced)
            return AckResponse(status=0x01)

        client.request.side_effect = acknowledge
        host.connect = lambda: client

        host._handle_position(["startpos", "moves", "e2e4", "e7e5"])

        self.assertTrue(host.position_synced)

    def test_all_non_null_hardware_bestmoves_must_be_legal(self):
        host = self.make_host()
        with self.assertRaisesRegex(HostError, "illegal bestmove a2a5"):
            host._format_bestmove(Move(8, 32), host.chess.Board())

    def test_null_hardware_bestmove_is_rejected_for_non_terminal_position(self):
        host = self.make_host()
        with self.assertRaisesRegex(HostError, "null bestmove for non-terminal position"):
            host._format_bestmove(Move(0, 0), host.chess.Board())

    def test_canceled_ponder_without_a_legal_result_completes_without_failure(self):
        """Stopping speculation before root legality is established must not report a failed played search."""
        host = self.make_host()
        host.client = mock.Mock()
        host._search_active = True
        host._stop_event.set()
        host.client.search_request.return_value = StatusResponse(
            status=1, error=EngineError.NONE, active_operation=0,
        )
        host.client.request.return_value = SearchResultResponse(
            Move(0, 0), 0, nodes=0, completed_depth=0, end_reason=EndReason.KILLED,
        )
        lines = []
        host.emit = lines.append

        host._search_worker(cmd_search_depth(1), host.board.copy(), False, True, cmd_search_depth(1))

        self.assertEqual(lines, ["bestmove 0000"])
        self.assertFalse(host._is_search_active())

    def test_search_errors_log_the_failed_position_and_command(self):
        """A tournament can diagnose an unscored null move without engine stdout."""
        host = self.make_host()
        host.client = mock.Mock()
        host.client.search_request.return_value = ErrorResponse(EngineError.INTERNAL, 1)
        host.emit = (lines := []).append
        command = cmd_search_depth(2)
        with self.assertLogs(host.logger, level="ERROR") as logs:
            host._search_worker(command, host.board.copy(), False, False, None)
        self.assertEqual(lines[-1], "bestmove 0000")
        self.assertIn(host.board.fen(), logs.output[0])
        self.assertIn(command.hex(), logs.output[0])
        self.assertIn("INTERNAL", logs.output[0])

    def test_completed_ponder_still_rejects_a_null_move(self):
        """A real ponderhit result keeps the same legal-move contract as an ordinary search."""
        for stopped in (False, True):
            with self.subTest(stopped=stopped):
                host = self.make_host()
                host.client = mock.Mock()
                host._search_active = True
                host._ponderhit_event.set()
                if stopped:
                    host._stop_event.set()
                host.client.search_request.return_value = SearchResultResponse(
                    Move(0, 0), 0, nodes=0, completed_depth=0, end_reason=EndReason.DEPTH_LIMIT,
                )
                host.emit = (lines := []).append
                with mock.patch.object(host, "logger"):
                    host._search_worker(cmd_search_depth(1), host.board.copy(), False, True, cmd_search_depth(1))

                self.assertTrue(any("search failed: FPGA returned null bestmove" in line for line in lines))


class UCIHostDiagnosticTests(unittest.TestCase):
    """Exercise diagnostics without requiring python-chess or a serial adapter."""

    def setUp(self):
        """Use the ordinary host initialization with a stand-in for the unused board."""
        with mock.patch.dict("sys.modules", chess=mock.Mock()):
            self.host = FPGAUCIHost("loop://", 2_000_000, 0.01, mock.Mock())
        self.host.client = mock.Mock()
        self.lines = []
        self.host.emit = self.lines.append

    def test_uci_advertises_only_runtime_options_without_touching_hardware(self):
        """Initialization and runtime option discovery must work before connection."""
        self.host.connect = mock.Mock()
        self.host.handle_line("uci")
        self.host.connect.assert_not_called()
        options = [line.split(" type ")[0] for line in self.lines if line.startswith("option ")]
        self.assertCountEqual(options, ["option name Ponder", "option name Move Overhead"])
        self.assertEqual(self.lines[-1], "uciok")

    def test_ponder_option_is_stored_and_build_properties_are_not_options(self):
        host = self.host
        host._handle_setoption(["name", "Ponder", "value", "true"])
        self.assertTrue(host.ponder_enabled)
        host._handle_setoption(["name", "Move", "Overhead", "value", "25"])
        self.assertEqual(host.move_overhead_ms, 25)
        host._handle_setoption(["name", "Threads", "value", "4"])
        host.client.request.assert_not_called()

    def test_isready_withholds_readyok_for_latched_engine_error(self):
        host = self.host
        host.client.request.return_value = StatusResponse(0x09, EngineError.INTERNAL, 0)
        host._handle_isready()
        host.client.request.assert_called_once_with(cmd_get_status())
        self.assertNotIn("readyok", self.lines)

    def test_isready_withholds_readyok_when_status_request_fails(self):
        self.host.client.request.side_effect = TimeoutError("no response")
        self.host._handle_isready()
        self.assertNotIn("readyok", self.lines)
        self.assertIn("no response", self.lines[0])

    def test_repeated_stop_sends_only_one_in_band_kill(self):
        host = self.host
        host._search_active = True
        host._hardware_search_inflight = True

        host.stop_search()
        host.stop_search()

        host.client.kill.assert_called_once_with()

    def test_repeated_ponderhit_sends_one_kill(self):
        host = self.host
        host._search_active = True
        host._search_is_ponder = True
        host._hardware_search_inflight = True

        host._handle_ponderhit()
        host._handle_ponderhit()

        host.client.kill.assert_called_once_with()

    def test_ponderhit_restarts_saved_search_limit(self):
        host = self.host
        host._ponderhit_event.set()
        resumed_result = SearchResultResponse(
            Move(6, 21), 10, nodes=12, completed_depth=2,
            end_reason=EndReason.TIME_LIMIT,
        )
        client = mock.Mock()
        client.search_request.return_value = resumed_result

        response, _elapsed = host._finish_ponder_search(
            client,
            StatusResponse(status=1, error=EngineError.NONE, active_operation=0),
            cmd_search_depth(4),
            1.0,
        )

        self.assertIs(response, resumed_result)
        client.search_request.assert_called_once()
        self.assertEqual(client.search_request.call_args.args[0], cmd_search_depth(4))

    def test_stop_during_ponder_does_not_restart(self):
        host = self.host
        host._stop_event.set()
        client = mock.Mock()
        killed = StatusResponse(status=1, error=EngineError.NONE, active_operation=0)

        response, elapsed = host._finish_ponder_search(client, killed, cmd_search_depth(4), 1.0)

        self.assertIs(response, killed)
        self.assertEqual(elapsed, 1.0)
        client.search_request.assert_not_called()

    def test_stop_before_search_write_is_honored_after_write(self):
        host = self.host
        host._stop_event.set()
        client = mock.Mock()

        host._mark_hardware_search_started(client)

        self.assertTrue(host._hardware_search_inflight)
        client.kill.assert_called_once_with()

    def test_latency_diagnostic_reports_rtt_distribution(self):
        host = self.host
        client = mock.Mock()
        client.request.return_value = StatusResponse(
            status=0x01, error=EngineError.NONE, active_operation=0
        )
        host.client = client

        timestamps = []
        for index in range(100):
            timestamps.extend([float(index), float(index) + 0.001])
        with mock.patch("software.engine.host.time.perf_counter", side_effect=timestamps):
            host._handle_debug_command(["latency", "100"])

        self.assertEqual(client.request.call_count, 100)
        self.assertEqual(
            self.lines,
            ["info string latency count=100 min_ms=1.000 median_ms=1.000 p95_ms=1.000"],
        )

    def test_debug_reset_does_not_initialize_a_new_connection_twice(self):
        host = self.host
        host.client = None
        client = mock.Mock()
        host.connect = mock.Mock(return_value=client)

        host._debug_reset()

        host.connect.assert_called_once_with()
        client.initialize.assert_not_called()
        self.assertFalse(host.position_synced)

    def test_debug_reset_reinitializes_an_existing_connection_once(self):
        host = self.host

        host._debug_reset()

        host.client.initialize.assert_called_once_with()

    def test_stats_diagnostic_formats_rates_and_per_thread_cycles(self):
        class Client:
            def request(self, command):
                address = command[1]
                values = {0: 1, 1: 1, 2: 10, 3: 8, 4: 2, 5: 4, 6: 3, 182: 0}
                return DebugStatResponse(address=address, value=values.get(address, address - 15))

        host = self.host
        host.client = Client()
        host.connect = lambda: host.client

        host._handle_debug_command(["stats"])

        self.assertEqual(self.lines[0], "info string move memory overflow=0")
        self.assertEqual(self.lines[1], "info string TT hits=2 lookups=8 hit_rate=25.00%")
        self.assertEqual(self.lines[2], "info string TT cache hits=3 lookups=4 hit_rate=75.00%")
        self.assertIn("ready=1", self.lines[3])
        self.assertIn("store_publish=8", self.lines[3])
        self.assertIn("done=10", self.lines[3])

    def test_stats_diagnostic_reports_move_overflow_when_search_stats_are_disabled(self):
        class Client:
            def request(self, command):
                address = command[1]
                return DebugStatResponse(address=address, value=int(address == 182))

        host = self.host
        host.client = Client()
        host.connect = lambda: host.client

        host._handle_debug_command(["stats"])

        self.assertEqual(
            self.lines,
            [
                "info string move memory overflow=1",
                "info string search statistics disabled in this FPGA build",
            ],
        )
