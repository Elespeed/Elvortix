import contextlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zlib

import gpu_viewer as viewer

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
SHA = "1234567890abcdef" * 2 + "12345678"


def save(path, data):
    path.write_text(json.dumps(data), encoding="utf-8")


class ViewerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temporary = tempfile.TemporaryDirectory(dir=HERE)
        cls.addClassCleanup(temporary.cleanup)
        cls.base = Path(temporary.name)
        cls.bridge = cls.base / "bridge"
        subprocess.run([sys.executable, "-B", str(ROOT / "tools/gpu_scene_bridge/gpu_scene_bridge.py"),
                        "--demo", "rotating_cube_6f", "--output", str(cls.bridge)],
                       cwd=ROOT, check=True, capture_output=True)
        cls.manifest_path = cls.bridge / "frame_manifest.json"
        cls.manifest, cls.scene = viewer.load_inputs(cls.manifest_path)

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(dir=self.base)
        self.addCleanup(temporary.cleanup)
        self.folder = Path(temporary.name)
        self.gpu = self.folder / "gpu"
        self.gpu.mkdir()
        self.output = self.folder / "viewer"
        self.result = self.folder / "result.json"
        self.runner = dict(status="PASS", git_sha=SHA, gpu_result="gpu/result.json", run_sec=1.25)
        (self.folder / "scene.cmd").write_bytes(viewer.scene_to_cmd(self.scene).encode())
        self.gpu_result = self.gpu / "result.json"
        self.payload = dict(schema_version=1, producer="sv", status="PASS", git_sha="0" * 40, frames=[])
        for frame in self.manifest["frames"]:
            fid = frame["frame_id"]
            record = dict(frame_id=fid, page=fid % 2, render_cycles=fid * 10)
            for plane, (w, h, stride) in viewer.PLANES.items():
                if plane == "rgb332" and not frame["check_video"]:
                    record["rgb332_crc32"] = None
                    continue
                data = bytes([fid]) * (w * h * stride)
                (self.gpu / f"frame_{fid}_{plane}.bin").write_bytes(data)
                record[f"{plane}_crc32"] = f"0x{zlib.crc32(data):08x}"
            self.payload["frames"].append(record)
        self.save_results()

    def save_results(self):
        save(self.result, self.runner)
        save(self.gpu_result, self.payload)

    def run_viewer(self, mode):
        return viewer.main(["--mode", mode, "--manifest", str(self.manifest_path),
                            "--result", str(self.result), "--output", str(self.output),
                            "--expected-git-sha", SHA])

    def report(self):
        return viewer.read_json(self.output / "viewer_report.json")

    def test_bridge_preview(self):
        self.assertEqual(self.run_viewer("preview"), 0)
        source, = self.report()["sources"]
        self.assertEqual(source["source_kind"], "software_reference")
        self.assertEqual(len(source["frames"]), 6)
        self.assertGreater(source["metrics"]["software_fps"], 0)
        directory = self.output / "software_reference"
        self.assertTrue((directory / "frame_6_z16.png").read_bytes().startswith(b"\x89PNG"))
        self.assertTrue((directory / "frame_1_rgb565.ppm").read_bytes().startswith(b"P6\n320 240\n"))
        self.assertIn("data:image/png;base64,", (self.output / "viewer.html").read_text(encoding="utf-8"))

    def test_rtl(self):
        with patch.object(viewer.exact_model, "render_scene", side_effect=AssertionError):
            self.assertEqual(self.run_viewer("rtl"), 0)
        source, = self.report()["sources"]
        self.assertEqual(source["source_kind"], "rtl_simulation")
        self.assertEqual(source["metrics"]["render_cycles"], 210)
        self.assertEqual(source["metrics"]["host_wall_seconds"], 1.25)
        self.assertEqual(source["metrics"]["git_sha"], SHA)
        self.assertEqual(source["metrics"]["offline_playback_fps"], 6)
        self.assertGreater(source["metrics"]["export_seconds"], 0)
        directory = self.output / "rtl_simulation"
        self.assertTrue((directory / "frame_1_rgb332.png").is_file())
        self.assertFalse((directory / "frame_2_rgb332.png").exists())

    def test_compare(self):
        self.assertEqual(self.run_viewer("compare"), 0)
        self.assertEqual({s["source_kind"] for s in self.report()["sources"]},
                         {"rtl_simulation", "software_reference"})

    def assert_rejected(self, message):
        self.save_results()
        stderr = io.StringIO()
        with patch.object(viewer.exact_model, "render_scene", side_effect=AssertionError), contextlib.redirect_stderr(stderr):
            self.assertEqual(self.run_viewer("compare"), 1)
        self.assertIn(message, stderr.getvalue())
        source, = self.report()["sources"]
        self.assertEqual(source["source_kind"], "rtl_simulation")
        self.assertEqual(source["status"], "FAIL")
        self.assertEqual(source["frames"], [])
        self.assertNotIn("data:image/png;base64,", (self.output / "viewer.html").read_text(encoding="utf-8"))

    def test_missing_file(self):
        (self.gpu / "frame_6_z16.bin").unlink()
        self.assert_rejected("frame_6_z16.bin")

    def test_missing_record(self):
        self.payload["frames"].pop()
        self.assert_rejected("缺帧")

    def test_bad_size(self):
        (self.gpu / "frame_3_rgb565.bin").write_bytes(b"bad")
        self.assert_rejected("字节数")

    def test_bad_crc(self):
        self.payload["frames"][0]["rgb332_crc32"] = "0x00000000"
        self.assert_rejected("CRC32")

    def test_duplicate_id(self):
        self.payload["frames"][1]["frame_id"] = 1
        self.assert_rejected("重复 frame_id")

    def test_failed_runner(self):
        self.runner["status"] = "FAIL"
        self.assert_rejected("状态 FAIL")

    def test_failed_gpu(self):
        self.payload["status"] = "FAIL"
        self.assert_rejected("GPU result.json 状态 FAIL")

    def test_wrong_page(self):
        self.payload["frames"][0]["page"] = 0
        self.assert_rejected("页号")

    def test_wrong_sha(self):
        self.payload["git_sha"] = "1" * 40
        self.assert_rejected("Git SHA")

    def test_wrong_command_stream(self):
        (self.folder / "scene.cmd").write_bytes(b"wrong")
        self.assert_rejected("scene.cmd")
