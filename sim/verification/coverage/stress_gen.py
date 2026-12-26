import argparse
from pathlib import Path
import random

try:
    from .coverage_model import write_json
except ImportError:
    from coverage_model import write_json


AXI_DELAYS = ("aw_delay", "w_delay", "b_stall", "r_stall")
COMPARE = {"equal": 2, "gequal": 3, "greater": 4, "never": 7}
SOLID = {"op": "set_combiner", "value": "0x7670767076737673"}
DEFAULT_TRIANGLE = ((16, 20), (48, 20), (16, 52))


def render_mode(compare=None, z_write=True):
    value = 0x11 | (0x08 if z_write else 0)
    if compare is not None:
        value |= 0x04 | (COMPARE[compare] << 13)
    return {"op": "set_render_mode", "value": f"0x{value:016x}"}


def triangle(tag, points=DEFAULT_TRIANGLE, z=0x4000, rgba="0xff0000ff", fraction=0):
    return {
        "op": "draw_triangle",
        "tag": tag,
        "vertices": [
            {"x": x * 16 + fraction, "y": y * 16 + fraction, "z": z,
             "q": 32768, "s": 0, "t": 0, "rgba": rgba}
            for x, y in points
        ],
    }


def frame(frame_id, commands, *, keep_z=False, color="0x10a2"):
    return {
        "frame_id": frame_id,
        "check_video": True,
        "clear": {"color_en": True, "z_en": not keep_z, "rgb565": color},
        "commands": [dict(SOLID), *commands, {"op": "flush"}, {"op": "present"}],
    }


def make_scene(scene_id, seed, clock_mode, bp_mode, frames, description):
    rng = random.Random(seed)
    delays = {name: 0 for name in AXI_DELAYS}
    if bp_mode == "random_bp":
        delays.update((name, rng.randint(1, 8)) for name in AXI_DELAYS)
    elif bp_mode != "none":
        delays[bp_mode] = 4
    # 使用契约冻结的时钟周期和相位。
    pixel_half, phase = (20.0, 0.0) if clock_mode == "sync" else (19.7, 3.1)
    return {
        "schema_version": 1,
        "scene_id": scene_id,
        "seed": seed,
        "description": description,
        "clock_mode": clock_mode,
        "clock_cfg": {"core_half_ns": 10.0, "pixel_half_ns": pixel_half, "phase_ns": phase},
        "backpressure": {"mode": bp_mode, **delays},
        "textures": [],
        "frames": frames,
    }


def stress_scene(seed, frame_count, clock_mode, bp_mode, *, probe_reset=False):
    if not 2 <= frame_count <= 6:
        raise ValueError("压力场景需要 2–6 帧")
    rng = random.Random(seed)
    frames = []
    for index in range(frame_count):
        keep_z = index == frame_count // 2 or (probe_reset and index == 0)
        commands = [render_mode("gequal")]
        if probe_reset and index == 0:
            probe = triangle("reset_z_zero", ((4, 4), (12, 4), (4, 12)), z=0)
            commands = [render_mode("equal"), probe, *commands]
        for draw in range(16):
            x, y = 16 + rng.randrange(4), 20 + rng.randrange(4)
            points = ((x, y), (x + 34, y + 2), (x + 1, y + 36))
            rgba = f"0x{rng.getrandbits(24):06x}ff"
            commands.append(triangle(f"stack_{index}_{draw}", points, rng.randint(1, 65535), rgba))
        frames.append(frame(index + 1, commands, keep_z=keep_z))
    return make_scene(f"stress_{seed}_{clock_mode}_{bp_mode}", seed, clock_mode, bp_mode, frames,
                      "重叠深度压力，逐帧换页，中途仅清颜色。"
                      + (" 在绘制堆栈前以零深度 EQUAL 探测复位初始化。" if probe_reset else ""))


def write_suite(directory, seed, count):
    directory.mkdir(parents=True, exist_ok=True)
    cases = []
    for index in range(count):
        clock_mode = "async" if index % 2 else "sync"
        scene = stress_scene(seed + index, 2 + index % 5, clock_mode, "random_bp", probe_reset=index > 0)
        filename = f"{scene['scene_id']}.scene_v1.json"
        write_json(directory / filename, scene)
        cases.append({"scene": filename, "start": "fresh_reset", "wait_for": "INIT_DONE"})
    write_json(directory / "stress_suite.json", {"schema_version": 1, "runs": cases})


def main():
    parser = argparse.ArgumentParser(description="生成 GPU 压力场景及复位启动顺序")
    parser.add_argument("--out-dir", required=True, type=Path)
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--count", type=int, default=5)
    args = parser.parse_args()
    if args.count < 2:
        parser.error("--count 必须至少为 2，覆盖两种时钟")
    write_suite(args.out_dir, args.seed, args.count)


if __name__ == "__main__":
    main()
