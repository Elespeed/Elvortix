"""运行 Elvortix GPU R2 冻结回归、边界、负例和随机场景。"""

import argparse
from collections import defaultdict
import hashlib
import json
import math
from pathlib import Path
import shlex
import subprocess
import sys
import time
from uuid import uuid4

ROOT = Path(__file__).resolve().parents[3]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from sim.verification.coverage.hw_coverage import collect_hw_coverage, write_hw_coverage_report
from sim.verification.coverage.ppm_diff import write_diff
from sim.verification.ref_py.frame_comparator import compare_case_frames
from sim.verification.ref_py.scene_gen import generate_scene
from sim.verification.ref_py.scene_to_cmd import scene_to_cmd
from sim.verification.runner.run_campaign import build_plusargs, win_to_wsl
from sim.verification.runner.run_gpu_verify import WINDOWS, command

VERIFY = ROOT / "sim/verification"
STAGES = ("frozen44", "edge", "neg", "ext_random")
NEG_MODES = ("pixel_flip", "proto_bresp", "proto_bad_cmd")
BP_DELAYS = {"aw_delay": 3, "w_delay": 2, "b_stall": 4, "r_stall": 3}
BP_MODES = ("none", *BP_DELAYS, "random_bp")
TIMEOUT = 300


def load(path):
    return json.loads(path.read_text(encoding="utf-8-sig"))


def save(path, value):
    # 同目录原子替换，保留上一份完整检查点直至新文件写完。
    temporary = path.with_suffix(path.suffix + ".tmp")
    temporary.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    temporary.replace(path)


def cmd_text(argv):
    if WINDOWS:
        return "& " + " ".join("'" + str(arg).replace("'", "''") + "'" for arg in argv)
    return shlex.join(map(str, argv))


def run(argv, **kwargs):
    return subprocess.run(argv, cwd=ROOT, capture_output=True, text=True,
                          encoding="utf-8", errors="replace", **kwargs)


def random_scene(index):
    seed = 20001 + index
    scene = generate_scene(seed, ["random_mix"])
    scene["scene_id"] = f"random_mix_s{seed}"
    if index % 2:
        scene["clock_mode"] = "async"
        scene["clock_cfg"].update(pixel_half_ns=19.7, phase_ns=3.1)
    mode = BP_MODES[index % len(BP_MODES)]
    scene["backpressure"] = {
        "mode": mode,
        **{key: delay if mode in (key, "random_bp") else 0 for key, delay in BP_DELAYS.items()},
    }
    scene["frames"][0]["check_video"] = index < 5 or (index + 1) % 10 == 0
    return scene


def plan_cases(args):
    plans = {stage: [] for stage in STAGES}
    excluded = []
    for stage in args.stages:
        if stage == "frozen44":
            frozen = load(VERIFY / "spec/r1_frozen_44_manifest.json")["cases"]
            if (len(frozen) != 44 or len({case["index"] for case in frozen}) != 44
                    or sum(case["r1_status"] == "FAIL" for case in frozen) != 10
                    or sum(case["name"] == "directed_degenerate" for case in frozen) != 1):
                raise ValueError("冻结清单必须包含 44 个独立用例、10 个旧失败和 directed_degenerate")
            plans[stage] = [
                (f'{case["index"]:02d}', case["scene"], True, {
                    "name": case["name"], "r1_index": case["index"], "r1_stage": case["stage"],
                    "r1_status": case["r1_status"], "r1_first_diff": case["r1_first_diff"],
                })
                for case in frozen
            ]
        elif stage == "edge":
            for case in load(VERIFY / "ref_py/vectors/r2_edge_manifest.json")["cases"]:
                metadata = {key: value for key, value in case.items() if key != "scene"}
                if case["reachability"] == "hw_reachable":
                    plans[stage].append((case["case_id"], case["scene"], True, metadata))
                elif case["reachability"] in ("undefined", "unsupported"):
                    excluded.append(dict(metadata, r2_status="NOT_APPLICABLE"))
                else:
                    raise ValueError(f'未知边界可达性 {case["reachability"]!r}')
        elif stage == "neg":
            plans[stage] = [(mode, None, False, {"name": mode}) for mode in NEG_MODES]
        else:
            plans[stage] = [
                (str(20001 + i), random_scene(i), args.py_check_ext or i < 20, {})
                for i in range(args.ext_random_seeds)
            ]
        if len({entry[0] for entry in plans[stage]}) != len(plans[stage]):
            raise ValueError(f"{stage} 含重复用例 ID")
    return plans, excluded


