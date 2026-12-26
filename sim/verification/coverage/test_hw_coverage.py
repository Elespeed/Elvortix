from collections import Counter
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from sim.verification.coverage.hw_coverage import (
    collect_hw_coverage,
    write_hw_coverage_report,
)


class HardwareCoverageTest(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.directory = Path(temp.name)
        self.path = self.directory / "hw_events.jsonl"
        self.scene = {"scene_id": "sample", "clock_mode": "async",
                      "backpressure": {"mode": "random_bp"},
                      "explicit_bins": ["geometry/sliver/interior"]}

    def collect(self, events, statuses=None):
        if events is not None:
            self.path.write_text("".join(json.dumps(event) + "\n" for event in events), encoding="utf-8")
        return collect_hw_coverage([(self.scene, self.path, statuses or {})])

    @staticmethod
    def event(kind, seq, frame=1, **fields):
        return {"event": kind, "frame_id": frame, "cmd_seq": seq, "cycle": 100 + seq, **fields}

    def axi(self, **changes):
        counters = dict(aw_wait=0, w_wait=0, aw_lag=0, w_lag=0, b_stall=0, r_stall=0)
        counters.update(changes)
        return self.event("axi_op", 1, op="draw", **counters)

    def triangle(self, seq, coords, frame=1):
        vertices = {f"v{i}": [x, y, 16384] for i, (x, y) in enumerate(coords)}
        return self.event("triangle", seq, frame, **vertices)

    def depth(self, seq, compare, relation, passed, write_en, written):
        return self.event("depth_eval", seq, z_test_en=1, z_compare=compare,
                          relation=relation, passed=passed, z_write_en=write_en,
                          z_written=written, count=30)

    def test_full_event_log_and_reports(self):
        events = [
            self.axi(aw_lag=2, w_wait=1, b_stall=3, r_stall=4),
            self.triangle(2, [(0, 0), (256, 0), (0, 256)]),
            self.triangle(3, [(256, 0), (0, 256), (256, 256)]),
            self.depth(4, 3, "gt", 1, 1, 1),
            self.event("clear", 5, color_en=1, z_en=0),
            self.event("present", 6, from_page=0, to_page=1, clock_mode="async", present_count=1),
            self.event("present", 7, frame=2, from_page=1, to_page=0, clock_mode="async", present_count=2),
            self.event("present", 8, frame=3, from_page=0, to_page=1, clock_mode="async", present_count=3),
        ]
        report = self.collect(events, {1: "PASS", 2: "PASS", 3: "PASS"})
        bins = report["bins"]
        self.assertEqual(Counter(entry["requirement_id"] for entry in bins.values()), {
            "GPU-GEOMETRY": 21, "GPU-DEPTH": 12, "GPU-AXI": 30, "GPU-PAGE": 8, "GPU-Z-GATE": 4,
        })
        self.assertEqual(report["summary"], {
            "planned": 1, "hw_hit": 14, "passed": 14, "failed": 0,
            "untested": 57, "unobserved": 57, "unreachable": 4,
        })
        for mode in ("aw_delay", "w_delay", "b_stall", "r_stall", "random_bp"):
            self.assertEqual(bins[f"axi/{mode}/draw"]["passed"], 1)
        self.assertEqual(bins["depth/near_pass/z_write_on"]["passed"], 1)
        for name in ("page0_to_1", "page1_to_0", "multi_frame_flip", "clear_keep_z"):
            self.assertGreater(bins[f"page/async/{name}"]["passed"], 0)
        trace = {"case_id": "sample", "frame_id": 1, "cmd_seq": 3, "cycle": 103}
        shared = bins["geometry/shared_edge/interior"]["evidence"]
        self.assertEqual(shared[0]["shared_edge_peer"], trace)
        self.assertEqual(shared[1], {**trace, "event": "triangle", "frame_status": "PASS",
                                     "shared_edge_peer": {"case_id": "sample", "frame_id": 1,
                                                          "cmd_seq": 2, "cycle": 102}})
        self.assertEqual(bins["geometry/sliver/interior"]["planned"], 1)
        self.assertEqual(bins["geometry/sliver/interior"]["hw_hit"], 0)
        for entry in bins.values():
            if entry["unreachable"]:
                self.assertIn("SLVERR", entry["unreachable_reason"])
        json_path, md_path = write_hw_coverage_report(self.directory, report)
        self.assertEqual(json.loads(json_path.read_text(encoding="utf-8")), report)
        self.assertIn("geometry/shared_edge/interior", md_path.read_text(encoding="utf-8"))

    def test_missing_and_empty_events(self):
        for events in (None, []):
            with self.subTest(events=events):
                report = self.collect(events, {1: "PASS"})
                self.assertEqual(report["summary"]["hw_hit"], 0)
                self.assertEqual(report["summary"]["untested"], 71)
                self.assertEqual(report["summary"]["unobserved"], 71)
                self.assertTrue(report["bins"]["geometry/sliver/interior"]["unobserved_reason"])

    def test_configured_backpressure_requires_bus_activity(self):
        for mode in ("b_stall", "random_bp", "aw_delay"):
            with self.subTest(mode=mode):
                self.scene["backpressure"]["mode"] = mode
                self.scene["scene_id"] = f"directed_axi_{mode}_draw"
                bins = self.collect([self.axi()], {1: "PASS"})["bins"]
                self.assertEqual(bins[f"axi/{mode}/draw"]["planned"], 1)
                self.assertEqual(bins[f"axi/{mode}/draw"]["hw_hit"], 0)
                self.assertEqual(bins["axi/none/draw"]["hw_hit"], 1)

    def test_failed_and_missing_frame_comparison(self):
        for statuses, failed in (({1: "FAIL"}, 1), ({2: "PASS"}, 0)):
            with self.subTest(statuses=statuses):
                entry = self.collect([self.axi()], statuses)["bins"]["axi/none/draw"]
                self.assertEqual((entry["hw_hit"], entry["failed"], entry["passed"]), (1, failed, 0))
                self.assertEqual(entry["untested"], not failed)

    def test_geometry_boundaries_and_shared_edge_scope(self):
        events = [
            self.triangle(1, [(319*16, 0), (335*16, 0), (334*16, 16)]),
            self.triangle(2, [(320*16, 0), (321*16, 0), (322*16 + 1, 0)]),
            self.triangle(3, [(319*16, 0), (335*16, 0), (334*16, 16)], frame=2),
        ]
        bins = self.collect(events)["bins"]
        self.assertEqual(bins["geometry/sliver/screen_edge"]["hw_hit"], 2)
        self.assertEqual(bins["geometry/degenerate/out_of_visible"]["hw_hit"], 1)
        self.assertEqual(bins["geometry/subpixel/out_of_visible"]["hw_hit"], 1)
        self.assertEqual(bins["geometry/shared_edge/screen_edge"]["hw_hit"], 0)

    def test_depth_compare_and_actual_write(self):
        events = []
        for seq, (mode, relation, passed) in enumerate(
            [(3, "gt", 1), (3, "lt", 0), (3, "eq", 1), (4, "eq", 0), (2, "eq", 1), (7, "gt", 0)]
        ):
            events.extend([self.depth(seq * 2, mode, relation, passed, 0, 0),
                           self.depth(seq * 2 + 1, mode, relation, passed, 1, passed)])
        bins = self.collect(events, {1: "PASS"})["bins"]
        self.assertEqual(sum(entry["passed"] for key, entry in bins.items() if key.startswith("depth/")), 12)
        disabled = {**self.depth(1, 3, "gt", 1, 1, 1), "z_test_en": 0}
        invalid = [disabled, self.depth(2, 3, "gt", 1, 1, 0),
                   self.depth(3, 3, "gt", 1, 0, 1), self.depth(4, 3, "gt", 0, 0, 0)]
        self.assertEqual(self.collect(invalid)["summary"]["hw_hit"], 0)

    def test_page_requires_matching_clock_and_flip(self):
        events = [
            self.event("present", 1, from_page=0, to_page=1, clock_mode="sync", present_count=3),
            self.event("present", 2, from_page=0, to_page=0, clock_mode="async", present_count=3),
            self.event("clear", 3, color_en=1, z_en=1),
            self.event("clear", 4, color_en=0, z_en=0),
        ]
        self.assertEqual(self.collect(events)["summary"]["hw_hit"], 0)


if __name__ == "__main__":
    unittest.main()
