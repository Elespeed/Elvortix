"""单元测试与定向仿真实测验证。"""

import argparse
import json
import struct
import unittest
from pathlib import Path

from perf_parser import GROUPS, derived, load_capture, ratio, validate


def anchor_commands():
    commands = ["CLEAR 1 1 10a2", "RAW 30 601d", "RAW 18 7670767076737673",
                "RAW 00 ff0000ff000000ff", "RAW 01 0"]
    # 同一个 4×4 tile，前两次覆盖相同的 6 个整点。第三次面积为零。
    for z, vertices in [
        (0x8000, [(4, 4), (6, 4), (4, 6)]),
        (0x4000, [(4, 4), (6, 4), (4, 6)]),
        (0x8000, [(4, 4), (5, 5), (6, 6)]),
    ]:
        for i, (x, y) in enumerate(vertices):
            commands.append(f"RAW {7 if i == 2 else 6:02x} 8000{z:04x}{y*16:04x}{x*16:04x}")
    return [*commands, "FLUSH", "PRESENT 1 1"]


def check(condition, message):
    if not condition:
        raise AssertionError(message)


def check_anchor(disabled, enabled):
    files = {"frame_1_rgb565.bin": 153600, "frame_1_z16.bin": 153600,
             "frame_1_rgb332.bin": 307200, "hw_events.jsonl": None, "result.json": None}
    for name, size in files.items():
        left, right = (disabled / name).read_bytes(), (enabled / name).read_bytes()
        check(left == right, f"PERF_EN changed {name}")
        check(size is None or len(right) == size, f"{name}: incorrect size")
    for name in ("perf_summary.json", "perf_triangles.jsonl"):
        check(not (disabled / name).exists(), f"PERF_EN=0 generated {name}")
    result = json.loads((enabled / "result.json").read_text(encoding="utf-8"))
    check(result["status"] == "PASS" and result["protocol_checks"]["failures"] == 0,
          "R2 scoreboard did not pass")
    summary, triangles = load_capture(enabled)
    expected = [(16, 6, 6, 0, 0), (16, 6, 6, 6, 0), (0, 0, 0, 0, 1)]
    keys = ("candidates_tested", "pixels_covered", "fragments_accepted", "z_reject", "degenerate_skipped")
    actual = [tuple(tri[key] for key in keys) for tri in triangles]
    check(actual == expected, f"triangle anchors expected {expected}, got {actual}")
    events = [json.loads(line) for line in (enabled / "hw_events.jsonl").read_text().splitlines()]
    compare_counts = {key: 0 for key in ("z_tests", "z_pass", "z_reject", "z_writes")}
    for event in events:
        if event["event"] == "depth_eval" and event["z_test_en"]:
            count = event["count"]
            compare_counts["z_tests"] += count
            compare_counts["z_pass" if event["passed"] else "z_reject"] += count
            compare_counts["z_writes"] += count * event["z_written"]
    expected_pp = dict(z_tests=12, z_pass=6, z_reject=6, z_writes=6,
                       color_writes=6, blend_or_dst_reads=0)
    pp = summary["pixel_pipeline"]
    check(pp == expected_pp, f"expected {expected_pp}, got {pp}")
    check(all(pp[key] == val for key, val in compare_counts.items()), "R2 depth trace disagrees")
    for key in ("triangles_submitted", "triangles_accepted", "triangles_retired"):
        check(summary["geometry"][key] == 3, f"{key}: expected 3")
    check(summary["geometry"]["triangles_degenerate_skipped"] == 1, "expected one degenerate skip")
    check(summary["geometry"]["tile_reject_count"] == 0, "one touched tile per nondegenerate triangle")

    # RAW 和 CLEAR 各有三次 AXI 写，其余两条各有一次。
    writes = sum(3 if line.startswith(("RAW ", "CLEAR ")) else 1 for line in anchor_commands())
    axi = summary["axi_backpressure"]
    check(axi == dict(aw_wait_cycles=0, w_wait_cycles=0, b_stall_cycles=4*writes, r_stall_cycles=0),
          f"unexpected AXI backpressure {axi}")
    check(sum(event["b_stall"] for event in events if event["event"] == "axi_op") == 4*writes,
          "R2 AXI trace disagrees")
    mem = summary["memory"]
    for direction in ("rd", "wr"):
        req, accept, ack = (mem[f"vram_{direction}_{key}"] for key in ("req", "accept", "ack"))
        check(req == accept == ack and ack > 0, f"incomplete VRAM {direction} transactions")
        check(mem[f"vram_{direction}_bytes"] == 32*ack, f"unexpected tile {direction} byte count")
    check(mem["vram_wr_ack"] == 2, "flush should write one dirty tile per cache")
    check(mem["cache_hits"] == 22 and mem["cache_misses"] == 2, f"unexpected cache tags {mem}")
    scan = summary["scanout"]
    check(scan["valid_pixels"] >= 307200 and scan["fifo_underrun_count"] == 0,
          f"unexpected scanout counts {scan}")
    frame = summary["frames"][0]
    check(frame["end_cycle"] == summary["total_cycles"], "single frame should cover full run")
    for key in GROUPS:
        check(frame[key] == summary[key], f"frame and total differ for {key}")

    for file, background, inside in (("rgb565", 0x10a2, 0xf800), ("z16", 0, 0x8000)):
        words = struct.unpack("<76800H", (enabled / f"frame_1_{file}.bin").read_bytes())
        expected_words = [background] * 76800
        for dy in range(3):
            for dx in range(3-dy):
                expected_words[(4+dy)*320 + 4+dx] = inside
        check(words == tuple(expected_words), f"hand-generated {file} plane mismatch")
    print(f"PASS byte equality and RTL anchors ({result['protocol_checks']['total']} R2 checks)")
    print(json.dumps({"triangles": actual, "pipeline": pp, "axi": axi, "memory": mem,
                      "scanout": scan, "phase_cycles": summary["phase_cycles"]}, indent=2))