def run_rtl(seed, plusargs, runner_out, row, scene_cmd=None):
    argv = [
        sys.executable, "-B", str(VERIFY / "runner/run_gpu_verify.py"),
        "--targets", "gpu_verify_smoke", "--seed", str(seed),
        "--timeout", str(TIMEOUT), "--out-dir", str(runner_out),
    ]
    if scene_cmd is not None:
        argv.extend(["--scene", str(scene_cmd)])
    argv.extend(f"--plusargs={arg}" for arg in plusargs)
    row["replay_cmd"] = cmd_text(argv)
    process = run(argv)
    row["rtl_rc"] = process.returncode
    manifest = next((Path(line.strip()) for line in process.stdout.splitlines()
                     if line.strip().endswith("manifest.json")), None)
    if manifest is None:
        raise ValueError(f"runner 未返回清单 (rc={process.returncode}): {process.stderr[-1000:]}")
    case, = load(manifest)["cases"]
    row.update(runner_manifest=str(manifest), simulator_status=case["status"],
               simulator_rc=case.get("exit_code"), cache_hit=case.get("cache_hit"),
               build_sec=case.get("build_sec"), run_sec=case.get("run_sec"))
    return manifest.parent / f"gpu_verify_smoke_seed{seed}" / "gpu"


def rtl_result(gpu_dir):
    path = gpu_dir / "result.json"
    return load(path) if path.is_file() else {}


def first_rtl_diff(rtl):
    return next((frame["first_diff"] for frame in rtl.get("frames", [])
                 if frame.get("first_diff")), None)


