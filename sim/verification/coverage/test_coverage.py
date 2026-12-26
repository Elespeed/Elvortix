import json
from pathlib import Path
import random
import sys
from tempfile import TemporaryDirectory
import unittest

try:
    from .coverage_model import collect_coverage, load_json, make_bins, write_json, write_report
    from .failure_reducer import reduce_failure
    from .gap_filler import directed_scene, fill_gaps
    from .ppm_diff import write_diff
    from .stress_gen import frame, make_scene, triangle, write_suite
except ImportError:
    from coverage_model import collect_coverage, load_json, make_bins, write_json, write_report
    from failure_reducer import reduce_failure
    from gap_filler import directed_scene, fill_gaps
    from ppm_diff import write_diff
    from stress_gen import frame, make_scene, triangle, write_suite


SIGNATURE = {"plane": "RGB565", "x": 20, "y": 23, "got": "0x001f", "expected": "0xf800",
             "error_kind": "synthetic_pixel_mismatch"}


def fake_oracle(path):
    scene = load_json(path)
    for frame_data in scene["frames"]:
        if any(command.get("tag") == "trigger" for command in frame_data["commands"]):
            return {"status": "FAIL", "failure_signature": {**SIGNATURE, "frame_id": frame_data["frame_id"]},
                    "tool_versions": {"controlled_oracle": "1"}}
    # 保持 FAIL 状态并改变像素值，验证仅检查退出状态会错误地接受此缩减。
    return {"status": "FAIL", "failure_signature": {**SIGNATURE, "got": "0x001e", "frame_id": 2}}


def observed_result(scene, key, *, passed=True, observed=True, executed=True, status="PASS"):
    return {**{field: scene[field] for field in ("schema_version", "scene_id", "seed", "clock_mode")},
            "status": status, "producer": "controlled_test", "frames": scene["frames"],
            "coverage_observations": [{"bin_id": key, "frame_id": scene["frames"][-1]["frame_id"],
                                       "executed": executed, "observed": observed, "passed": passed}]}


def test_command(*args):
    return " ".join(f'"{value}"' for value in [Path(sys.executable).as_posix(), Path(__file__).resolve().as_posix(), *args])


