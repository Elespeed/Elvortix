import copy
import json
import subprocess
import tempfile
import unittest
from collections import defaultdict
from pathlib import Path
from struct import unpack_from

from .exact_model import WIDTH, render_scene
from .r2_edge_scenes import generate_cases, manifest_bytes
from .scene_gen import scene_bytes
from .scene_to_cmd import scene_to_cmd

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
CASES = generate_cases()


class R2EdgeTests(unittest.TestCase):
    def test_manifest_replay(self):
        self.assertEqual(CASES, generate_cases())
        self.assertEqual(manifest_bytes(), (HERE / "vectors/r2_edge_manifest.json").read_bytes())
        self.assertEqual(len({case["case_id"] for case in CASES}), len(CASES))

    def test_paired_controls(self):
        groups = defaultdict(list)
        for case in CASES:
            scene = copy.deepcopy(case["scene"])
            del scene["scene_id"]
            for command in scene["frames"][0]["commands"]:
                if command["op"] == "set_texture":
                    command["value"] &= ~(15 << 16)
                elif command["op"] == "set_render_mode":
                    command["value"] &= ~0x400
                elif command["op"] == "draw_triangle":
                    for vertex in command["vertices"]:
                        vertex["q"] = 32768
            groups[case["pair_group"]].append(scene)
        self.assertEqual({key: len(value) for key, value in groups.items()},
                         dict(tex_u=3, tex_v=3, dither=2, perspective_q=7))
        for group in groups.values():
            self.assertTrue(all(scene == group[0] for scene in group))

    def test_reachability(self):
        for case in CASES:
            with self.subTest(case=case["case_id"]):
                scene = case["scene"]
                tag = case["reachability"]
                if tag == "unsupported":
                    with self.assertRaises(ValueError):
                        scene_to_cmd(scene)
                else:
                    self.assertTrue(scene_to_cmd(scene).endswith("PRESENT 1 1\n"))
                    if tag == "undefined":
                        with self.assertRaisesRegex(ValueError, "positive interpolated Q"):
                            render_scene(scene)
                    else:
                        self.assertEqual(tag, "hw_reachable")

    def test_exact_model(self):
        # 清单保留原始模型的预期错误，新增路径的手算颜色在此补齐。
        exact_colors = {
            "tex_u_clamp": (0xf800, 0xf800, 0xf800, 0xffff, 0xffff, 0xffff),
            "tex_u_mirror": (0x001f, 0xf800, 0xf800, 0xffff, 0xffff, 0x07e0),
            "tex_v_clamp": (0xf800, 0xf800, 0xf800, 0x001f, 0x001f, 0x001f),
            "tex_v_mirror": (0x07e0, 0xf800, 0xf800, 0x001f, 0x001f, 0x07e0),
            "dither_on": (0, 0x0821, 0, 0xffff),
        }
        reachable = [case for case in CASES if case["reachability"] == "hw_reachable"]
        self.assertEqual(len(reachable), 12)
        self.assertEqual(sum(len(case["hand_anchors"]) for case in reachable), 48)
        for case in reachable:
            case_id = case["case_id"]
            with self.subTest(case=case_id):
                frame, = render_scene(case["scene"])
                anchors = case["hand_anchors"]
                expected = exact_colors.get(case_id, tuple(p["exact_rgb565"] for p in anchors))
                for point, rgb565 in zip(anchors, expected, strict=True):
                    index = point["y"] * WIDTH + point["x"]
                    self.assertEqual(frame.coverage[index], 1, point)
                    self.assertEqual(frame.rgb565[index], rgb565, point)

    def test_cpp_hand_anchors(self):
        # 在临时目录构建和运行，避免在工作树产生二进制产物。
        source = HERE.parent / "ref_cpp"
        with tempfile.TemporaryDirectory() as temp:
            work = Path(temp)
            binary = work / "gpu_ref_cpp"
            subprocess.run(["g++", "-std=c++17", "-O2", str(source / "main.cpp"),
                            str(source / "renderer.cpp"), "-o", str(binary)], check=True)
            for case in CASES:
                if case["reachability"] != "hw_reachable":
                    continue
                with self.subTest(case=case["case_id"]):
                    scene_path = work / "scene.json"
                    scene_path.write_bytes(scene_bytes(case["scene"]))
                    output = work / case["case_id"]
                    subprocess.run([str(binary), "--scene", str(scene_path), "--out-dir",
                                    str(output)], cwd=ROOT, check=True, capture_output=True)
                    result = json.loads((output / "result.json").read_bytes())
                    frame, = result["frames"]
                    plane = (output / frame["artifacts"]["rgb565_bin"]).read_bytes()
                    for point in case["hand_anchors"]:
                        index = point["y"] * WIDTH + point["x"]
                        self.assertEqual(unpack_from("<H", plane, index * 2)[0],
                                         point["cpp_rgb565"], point)


if __name__ == "__main__":
    unittest.main()
