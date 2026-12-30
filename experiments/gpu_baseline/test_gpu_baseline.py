import copy
import csv
import hashlib
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from workload_matrix import ROOT, build_scene, json_bytes, manifest
from report_generator import measurement, write_reports
from sim.verification.perf.perf_parser import GROUPS


class BaselineTests(unittest.TestCase):
    def test_all_frozen_scenes_generate_and_convert(self):
        here = Path(__file__).parent
        frozen = json.loads((here / "b0_workload_manifest.json").read_bytes())
        self.assertEqual(frozen, manifest())
        self.assertEqual(sum(case["check_video"] for case in frozen["cases"]), 1)
        self.assertEqual(sum(case["triangle_count"] for case in frozen["cases"]), 31)
        with tempfile.TemporaryDirectory() as temporary:
            out = Path(temporary)
            subprocess.run([sys.executable, "-B", str(here / "run_b0_benchmark.py"),
                            "--dry-run", "--out-dir", temporary], check=True, capture_output=True)
            self.assertFalse((out / "rtl").exists())
            for case in frozen["cases"]:
                name = case["case"]
                with self.subTest(case=name):
                    source = out / "scenes" / f"{name}.json"
                    binary = source.read_bytes()
                    self.assertEqual(binary, json_bytes(build_scene(name)))
                    self.assertEqual(hashlib.sha256(binary).hexdigest(), case["scene_sha256"])
                    command = source.with_suffix(".cmd").read_bytes()
                    subprocess.run([sys.executable, "-B",
                                    str(ROOT / "sim/verification/ref_py/scene_to_cmd.py"),
                                    str(source), str(out / "converted.cmd")], check=True)
                    self.assertEqual(command, (out / "converted.cmd").read_bytes())
                    self.assertEqual(command.count(b"RAW 07 "), case["triangle_count"])
                    self.assertTrue(command.endswith(f"PRESENT 1 {int(case['check_video'])}\n".encode()))

    def test_report_windows_and_missing_metrics(self):
        case = manifest()["cases"][2]
        scene = build_scene(case["case"])
        frame = {group: dict.fromkeys(keys.split(), 0) for group, keys in GROUPS.items()}
        frame["geometry"].update(hiz_enabled=False, triangles_submitted=1)
        frame["phase_cycles"].update(init=3, clear=5, flush=2, present=40, idle=2)
        frame["memory"].update(cache_hits=None, cache_misses=None)
        frame.update(frame_id=1, start_cycle=0, end_cycle=52,
                     core_only_cycles=10, end_to_end_cycles=52)
        summary = {key: copy.deepcopy(frame[key]) for key in GROUPS}
        summary.update(schema_version=1, perf_enabled=True, clock_mode="sync",
                       core_clk_mhz=50.0, pixel_clk_mhz=25.0, total_cycles=53,
                       signal_availability=dict(cache_hits="not_observable", cache_misses="not_observable"),
                       frames=[frame], triangles_file="perf_triangles.jsonl")
        summary["phase_cycles"]["idle"] += 1
        with tempfile.TemporaryDirectory() as temporary:
            out = Path(temporary)
            source = out / "perf_summary.json"
            source.write_bytes(json_bytes(summary))
            run = dict(git_sha="a" * 40, run_sec=0.01)
            row = measurement(case, scene, json.loads(source.read_bytes()), run)
            self.assertEqual((row["core_only_cycles"], row["end_to_end_cycles"]), (10, 52))
            self.assertIsNone(row["cache_hit_rate"])
            self.assertIsNone(row["z_reject_rate"])
            self.assertIsNone(row["accepted_fragments_per_draw_cycle"])
            write_reports(out, [row])
            prefix = out / "b0_benchmark_results"
            result, = json.loads(prefix.with_suffix(".json").read_bytes())["cases"]
            self.assertIsNone(result["cache_hit_rate"])
            with prefix.with_suffix(".csv").open(encoding="utf-8", newline="") as stream:
                record, = csv.DictReader(stream)
            self.assertEqual((record["core_only_cycles"], record["end_to_end_cycles"]), ("10", "52"))
            self.assertEqual(record["cache_hit_rate"], "")
            report = prefix.with_suffix(".md").read_text(encoding="utf-8")
            self.assertIn("frame.memory.cache_hits", report)
            self.assertIn("| 10 | 52 |", report)

            summary["frames"][0]["end_to_end_cycles"] = 53
            with self.assertRaises(ValueError):
                measurement(case, scene, summary, run)

