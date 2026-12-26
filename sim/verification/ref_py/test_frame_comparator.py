import json
from pathlib import Path
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from sim.verification.ref_py import frame_comparator


class FrameComparatorTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.rtl = self.root / "rtl"
        self.cpp = self.root / "cpp"
        self.scene = dict(schema_version=1, textures=[], frames=[
            dict(frame_id=1, check_video=True, commands=[{"op": "present"}]),
            dict(frame_id=2, check_video=False, commands=[{"op": "present"}]),
        ])
        self.records = [dict(frame_id=1, page=1, video_timing_diff_count=0),
                        dict(frame_id=2, page=0, video_timing_diff_count=0)]
        for directory in (self.rtl, self.cpp):
            directory.mkdir()
            self.write_records(directory, self.records)
            for frame_id in (1, 2):
                for plane in ("rgb565", "z16"):
                    (directory / f"frame_{frame_id}_{plane}.bin").write_bytes(bytes(153600))
            (directory / "frame_1_rgb332.bin").write_bytes(bytes(307200))

    def write_records(self, directory, records):
        (directory / "result.json").write_text(json.dumps({"frames": records}), encoding="utf-8")

    def compare(self, **options):
        return frame_comparator.compare_case_frames(self.scene, self.rtl, self.cpp, **options)

    def assert_failure(self, result, code, frame_id, **details):
        self.assertEqual(result["overall_status"], "FAIL")
        self.assertEqual(result["status"], "FAIL")
        expected = dict(code=code, frame_id=frame_id, **details)
        self.assertTrue(any(expected.items() <= error.items() for error in result["errors"]),
                        result["errors"])

    def test_two_pages_with_video_and_reversed_metadata(self):
        self.write_records(self.cpp, self.records[::-1])
        result = self.compare()
        self.assertEqual(result["status"], "PASS")
        self.assertEqual(result["py_exact_status"], "PASS")
        self.assertEqual([f["expected_page"] for f in result["frames"]], [1, 0])
        for frame, planes in zip(result["frames"], ({"rgb565", "z16", "rgb332"}, {"rgb565", "z16"})):
            self.assertEqual(set(frame["rtl_vs_cpp"]), planes)
            self.assertEqual(frame["rtl_vs_py_exact"]["total_diffs"], 0)
            for cmp in frame["rtl_vs_cpp"].values():
                self.assertEqual(cmp["diff_count"], 0)
                self.assertEqual(cmp["crc32"]["actual"], cmp["crc32"]["reference"])

    def test_second_frame_rtl_pixel_flip(self):
        path = self.rtl / "frame_2_rgb565.bin"
        with path.open("r+b") as stream:
            stream.seek(2 * (320 * 12 + 23))
            stream.write(struct.pack("<H", 0x102))
        result = self.compare()
        self.assert_failure(result, "pixel_mismatch", 2)
        cmp = result["frames"][1]["rtl_vs_cpp"]["rgb565"]
        self.assertEqual(cmp["diff_count"], 1)
        self.assertEqual(cmp["first_diff"],
                         dict(frame_id=2, plane="RGB565", x=23, y=12, got=0x102, expected=0))
        self.assertEqual(cmp["comparison_pair"], "rtl_vs_cpp")
        self.assertEqual(cmp["sources"], {"actual": str(path),
                                          "reference": str(self.cpp / path.name)})
        self.assertNotEqual(cmp["crc32"]["actual"], cmp["crc32"]["reference"])
        diagnosis = result["frames"][1]["rtl_vs_py_exact"]
        self.assertEqual(diagnosis["counts"]["implementation_bug"], 1)
        self.assertEqual(diagnosis["sample_diffs"][0]["got"], 0x102)

    def test_last_frame_missing_in_each_source(self):
        for source, directory in (("rtl", self.rtl), ("cpp", self.cpp)):
            with self.subTest(source=source):
                self.write_records(directory, self.records[:1])
                self.assert_failure(self.compare(run_py_exact=False), "missing_frame", 2, source=source)
                self.write_records(directory, self.records)

    def test_duplicates_in_each_source(self):
        for source, directory in (("rtl", self.rtl), ("cpp", self.cpp)):
            with self.subTest(source=source):
                self.write_records(directory, [*self.records, self.records[0]])
                self.assert_failure(self.compare(run_py_exact=False), "duplicate_frame_id", 1,
                                    source=source)
                self.write_records(directory, self.records)

    def test_both_sources_agree_on_wrong_page(self):
        records = [self.records[0], dict(self.records[1], page=1)]
        self.write_records(self.rtl, records)
        self.write_records(self.cpp, records)
        result = self.compare(run_py_exact=False)
        for source in ("rtl", "cpp"):
            self.assert_failure(result, "wrong_page", 2, source=source, got=1, expected=0)

    def test_surface_check_does_not_toggle_page(self):
        self.scene["frames"][1]["commands"] = [{"op": "check_surface"}]
        self.scene["frames"].append(dict(frame_id=3, check_video=False, commands=[{"op": "present"}]))
        records = [*self.records, dict(frame_id=3, page=0, video_timing_diff_count=0)]
        for directory in (self.rtl, self.cpp):
            self.write_records(directory, records)
            for plane in ("rgb565", "z16"):
                (directory / f"frame_3_{plane}.bin").write_bytes(bytes(153600))
        result = self.compare()
        self.assertEqual(result["status"], "PASS")
        self.assertEqual([f["expected_page"] for f in result["frames"]], [1, 0, 0])

    def test_missing_video_is_not_backfilled(self):
        (self.rtl / "frame_1_rgb332.bin").unlink()
        result = self.compare()
        self.assert_failure(result, "missing_plane", 1, source="rtl", plane="RGB332")
        self.assertIsNone(result["frames"][0]["rtl_vs_py_exact"])
        self.assertIsNotNone(result["frames"][1]["rtl_vs_py_exact"])

    def test_truncated_and_oversized_planes(self):
        for size in (153599, 153601):
            with self.subTest(size=size):
                (self.rtl / "frame_2_z16.bin").write_bytes(bytes(size))
                self.assert_failure(self.compare(run_py_exact=False), "invalid_plane_size", 2,
                                    source="rtl", plane="Z16", expected_bytes=153600)

    def test_video_timing_difference(self):
        self.write_records(self.rtl, [dict(self.records[0], video_timing_diff_count=4), self.records[1]])
        self.assert_failure(self.compare(run_py_exact=False), "video_timing_diff_count", 1, got=4)

    def test_python_exception_fails_case(self):
        with patch.object(frame_comparator.exact_model, "render_scene", side_effect=RuntimeError("boom")):
            result = self.compare()
        self.assertEqual(result["py_exact_status"], "ERROR")
        self.assert_failure(result, "py_exact_error", None, message="RuntimeError: boom")
        self.assertEqual(result["frames"][1]["rtl_vs_cpp"]["rgb565"]["diff_count"], 0)

    def test_cli_exit_codes(self):
        scene_path = self.root / "scene.json"
        scene_path.write_text(json.dumps(self.scene), encoding="utf-8")
        out = self.root / "comparison.json"
        command = [sys.executable, "-B", "-m", frame_comparator.__name__, "--scene", str(scene_path),
                   "--rtl-dir", str(self.rtl), "--cpp-dir", str(self.cpp), "--out", str(out)]
        self.assertEqual(subprocess.run(command, check=False).returncode, 0)
        self.assertEqual(json.loads(out.read_text(encoding="utf-8"))["status"], "PASS")
        (self.rtl / "frame_2_z16.bin").unlink()
        self.assertEqual(subprocess.run(command, check=False).returncode, 1)
        self.assertEqual(json.loads(out.read_text(encoding="utf-8"))["status"], "FAIL")
