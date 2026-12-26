"""Elvortix GPU 限时验证专项总控脚本（串联 A/B/C/D/E）。"""

import argparse
import hashlib
import json
import os
import subprocess
import sys
import time
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from sim.verification.coverage.coverage_model import (
    CROSSES,
    collect_coverage,
    compatible,
    write_json,
    write_report,
)
from sim.verification.coverage.gap_filler import directed_scene
from sim.verification.coverage.ppm_diff import write_diff
from sim.verification.coverage.stress_gen import stress_scene
from sim.verification.ref_py.exact_model import (
    Frame,
    Q12,
    RTL,
    compare_against_fixed_point,
    render_scene as render_py_exact,
)
from sim.verification.ref_py.scene_gen import CATEGORIES, generate_scene
from sim.verification.ref_py.scene_to_cmd import scene_to_cmd
import struct

RUNNER_PY = REPO_ROOT / "sim/verification/runner/run_gpu_verify.py"
REF_CPP_BIN = REPO_ROOT / "sim/verification/ref_cpp/gpu_ref_cpp"
HEX_DIR = REPO_ROOT / "rtl/gpu_pico/components/rasterizer"


def win_to_wsl(path: Path) -> str:
    s = str(path.resolve()).replace("\\", "/")
    if len(s) >= 2 and s[1] == ":":
        return f"/mnt/{s[0].lower()}{s[2:]}"
    return s


def git_sha() -> str:
    cp = subprocess.run(["git", "rev-parse", "HEAD"], cwd=REPO_ROOT, capture_output=True, text=True)
    return cp.stdout.strip() if cp.returncode == 0 else "unknown"


def run_cpp_ref(scene_path: Path, ref_out_dir: Path) -> tuple[int, float, dict | None, str]:
    ref_out_dir.mkdir(parents=True, exist_ok=True)
    t0 = time.monotonic()
    cmd = [
        "wsl", "--cd", str(REPO_ROOT),
        "bash", "-lc",
        f"sim/verification/ref_cpp/gpu_ref_cpp --scene '{win_to_wsl(scene_path)}' "
        f"--out-dir '{win_to_wsl(ref_out_dir)}' --hex-dir rtl/gpu_pico/components/rasterizer",
    ]
    cp = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
    dt = time.monotonic() - t0
    res_file = ref_out_dir / "result.json"
    res = json.loads(res_file.read_text(encoding="utf-8")) if res_file.is_file() else None
    return cp.returncode, dt, res, ((cp.stdout or "") + "\n" + (cp.stderr or "")).strip()


def build_plusargs(scene: dict, cmd_path: Path, ref_dir: Path) -> list[str]:
    args = [
        f"+CMD_FILE={win_to_wsl(cmd_path)}",
        f"+REF_DIR={win_to_wsl(ref_dir)}",
        f"+SCENE_ID={scene['scene_id']}",
    ]
    if scene.get("clock_mode") == "async":
        args.append("+ASYNC_CLOCKS")
    bp = scene.get("backpressure") or {}
    mode = bp.get("mode", "none")
    if mode == "random_bp":
        args.append("+RAND_BP=1")
    for key, flag in (
        ("aw_delay", "+AW_DELAY"),
        ("w_delay", "+W_DELAY"),
        ("b_stall", "+B_STALL"),
        ("r_stall", "+R_STALL"),
    ):
        val = int(bp.get(key, 0))
        if val > 0:
            args.append(f"{flag}={val}")
    return args


