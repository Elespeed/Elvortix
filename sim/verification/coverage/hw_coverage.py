from collections import defaultdict
from itertools import combinations
import json
from pathlib import Path

from .coverage_model import CROSSES, make_bins, write_json


_AXI_COUNTERS = ("aw_wait", "w_wait", "aw_lag", "w_lag", "b_stall", "r_stall")
_DEPTH_RESULTS = {
    (3, "gt", 1): "near_pass",
    (3, "lt", 0): "far_reject",
    (3, "eq", 1): "equal_gequal",
    (4, "eq", 0): "equal_greater",
    (2, "eq", 1): "equal_equal",
}


def load_hw_events(path):
    """读取硬件 JSONL。文件缺失或无内容时返回空列表。"""
    if path is None:
        return []
    path = Path(path)
    try:
        with path.open(encoding="utf-8-sig") as stream:
            return [json.loads(line) for line in stream if line.strip()]
    except FileNotFoundError:
        return []


def _geometry(event):
    vertices = [event[name][:2] for name in ("v0", "v1", "v2")]
    points = [(x >> 4, y >> 4) for x, y in vertices]
    xs, ys = zip(*points)
    if max(xs) < 320 and max(ys) < 240:
        boundary = "interior"
    elif min(xs) >= 320 or min(ys) >= 240:
        boundary = "out_of_visible"
    else:
        boundary = "screen_edge"

    (ax, ay), (bx, by), (cx, cy) = points
    area = (bx - ax) * (cy - ay) - (by - ay) * (cx - ax)
    dx, dy = max(xs) - min(xs), max(ys) - min(ys)
    span = max(dx, dy)
    sliver = area != 0 and span >= 8 and (abs(area) <= span * 2 or min(dx, dy) <= 2)
    subpixel = any(x & 15 or y & 15 for x, y in vertices)
    kinds = ["ccw" if area > 0 else "cw" if area < 0 else "degenerate"]
    if subpixel:
        kinds.append("subpixel")
    if sliver:
        kinds.append("sliver")
    if area and not sliver and not subpixel:
        kinds.append("normal")
    edges = {tuple(sorted((a, b))) for a, b in combinations(points, 2) if a != b}
    return boundary, kinds, edges


def _depth_bins(event):
    if event["z_test_en"] != 1:
        return
    passed, written, write_en = (event[key] for key in ("passed", "z_written", "z_write_en"))
    if write_en == 1 and (passed == 0 or written == 1):
        write = "z_write_on"
    elif write_en == 0 and written == 0:
        write = "z_write_off"
    else:
        return
    comparison = _DEPTH_RESULTS.get((event["z_compare"], event["relation"], passed))
    if event["z_compare"] == 7 and passed == 0:
        comparison = "never"
    if comparison:
        yield f"depth/{comparison}/{write}"


def _axi_bins(event, bp_mode):
    op = event["op"]
    if op not in CROSSES["axi"][1]:
        return
    aw_wait, w_wait, aw_lag, w_lag, b_stall, r_stall = (event[key] for key in _AXI_COUNTERS)
    activity = aw_wait + w_wait + aw_lag + w_lag + b_stall + r_stall
    for mode, observed in (
        ("none", activity == 0),
        ("aw_delay", aw_wait > 0 or aw_lag > 0),
        ("w_delay", w_wait > 0 or w_lag > 0),
        ("b_stall", b_stall > 0),
        ("r_stall", r_stall > 0),
        ("random_bp", bp_mode == "random_bp" and activity > 0),
    ):
        if observed:
            yield f"axi/{mode}/{op}"


def _page_bins(event, clock):
    if clock not in CROSSES["page"][0]:
        return
    if event["event"] == "clear":
        # 契约中的 clear 无时钟字段，使用本次运行的时钟模式。
        if event.get("clock_mode", clock) == clock and event["color_en"] == 1 and event["z_en"] == 0:
            yield f"page/{clock}/clear_keep_z"
    elif event["clock_mode"] == clock:
        transition = (event["from_page"], event["to_page"])
        if transition in {(0, 1), (1, 0)}:
            yield f"page/{clock}/page{transition[0]}_to_{transition[1]}"
            if event["present_count"] >= 3:
                yield f"page/{clock}/multi_frame_flip"