def execute_positive(scene, run_py_exact, folder, runner_out, row):
    scene_path = folder / "scene.json"
    scene_cmd = folder / "scene.cmd"
    ref_dir = folder / "ref_cpp"
    save(scene_path, scene)
    row["scene_path"] = str(scene_path)
    scene_cmd.write_text(scene_to_cmd(scene), encoding="utf-8")
    ref_dir.mkdir()
    cpp_argv = command(
        ROOT, "sim/verification/ref_cpp/gpu_ref_cpp", "--scene", win_to_wsl(scene_path),
        "--out-dir", win_to_wsl(ref_dir), "--hex-dir", "rtl/gpu_pico/components/rasterizer",
    )
    row["replay_cmd"] = cmd_text(cpp_argv)
    cpp = run(cpp_argv, timeout=TIMEOUT)
    row["cpp_rc"] = cpp.returncode
    if cpp.returncode or load(ref_dir / "result.json").get("status") != "PASS":
        raise ValueError(f"C++ 参考执行失败 (rc={cpp.returncode}): {(cpp.stderr + cpp.stdout)[-1000:]}")

    # 命令流由 runner 复制，时钟参数取自场景。
    plusargs = build_plusargs(scene, scene_cmd, ref_dir)[1:]
    plusargs.extend(f"+{key.upper()}={value}" for key, value in scene.get("clock_cfg", {}).items())
    gpu_dir = run_rtl(scene["seed"], plusargs, runner_out, row, scene_cmd)
    events = gpu_dir / "hw_events.jsonl"
    row["hw_events_path"] = str(events)
    comparison = compare_case_frames(scene, gpu_dir, ref_dir, run_py_exact=run_py_exact)
    path = folder / "frame_comparison.json"
    save(path, comparison)
    row["comparison_path"] = str(path)

    rtl = rtl_result(gpu_dir)
    protocol = rtl.get("protocol_checks", {})
    bit_diff = next((plane for frame in comparison["frames"] for plane in frame["rtl_vs_cpp"].values()
                     if plane["first_diff"]), None)
    first_diff = bit_diff["first_diff"] if bit_diff else first_rtl_diff(rtl)
    if first_diff is None:
        first_diff = next((
            dict(diff, frame_id=frame["frame_id"], comparison_pair="rtl_vs_py_exact")
            for frame in comparison["frames"]
            for diff in (frame["rtl_vs_py_exact"] or {}).get("sample_diffs", [])
            if diff["classification"] == "implementation_bug"
        ), None)
    errors = comparison["errors"]
    rtl_ok = (row["rtl_rc"] == row["simulator_rc"] == 0
              and row["simulator_status"] == rtl.get("status") == "PASS")
    bad_frames = {error["frame_id"] for error in errors}
    global_failure = (None in bad_frames or bool(protocol.get("failures"))
                      or (not rtl_ok and not errors))
    row.update(protocol_checks=protocol, first_diff=first_diff, per_frame_status={
        str(frame["frame_id"]): "FAIL" if global_failure or frame["frame_id"] in bad_frames else "PASS"
        for frame in comparison["frames"]
    })
    if rtl_ok and comparison["status"] == "PASS" and events.is_file():
        return "PASS"

    row["failure_signature"] = (
        first_diff or protocol.get("first_error") or next(iter(errors), None)
        or ("missing_hw_events" if not events.is_file() else "rtl_run_failed")
    )
    if first_diff:
        diff_path = folder / f'diff_frame_{first_diff["frame_id"]}.ppm'
        artifacts = None
        if bit_diff:
            artifacts = {"got": bit_diff["sources"]["actual"],
                         "expected": bit_diff["sources"]["reference"]}
        write_diff(diff_path, first_diff, folder, artifacts)
        row["diff_ppm"] = str(diff_path)
    return "FAIL"


def execute_negative(mode, runner_out, row):
    rtl = rtl_result(run_rtl(1, [f"+NEG_MODE={mode}"], runner_out, row))
    protocol = rtl.get("protocol_checks", {})
    first_diff = first_rtl_diff(rtl)
    if mode == "pixel_flip":
        detected = bool(first_diff and first_diff["plane"] == "RGB565"
                        and (first_diff["x"], first_diff["y"]) == (10, 20))
    else:
        expected = {"proto_bresp": "BVALID/BRESP changed under backpressure",
                    "proto_bad_cmd": "write SLVERR"}[mode]
        detected = bool(protocol.get("failures") and expected in (protocol.get("first_error") or ""))
    caught = (row["rtl_rc"] != 0 and row["simulator_rc"] != 0
              and row["simulator_status"] == rtl.get("status") == "FAIL" and detected)
    row.update(caught=caught, escaped=row["rtl_rc"] == 0,
               protocol_checks=protocol, first_diff=first_diff)
    if not caught:
        row["failure_signature"] = (
            "negative_escaped" if row["escaped"] else "expected_injection_evidence_missing"
        )
    return "PASS" if caught else "FAIL"


def stage_summary(rows, selected):
    passed = sum(row["r2_status"] == "PASS" for row in rows)
    failed = sum(row["r2_status"] == "FAIL" for row in rows)
    pending = len(rows) - passed - failed
    status = ("NOT_SELECTED" if not selected else "FAIL" if failed
              else "INCOMPLETE" if pending else "PASS")
    return dict(status=status, planned=len(rows), executed=passed + failed,
                passed=passed, failed=failed, pending=pending, cases=rows)