def infer_observed_bins(scene: dict, result: dict, explicit_bins: list[str] | None = None) -> list[dict]:
    """仅根据已实际执行且在 result.frames 中观测到的帧生成覆盖观测记录。"""
    passed = result.get("status") == "PASS"
    recorded_ids = {f["frame_id"] for f in result.get("frames", [])}
    obs = []
    seen = set()

    def add(bin_id: str, frame_id: int):
        if (bin_id, frame_id) in seen:
            return
        frame = next((f for f in scene["frames"] if f["frame_id"] == frame_id), None)
        if frame is None or frame_id not in recorded_ids:
            return
        if not compatible(bin_id, scene, frame):
            return
        seen.add((bin_id, frame_id))
        obs.append({
            "bin_id": bin_id,
            "frame_id": frame_id,
            "executed": True,
            "observed": True,
            "passed": passed,
        })

    if explicit_bins:
        for b in explicit_bins:
            for fid in sorted(recorded_ids):
                add(b, fid)

    # AXI 反压 × 操作覆盖
    bp_mode = (scene.get("backpressure") or {}).get("mode", "none")
    if bp_mode in CROSSES["axi"][0]:
        for frame in scene["frames"]:
            fid = frame["frame_id"]
            if fid not in recorded_ids:
                continue
            ops = {c["op"] for c in frame["commands"]}
            if frame.get("clear"):
                add(f"axi/{bp_mode}/clear", fid)
            if ops & {"set_render_mode", "set_combiner", "set_texture", "set_tex0", "raw"}:
                add(f"axi/{bp_mode}/raw_reg", fid)
            if "draw_triangle" in ops:
                add(f"axi/{bp_mode}/draw", fid)
            if "flush" in ops:
                add(f"axi/{bp_mode}/flush", fid)
            if "present" in ops:
                add(f"axi/{bp_mode}/present", fid)

    # 时钟 × 换页覆盖
    clk = scene.get("clock_mode", "sync")
    if clk in CROSSES["page"][0]:
        n_frames = len(scene["frames"])
        for idx, frame in enumerate(scene["frames"]):
            fid = frame["frame_id"]
            if fid not in recorded_ids:
                continue
            clear = frame.get("clear") or {}
            if clear.get("color_en") is True and clear.get("z_en") is False:
                add(f"page/{clk}/clear_keep_z", fid)
            if any(c["op"] == "present" for c in frame["commands"]):
                if idx == 0:
                    add(f"page/{clk}/page0_to_1", fid)
                elif idx == 1:
                    add(f"page/{clk}/page1_to_0", fid)
                if n_frames >= 3 and idx >= 2:
                    add(f"page/{clk}/multi_frame_flip", fid)

    # 从命令内容与标签推断几何与深度组合
    for frame in scene["frames"]:
        fid = frame["frame_id"]
        if fid not in recorded_ids:
            continue
        cur_rm = 0x601D
        for cmd in frame["commands"]:
            if cmd["op"] == "set_render_mode":
                cur_rm = int(cmd["value"], 0)
            elif cmd["op"] == "draw_triangle":
                verts = cmd["vertices"]
                xs = [v["x"] >> 4 for v in verts]
                ys = [v["y"] >> 4 for v in verts]
                if max(xs) < 320 and max(ys) < 240:
                    bnd = "interior"
                elif min(xs) >= 320 or min(ys) >= 240:
                    bnd = "out_of_visible"
                else:
                    bnd = "screen_edge"
                tag = cmd.get("tag", "")
                area = (xs[1] - xs[0]) * (ys[2] - ys[0]) - (ys[1] - ys[0]) * (xs[2] - xs[0])
                if area == 0:
                    add(f"geometry/degenerate/{bnd}", fid)
                elif area > 0:
                    add(f"geometry/ccw/{bnd}", fid)
                else:
                    add(f"geometry/cw/{bnd}", fid)
                if any((v["x"] & 15) or (v["y"] & 15) for v in verts):
                    add(f"geometry/subpixel/{bnd}", fid)
                if "sliver" in tag:
                    add(f"geometry/sliver/{bnd}", fid)
                if "shared_edge" in tag:
                    add(f"geometry/shared_edge/{bnd}", fid)
                if "normal" in tag or (area > 0 and "sliver" not in tag and "subpixel" not in tag):
                    add(f"geometry/normal/{bnd}", fid)

                z_test = bool(cur_rm & 0x4)
                z_wr = "z_write_on" if (cur_rm & 0x8) else "z_write_off"
                z_cmp = (cur_rm >> 13) & 0x7
                if z_test:
                    if z_cmp == 7:
                        add(f"depth/never/{z_wr}", fid)
                    elif z_cmp == 2:
                        add(f"depth/equal_equal/{z_wr}", fid)
                    elif z_cmp == 4:
                        add(f"depth/equal_greater/{z_wr}", fid)
                    elif z_cmp == 3:
                        if "far_reject" in tag or "occlusion" in tag:
                            add(f"depth/far_reject/{z_wr}", fid)
                        if "equal_gequal" in tag or "equal_depth" in tag:
                            add(f"depth/equal_gequal/{z_wr}", fid)
                        add(f"depth/near_pass/{z_wr}", fid)

    return obs


