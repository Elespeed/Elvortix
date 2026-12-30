"""生成冻结场景，运行 V03 被动采样并汇总 B0 结果。"""

import argparse
import json
import subprocess
import sys
from pathlib import Path

from workload_matrix import ROOT, build_scene, json_bytes, manifest
from report_generator import measurement, write_reports
from sim.verification.ref_py.scene_to_cmd import scene_to_cmd

RUNNER = ROOT / "sim/verification/runner/run_gpu_verify.py"
TARGET = "gpu_verify_smoke"


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8"))


def execute(case, scene, cmd, out, timeout):
    args = [sys.executable, "-B", str(RUNNER), "--targets", TARGET,
            "--seed", str(scene["seed"]), "--scene", str(cmd), "--out-dir", str(out / "rtl"),
            "--timeout", str(timeout), "--plusargs", "+PERF_EN=1",
            "--plusargs", f"+SCENE_ID={case['case']}"]
    for key, delay in scene["backpressure"].items():
        if key != "mode" and delay:
            args.extend(["--plusargs", f"+{key.upper()}={delay}"])
    process = subprocess.run(args, cwd=ROOT, capture_output=True, text=True,
                             encoding="utf-8", errors="replace")
    print(process.stdout, end="", flush=True)
    if process.returncode:
        raise ValueError(f"{case['case']}: runner exit {process.returncode}: {process.stderr.strip()}")
    manifest_path = Path(process.stdout.splitlines()[0].strip())
    run_manifest = read_json(manifest_path)
    record, = run_manifest["cases"]
    run_dir = manifest_path.parent / f"{TARGET}_seed{scene['seed']}"
    gpu_result = run_dir / record["gpu_result"]
    if record["status"] != "PASS" or read_json(gpu_result)["status"] != "PASS":
        raise ValueError(f"{case['case']}: GPU verification failed, see {run_dir}")
    return measurement(case, scene, read_json(gpu_result.with_name("perf_summary.json")),
                       dict(git_sha=run_manifest["git_sha"], run_sec=record["run_sec"],
                            build_sec=record["build_sec"], dependency_hash=record["dependency_hash"],
                            tool_versions=run_manifest["tool_versions"],
                            capture_dir=gpu_result.parent.relative_to(out).as_posix()))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--cases", nargs="+", help="用空格或逗号分隔用例")
    parser.add_argument("--out-dir", type=Path, default=ROOT / ".elantio/runs/gpu_baseline")
    parser.add_argument("--timeout", type=float, default=120)
    args = parser.parse_args()
    frozen = manifest()
    if read_json(Path(__file__).with_name("b0_workload_manifest.json")) != frozen:
        parser.error("generated workload differs from frozen manifest")
    names = {row["case"] for row in frozen["cases"]}
    selected = {name for group in args.cases for name in group.split(",")} if args.cases else names
    if selected - names:
        parser.error(f"unknown cases: {', '.join(sorted(selected - names))}")
    if args.timeout <= 0:
        parser.error("--timeout must be positive")
    out = args.out_dir.resolve()
    rows = []
    try:
        for case in frozen["cases"]:
            name = case["case"]
            if name not in selected:
                continue
            scene = build_scene(name)
            scene_dir = out / "scenes"
            scene_dir.mkdir(parents=True, exist_ok=True)
            (scene_dir / f"{name}.json").write_bytes(json_bytes(scene))
            cmd = scene_dir / f"{name}.cmd"
            cmd.write_bytes(scene_to_cmd(scene).encode("ascii"))
            print(f"{name}: {case['triangle_count']} triangles, {case['scene_sha256']}", flush=True)
            if not args.dry_run:
                rows.append(execute(case, scene, cmd, out, args.timeout))
        if rows:
            write_reports(out, rows)
    except (OSError, ValueError, KeyError, IndexError) as error:
        parser.exit(1, f"B0: {error}\n")


if __name__ == "__main__":
    main()
