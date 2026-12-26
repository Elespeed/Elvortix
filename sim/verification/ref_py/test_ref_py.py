import json
import unittest
from collections import Counter
from dataclasses import replace
from fractions import Fraction
from pathlib import Path

from .exact_model import Q12, RTL, WIDTH, compare_against_fixed_point, render_scene
from .scene_gen import CATEGORIES, generate_scene, scene_bytes
from .scene_to_cmd import scene_to_cmd

HERE = Path(__file__).parent
SAMPLE = HERE.parent / "spec" / "sample_scene_v1.json"
VECTORS = HERE / "vectors"


def load(path):
    return json.loads(path.read_bytes())


def triangles(scene):
    return [command["vertices"] for frame in scene["frames"] for command in frame["commands"]
            if command["op"] == "draw_triangle"]


class SceneTests(unittest.TestCase):
    def test_replay(self):
        first = generate_scene(15)
        self.assertEqual(scene_bytes(first), scene_bytes(generate_scene(15)))
        self.assertEqual(scene_bytes(first), (VECTORS / "directed_all_categories.json").read_bytes())
        self.assertNotEqual(triangles(first), triangles(generate_scene(16)))

    def test_legal_geometry_and_modes(self):
        for seed in range(20):
            for category in (*CATEGORIES, "random_mix"):
                scene = generate_scene(seed, (category,))
                for triangle in triangles(scene):
                    for vertex in triangle:
                        self.assertTrue(0 <= vertex["x"] < 8192)
                        self.assertTrue(0 <= vertex["y"] < 4096)
                for command in scene["frames"][0]["commands"]:
                    if command["op"] == "set_render_mode":
                        self.assertIn(int(command["value"], 16) >> 13 & 7, (2, 3, 4, 7))
                self.assertTrue(scene_to_cmd(scene).endswith("PRESENT 1 1\n"))

    def test_converter_sample(self):
        cmd = scene_to_cmd(load(SAMPLE))
        self.assertEqual(cmd.encode(), (VECTORS / "smoke_min_frame_v1.cmd").read_bytes())
        lines = cmd.splitlines()
        self.assertEqual(lines[:3], ["CLEAR 1 1 10a2", "RAW 30 000000000000601d",
                                     "RAW 18 7670767076737673"])
        self.assertEqual(lines[3:6], ["RAW 00 ff0000ff000000ff", "RAW 01 0000000000000000",
                                    "RAW 06 8000400001400020"])
        self.assertEqual(sum(line.startswith("RAW 07 ") for line in lines), 2)
        self.assertEqual(lines[-2:], ["FLUSH", "PRESENT 1 1"])

    def test_converter_rejects_illegal_vertex(self):
        scene = load(SAMPLE)
        triangles(scene)[0][0]["x"] = 8192
        with self.assertRaises(ValueError):
            scene_to_cmd(scene)


class ExactTests(unittest.TestCase):
    def test_hand_triangle(self):
        scene = load(SAMPLE)
        frame = scene["frames"][0]
        frame["clear"]["rgb565"] = 0
        del frame["commands"][3]
        for vertex, (x, y, z) in zip(triangles(scene)[0], ((0, 0, 1), (32, 0, 2), (0, 32, 3))):
            vertex.update(x=x, y=y, z=z)
        golden = load(VECTORS / "hand_triangle.json")
        for mode in (RTL, Q12):
            result, = render_scene(scene, mode)
            self.assertEqual(sum(result.coverage), golden["covered_pixels"])
            for x, y, z, color in golden["pixels_xy_z_rgb565"]:
                i = y * WIDTH + x
                self.assertEqual((result.coverage[i], result.exact_z[i], result.rgb565[i]),
                                 (1, Fraction(z), color))
            self.assertEqual(result.crcs(), golden["crc32"])

    def test_frozen_sample(self):
        for mode in (RTL, Q12):
            result, = render_scene(load(SAMPLE), mode)
            # 单三角形 153 像素，重叠三角形 91 像素，近处蓝色覆盖红色。
            self.assertEqual(sum(result.coverage), 215)
            self.assertEqual(Counter(result.rgb565), {0x10a2: 76585, 0xf800: 62, 0x001f: 153})
            self.assertEqual(Counter(result.z16), {0: 76585, 16384: 62, 32768: 153})
            self.assertEqual(result.crcs(), dict(rgb565="0xca7c8b86", z16="0x3a202678",
                                                 rgb332="0xce5d9af0"))

    def test_classifier(self):
        scene = generate_scene(42, ("subpixel",))
        baseline, = render_scene(scene)
        subpixel, = render_scene(scene, Q12)
        differences = compare_against_fixed_point(baseline, subpixel, subpixel=subpixel)
        self.assertTrue(differences)
        self.assertEqual({d["pd"] for d in differences}, {"PD-01"})
        colors = list(baseline.rgb565)
        index = baseline.coverage.index(1)
        colors[index] ^= 0x0800
        colors[0] ^= 1
        modified = replace(baseline, rgb565=tuple(colors))
        self.assertEqual([d["classification"] for d in
                          compare_against_fixed_point(baseline, modified)],
                         ["implementation_bug", "quantization_error"])

    def test_shared_edge_alternative(self):
        scene = generate_scene(42, ("shared_edge",))
        commands = scene["frames"][0]["commands"]
        commands[2:4] = reversed(commands[2:4])
        baseline, = render_scene(scene)
        tie, = render_scene(scene, _shared_tie_variant=True)
        differences = compare_against_fixed_point(baseline, tie, shared_tie=tie)
        self.assertTrue(differences)
        self.assertEqual({d["pd"] for d in differences}, {"PD-02"})

    def test_directed_scene(self):
        scene = load(VECTORS / "directed_all_categories.json")
        result, = render_scene(scene)
        self.assertGreater(sum(result.coverage), 0)
        self.assertIn("UPLOAD_CHECKER", scene_to_cmd(scene))
        for category in ("degenerate", "screen_edge", "textured_blend"):
            isolated, = render_scene(generate_scene(15, (category,)))
            if category == "degenerate":
                self.assertFalse(any(isolated.coverage))
            else:
                self.assertTrue(any(isolated.coverage))


if __name__ == "__main__":
    unittest.main()