def execute_scene_case(
    name: str,
    scene: dict,
    case_dir: Path,
    runner_out_dir: Path,
    *,
    run_py_check: bool = True,
    explicit_bins: list[str] | None = None,
    timeout: int = 300,
) -> dict:
    case_dir.mkdir(parents=True, exist_ok=True)
    scene_path = case_dir / f"{name}.scene_v1.json"
    cmd_path = case_dir / f"{name}.cmd"
    ref_dir = case_dir / "ref_cpp"
    write_json(scene_path, scene)

    # 1. 转换为 SV 命令流
    cmd_text = scene_to_cmd(scene)
    cmd_path.write_text(cmd_text, encoding="utf-8")

    # 2. 运行 C++ 定点参考渲染器
    cpp_rc, cpp_sec, cpp_res, cpp_log = run_cpp_ref(scene_path, ref_dir)
    if cpp_rc != 0 or cpp_res is None:
        return {
            "name": name,
            "scene_id": scene["scene_id"],
            "seed": scene["seed"],
            "status": "FAIL",
            "stage_failed": "ref_cpp",
            "cpp_rc": cpp_rc,
            "cpp_sec": round(cpp_sec, 3),
            "error": cpp_log[-500:],
            "scene_path": str(scene_path),
        }

    # 3. 可选运行 Python 精确数学参考（误差分布分类，不放松 C 的逐位检查）
    py_summary = None
    if run_py_check:
        try:
            t_py = time.monotonic()
            py_rtl_frames = render_py_exact(scene, boundary_mode=RTL)
            py_q12_frames = render_py_exact(scene, boundary_mode=Q12)
            f1 = scene["frames"][0]["frame_id"]
            cpp_rgb_bytes = (ref_dir / f"frame_{f1}_rgb565.bin").read_bytes()
            cpp_z_bytes = (ref_dir / f"frame_{f1}_z16.bin").read_bytes()
            cpp_rgb332_path = ref_dir / f"frame_{f1}_rgb332.bin"
            cpp_rgb332 = cpp_rgb332_path.read_bytes() if cpp_rgb332_path.is_file() else b""
            cpp_rgb = struct.unpack(f"<{320*240}H", cpp_rgb_bytes)
            cpp_z = struct.unpack(f"<{320*240}H", cpp_z_bytes)
            py_f = py_rtl_frames[0]
            actual_frame = Frame(
                frame_id=f1,
                page=py_f.page,
                coverage=py_f.coverage,
                exact_z=cpp_z,
                rgb565=cpp_rgb,
                rgb332=cpp_rgb332 if len(cpp_rgb332) == len(py_f.rgb332) else py_f.rgb332,
            )
            diffs_rtl = compare_against_fixed_point(py_f, actual_frame, subpixel=py_q12_frames[0])
            counts = {"quantization_error": 0, "semantic_undefined_or_pd": 0, "implementation_bug": 0}
            for d in diffs_rtl:
                counts[d["classification"]] = counts.get(d["classification"], 0) + 1
            py_summary = {
                "sec": round(time.monotonic() - t_py, 3),
                "total_diffs_vs_exact": len(diffs_rtl),
                "counts": counts,
                "sample_diffs": diffs_rtl[:5],
            }
        except Exception as exc:
            py_summary = {"error": str(exc)}

    # 4. 运行真实 RTL 仿真（通过 A 的 runner 复用单份编译缓存）
    plusargs = build_plusargs(scene, cmd_path, ref_dir)
    argv = [
        sys.executable, "-B", str(RUNNER_PY),
        "--targets", "gpu_verify_smoke",
        "--seed", str(scene["seed"]),
        "--timeout", str(timeout),
        "--out-dir", str(runner_out_dir),
    ]
    for p in plusargs:
        argv.extend(["--plusargs", p])

    t_rtl = time.monotonic()
    cp = subprocess.run(argv, cwd=REPO_ROOT, capture_output=True, text=True, encoding="utf-8", errors="replace")
    rtl_wall = time.monotonic() - t_rtl

    manifest_line = next((ln.strip() for ln in cp.stdout.splitlines() if ln.strip().endswith("manifest.json")), "")
    manifest = json.loads(Path(manifest_line).read_text(encoding="utf-8")) if manifest_line and Path(manifest_line).is_file() else None
    case_rec = manifest["cases"][0] if manifest and manifest.get("cases") else {}
    gpu_res = None
    gpu_dir = None
    if manifest_line:
        run_dir = Path(manifest_line).parent / f"gpu_verify_smoke_seed{scene['seed']}"
        gpu_dir = run_dir / "gpu"
        gpu_res_file = gpu_dir / "result.json"
        if gpu_res_file.is_file():
            gpu_res = json.loads(gpu_res_file.read_text(encoding="utf-8"))

    status = "PASS" if (cp.returncode == 0 and case_rec.get("status") == "PASS" and gpu_res and gpu_res.get("status") == "PASS") else "FAIL"

    # 5. 保存带实测覆盖观测的 result.json
    enriched_res = dict(gpu_res or {
        "schema_version": 1,
        "scene_id": scene["scene_id"],
        "seed": scene["seed"],
        "clock_mode": scene["clock_mode"],
        "status": status,
        "frames": [],
    })
    enriched_res["scene_id"] = scene["scene_id"]
    enriched_res["seed"] = scene["seed"]
    enriched_res["clock_mode"] = scene["clock_mode"]
    enriched_res["coverage_observations"] = infer_observed_bins(scene, enriched_res, explicit_bins)
    res_out_path = case_dir / f"{name}.result.json"
    write_json(res_out_path, enriched_res)

    # 6. 若失败则生成 PPM 差分图
    diff_ppm = None
    if status != "PASS" and gpu_dir is not None:
        for fr in enriched_res.get("frames", []):
            fid = fr["frame_id"]
            got_bin = gpu_dir / f"frame_{fid}_rgb565.bin"
            exp_bin = ref_dir / f"frame_{fid}_rgb565.bin"
            if got_bin.is_file() and exp_bin.is_file() and got_bin.read_bytes() != exp_bin.read_bytes():
                ppm_path = case_dir / f"diff_frame_{fid}.ppm"
                sig = fr.get("first_diff") or {"plane": "RGB565", "x": 0, "y": 0, "got": 0, "expected": 0}
                write_diff(ppm_path, sig, Path("."), {"got": str(got_bin), "expected": str(exp_bin)})
                diff_ppm = str(ppm_path)
                break

    return {
        "name": name,
        "scene_id": scene["scene_id"],
        "seed": scene["seed"],
        "clock_mode": scene["clock_mode"],
        "backpressure": (scene.get("backpressure") or {}).get("mode", "none"),
        "frames": len(scene["frames"]),
        "status": status,
        "rtl_rc": cp.returncode,
        "cache_hit": case_rec.get("cache_hit"),
        "build_sec": round(float(case_rec.get("build_sec", 0.0)), 3),
        "run_sec": round(float(case_rec.get("run_sec", rtl_wall)), 3),
        "cpp_sec": round(cpp_sec, 3),
        "py_check": py_summary,
        "first_diff": next((f.get("first_diff") for f in enriched_res.get("frames", []) if f.get("first_diff")), None),
        "protocol_checks": enriched_res.get("protocol_checks"),
        "replay_cmd": case_rec.get("replay_cmd"),
        "scene_path": str(scene_path),
        "result_path": str(res_out_path),
        "diff_ppm": diff_ppm,
    }


