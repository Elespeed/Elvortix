"""读取并校验 GPU 被动性能采样 v1。"""

import argparse
import json
import math
from pathlib import Path


GROUPS = {
    "phase_cycles": "init clear draw flush present idle",
    "geometry": (
        "triangles_submitted triangles_accepted triangles_degenerate_skipped "
        "triangles_retired bbox_candidates_tested bbox_pixels_covered "
        "fragments_emitted fragments_accepted tile_reject_count tile_full_cover_count hiz_reject_count"
    ),
    "pixel_pipeline": "z_tests z_pass z_reject z_writes color_writes blend_or_dst_reads",
    "memory": (
        "vram_rd_req vram_rd_ack vram_wr_req vram_wr_ack vram_wr_bytes vram_rd_bytes "
        "vram_stall_cycles cache_hits cache_misses cache_flushes"
    ),
    "scanout": "fifo_min_level fifo_underrun_count active_pixels",
    "axi_backpressure": "aw_wait_cycles w_wait_cycles b_stall_cycles r_stall_cycles",
}
EXTENSIONS = {
    "memory": "vram_rd_accept vram_wr_accept vram_rd_bursts vram_wr_bursts",
    "scanout": "valid_pixels",
}
TRI_COUNTS = (
    "candidates_tested pixels_covered fragments_emitted z_tests z_reject vram_wr_ack"
)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def number(value):
    return type(value) is int and value >= 0


def ordered(*values):
    return all(x <= y for x, y in zip(values, values[1:]) if x is not None and y is not None)


def validate_window(window, availability, where):
    for group, fields in GROUPS.items():
        # 共享契约要求顶层 AXI 组。本实现另输出分帧 AXI。
        if group == "axi_backpressure" and group not in window and where != "summary":
            continue
        data = window.get(group)
        require(isinstance(data, dict), f"{where}.{group} missing")
        for key in fields.split() + [k for k in EXTENSIONS.get(group, "").split() if k in data]:
            require(key in data, f"{where}.{group}.{key} missing")
            value = data[key]
            require(number(value) or (
                value is None and availability.get(key) in {
                    "unimplemented_in_rtl", "not_observable", "observable_when_display_enabled"
                }
            ), f"{where}.{group}.{key} invalid")
    g = window["geometry"]
    require(g.get("hiz_enabled") is False and g["hiz_reject_count"] == 0, f"{where}: Hi-Z")
    require(ordered(g["triangles_accepted"], g["triangles_submitted"]), f"{where}: triangle acceptance")
    require(ordered(g["triangles_retired"], g["triangles_submitted"]), f"{where}: triangle retirement")
    require(ordered(g["triangles_degenerate_skipped"], g["triangles_accepted"]), f"{where}: degenerate")
    require(ordered(g["fragments_accepted"], g["fragments_emitted"], g["bbox_pixels_covered"],
                    g["bbox_candidates_tested"]), f"{where}: fragment accounting")
    pp = window["pixel_pipeline"]
    if None not in (pp["z_tests"], pp["z_pass"], pp["z_reject"]):
        require(pp["z_pass"] + pp["z_reject"] == pp["z_tests"], f"{where}: Z accounting")

    phases = window["phase_cycles"]
    elapsed = window.get("end_to_end_cycles", window.get("total_cycles"))
    require(number(elapsed) and sum(phases[k] for k in GROUPS["phase_cycles"].split()) == elapsed,
            f"{where}: phase sum")
    if "total_cycles" in window:
        require(number(window["total_cycles"]) and window["total_cycles"] == elapsed,
                f"{where}: total cycles")
    core_cycles = sum(phases[k] for k in ("init", "clear", "draw", "flush"))
    require(window.get("core_only_cycles", core_cycles) == core_cycles, f"{where}: core cycles")
    require(ordered(window["memory"]["vram_stall_cycles"], elapsed), f"{where}: VRAM stall cycles")
    scan = window["scanout"]
    require(ordered(scan.get("valid_pixels"), scan["active_pixels"]), f"{where}: scanout pixels")
    require(scan["fifo_min_level"] is None or scan["fifo_min_level"] <= 2, f"{where}: FIFO level")
    return elapsed