class TestCoverage(unittest.TestCase):
    def test_run_evidence_and_states(self):
        key = "depth/equal_gequal/z_write_off"
        untouched = "geometry/cw/screen_edge"
        scene = directed_scene(key, 1)
        committed = observed_result(scene, key, status="FAIL", passed=False)
        committed["coverage_observations"] *= 2
        runs = [(scene, None), (scene, committed), (scene, observed_result(scene, key, observed=False)),
                (scene, observed_result(scene, key, executed=False)),
                (scene, observed_result(scene, key, status="TIMEOUT")),
                (scene, {**observed_result(scene, key), "frames": []}),
                (scene, {**observed_result(scene, key), "seed": -1})]
        report = collect_coverage(runs)
        self.assertEqual(report["summary"], {"hit": 1, "passed": 0, "uncovered": 70, "unreachable": 4})
        self.assertTrue(report["bins"][untouched]["uncovered"])
        self.assertIn("BAD_Z_MODE", report["bins"]["depth_gate/less/z_test_on"]["unreachable_reason"])
        runs.append((scene, observed_result(scene, key)))
        report = collect_coverage(runs)
        self.assertEqual((report["bins"][key]["hit"], report["bins"][key]["passed"]), (2, 1))
        with TemporaryDirectory() as directory:
            write_report(directory, report)
            self.assertEqual(load_json(Path(directory) / "coverage_report.json"), report)
            self.assertIn(key, (Path(directory) / "coverage_report.md").read_text(encoding="utf-8"))

    def test_frozen_samples_have_no_runtime_evidence(self):
        spec = Path(__file__).resolve().parents[1] / "spec"
        scene = load_json(spec / "sample_scene_v1.json")
        result = load_json(spec / "sample_result_v1.json")
        self.assertEqual(collect_coverage([(scene, result)])["summary"]["hit"], 0)

    def assert_scene_legal(self, scene):
        self.assertEqual(scene["schema_version"], 1)
        ids = [item["frame_id"] for item in scene["frames"]]
        self.assertEqual(ids, list(range(1, len(ids) + 1)))
        for item in scene["frames"]:
            self.assertTrue(item["clear"]["color_en"] or item["clear"]["z_en"])
            self.assertEqual([cmd["op"] for cmd in item["commands"][-2:]], ["flush", "present"])
            for cmd in item["commands"]:
                self.assertIn(cmd["op"], {"set_combiner", "set_render_mode", "draw_triangle", "flush", "present"})
                if cmd["op"] == "set_render_mode":
                    mode = int(cmd["value"], 16)
                    if mode & 4:
                        self.assertIn((mode >> 13) & 7, {2, 3, 4, 7})
                if cmd["op"] == "draw_triangle":
                    self.assertEqual(len(cmd["vertices"]), 3)
                    for vertex in cmd["vertices"]:
                        for axis, limit in (("x", 8192), ("y", 4096), ("z", 65536), ("q", 65536)):
                            self.assertIn(vertex[axis], range(limit))

    def test_stress_suite(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            write_suite(root, 42, 5)
            suite = load_json(root / "stress_suite.json")
            modes = set()
            for index, run in enumerate(suite["runs"]):
                self.assertEqual((run["start"], run["wait_for"]), ("fresh_reset", "INIT_DONE"))
                scene = load_json(root / run["scene"])
                self.assert_scene_legal(scene)
                self.assertEqual(len(scene["frames"]), index + 2)
                self.assertFalse(scene["frames"][(index + 2) // 2]["clear"]["z_en"])
                self.assertEqual(scene["clock_cfg"]["pixel_half_ns"], 19.7 if index % 2 else 20.0)
                self.assertTrue(all(scene["backpressure"][field] > 0
                                    for field in ("aw_delay", "w_delay", "b_stall", "r_stall")))
                modes.add(scene["clock_mode"])
            self.assertEqual(modes, {"sync", "async"})

    def test_each_gap_has_a_legal_scene(self):
        for key, entry in make_bins().items():
            if entry["unreachable_reason"]:
                continue
            with self.subTest(key=key):
                scene = directed_scene(key, 42)
                self.assertEqual(scene["scene_id"], entry["case_id"])
                self.assert_scene_legal(scene)
                self.assertEqual(collect_coverage([(scene, observed_result(scene, key))])["bins"][key]["hit"], 1)

    def test_gap_generation_requires_replayed_evidence_to_close(self):
        key = "geometry/shared_edge/screen_edge"
        report = collect_coverage([])
        report["bins"] = {name: report["bins"][name] for name in (key, "depth_gate/less/z_test_on")}
        with TemporaryDirectory() as directory:
            root = Path(directory)
            generated = fill_gaps(report, root / "offline", 2, 20)
            self.assertEqual(generated["still_uncovered"], [key])
            self.assertEqual(len(generated["generated"]), 1)
            runner = test_command("--fake-runner", "{scene}", "{result}")
            verified = fill_gaps(report, root / "replay", 2, 20, runner)
            self.assertEqual(verified["still_uncovered"], [])
            self.assertEqual([item["hit"] for item in verified["generated"]], [False, True])

    def test_reducer_preserves_exact_failure(self):
        rng = random.Random(9)
        frames = []
        for frame_id in (1, 2, 3):
            tags = ["unrelated"] * 4
            if frame_id == 2:
                tags[rng.randrange(len(tags))] = "trigger"
            frames.append(frame(frame_id, [triangle(tag) for tag in tags]))
        scene = make_scene("controlled", 9, "async", "random_bp", frames, "受控负例")
        with TemporaryDirectory() as directory:
            root = Path(directory)
            original = root / "original.json"
            write_json(original, scene)
            out = root / "failure"
            report = reduce_failure(original, out, test_command("--fake-oracle", "{scene}"), 20)
            self.assertEqual(report["original"], {"frames": 3, "commands": 21})
            self.assertEqual(report["reduced"], {"frames": 1, "commands": 1})
            self.assertEqual(report["failure_signature"], SIGNATURE)
            self.assertEqual(fake_oracle(out / "reduced_scene.json")["failure_signature"],
                             {**SIGNATURE, "frame_id": 2})
            self.assertEqual((out / "scene_v1.json").read_bytes(), original.read_bytes())
            self.assertEqual((out / "diff_frame_2.ppm").read_bytes(),
                             b"P6\n3 1\n255\n\x00\x00\xff\xff\x00\x00\xff\x00\xff")

    def test_diff_full_planes(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            expected = bytes(320 * 240 * 2)
            (root / "expected.bin").write_bytes(expected)
            (root / "got.bin").write_bytes(b"\x1f\x00" + expected[2:])
            image = root / "diff.ppm"
            metadata = write_diff(image, SIGNATURE, root, {"got": "got.bin", "expected": "expected.bin"})
            header = b"P6\n960 240\n255\n"
            data = image.read_bytes()
            self.assertEqual(metadata["scope"], "full_frame")
            self.assertEqual(len(data), len(header) + 960 * 240 * 3)
            self.assertTrue(data.startswith(header + b"\x00\x00\xff"))
            self.assertEqual(data[len(header) + 640 * 3:len(header) + 641 * 3], b"\xff\x00\xff")


if __name__ == "__main__":
    if sys.argv[1:2] == ["--fake-oracle"]:
        print(json.dumps(fake_oracle(sys.argv[2])))
    elif sys.argv[1:2] == ["--fake-runner"]:
        scene = load_json(sys.argv[2])
        result = observed_result(scene, "geometry/shared_edge/screen_edge", observed=scene["seed"] == 2)
        write_json(sys.argv[3], result)
    else:
        unittest.main()
