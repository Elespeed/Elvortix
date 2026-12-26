"""运行 PD-05 纹理方向回归，逐帧比较 RTL/C++ 并检查手算锚点。"""

import argparse
from copy import deepcopy
import json
from pathlib import Path
import struct
import subprocess
import sys

from run_gpu_verify import ROOT, write_json

sys.path.insert(0, str(ROOT))
from sim.verification.ref_py.scene_to_cmd import TEXTURED, scene_to_cmd
from sim.verification.runner.run_campaign import build_plusargs, run_cpp_ref


VERIFY = ROOT / "sim/verification"
VECTOR = VERIFY / "ref_py/vectors/uv_orientation_r2.json"
FROZEN = VERIFY / "spec/r1_frozen_44_manifest.json"


def load_json(path):
    return json.loads(path.read_text(encoding="utf-8"))


def raw(reg, value):
    return {"op": "raw", "reg": reg, "value": value}


def upload_texture(texture):
    # 8×8 表观纹理使用单个 4×4 索引块，U 为字节排列的快轴。
    indices = bytes(index for row in texture["index_rows"] for index in row)
    yield raw(0x70, 0x30000)
    for offset in range(0, len(indices), 8):
        yield raw(0x71, int.from_bytes(indices[offset:offset + 8], "little"))

    # 主机 RGBA 转为显存中的低字节 R，每个索引的四个象限按 {V[0], U[0]} 排列。
    colors = b"".join(int(color, 16).to_bytes(4, "big")
                      for entry in texture["palette_rgba_vu"] for color in entry)
    palette = colors.ljust(4096, b"\0")
    yield raw(0x70, 0x32000)
    for offset in range(0, len(palette), 8):
        yield raw(0x71, int.from_bytes(palette[offset:offset + 8], "little"))
    yield raw(0x12, 0x10c80)


def make_scene(vector):
    commands = list(upload_texture(vector["texture"]))
    commands.extend([
        {"op": "set_texture", "value": 0x00000c0000003301},
        {"op": "set_render_mode", "value": 0x601d},
        {"op": "set_combiner", "value": TEXTURED},
    ])
    for anchor in vector["anchors"]:
        x, y = anchor["xy"]
        u, v = anchor["uv"]
        # W=1，采样取每个纹素中心。常量 ST 消除插值边界误差。
        vertices = [
            dict(x=16 * (x + dx), y=16 * (y + dy), z=0x4000, q=0x8000,
                 s=512 * u + 256, t=512 * v + 256, rgba="0xffffffff")
            for dx, dy in [(-1, -1), (7, -1), (-1, 7)]
        ]
        commands.append({"op": "draw_triangle", "tag": anchor["name"], "vertices": vertices})
    commands.extend([{"op": "flush"}, {"op": "present"}])
    return dict(schema_version=1, scene_id=vector["scene_id"], seed=1, clock_mode="sync",
                backpressure={"mode": "none"}, textures=[], frames=[
                    dict(frame_id=1, check_video=True,
                         clear={"color_en": True, "z_en": True, "rgb565": "0x10a2"},
                         commands=commands),
                ])


def check_anchors(anchors, rtl_dir, ref_dir):
    rtl = (rtl_dir / "frame_1_rgb565.bin").read_bytes()
    ref = (ref_dir / "frame_1_rgb565.bin").read_bytes()
    results = []
    for anchor in anchors:
        x, y = anchor["xy"]
        offset = 2 * (320 * y + x)
        rtl_pixel = f"0x{struct.unpack_from('<H', rtl, offset)[0]:04x}"
        cpp_pixel = f"0x{struct.unpack_from('<H', ref, offset)[0]:04x}"
        results.append(dict(anchor, rtl=rtl_pixel, cpp=cpp_pixel,
                            matched=rtl_pixel == cpp_pixel == anchor["rgb565"],
                            matches_swapped=rtl_pixel == anchor["swapped_rgb565"]))
    return results


