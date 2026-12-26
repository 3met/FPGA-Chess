"""Package ownership, build isolation and compiler wiring."""

import argparse
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from tools.evaluation_model import ROM_FILES
from tools.hardware_build.common import BuildError
from tools.hardware_build.engine_config import config_for_target, load_engine_config
from tools.hardware_build.manifest import expand_source_set, load_manifest
from tools.hardware_build.rtl_config import configuration_inputs, configured_sources
from tools.hardware_build.simulation import command_compile, compile_modelsim
from tools.hardware_build.synthesis import write_vivado_project


class RTLConfigTests(unittest.TestCase):
    def setUp(self):
        self.manifest = load_manifest()
        self.simulation = self.manifest["simulator"]

    def test_separate_builds_keep_their_selected_capacities(self):
        """Single-entry and non-power-of-two type widths remain build-local."""
        config = load_engine_config(self.simulation["engine_config"])
        sources = expand_source_set(self.manifest, "engine-types")
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            cases = ((1, 1, 2), (3, 33, 4), (17, 65, 16))
            for threads, stack_depth, slots in cases:
                config.update(threads=threads, stack_depth=stack_depth, nnue_cache_entries=slots)
                configured_sources(root / str(threads), sources, config)
            for threads, stack_depth, slots in cases:
                directory = root / str(threads)
                self.assertEqual([p.name for p in directory.iterdir()], ["engine_config.sv"])
                source = (directory / "engine_config.sv").read_text()
                self.assertIn(f"THREAD_COUNT = {threads};", source)
                self.assertIn(f"STACK_DEPTH = {stack_depth};", source)
                self.assertIn(f"NNUE_CACHE_ENTRIES = {slots};", source)

    def test_board_clocks_survive_engine_selection(self):
        """An engine override can change resources without silently changing PLLs."""
        target = self.manifest["synthesis_targets"]["quartus-de1-soc"]
        profile = self.simulation["engine_config"]
        board = config_for_target(target)
        alternate = config_for_target(dict(target, engine_config=profile))
        self.assertEqual(alternate["clocks"], board["clocks"])
        self.assertEqual(alternate["engine_config"], profile)
        self.assertNotEqual(alternate["digest"], board["digest"])
        for invalid in ({}, {"engine_config": ""}, {"board_config": ""}):
            with self.subTest(target=invalid), self.assertRaises(BuildError):
                config_for_target(invalid)

    def test_transport_and_common_rtl_skip_configuration(self):
        """Independent RTL can compile without loading the chess evaluation model."""
        with tempfile.TemporaryDirectory() as temporary, \
                mock.patch("tools.hardware_build.rtl_config.load_engine_config") as load:
            for name in ("uart", "sdram", "async-fifo", "reset-control"):
                sources = expand_source_set(self.manifest, name)
                self.assertEqual(configured_sources(Path(temporary), sources, "unused"), sources)
            load.assert_not_called()
            self.assertFalse(list(Path(temporary).iterdir()))

    def test_isolated_configuration_skips_evaluation_model(self):
        """Generating type widths and time policy does not require NNUE data."""
        with tempfile.TemporaryDirectory() as temporary, \
                mock.patch("tools.hardware_build.engine_config.load_model") as load:
            root = Path(temporary)
            sources = expand_source_set(self.manifest, "time-management")
            configured_sources(root, sources, self.simulation["engine_config"])
            load.assert_not_called()
            self.assertEqual({p.name for p in root.iterdir()}, {"engine_config.sv", "search_config.sv"})

    def test_selected_roms_match_consumers(self):
        """Only compile the ROM images referenced by each source set."""
        for name, expected in (("board-update-pipeline", {"pst_values.hex", "pst_values_endgame.hex"}),
                               ("nnue", {rom for rom in ROM_FILES if not rom.startswith("pst_")}),
                               ("move-generator", set()), ("engine", set(ROM_FILES))):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                sources = expand_source_set(self.manifest, name)
                configured_sources(root, sources, self.simulation["engine_config"])
                self.assertEqual({p.name for p in (root / "rom").glob("*.hex")}, expected)
                self.assertFalse((root / "board_config.sv").exists())

    def test_header_references_and_comments(self):
        """An include may use a generated package even when its parent does not."""
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / "bench.sv"
            source.write_text('`include "inner.svh"\n// board_config::ENGINE_CLOCK_FREQ\n')
            (root / "inner.svh").write_text("/* import engine_config::*; */ import search_config::*;")
            self.assertEqual(configuration_inputs([source]), {"search_config": {"*"}})

    def test_modelsim_compiles_packages_first(self):
        """Pass the package to vlog before the consuming RTL."""
        sources = expand_source_set(self.manifest, "engine-types")
        with tempfile.TemporaryDirectory() as temporary, \
                mock.patch("tools.hardware_build.simulation.modelsim_tools", return_value={"vlib": "vlib", "vlog": "vlog"}), \
                mock.patch("tools.hardware_build.simulation.run_command", return_value=(0, "", 0)) as run:
            result = compile_modelsim("types", sources, Path(temporary), self.simulation)
            self.assertTrue(result["ok"])
            command = run.call_args.args[0]
            generated = Path(temporary) / "engine_config.sv"
            self.assertLess(command.index(str(generated)), command.index(str(sources[0])))

    def test_compile_selects_clocks_only_for_board_and_profiler(self):
        """Compiling several sets in one process must keep their options isolated."""
        with mock.patch("tools.hardware_build.simulation.compile_modelsim") as compile_set, \
                mock.patch("builtins.print"):
            compile_set.return_value = {"ok": True, "message": "", "elapsed": 0, "log": Path.cwd()}
            command_compile(argparse.Namespace(sets=["engine-profile", "quartus-de1-soc", "engine"]))
        profile, board, standalone = [call.args[3] for call in compile_set.call_args_list]
        self.assertEqual(profile["engine_config"]["clocks"], board["engine_config"]["clocks"])
        self.assertIn("+define+FPGA_CHESS_PROFILE", profile["modelsim"]["vlog_args"])
        self.assertEqual(board["modelsim"], self.simulation["modelsim"])
        self.assertEqual(standalone, self.simulation)

    def test_vivado_compiles_only_selected_packages(self):
        """Module targets use independent build directories and no board logic."""
        for name in ("vivado-generic", "vivado-nnue"):
            target = self.manifest["synthesis_targets"][name]
            with self.subTest(name=name), tempfile.TemporaryDirectory() as temporary, \
                    mock.patch("tools.hardware_build.synthesis.BUILD_ROOT", Path(temporary)):
                tcl = write_vivado_project(self.manifest, name, target, "test-part")
                source = tcl.read_text()
                self.assertLess(source.index("evaluation_config.sv"), source.index("chess_defs.sv"))
                self.assertLess(source.index("engine_config.sv"), source.index("engine_types.sv"))
                self.assertNotIn("board_config.sv", source)
                self.assertNotIn("search_config.sv", source)
