import hashlib
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

from tools.gpu_scene_bridge import gpu_scene_bridge as bridge
from sim.verification.ref_py.exact_model import render_scene
from sim.verification.ref_py.scene_to_cmd import vertex_fields


class BridgeTests(unittest.TestCase):
    def test_obj_indices_uv_and_triangulation(self):
        mesh = bridge.parse_obj(
            "v 0 0 0\nv 1 0 0\nv 1 1 0\nv 0 1 0\nvt 0.5 0.25\n"
            "f -4/-1 -3//1 3/1/1 4 # quad\n"
        )
        self.assertEqual(len(mesh), 2)
        self.assertEqual(mesh[0][0], ((0, 0, 0), (0.5, 0.25)))
        self.assertIsNone(mesh[0][1][1])
        self.assertEqual(mesh[1][2][0], (0, 1, 0))
        with self.assertRaisesRegex(ValueError, "OBJ"):
            bridge.parse_obj("v 0 0 0\nf 0 1 1")

    def test_projection_view_and_quantization(self):
        pose = bridge.Pose(translate=(1, 0, 0), camera_translate=(1, 0, 0))
        vertex = bridge.project(((1, 1, 2), (0.5, -0.5)), pose, 1, 9, 1)
        fields = bridge.quantize(vertex, 0xffffffff)
        self.assertEqual(vertex_fields(fields), (3520, 960, 28672, 16384, 1024, -1024, 0xffffffff))
        for w, expected in ((1, 65535), (9, 0)):
            vertex = bridge.project(((0, 0, w), None), pose, 1, 9, 1)
            self.assertEqual(bridge.quantize(vertex, 0)["z"], expected)

    def test_near_intersections_and_discard(self):
        polygon = [(0, 0, 1.125, 0, 0, 0), (-0.5, 0, 0.875, 2, 1, 0),
                   (0.5, 0.5, 0.875, 2, 0, 1)]
        clipped = bridge.clip_polygon(polygon)
        self.assertEqual(len(clipped), 4)
        near = [v for v in clipped if v[3] == 1]
        self.assertEqual(near, [(0.25, 0.25, 1, 1, 0, 0.5), (-0.25, 0, 1, 1, 0.5, 0)])
        self.assertTrue(all(bridge.quantize(v, 0)["z"] == 65535 for v in near))
        self.assertEqual(bridge.clip_polygon(polygon[:1]), [])

    def test_screen_edges(self):
        _, samples = bridge.demo_samples("near_clip")
        scene, _ = bridge.bake("near_clip", samples)
        points = [v for cmd in scene["frames"][0]["commands"]
                  if cmd["op"] == "draw_triangle" for v in cmd["vertices"]]
        self.assertEqual(min(v["x"] for v in points), 0)
        self.assertEqual(max(v["x"] for v in points), 5119)
        self.assertEqual(max(v["y"] for v in points), 3839)
        self.assertTrue(all(0 <= v["y"] < 3840 and v["q"] > 0 for v in points))

    def test_replay_conversion_and_render(self):
        with TemporaryDirectory(dir=bridge.ASSETS.parent) as directory:
            root = Path(directory)
            for name, count, textured in (("rotating_cube_6f", 6, False),
                                          ("camera_motion", 3, True), ("near_clip", 1, False)):
                with self.subTest(name=name):
                    asset, samples = bridge.demo_samples(name)
                    a = bridge.write_sequence(root / name / "a", name, asset, samples, textured=textured)
                    b = bridge.write_sequence(root / name / "b", name, asset, samples, textured=textured)
                    self.assertEqual(a.read_bytes(), b.read_bytes())
                    manifest = json.loads(a.read_bytes())
                    scene_file = manifest["scene_file"]
                    payload = (a.parent / scene_file).read_bytes()
                    self.assertEqual(payload, (b.parent / scene_file).read_bytes())
                    self.assertEqual(manifest["scene_sha256"], hashlib.sha256(payload).hexdigest())
                    self.assertEqual(manifest["frame_count"], count)
                    self.assertEqual([f["check_video"] for f in manifest["frames"]], [True] + [False] * (count - 1))
                    checked = root / "checked.cmd"
                    subprocess.run([sys.executable, "-B", str(bridge.ROOT / "sim/verification/ref_py/scene_to_cmd.py"),
                                    str(a.parent / scene_file), str(checked)], check=True)
                    cmd = checked.read_bytes()
                    self.assertEqual(cmd, (a.parent / f"{name}.cmd").read_bytes())
                    self.assertEqual(cmd, (b.parent / f"{name}.cmd").read_bytes())
                    scene = json.loads(payload)
                    for entry, frame in zip(manifest["frames"], scene["frames"]):
                        self.assertEqual(entry["triangle_count"], sum(
                            op["op"] == "draw_triangle" for op in frame["commands"]))
                    rendered = list(render_scene(scene))
                    self.assertEqual(len(rendered), count)
                    self.assertTrue(all(any(frame.coverage) for frame in rendered))
                    if count > 1:
                        self.assertNotEqual(rendered[0].rgb565, rendered[-1].rgb565)

    def test_blender_missing_message(self):
        result = subprocess.run([sys.executable, "-B", str(bridge.ASSETS.parent / "blender_export_mesh.py")],
                                capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"gpu_scene_bridge.py", result.stderr)


if __name__ == "__main__":
    unittest.main()