def _event_hits(events, clock, bp_mode):
    triangles = defaultdict(list)
    for event in events:
        kind = event["event"]
        if kind == "triangle":
            boundary, kinds, edges = _geometry(event)
            triangles[event["frame_id"]].append((event, boundary, edges))
            keys = (f"geometry/{label}/{boundary}" for label in kinds)
        elif kind == "depth_eval":
            keys = _depth_bins(event)
        elif kind == "axi_op":
            keys = _axi_bins(event, bp_mode)
        elif kind in {"present", "clear"}:
            keys = _page_bins(event, clock)
        else:
            continue
        for key in keys:
            yield key, event, None

    for frame in triangles.values():
        by_edge = defaultdict(list)
        for event, boundary, edges in frame:
            for edge in sorted(edges):
                by_edge[edge].append(event)
        for event, boundary, edges in frame:
            peer = next(
                (other for edge in sorted(edges) for other in by_edge[edge]
                 if (other["cmd_seq"], other["cycle"]) != (event["cmd_seq"], event["cycle"])),
                None,
            )
            if peer is not None:
                yield f"geometry/shared_edge/{boundary}", event, peer


def collect_hw_coverage(runs):
    """汇总 (scene, hw_events_path, {frame_id: status}) 三元组的可迭代对象。

    planned 按运行计数。hw_hit、passed 和 failed 按每个 bin 的证据事件计数。
    summary 统计每项非零的 bin 数。缺失逐帧比对结果的证据只计 hw_hit。
    """
    bins = make_bins()
    for entry in bins.values():
        del entry["hit"]
        entry.update(planned=0, hw_hit=0, failed=0, evidence=[])

    for scene, path, frame_statuses in runs:
        case_id = scene["scene_id"]
        planned = set(scene.get("explicit_bins", ()))
        planned.update(key for key, entry in bins.items() if entry["case_id"] == case_id)
        for key in planned & bins.keys():
            if bins[key]["unreachable_reason"] is None:
                bins[key]["planned"] += 1

        def trace(event):
            return {"case_id": case_id, **{key: event[key] for key in ("frame_id", "cmd_seq", "cycle")}}

        bp_mode = scene.get("backpressure", {}).get("mode")
        seen = set()
        for key, event, peer in _event_hits(load_hw_events(path), scene.get("clock_mode"), bp_mode):
            # 保留同一拍不同类别的证据，并去除完全相同的重复事件。
            fingerprint = (key, json.dumps(event, sort_keys=True))
            if fingerprint in seen:
                continue
            seen.add(fingerprint)
            status = (frame_statuses or {}).get(event["frame_id"])
            evidence = {**trace(event), "event": event["event"], "frame_status": status}
            if peer is not None:
                evidence["shared_edge_peer"] = trace(peer)
            entry = bins[key]
            entry["evidence"].append(evidence)
            entry["hw_hit"] += 1
            entry["passed"] += int(status == "PASS")
            entry["failed"] += int(status == "FAIL")

    for entry in bins.values():
        entry["unreachable"] = entry["unreachable_reason"] is not None
        entry["unobserved"] = not entry["hw_hit"] and not entry["unreachable"]
        entry["untested"] = not entry["unreachable"] and not (entry["passed"] or entry["failed"])
        entry["unobserved_reason"] = "无符合该 bin 条件的硬件事件" if entry["unobserved"] else None
    fields = ("planned", "hw_hit", "passed", "failed", "untested", "unobserved", "unreachable")
    summary = {field: sum(bool(entry[field]) for entry in bins.values()) for field in fields}
    return {"schema_version": 1, "summary": summary, "bins": bins}


def write_hw_coverage_report(directory, report):
    """写入 JSON 和 Markdown 报告，返回两个文件的路径。"""
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    json_path = directory / "hw_coverage_report.json"
    markdown_path = directory / "hw_coverage_report.md"
    write_json(json_path, report)
    lines = [
        "# GPU 硬件事件覆盖率", "",
        " | ".join(f"{name} {count}" for name, count in report["summary"].items()),
        "", "摘要按 bin 计数。表内计划按运行计数，命中和比对结果按证据事件计数。", "",
        "| Requirement | Bin | Planned | HW hit | Passed | Failed | Untested | Reason |",
        "| --- | --- | ---: | ---: | ---: | ---: | --- | --- |",
    ]
    for key, entry in report["bins"].items():
        reason = entry["unreachable_reason"] or entry["unobserved_reason"] or "—"
        lines.append(
            f"| {entry['requirement_id']} | `{key}` | {entry['planned']} | {entry['hw_hit']} | "
            f"{entry['passed']} | {entry['failed']} | {'是' if entry['untested'] else '—'} | {reason} |"
        )
    markdown_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return json_path, markdown_path
