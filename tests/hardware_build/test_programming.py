import hashlib
import json
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from tools.hardware_build.common import BuildError
from tools.hardware_build.programming import flash_quartus, validate_synthesized_artifact


class CableSelectionTests(unittest.TestCase):
    def test_programmer_uses_the_matching_chain_and_position(self):
        """A digit in a cable name must not override the numeric chain selection."""
        scan = "1) USB-1 [port 2]\n  11111111\n2) USB-2 [port 1]\n  11111111\n  22222222\n"
        for cable, device, chain, position in ((None, "22222222", "2", 2), ("1", "11111111", "1", 1)):
            with self.subTest(cable=cable), mock.patch(
                "tools.hardware_build.programming.require_tool"
            ), mock.patch("tools.hardware_build.programming.run_command",
                          side_effect=[(0, scan, 0), (0, "", 0)]) as run, mock.patch("builtins.print"):
                target = {"mode": "jtag", "jtag_id": device, "synthesis_target": "fixture"}
                flash_quartus("fixture", target, Path("image.sof"), cable, None, False)
                command = run.call_args.args[0]
                self.assertEqual(command[command.index("-c") + 1], chain)
                self.assertIn(f"p;image.sof@{position}", command)


class ProgrammingReceiptTests(unittest.TestCase):
    def test_rejects_non_object_receipts_and_missing_build_identity(self):
        """A matching file hash alone cannot establish a successful build."""
        with tempfile.TemporaryDirectory() as temporary:
            build_root = Path(temporary)
            build_dir = build_root / "fixture"
            build_dir.mkdir()
            artifact = build_dir / "image.sof"
            artifact.write_bytes(b"image")
            incomplete = {
                "status": "complete",
                "artifact": str(artifact),
                "artifact_sha256": hashlib.sha256(artifact.read_bytes()).hexdigest(),
            }
            for receipt in (None, [], "invalid", incomplete):
                (build_dir / "synthesis.json").write_text(json.dumps(receipt), encoding="utf-8")
                with self.subTest(receipt=receipt), mock.patch(
                    "tools.hardware_build.programming.BUILD_ROOT", build_root
                ), self.assertRaises(BuildError):
                    validate_synthesized_artifact({"synthesis_target": "fixture"}, artifact)

    def test_accepts_only_the_artifact_named_by_a_successful_receipt(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            build_root = Path(temp_dir)
            build_dir = build_root / "quartus-test"
            build_dir.mkdir()
            artifact = build_dir / "fpga_chess.sof"
            artifact.write_bytes(b"candidate image")
            digest = hashlib.sha256(artifact.read_bytes()).hexdigest()
            target = {"synthesis_target": "quartus-test"}
            metadata = {
                "status": "complete",
                "build_id": "1234",
                "validated_build_id": "1234",
                "artifact": str(artifact),
                "artifact_sha256": digest,
            }
            (build_dir / "synthesis.json").write_text(json.dumps(metadata), encoding="utf-8")

            with mock.patch("tools.hardware_build.programming.BUILD_ROOT", build_root):
                validate_synthesized_artifact(target, artifact)
                # Change one receipt field at a time so each rejection has one cause.
                for field, value in (("status", "failed"), ("build_id", None),
                                     ("validated_build_id", "different"),
                                     ("artifact", str(build_dir / "other.sof")),
                                     ("artifact_sha256", "wrong digest")):
                    with self.subTest(field=field):
                        (build_dir / "synthesis.json").write_text(
                            json.dumps({**metadata, field: value}), encoding="utf-8")
                        with self.assertRaisesRegex(BuildError, "latest successful synthesis"):
                            validate_synthesized_artifact(target, artifact)
                (build_dir / "synthesis.json").write_text(json.dumps(metadata), encoding="utf-8")
                artifact.write_bytes(b"stale image")
                with self.assertRaisesRegex(BuildError, "latest successful synthesis"):
                    validate_synthesized_artifact(target, artifact)


if __name__ == "__main__":
    unittest.main()