def main():
    parser = argparse.ArgumentParser(description="Elvortix GPU 限时专项回归总控")
    parser.add_argument("--out-dir", required=True, type=Path)
    parser.add_argument("--runner-out-dir", required=True, type=Path)
    parser.add_argument("--random-seeds", type=int, default=12)
    parser.add_argument("--stress-count", type=int, default=5)
    parser.add_argument("--gap-rounds", type=int, default=2)
    parser.add_argument("--time-budget-sec", type=float, default=7200.0)
    args = parser.parse_args()

    t_start = time.monotonic()
    deadline = t_start + args.time_budget_sec
    args.out_dir.mkdir(parents=True, exist_ok=True)
    args.runner_out_dir.mkdir(parents=True, exist_ok=True)

    all_records = []
    cov_runs = []

    def record_case(stage: str, rec: dict, scene: dict):
        rec["stage"] = stage
        all_records.append(rec)
        if rec.get("result_path") and Path(rec["result_path"]).is_file():
            cov_runs.append((scene, json.loads(Path(rec["result_path"]).read_text(encoding="utf-8"))))
        print(
            f"[{stage}] {rec['name']}: {rec['status']} "
            f"(rtl={rec.get('run_sec', 0)}s, cpp={rec.get('cpp_sec', 0)}s, cache={rec.get('cache_hit')})",
            flush=True,
        )

    # 1. 定向场景回归：完整综合定向场景 + 9 类几何分项
    print("=== STAGE 2A: DIRECTED GEOMETRY SUITE ===", flush=True)
    directed_all = json.loads((REPO_ROOT / "sim/verification/ref_py/vectors/directed_all_categories.json").read_text(encoding="utf-8"))
    rec = execute_scene_case("directed_all_categories", directed_all, args.out_dir / "directed/all", args.runner_out_dir)
    record_case("directed", rec, directed_all)

    for idx, cat in enumerate(CATEGORIES, start=1):
        if time.monotonic() >= deadline:
            break
        sc = generate_scene(200 + idx, [cat])
        sc["frames"][0]["check_video"] = (idx <= 3)
        rec = execute_scene_case(f"directed_{cat}", sc, args.out_dir / f"directed/{cat}", args.runner_out_dir)
        record_case("directed", rec, sc)

    # 2. 多 Seed 随机回归（交替 sync/async 与反压）
    print("=== STAGE 2B: MULTI-SEED RANDOM SUITE ===", flush=True)
    bp_modes = ("none", "aw_delay", "w_delay", "b_stall", "r_stall", "random_bp")
    for idx in range(args.random_seeds):
        if time.monotonic() >= deadline:
            break
        seed = 1001 + idx
        sc = generate_scene(seed, ["random_mix"])
        sc["scene_id"] = f"random_mix_s{seed}"
        sc["clock_mode"] = "async" if (idx % 2 == 1) else "sync"
        bp_mode = bp_modes[idx % len(bp_modes)]
        sc["backpressure"] = {
            "mode": bp_mode,
            "aw_delay": 3 if bp_mode in ("aw_delay", "random_bp") else 0,
            "w_delay": 2 if bp_mode in ("w_delay", "random_bp") else 0,
            "b_stall": 4 if bp_mode in ("b_stall", "random_bp") else 0,
            "r_stall": 3 if bp_mode in ("r_stall", "random_bp") else 0,
        }
        sc["frames"][0]["check_video"] = (idx < 4)
        rec = execute_scene_case(f"random_s{seed}", sc, args.out_dir / f"random/s{seed}", args.runner_out_dir)
        record_case("random", rec, sc)

    # 3. 双时钟多帧压力回归
    print("=== STAGE 2C: DUAL-CLOCK MULTI-FRAME STRESS SUITE ===", flush=True)
    for idx in range(args.stress_count):
        if time.monotonic() >= deadline:
            break
        clk = "async" if idx % 2 else "sync"
        n_frames = 2 + (idx % 4)
        sc = stress_scene(3001 + idx, n_frames, clk, "random_bp", probe_reset=(idx > 0))
        # 保留首末帧完整视频扫描以控制单次多帧压力耗时，同时所有帧均做完整 RGB565+Z16 比对
        for fi, fr in enumerate(sc["frames"]):
            fr["check_video"] = (fi == 0 or fi == len(sc["frames"]) - 1)
        rec = execute_scene_case(f"stress_{idx+1}_{clk}_{n_frames}f", sc, args.out_dir / f"stress/c{idx+1}", args.runner_out_dir, run_py_check=False)
        record_case("stress", rec, sc)

    # 4. 覆盖率汇总与缺口自动补测（最多 2 轮）
    print("=== STAGE 2D: COVERAGE & GAP-FILL ROUNDS ===", flush=True)
    for rnd in range(1, args.gap_rounds + 1):
        if time.monotonic() >= deadline:
            break
        cov_report = collect_coverage(cov_runs)
        uncovered = [k for k, v in cov_report["bins"].items() if v["uncovered"]]
        print(f"[coverage] before round {rnd}: summary={cov_report['summary']}, remaining={len(uncovered)}", flush=True)
        if not uncovered:
            break
        for g_idx, bin_id in enumerate(uncovered, start=1):
            if time.monotonic() >= deadline:
                break
            sc = directed_scene(bin_id, 5000 + rnd * 100 + g_idx)
            # page 组保持完整视频扫描，其余组检查表面 + 协议，显著加速覆盖收敛
            if not bin_id.startswith("page/"):
                for fr in sc["frames"]:
                    fr["check_video"] = False
            safe_name = f"gap_r{rnd}_" + bin_id.replace("/", "_")
            rec = execute_scene_case(
                safe_name, sc, args.out_dir / f"gap_r{rnd}/{safe_name}", args.runner_out_dir,
                run_py_check=False, explicit_bins=[bin_id],
            )
            record_case(f"gap_round_{rnd}", rec, sc)

    final_cov = collect_coverage(cov_runs)
    write_report(args.out_dir / "coverage", final_cov)

    total_sec = round(time.monotonic() - t_start, 2)
    passed_cnt = sum(1 for r in all_records if r["status"] == "PASS")
    failed_cnt = sum(1 for r in all_records if r["status"] != "PASS")
    summary = {
        "schema_version": 1,
        "git_sha": git_sha(),
        "total_sec": total_sec,
        "total_cases": len(all_records),
        "passed": passed_cnt,
        "failed": failed_cnt,
        "coverage_summary": final_cov["summary"],
        "failures": [r for r in all_records if r["status"] != "PASS"],
        "cases": all_records,
    }
    write_json(args.out_dir / "campaign_summary.json", summary)
    print(f"=== CAMPAIGN DONE: {passed_cnt}/{len(all_records)} PASS, {failed_cnt} FAIL, cov={final_cov['summary']}, total={total_sec}s ===", flush=True)
    sys.exit(0 if failed_cnt == 0 else 1)


if __name__ == "__main__":
    main()
