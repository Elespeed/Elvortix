import argparse
from itertools import product
import json
from pathlib import Path


CROSSES = {
    "geometry": (
        ("normal", "sliver", "degenerate", "shared_edge", "subpixel", "cw", "ccw"),
        ("interior", "screen_edge", "out_of_visible"),
    ),
    "depth": (
        ("near_pass", "far_reject", "equal_gequal", "equal_greater", "equal_equal", "never"),
        ("z_write_on", "z_write_off"),
    ),
    "axi": (
        ("none", "aw_delay", "w_delay", "b_stall", "r_stall", "random_bp"),
        ("raw_reg", "draw", "clear", "flush", "present"),
    ),
    "page": (
        ("sync", "async"),
        ("page0_to_1", "page1_to_0", "multi_frame_flip", "clear_keep_z"),
    ),
}

REQUIREMENTS = {
    "GPU-GEOMETRY": ("geometry", "片元覆盖、共享边写入和可见区裁剪"),
    "GPU-DEPTH": ("depth", "重叠像素的 RGB565 与 Z16 比较"),
    "GPU-AXI": ("axi", "针对操作的 AXI 握手、响应及反压稳定性"),
    "GPU-PAGE": ("page", "VSYNC 换页确认、前页状态及共享深度保留"),
    "GPU-Z-GATE": ("depth_gate", "AXI SLVERR 与 BAD_Z_MODE"),
}

UNREACHABLE = {
    f"depth_gate/{mode}/z_test_on": "RENDER_MODE 写入由 AXI 门禁以 BAD_Z_MODE + SLVERR 拒绝，无法执行比较。"
    for mode in ("less", "lequal", "always", "notequal")
}


def load_json(path):
    return json.loads(Path(path).read_text(encoding="utf-8-sig"))


def write_json(path, data):
    Path(path).write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def case_id(bin_id):
    return "directed_" + "_".join(bin_id.split("/"))


def make_bins():
    bins = {}
    for requirement_id, (cross, observation_point) in REQUIREMENTS.items():
        keys = (f"{cross}/{a}/{b}" for a, b in product(*CROSSES[cross])) if cross in CROSSES else UNREACHABLE
        for key in keys:
            reason = UNREACHABLE.get(key)
            bins[key] = {
                "requirement_id": requirement_id,
                "case_id": None if reason else case_id(key),
                "observation_point": observation_point,
                "hit": 0,
                "passed": 0,
                "unreachable_reason": reason,
            }
    return bins


def compatible(key, scene, frame):
    cross, first, second = key.split("/")
    ops = {command["op"] for command in frame["commands"]}
    if cross in {"geometry", "depth"}:
        return "draw_triangle" in ops
    if cross == "axi":
        if scene["backpressure"]["mode"] != first:
            return False
        if second == "clear":
            return bool(frame.get("clear"))
        if second == "raw_reg":
            return bool(ops & {"set_render_mode", "set_combiner", "set_texture", "raw"})
        return {"draw": "draw_triangle"}.get(second, second) in ops
    if scene["clock_mode"] != first:
        return False
    if second == "clear_keep_z":
        clear = frame.get("clear") or {}
        return clear.get("color_en") is True and clear.get("z_en") is False
    return "present" in ops


def collect_coverage(runs):
    bins = make_bins()
    for scene, result in runs:
        if result is None or result.get("status") not in {"PASS", "FAIL"}:
            continue
        if result.get("producer") == "example_template":
            continue
        if any(result.get(field) != scene.get(field) for field in ("scene_id", "seed", "clock_mode")):
            continue
        if scene.get("schema_version") != 1 or result.get("schema_version") != 1:
            continue
        declared = {frame["frame_id"]: frame for frame in scene["frames"]}
        recorded = {frame["frame_id"] for frame in result.get("frames", [])}
        evidence = {}
        for item in result.get("coverage_observations", []):
            key, frame_id = item.get("bin_id"), item.get("frame_id")
            if key not in bins or key in UNREACHABLE or frame_id not in declared or frame_id not in recorded:
                continue
            if item.get("executed") is not True or item.get("observed") is not True:
                continue
            if type(item.get("passed")) is not bool or not compatible(key, scene, declared[frame_id]):
                continue
            evidence.setdefault(key, []).append(item["passed"])
        # 同一次运行中重复上报只计一次，任意一次观测失败即不计通过。
        for key, checks in evidence.items():
            bins[key]["hit"] += 1
            bins[key]["passed"] += int(all(checks))

    for entry in bins.values():
        entry["unreachable"] = entry["unreachable_reason"] is not None
        entry["uncovered"] = not entry["hit"] and not entry["unreachable"]
    summary = {field: sum(bool(entry[field]) for entry in bins.values())
               for field in ("hit", "passed", "uncovered", "unreachable")}
    return {"schema_version": 1, "summary": summary, "bins": bins}


def write_report(directory, report):
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    write_json(directory / "coverage_report.json", report)
    lines = ["# GPU 功能覆盖率", "", " | ".join(f"{name} {count}" for name, count in report["summary"].items()),
             "", "| Requirement | Bin | Case | Observation | Hit runs | Passed runs | Uncovered | Unreachable |",
             "| --- | --- | --- | --- | ---: | ---: | --- | --- |"]
    for key, entry in report["bins"].items():
        lines.append(f"| {entry['requirement_id']} | `{key}` | {entry['case_id'] or '—'} | "
                     f"{entry['observation_point']} | {entry['hit']} | {entry['passed']} | "
                     f"{'是' if entry['uncovered'] else '—'} | {entry['unreachable_reason'] or '—'} |")
    (directory / "coverage_report.md").write_text("\n".join(lines) + "\n", encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description="汇总 v1 场景与运行结果中的覆盖证据")
    parser.add_argument("--run", nargs=2, action="append", metavar=("SCENE", "RESULT"), default=[])
    parser.add_argument("--out-dir", required=True, type=Path)
    args = parser.parse_args()
    runs = ((load_json(scene), load_json(result) if Path(result).is_file() else None)
            for scene, result in args.run)
    write_report(args.out_dir, collect_coverage(runs))


if __name__ == "__main__":
    main()
