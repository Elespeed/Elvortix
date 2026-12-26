import argparse
from pathlib import Path
import shlex
import subprocess
import time

try:
    from .coverage_model import case_id, collect_coverage, load_json, make_bins, write_json
    from .stress_gen import frame, make_scene, render_mode, triangle
except ImportError:
    from coverage_model import case_id, collect_coverage, load_json, make_bins, write_json
    from stress_gen import frame, make_scene, render_mode, triangle


def geometry_draws(kind, boundary):
    x, y = {"interior": (16, 20), "screen_edge": (315, 20), "out_of_visible": (336, 20)}[boundary]
    a, b, c = (x, y), (x + 12, y), (x, y + 12)
    if kind == "sliver":
        c = (x + 11, y + 1)
    elif kind == "degenerate":
        c = (x + 6, y)
    elif kind == "cw":
        b, c = c, b
    first = triangle(kind, (a, b, c), fraction=7 if kind == "subpixel" else 0)
    if kind == "shared_edge":
        second = triangle("shared_edge_second", (b, (x + 12, y + 12), c), rgba="0x0000ffff")
        return [first, second]
    return [first]


def directed_scene(bin_id, seed):
    cross, first, second = bin_id.split("/")
    clock_mode, bp_mode = "sync", "none"
    if cross == "geometry":
        frames = [frame(1, [render_mode(), *geometry_draws(first, second)])]
    elif cross == "depth":
        compare, depth = {
            "near_pass": ("gequal", 0x6000),
            "far_reject": ("gequal", 0x2000),
            "equal_gequal": ("gequal", 0x4000),
            "equal_greater": ("greater", 0x4000),
            "equal_equal": ("equal", 0x4000),
            "never": ("never", 0x6000),
        }[first]
        frames = [frame(1, [render_mode(), triangle("reference"),
                            render_mode(compare, second == "z_write_on"),
                            triangle("depth_probe", z=depth, rgba="0x0000ffff")])]
    elif cross == "axi":
        bp_mode = first
        frames = [frame(1, [render_mode(), triangle("axi_draw")])]
    elif cross == "page":
        clock_mode = first
        frames = [frame(1, [render_mode(), triangle("page_depth_seed")])]
        if second == "clear_keep_z":
            frames.append(frame(2, [render_mode("greater"), triangle("far_after_clear", z=0x2000)],
                                keep_z=True))
        elif second in {"page1_to_0", "multi_frame_flip"}:
            frames.append(frame(2, [render_mode(), triangle("page_second", rgba="0x0000ffff")]))
            if second == "multi_frame_flip":
                frames.append(frame(3, [render_mode(), triangle("page_third", rgba="0x00ff00ff")]))
    else:
        raise ValueError(f"无可执行定向场景：{bin_id}")
    return make_scene(case_id(bin_id), seed, clock_mode, bp_mode, frames, f"定向覆盖目标 {bin_id}")


def fill_gaps(report, directory, max_rounds, time_budget_sec, runner=None):
    if not 1 <= max_rounds <= 2 or time_budget_sec <= 0:
        raise ValueError("轮数必须为 1–2 且时间预算必须为正数")
    directory.mkdir(parents=True, exist_ok=True)
    deadline = time.monotonic() + time_budget_sec
    known_bins = make_bins()
    pending = {key: seed for seed, (key, entry) in enumerate(report["bins"].items(), 1)
               if key in known_bins and entry.get("uncovered") is True
               and not entry.get("unreachable") and not known_bins[key]["unreachable_reason"]}
    generated = []
    for round_number in range(1, (max_rounds if runner else 1) + 1):
        for key, seed in list(pending.items()):
            if time.monotonic() >= deadline:
                break
            scene = directed_scene(key, seed + round_number - 1)
            round_dir = directory / f"round_{round_number}"
            round_dir.mkdir(exist_ok=True)
            path = round_dir / f"{scene['scene_id']}.scene_v1.json"
            write_json(path, scene)
            record = {"bin_id": key, "scene": path.relative_to(directory).as_posix(), "hit": False}
            generated.append(record)
            if runner:
                result_path = path.with_suffix(".result.json")
                result_path.unlink(missing_ok=True)
                argv = [arg.replace("{scene}", str(path.resolve())).replace("{result}", str(result_path.resolve()))
                        for arg in shlex.split(runner)]
                try:
                    subprocess.run(argv, timeout=max(0.001, deadline - time.monotonic()), check=False)
                except subprocess.TimeoutExpired:
                    record["timed_out"] = True
                    break
                if result_path.is_file():
                    result = load_json(result_path)
                    record["hit"] = bool(collect_coverage([(scene, result)])["bins"][key]["hit"])
                    if record["hit"]:
                        del pending[key]
        if not pending or time.monotonic() >= deadline:
            break
    manifest = {"schema_version": 1, "generated": generated, "still_uncovered": list(pending)}
    write_json(directory / "gap_manifest.json", manifest)
    return manifest


def main():
    parser = argparse.ArgumentParser(description="从覆盖缺口生成定向场景")
    parser.add_argument("report", type=Path)
    parser.add_argument("--out-dir", required=True, type=Path)
    parser.add_argument("--max-rounds", type=int, choices=(1, 2), default=2)
    parser.add_argument("--time-budget-sec", type=float, default=30.0)
    parser.add_argument("--runner-cmd", help="运行场景并输出结果的命令，包含 {scene} 与 {result}")
    args = parser.parse_args()
    if args.runner_cmd and any(marker not in args.runner_cmd for marker in ("{scene}", "{result}")):
        parser.error("--runner-cmd 必须包含 {scene} 与 {result}")
    if not args.time_budget_sec > 0:
        parser.error("--time-budget-sec 必须为正数")
    fill_gaps(load_json(args.report), args.out_dir, args.max_rounds, args.time_budget_sec, args.runner_cmd)


if __name__ == "__main__":
    main()
