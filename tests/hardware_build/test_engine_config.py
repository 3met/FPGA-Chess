import json
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from tools.hardware_build.common import BuildError
from tools.hardware_build.engine_config import engine_rtl_parameter_values, load_engine_config


class EngineConfigTests(unittest.TestCase):
    def load_temporary_config(self, search_updates=None, engine_updates=None):
        """Load a temporary profile derived from the checked-in defaults."""
        root = Path(self.temp_dir.name)
        search = json.loads(Path("hardware/config/search/default.json").read_text(encoding="utf-8"))
        engine = json.loads(Path("hardware/config/engine/de1-soc.json").read_text(encoding="utf-8"))
        for section, updates in (search_updates or {}).items():
            search[section].update(updates)
        for section, updates in (engine_updates or {}).items():
            engine[section].update(updates)
        search_path = root / "search.json"
        engine_path = root / "engine.json"
        search_path.write_text(json.dumps(search), encoding="utf-8")
        engine["search_config"] = str(search_path)
        engine_path.write_text(json.dumps(engine), encoding="utf-8")
        with mock.patch("tools.hardware_build.engine_config.repo_path", side_effect=lambda value: Path(value).resolve()), \
                mock.patch("tools.hardware_build.engine_config.rel", side_effect=lambda value: str(value)):
            return load_engine_config(str(engine_path))

    def setUp(self):
        self.temp_dir = tempfile.TemporaryDirectory()

    def tearDown(self):
        self.temp_dir.cleanup()

    def test_checked_in_profile_resolves_and_quantizes_search_policy(self):
        engine = json.loads(Path("hardware/config/engine/de1-soc.json").read_text(encoding="utf-8"))
        search = json.loads(Path(engine["search_config"]).read_text(encoding="utf-8"))
        config = load_engine_config("hardware/config/engine/de1-soc.json")
        self.assertEqual(config["threads"], engine["engine"]["threads"])
        self.assertEqual(config["stack_depth"], engine["engine"]["stack_depth"])
        self.assertEqual(config["clocks"], engine["clocks"])
        self.assertEqual(config["search"]["aspiration_delta_multiplier_q3"], round(search["aspiration"]["delta_multiplier"] * 8))
        self.assertEqual(config["search"]["lmr_a_q8"], round(search["lmr"]["base"] * 256))
        self.assertEqual(config["search"]["lmr_b_q8"], round(search["lmr"]["divisor"] * 256))
        self.assertEqual(config["search"]["rfp_base_margin"], search["rfp"]["base_margin"])
        self.assertEqual(config["search"]["rfp_margin_per_depth"], search["rfp"]["margin_per_depth"])
        self.assertEqual(config["search"]["rfp_maximum_depth"], search["rfp"]["maximum_depth"])
        self.assertEqual(config["search"]["futility_base_margin"], search["futility"]["base_margin"])
        self.assertEqual(config["search"]["futility_margin_per_depth"], search["futility"]["margin_per_depth"])
        self.assertEqual(config["search"]["futility_maximum_depth"], search["futility"]["maximum_depth"])
        self.assertEqual(
            config["search"]["qdelta_margin"],
            search["qsearch_delta_pruning"]["margin"],
        )
        rtl_parameters = engine_rtl_parameter_values(config)
        self.assertEqual(rtl_parameters["HISTORY_ENTRY_COUNT"], engine["history_heuristic"]["entry_count"])
        self.assertEqual(rtl_parameters["HISTORY_ENTRY_BITS"], engine["history_heuristic"]["entry_bits"])
        self.assertEqual(rtl_parameters["RFP_BASE_MARGIN"], search["rfp"]["base_margin"])
        self.assertEqual(rtl_parameters["RFP_MARGIN_PER_DEPTH"], search["rfp"]["margin_per_depth"])
        self.assertEqual(rtl_parameters["RFP_MAXIMUM_DEPTH"], search["rfp"]["maximum_depth"])
        self.assertEqual(rtl_parameters["FUTILITY_BASE_MARGIN"], search["futility"]["base_margin"])
        self.assertEqual(rtl_parameters["FUTILITY_MARGIN_PER_DEPTH"], search["futility"]["margin_per_depth"])
        self.assertEqual(rtl_parameters["FUTILITY_MAXIMUM_DEPTH"], search["futility"]["maximum_depth"])
        self.assertEqual(
            rtl_parameters["QDELTA_MARGIN"],
            search["qsearch_delta_pruning"]["margin"],
        )
        timing = search["time_management"]
        self.assertEqual(rtl_parameters["MOVES_TO_GO_BUFFER"], timing["moves_to_go_buffer"])
        self.assertEqual(rtl_parameters["DEFAULT_MOVES_DIVISOR"], timing["default_moves_divisor"])
        self.assertEqual(rtl_parameters["SCORE_DROP_THRESHOLD"], timing["score_drop_evalscore"])
        self.assertEqual(rtl_parameters["SINGLE_LEGAL_MOVE_MS"], timing["single_legal_move_ms"])
        self.assertEqual(len(config["digest"]), 64)

    def test_signed_history_defaults_and_thresholds_reach_rtl(self):
        """Negative priors and boundaries retain their signed values through configuration."""
        policy = {"default_score": -21,
                  "quiet_bucket_thresholds": [-40, -7, 23]}
        config = self.load_temporary_config({"history": policy}, {
            "history_heuristic": {"entry_bits": 8},
        })
        params = engine_rtl_parameter_values(config)
        self.assertEqual(params["HISTORY_DEFAULT_SCORE"], policy["default_score"])
        for index, threshold in enumerate(policy["quiet_bucket_thresholds"], 1):
            self.assertEqual(params[f"QUIET_THRESHOLD_{index}"], threshold)

    def test_signed_history_boundaries(self):
        """Test both signed endpoints and adjacent failures using explicit widths."""
        for bits in (5, 8):
            limit = 1 << (bits - 1)
            engine = {"history_heuristic": {"entry_bits": bits}}
            policy = {"maximum_reward": limit - 1, "castling_bonus": 0}
            for prior in (-limit, limit - 1):
                with self.subTest(bits=bits, prior=prior):
                    config = self.load_temporary_config(
                        {"history": {**policy, "default_score": prior}}, engine)
                    self.assertEqual(engine_rtl_parameter_values(config)["HISTORY_DEFAULT_SCORE"], prior)
            for prior in (-limit - 1, limit):
                with self.subTest(bits=bits, prior=prior), self.assertRaisesRegex(
                        BuildError, "default_score must fit"):
                    self.load_temporary_config(
                        {"history": {**policy, "default_score": prior}}, engine)
            with self.subTest(bits=bits), self.assertRaisesRegex(BuildError, "maximum_reward must fit"):
                self.load_temporary_config(
                    {"history": {"default_score": 0, "castling_bonus": 0, "maximum_reward": limit}}, engine)

    def test_tt_queue_depths_reach_rtl_parameters(self):
        """Check device overrides independently of the production queue sizes."""
        queues = {"store_fifo_depth": 17, "outstanding_depth": 16,
                  "response_fifo_depth": 128, "writeback_fifo_depth": 32}
        config = self.load_temporary_config(engine_updates={"transposition_table": queues})
        params = engine_rtl_parameter_values(config)
        for field, depth in queues.items():
            with self.subTest(field=field):
                self.assertEqual(params["TT_" + field.upper()], depth)

    def test_tt_queue_depths_reject_invalid_pointer_configurations(self):
        """Validate queue capacity and the CDC Gray-pointer power-of-two rule."""
        for field in ("store_fifo_depth", "outstanding_depth", "response_fifo_depth", "writeback_fifo_depth"):
            for depth in (0, 1, True):
                with self.subTest(field=field, depth=depth), self.assertRaises(BuildError):
                    self.load_temporary_config(engine_updates={"transposition_table": {field: depth}})
        for field in ("outstanding_depth", "response_fifo_depth", "writeback_fifo_depth"):
            with self.subTest(field=field), self.assertRaisesRegex(BuildError, "power of two"):
                self.load_temporary_config(engine_updates={"transposition_table": {field: 12}})

    def test_move_memory_device_parameters_and_ratio_order(self):
        move_memory = {"entries_per_thread": 2304,
                       "bucket_ratios_descending": [8, 7, 6, 5, 4, 3, 2, 1]}
        config = self.load_temporary_config(engine_updates={"move_memory": move_memory})
        params = engine_rtl_parameter_values(config)
        self.assertEqual(params["MOVE_MEMORY_ENTRIES"], move_memory["entries_per_thread"])
        self.assertEqual([params[f"MOVE_BUCKET_{b}_RATIO"] for b in range(7, -1, -1)],
                         move_memory["bucket_ratios_descending"])

    def test_move_memory_rejects_invalid_partitions(self):
        for updates in ({"entries_per_thread": 2049},
                        {"bucket_ratios_descending": [1] * 7},
                        {"bucket_ratios_descending": [0] * 8},
                        {"bucket_ratios_descending": [True] * 8},
                        {"entries_per_thread": 16384}):
            with self.subTest(updates=updates), self.assertRaises(BuildError):
                self.load_temporary_config(engine_updates={"move_memory": updates})

    def test_soft_factor_range_must_contain_default(self):
        with self.assertRaisesRegex(BuildError, "minimum <= default <= maximum"):
            self.load_temporary_config({"time_management": {
                "soft_factor_minimum": 5, "soft_factor_default": 4, "soft_factor_maximum": 8}})

    def test_structural_values_have_no_policy_ceiling(self):
        """Non-power-of-two capacities are accepted without unrelated fixture copies."""
        config = self.load_temporary_config(engine_updates={
            "engine": {"threads": 17, "stack_depth": 65},
        })
        self.assertEqual(config["threads"], 17)
        self.assertEqual(config["stack_depth"], 65)

    def test_nnue_snapshot_cache_geometry(self):
        """Only powers of two with separate source/destination slots are accepted."""
        for entries in (2, 4, 16):
            config = self.load_temporary_config(engine_updates={"engine": {"nnue_cache_entries": entries}})
            self.assertEqual(config["nnue_cache_entries"], entries)
        for entries in (0, 1, 3, 6, True):
            with self.subTest(entries=entries), self.assertRaises(BuildError):
                self.load_temporary_config(engine_updates={"engine": {"nnue_cache_entries": entries}})

    def test_zero_thread_count_is_rejected(self):
        """Reject the capacity itself while all other settings remain valid."""
        with self.assertRaisesRegex(BuildError, "threads must be an integer of at least 1"):
            self.load_temporary_config(engine_updates={"engine": {"threads": 0}})

    def test_history_entry_count_must_be_a_power_of_two(self):
        with self.assertRaisesRegex(BuildError, "must be a power of two"):
            self.load_temporary_config(engine_updates={
                "history_heuristic": {"entry_count": 8191}
            })

    def test_history_policy_must_fit_entry_width(self):
        with self.assertRaisesRegex(BuildError, "castling_bonus must fit"):
            self.load_temporary_config(
                {"history": {"default_score": 8, "maximum_reward": 15, "castling_bonus": 32}},
                {"history_heuristic": {"entry_bits": 5}},
            )

    def test_quiet_thresholds_require_three_ascending_boundaries(self):
        for thresholds in ([8, 8, 16], [16, 8, 32], [8], [8, 16], [8, 16, 24, 32], [True, 8, 16]):
            with self.subTest(thresholds=thresholds):
                with self.assertRaisesRegex(BuildError, "three ascending integers"):
                    self.load_temporary_config({"history": {"quiet_bucket_thresholds": thresholds}})

    def test_quiet_thresholds_can_exceed_history_range_for_combined_scores(self):
        self.load_temporary_config(
            {"history": {"default_score": 8, "maximum_reward": 15, "quiet_bucket_thresholds": [16, 32, 64]}},
            {"history_heuristic": {"entry_bits": 5}},
        )
        for thresholds in ([-(1 << 31) - 1, -2, 0], [8, 16, 1 << 31]):
            with self.subTest(thresholds=thresholds), self.assertRaisesRegex(
                    BuildError, "must fit the signed ordering score"):
                self.load_temporary_config({"history": {"quiet_bucket_thresholds": thresholds}})

    def test_aspiration_multiplier_must_grow_the_delta(self):
        with self.assertRaisesRegex(BuildError, "must be greater than one"):
            self.load_temporary_config({"aspiration": {"delta_multiplier": 1.0}})

    def test_null_move_deep_threshold_must_follow_minimum(self):
        with self.assertRaisesRegex(BuildError, "must not precede minimum_depth"):
            self.load_temporary_config({"null_move": {"minimum_depth": 7, "deep_depth_threshold": 6}})

    def test_null_move_reductions_must_leave_child_depth(self):
        with self.assertRaisesRegex(BuildError, "smaller than their depth thresholds"):
            self.load_temporary_config({"null_move": {
                "minimum_depth": 3, "deep_depth_threshold": 6,
                "shallow_reduction": 3, "deep_reduction": 4}})

    def test_rejects_search_policy_values_that_overflow_rtl(self):
        """Reject values at the first unrepresentable bit before synthesis."""
        for group, key, value in (
            ("rfp", "margin_per_depth", 4096),
            ("futility", "base_margin", 4096),
            ("qsearch_delta_pruning", "margin", 4096),
            ("time_management", "soft_factor_maximum", 16),
            ("time_management", "single_legal_move_ms", 1 << 24),
            ("time_management", "moves_to_go_buffer", 1 << 16),
            ("time_management", "increment_fraction", [257, 258]),
            ("time_management", "hard_base_multiplier", 1 << 24),
        ):
            with self.subTest(key=key), self.assertRaisesRegex(BuildError, key):
                self.load_temporary_config({group: {key: value}})

    def test_thread_offsets_must_fit_the_aspiration_window(self):
        """Only helper threads need room for the extra delta."""
        policy = {"aspiration": {"starting_delta": 4095}}
        self.load_temporary_config(policy, {"engine": {"threads": 1}})
        with self.assertRaisesRegex(BuildError, "thread offset"):
            self.load_temporary_config(policy, {"engine": {"threads": 2}})

    def test_rfp_maximum_depth_must_be_positive(self):
        with self.assertRaisesRegex(BuildError, "at least 1"):
            self.load_temporary_config({"rfp": {"maximum_depth": 0}})

    def test_futility_maximum_depth_must_be_positive(self):
        with self.assertRaisesRegex(BuildError, "at least 1"):
            self.load_temporary_config({"futility": {"maximum_depth": 0}})

    def test_rfp_maximum_depth_must_fit_the_engine_stack(self):
        with self.assertRaisesRegex(BuildError, "must not exceed the engine stack depth"):
            self.load_temporary_config(
                {"rfp": {"maximum_depth": 5}},
                {"engine": {"stack_depth": 4}},
            )

    def test_futility_maximum_depth_must_fit_the_engine_stack(self):
        with self.assertRaisesRegex(BuildError, "must be smaller than the engine stack depth"):
            self.load_temporary_config(
                {"rfp": {"maximum_depth": 4}, "futility": {"maximum_depth": 4}},
                {"engine": {"stack_depth": 4}},
            )

    def test_tt_tag_must_leave_index_entropy(self):
        with self.assertRaisesRegex(BuildError, "between 1 and 63"):
            self.load_temporary_config(engine_updates={"transposition_table": {"tag_bits": 64}})

    def test_tt_cache_index_bits_must_be_positive(self):
        with self.assertRaisesRegex(BuildError, "at least 1"):
            self.load_temporary_config(engine_updates={"transposition_table": {"cache_index_bits": 0}})


if __name__ == "__main__":
    unittest.main()