def validate(summary, triangles):
    require(isinstance(summary, dict), "summary must be an object")
    require(type(summary.get("schema_version")) is int and summary["schema_version"] == 1
            and summary.get("perf_enabled") is True, "expected enabled performance schema v1")
    require(summary.get("clock_mode") in {"sync", "async"}, "invalid clock mode")
    for key in ("core_clk_mhz", "pixel_clk_mhz"):
        clock = summary.get(key)
        require(type(clock) in (int, float) and math.isfinite(clock) and clock > 0, f"invalid {key}")
    require(number(summary.get("total_cycles")), "invalid total_cycles")
    availability = summary.get("signal_availability")
    require(isinstance(availability, dict), "signal_availability missing")
    elapsed = validate_window(summary, availability, "summary")
    frames = summary.get("frames")
    require(isinstance(frames, list), "frames missing")
    end = 0
    for frame in frames:
        require(isinstance(frame, dict) and number(frame.get("frame_id")), "invalid frame")
        require(number(frame.get("start_cycle")) and number(frame.get("end_cycle"))
                and frame["start_cycle"] == end <= frame["end_cycle"] <= elapsed,
                "invalid frame cycle window")
        require(number(frame.get("core_only_cycles")) and number(frame.get("end_to_end_cycles")),
                "missing frame cycle counts")
        require(validate_window(frame, availability, f"frame {frame['frame_id']}")
                == frame["end_cycle"] - end, "frame cycle span mismatch")
        end = frame["end_cycle"]

    previous_submit = -1
    retired = 0
    for line, tri in enumerate(triangles, 1):
        where = f"triangle line {line}"
        require(isinstance(tri, dict), f"{where}: expected object")
        for key in ("cmd_seq frame_id submit_cycle " + TRI_COUNTS).split():
            require(number(tri.get(key)), f"{where}: invalid {key}")
        start = tri["submit_cycle"]
        require(previous_submit < start < elapsed, f"{where}: invalid submit_cycle")
        previous_submit = start
        require("retire_cycle" in tri and "cycles" in tri, f"{where}: missing retirement fields")
        finish = tri["retire_cycle"]
        if finish is None:
            require(tri["cycles"] is None, f"{where}: incomplete retirement")
        else:
            require(number(finish) and start < finish <= elapsed
                    and number(tri["cycles"]) and tri["cycles"] == finish-start,
                    f"{where}: invalid retirement window")
            retired += 1
        require(ordered(tri["z_reject"], tri["z_tests"]), f"{where}: invalid Z coverage")
        require(ordered(tri["fragments_emitted"], tri["pixels_covered"], tri["candidates_tested"]),
                f"{where}: invalid geometry coverage")
    geometry = summary["geometry"]
    require(geometry["triangles_submitted"] == len(triangles)
            and geometry["triangles_retired"] == retired, "triangle file and summary disagree")


def load_capture(directory):
    directory = Path(directory)
    summary = json.loads((directory / "perf_summary.json").read_text(encoding="utf-8"))
    require(isinstance(summary, dict) and summary.get("triangles_file") == "perf_triangles.jsonl",
            "expected triangles_file perf_triangles.jsonl")
    with (directory / summary["triangles_file"]).open(encoding="utf-8") as source:
        triangles = [json.loads(line) for line in source]
    validate(summary, triangles)
    return summary, triangles


def ratio(numerator, denominator):
    return None if numerator is None or denominator is None or denominator == 0 else numerator / denominator


def derived(window):
    geometry, mem = window["geometry"], window["memory"]
    cycles = window.get("end_to_end_cycles", window.get("total_cycles"))
    draw = window["phase_cycles"]["draw"]
    axi = window.get("axi_backpressure", {})
    metrics = {
        "candidate_efficiency": ratio(geometry["bbox_pixels_covered"], geometry["bbox_candidates_tested"]),
        "accepted_fragments_per_draw_cycle": ratio(geometry["fragments_accepted"], draw),
        "accepted_fragments_per_end_to_end_cycle": ratio(geometry["fragments_accepted"], cycles),
        "draw_cycles_per_retired_triangle": ratio(draw, geometry["triangles_retired"]),
        "vram_backpressure_rate": ratio(mem["vram_stall_cycles"], cycles),
        "z_reject_rate": ratio(window["pixel_pipeline"]["z_reject"], window["pixel_pipeline"]["z_tests"]),
    }
    hits, misses = mem["cache_hits"], mem["cache_misses"]
    metrics["cache_hit_rate"] = ratio(hits, None if hits is None or misses is None else hits + misses)
    for channel in ("aw_wait", "w_wait", "b_stall", "r_stall"):
        metrics[f"axi_{channel}_rate"] = ratio(axi.get(f"{channel}_cycles"), cycles)
    return metrics


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("directory", type=Path)
    args = cli.parse_args()
    summary, triangles = load_capture(args.directory)
    print(json.dumps({
        "summary": derived(summary),
        "frames": [{"frame_id": frame["frame_id"], **derived(frame)} for frame in summary["frames"]],
        "triangles": len(triangles),
    }, indent=2))


if __name__ == "__main__":
    main()