def verify(scene, anchors, out, swapped):
    case_dir = out / (scene["scene_id"] + ("_swapped" if swapped else ""))
    case_dir.mkdir(parents=True, exist_ok=True)
    scene_path = case_dir / "scene.json"
    ref_dir = case_dir / "ref_cpp"
    write_json(scene_path, scene)
    cpp_rc, _, cpp, cpp_log = run_cpp_ref(scene_path, ref_dir)
    if cpp_rc or not cpp or cpp["status"] != "PASS":
        raise RuntimeError(f"C++ reference failed (exit {cpp_rc}): {cpp_log}")

    rtl_scene = deepcopy(scene) if swapped else scene
    if swapped:
        # 只交换送给 RTL 的主机 ST，保留 C++ 帧与手算锚点作为原方向基准。
        for frame in rtl_scene["frames"]:
            for item in frame["commands"]:
                for vertex in item.get("vertices", []):
                    vertex["s"], vertex["t"] = vertex["t"], vertex["s"]
    cmd_path = case_dir / "scene.cmd"
    cmd_path.write_text(scene_to_cmd(rtl_scene), encoding="ascii")
    argv = [sys.executable, "-B", str(VERIFY / "runner/run_gpu_verify.py"),
            "--targets", "gpu_verify_smoke", "--seed", str(scene["seed"]),
            "--out-dir", str(out)]
    for plusarg in build_plusargs(scene, cmd_path, ref_dir):
        argv.extend(["--plusargs", plusarg])
    run = subprocess.run(argv, cwd=ROOT, capture_output=True, text=True)
    manifest_path = next((Path(line) for line in run.stdout.splitlines()
                          if line.endswith("manifest.json")), None)
    if manifest_path is None:
        raise RuntimeError(run.stdout + run.stderr)
    case = load_json(manifest_path)["cases"][0]
    rtl_dir = manifest_path.parent / f"gpu_verify_smoke_seed{scene['seed']}" / "gpu"
    rtl = load_json(rtl_dir / "result.json") if (rtl_dir / "result.json").is_file() else {}
    results = check_anchors(anchors, rtl_dir, ref_dir) if anchors and rtl.get("frames") else []
    frames = rtl.get("frames", [])
    first_diff = next((f["first_diff"] for f in frames if f["first_diff"]), None)
    diff_fields = ("rgb565_diff_count", "z16_diff_count", "rgb332_diff_count",
                   "video_timing_diff_count")
    passed = (run.returncode == case["exit_code"] == 0 and rtl.get("status") == "PASS"
              and len(frames) == len(scene["frames"])
              and all(frame[field] == 0 for frame in frames for field in diff_fields)
              and len(results) == len(anchors) and all(r["matched"] for r in results))
    proof = dict(status="PASS" if passed else "FAIL", cpp_exit_code=cpp_rc,
                 runner_exit_code=run.returncode, simulator_exit_code=case["exit_code"],
                 manifest=str(manifest_path), deliberate_swap=swapped,
                 first_diff=first_diff, frames=frames, cpp_frames=cpp["frames"], anchors=results)
    write_json(case_dir / "proof.json", proof)
    print(json.dumps(proof, ensure_ascii=False, indent=2))
    return 0 if passed else run.returncode or 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out-dir", type=Path, required=True)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--directed-textured-blend", action="store_true")
    modes.add_argument("--deliberate-swap-check", action="store_true")
    args = parser.parse_args()

    if args.directed_textured_blend:
        case = next(case for case in load_json(FROZEN)["cases"]
                    if case["name"] == "directed_textured_blend")
        return verify(case["scene"], [], args.out_dir.resolve(), False)
    vector = load_json(VECTOR)
    return verify(make_scene(vector), vector["anchors"], args.out_dir.resolve(),
                  args.deliberate_swap_check)


if __name__ == "__main__":
    sys.exit(main())