def empty_summary():
    return {
        "schema_version": 1, "perf_enabled": True, "clock_mode": "sync",
        "core_clk_mhz": 50, "pixel_clk_mhz": 25, "total_cycles": 0,
        "signal_availability": {"tile_full_cover_count": "unimplemented_in_rtl",
                                "fifo_min_level": "observable_when_display_enabled"},
        "frames": [],
        **{group: dict.fromkeys(keys.split(), 0) for group, keys in GROUPS.items()},
    }


class PerfParserTests(unittest.TestCase):
    def setUp(self):
        self.summary = empty_summary()
        self.summary["geometry"].update(hiz_enabled=False, tile_full_cover_count=None)
        self.summary["scanout"]["fifo_min_level"] = None

    def test_empty_capture(self):
        validate(self.summary, [])
        self.assertTrue(all(value is None for value in derived(self.summary).values()))

    def test_null_requires_reason(self):
        self.summary["geometry"]["tile_reject_count"] = None
        with self.assertRaisesRegex(ValueError, "tile_reject_count"):
            validate(self.summary, [])

    def test_invalid_phase_sum(self):
        self.summary["total_cycles"] = 10
        with self.assertRaisesRegex(ValueError, "phase sum"):
            validate(self.summary, [])

    def test_ratios(self):
        self.assertIsNone(ratio(None, 4))
        self.assertIsNone(ratio(4, None))
        self.assertIsNone(ratio(0, 0))
        self.assertEqual(ratio(6, 16), 0.375)
        self.summary["geometry"].update(bbox_pixels_covered=6, bbox_candidates_tested=16)
        self.assertEqual(derived(self.summary)["candidate_efficiency"], 0.375)

    def test_mismatched_triangle_file(self):
        self.summary["geometry"]["triangles_submitted"] = 1
        with self.assertRaisesRegex(ValueError, "triangle file and summary disagree"):
            validate(self.summary, [])

    def test_reject_inconsistent_z_outcome(self):
        self.summary["pixel_pipeline"]["z_tests"] = 1
        with self.assertRaisesRegex(ValueError, "Z accounting"):
            validate(self.summary, [])

    def test_reject_non_integer_count(self):
        self.summary["memory"]["vram_wr_ack"] = False
        with self.assertRaisesRegex(ValueError, "vram_wr_ack"):
            validate(self.summary, [])


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    action = cli.add_mutually_exclusive_group()
    action.add_argument("--write-anchor", type=Path)
    action.add_argument("--check-anchor", type=Path, nargs=2, metavar=("PERF_OFF", "PERF_ON"))
    args, unittest_args = cli.parse_known_args()
    if args.write_anchor:
        args.write_anchor.write_text("\n".join(anchor_commands()) + "\n", encoding="utf-8")
    elif args.check_anchor:
        check_anchor(*args.check_anchor)
    else:
        unittest.main(argv=[__file__, *unittest_args])