def coverage_report(out, name, runs):
    report = collect_hw_coverage(runs)
    json_path, markdown_path = write_hw_coverage_report(out / name, report)
    return {**report["summary"], "json_path": str(json_path), "markdown_path": str(markdown_path)}


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out-dir", required=True, type=Path)
    parser.add_argument("--runner-out-dir", required=True, type=Path)
    parser.add_argument("--stages", default=",".join(STAGES), metavar="CSV",
                        help=f"可选阶段 {','.join(STAGES)}，默认运行全部")
    parser.add_argument("--ext-random-seeds", type=int, default=120, metavar="N",
                        help="扩展随机种子数，100–300，默认 120")
    parser.add_argument("--time-budget-sec", type=float, default=5400.0,
                        help="总预算秒数，预留 15%% 用于保存和汇总")
    parser.add_argument("--resume", action="store_true", help="复用同一提交的已完成用例")
    parser.add_argument("--py-check-ext", action="store_true", help="扩展随机全量运行 Python 精确模型")
    args = parser.parse_args()
    args.stages = tuple(dict.fromkeys(stage.strip() for stage in args.stages.split(",")))
    if set(args.stages) - set(STAGES):
        parser.error(f"--stages 仅接受 {','.join(STAGES)}")
    if not 100 <= args.ext_random_seeds <= 300:
        parser.error("--ext-random-seeds 必须在 100–300 之间")
    if not math.isfinite(args.time_budget_sec) or args.time_budget_sec <= 0:
        parser.error("--time-budget-sec 必须为有限正数")
    args.out_dir = args.out_dir.resolve()
    args.runner_out_dir = args.runner_out_dir.resolve()
    return args


