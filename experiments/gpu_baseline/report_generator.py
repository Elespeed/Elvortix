"""校验 v1 采样并导出 B0 实测报告。"""

import csv
import math

from workload_matrix import json_bytes
from sim.verification.perf.perf_parser import derived, number, require, validate_window


def measurement(case, scene, summary, run):
    require(type(summary["schema_version"]) is int and summary["schema_version"] == 1
            and summary["perf_enabled"] is True, "expected enabled performance schema v1")
    require(summary["clock_mode"] == scene["clock_mode"], "clock mode mismatch")
    for domain in ("core", "pixel"):
        expected = 500 / scene["clock_cfg"][f"{domain}_half_ns"]
        actual = summary[f"{domain}_clk_mhz"]
        require(type(actual) in (float, int) and math.isclose(actual, expected),
                f"{domain} clock mismatch")
    availability = summary["signal_availability"]
    require(isinstance(availability, dict), "invalid signal_availability")
    require(number(summary["total_cycles"]), "invalid total_cycles")
    validate_window(summary, availability, "summary")
    require(isinstance(summary["frames"], list) and len(summary["frames"]) == 1,
            "expected exactly one captured frame")
    frame, = summary["frames"]
    elapsed = validate_window(frame, availability, "frame")
    require(frame["frame_id"] == scene["frames"][0]["frame_id"]
            and number(frame["start_cycle"]) and number(frame["end_cycle"])
            and frame["end_cycle"] - frame["start_cycle"] == elapsed
            and frame["end_cycle"] <= summary["total_cycles"], "invalid frame window")
    core = frame["core_only_cycles"]
    end_to_end = frame["end_to_end_cycles"]
    require(number(core) and number(end_to_end), "missing frame cycle counts")
    require(frame["geometry"]["triangles_submitted"] == case["triangle_count"],
            "submitted triangle count differs from workload")
    gaps = {}
    for scope, window in (("summary", summary), ("frame", frame)):
        for group, values in window.items():
            if group == "signal_availability" or not isinstance(values, dict):
                continue
            for key, value in values.items():
                if value is None:
                    gaps[f"{scope}.{group}.{key}"] = availability.get(key)
    gaps.update({key: None for key, value in availability.items() if value is None})
    return dict(**case, **run, clock_mode=summary["clock_mode"],
                core_clk_mhz=summary["core_clk_mhz"], pixel_clk_mhz=summary["pixel_clk_mhz"],
                phase_ns=scene["clock_cfg"]["phase_ns"],
                start_cycle=frame["start_cycle"], end_cycle=frame["end_cycle"],
                core_only_cycles=core, end_to_end_cycles=end_to_end,
                **derived(frame),
                phase_cycles=frame["phase_cycles"], gaps=gaps, perf_summary=summary)


def write_reports(out, rows):
    prefix = out / "b0_benchmark_results"
    prefix.with_suffix(".json").write_bytes(json_bytes(dict(schema_version=1, baseline="B0", cases=rows)))
    fields = [key for key, value in rows[0].items() if not isinstance(value, dict)]
    with prefix.with_suffix(".csv").open("w", encoding="utf-8", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=fields, extrasaction="ignore")
        writer.writeheader()
        writer.writerows(rows)

    lines = [
        "# B0 GPU 性能实测", "",
        "Git SHA、时钟模式、频率、相偏及各帧起止周期见 CSV / JSON。", "",
        "内核窗口为 init + clear + draw + flush。端到端窗口还包含 present 与 idle；"
        "仅启用视频检查的用例包含完整 scanout 检查等待。端点按 [start_cycle, end_cycle) 计。", "",
        "同一 Verilator 构建、同步时钟、场景和固定种子下，仿真周期预期可重复。"
        "宿主时间取 runner 的单次 run_sec，包含仿真进程启动与运行，编译单独记录。"
        "多次重复时分别保留原始时间并报告中位数与范围。", "",
        "空值或空单元格表示不可观测或分母为零。", "",
        "| 用例 | 内核周期 | 端到端周期 | Draw 周期 | 视频检查 | 宿主秒 |",
        "|---|---:|---:|---:|---|---:|",
    ]
    for row in rows:
        lines.append(f"| {row['case']} | {row['core_only_cycles']} | {row['end_to_end_cycles']} | "
                     f"{row['phase_cycles']['draw']} | {row['check_video']} | {row['run_sec']:.3f} |")
    lines.extend(["", "## 信号缺口", ""])
    for row in rows:
        for field, reason in sorted(row["gaps"].items()):
            lines.append(f"- `{row['case']}` · `{field}` · {reason or 'null'}")
    if all(not row["gaps"] for row in rows):
        lines.append("本次采样无空信号。")
    prefix.with_suffix(".md").write_text("\n".join(lines) + "\n", encoding="utf-8")