def main():
    args = parse_args()
    started = time.monotonic()
    cutoff = started + args.time_budget_sec * 0.85
    sha = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    plans, excluded = plan_cases(args)
    out = args.out_dir
    out.mkdir(parents=True, exist_ok=True)
    checkpoint_path = out / "checkpoint.json"
    completed = {}
    if args.resume and checkpoint_path.is_file():
        checkpoint = load(checkpoint_path)
        if checkpoint["git_sha"] == sha:
            completed = checkpoint["completed"]
        else:
            print("检查点提交与当前 HEAD 不同，重新执行所选用例。", flush=True)

    argv = [
        sys.executable, "-B", str(Path(__file__).resolve()), "--out-dir", str(out),
        "--runner-out-dir", str(args.runner_out_dir), "--stages", ",".join(args.stages),
        "--ext-random-seeds", str(args.ext_random_seeds), "--time-budget-sec",
        str(args.time_budget_sec), "--resume",
    ]
    if args.py_check_ext:
        argv.append("--py-check-ext")
    resume_cmd = cmd_text(argv)
    rows = {stage: [] for stage in STAGES}
    timings = dict.fromkeys(STAGES, 0.0)
    scheduled = []
    for stage in args.stages:
        for case_id, scene, py_exact, metadata in plans[stage]:
            key = f"{stage}/{case_id}"
            row = dict(metadata, case_id=case_id, r2_status="NOT_RUN")
            if scene is not None:
                hash_id = hashlib.sha256(json.dumps(scene, sort_keys=True).encode()).hexdigest()[:16]
                row.update(scene_id=scene["scene_id"], seed=scene["seed"], scene_hash=hash_id,
                           clock_mode=scene["clock_mode"], backpressure=scene["backpressure"]["mode"],
                           check_video=any(frame["check_video"] for frame in scene["frames"]),
                           run_py_exact=py_exact)
            prior = completed.get(key)
            if (prior and prior["r2_status"] in ("PASS", "FAIL")
                    and prior.get("scene_hash") == row.get("scene_hash")
                    and prior.get("run_py_exact") == row.get("run_py_exact")):
                row.update(prior)
            rows[stage].append(row)
            scheduled.append((stage, key, scene, py_exact, row))

    def save_checkpoint():
        unrun = [row["seed"] for row in rows["ext_random"] if row["r2_status"] == "NOT_RUN"]
        save(checkpoint_path, dict(schema_version=1, git_sha=sha, completed=completed,
                                   unrun_seeds=unrun, resume_cmd=resume_cmd))
        return unrun

    save_checkpoint()
    for stage, key, scene, py_exact, row in scheduled:
        if row["r2_status"] != "NOT_RUN" or time.monotonic() >= cutoff:
            continue
        case_started = time.monotonic()
        try:
            if scene is None:
                status = execute_negative(row["name"], args.runner_out_dir, row)
            else:
                folder = out / "cases" / key / uuid4().hex[:12]
                folder.mkdir(parents=True)
                status = execute_positive(scene, py_exact, folder, args.runner_out_dir, row)
        except (OSError, ValueError, KeyError, subprocess.SubprocessError) as exc:
            status = "FAIL"
            row.setdefault("failure_signature", type(exc).__name__)
            row.setdefault("first_diff", None)
            row["error"] = str(exc)
        row.update(r2_status=status, elapsed_sec=round(time.monotonic() - case_started, 3))
        completed[key] = row
        save_checkpoint()
        timings[stage] += time.monotonic() - case_started
        print(f"[{stage}] {row.get('name') or row['case_id']}: {status}", flush=True)

    coverage = defaultdict(list)
    for stage, _, scene, _, row in scheduled:
        if row.get("hw_events_path"):
            coverage[stage].append((
                scene, Path(row["hw_events_path"]),
                {int(frame): status for frame, status in row.get("per_frame_status", {}).items()},
            ))

    unrun = save_checkpoint()
    save(out / "unrun_seeds.json", dict(unrun_seeds=unrun, resume_cmd=resume_cmd))
    stats = {stage: stage_summary(rows[stage], stage in args.stages) for stage in STAGES}
    frozen = rows["frozen44"]
    stats["frozen44"].update(
        r1_failures=[row for row in frozen if row["r1_status"] == "FAIL"],
        directed_degenerate=next((row for row in frozen if row["name"] == "directed_degenerate"), None),
    )
    stats["edge"].update(hw_reachable=len(rows["edge"]), non_reachable=excluded)
    stats["neg"].update(caught=sum(bool(row.get("caught")) for row in rows["neg"]),
                        escaped=sum(bool(row.get("escaped")) for row in rows["neg"]))
    hashes = [row["scene_hash"] for row in rows["ext_random"] if row["r2_status"] != "NOT_RUN"]
    stats["ext_random"].update(unique_scene_hashes=len(set(hashes)),
                               duplicate_scene_hashes=len(hashes) - len(set(hashes)))
    coverage_reports = {}
    coverage_errors = {}
    for key, folder, runs in (
        ("hw_coverage_frozen44", "coverage_frozen44", coverage["frozen44"]),
        ("hw_coverage_all", "coverage_all", (item for runs in coverage.values() for item in runs)),
    ):
        try:
            coverage_reports[key] = coverage_report(out, folder, runs)
        except (OSError, ValueError, KeyError, TypeError) as exc:
            coverage_reports[key] = None
            coverage_errors[key] = str(exc)
    failed = bool(coverage_errors) or any(stat["failed"] for stat in stats.values())
    pending = any(stat["pending"] for stat in stats.values())
    summary = dict(
        schema_version=1, git_sha=sha, **stats,
        status="FAIL" if failed else "INCOMPLETE" if pending else "PASS",
        **coverage_reports, coverage_errors=coverage_errors,
        stage_timings_sec={stage: round(elapsed, 3) for stage, elapsed in timings.items()},
        total_sec=round(time.monotonic() - started, 3),
        unrun_seeds=unrun, resume_cmd=resume_cmd,
    )
    save(out / "r2_campaign_summary.json", summary)
    print(f'{summary["status"]} {out / "r2_campaign_summary.json"}', flush=True)
    return 1 if failed else 2 if pending else 0


if __name__ == "__main__":
    raise SystemExit(main())
