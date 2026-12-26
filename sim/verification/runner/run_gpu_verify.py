"""Elvortix GPU 回归入口。"""

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
from contextlib import contextmanager
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import time
import tomllib
from uuid import uuid4


ROOT = Path(__file__).resolve().parents[3]
ENTRY = Path(__file__).resolve()
OUTPUT = ROOT / ".elantio/runs/gpu-verify"
WINDOWS = os.name == "nt"


def command(cwd, *args):
    if WINDOWS:
        return ["wsl", "--cd", str(cwd), "--exec", *args]
    return list(args)


def tool_output(cwd, *args):
    return subprocess.check_output(command(cwd, *args), cwd=cwd, stderr=subprocess.DEVNULL).decode().strip()


def linux_path(path):
    return tool_output(ROOT, "wslpath", "-a", str(path)) if WINDOWS else str(path)


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def dependencies(target, build_args):
    files = set()
    sources = set()
    includes = [ROOT]

    def scan(tokens, base):
        tokens = iter(tokens)
        for token in tokens:
            if token in {"-f", "-F"}:
                path = (base / next(tokens)).resolve()
                scan_list(path, path.parent if token == "-F" else ROOT)
            elif token.startswith("+incdir+"):
                includes.extend((base / item).resolve() for item in token.split("+")[2:])
            elif token in {"-I", "-y"}:
                includes.append((base / next(tokens)).resolve())
            elif token.startswith("-I") and len(token) > 2:
                includes.append((base / token[2:]).resolve())
            elif token in {"-v", "-include"}:
                sources.add((base / next(tokens)).resolve())
            elif not token.startswith(("-", "+")) and (base / token).is_file():
                sources.add((base / token).resolve())
            elif Path(token).suffix.lower() in {".sv", ".v", ".svh", ".vh", ".cpp", ".cc", ".c", ".h", ".hpp", ".hex", ".mem"}:
                raise FileNotFoundError(base / token)

    def scan_list(path, base):
        if path not in files:
            files.add(path)
            content = re.sub(r"/\*.*?\*/|//[^\n]*", "", path.read_text(encoding="utf-8-sig"), flags=re.S)
            scan(shlex.split(content, comments=True), base)

    for name in target["filelists"]:
        path = (ROOT / name).resolve()
        scan_list(path, path.parent)
    scan(build_args, ROOT)
    runtime = {(ROOT / name).resolve() for name in target.get("runtime_files", [])}
    for folder in includes[1:]:
        sources.update(path for path in folder.rglob("*") if path.is_file())
    while sources:
        path = sources.pop()
        if path in files:
            continue
        files.add(path)
        if path.suffix.lower() not in {".v", ".sv", ".vh", ".svh", ".c", ".cpp", ".cc", ".h", ".hpp"}:
            continue
        content = path.read_text(encoding="utf-8", errors="replace")
        for name in re.findall(r'(?m)(?:`include|#\s*include)\s*"([^"]+)"', content):
            candidates = [folder / name for folder in [path.parent, *includes]]
            sources.update(candidate.resolve() for candidate in candidates if candidate.is_file())
        for name in re.findall(r'\$readmem[hb]\s*\(\s*"([^"]+)"', content):
            for folder in [ROOT, path.parent]:
                candidate = (folder / name).resolve()
                if candidate.is_file():
                    runtime.add(candidate)
    runtime.update(path for path in files if path.suffix.lower() in {".hex", ".mem", ".mif"})
    files.update(runtime)
    hashes = {os.path.relpath(path, ROOT): hashlib.sha256(path.read_bytes()).hexdigest()
              for path in sorted(files)}
    return digest(hashes), sorted(runtime)


@contextmanager
def build_lock(path):
    with path.open("a+b") as lock:
        if WINDOWS:
            import msvcrt

            while True:
                lock.seek(0)
                try:
                    msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
                    break
                except OSError as exc:
                    if exc.errno != 13:
                        raise
                    time.sleep(0.1)
        else:
            import fcntl

            fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def write_json(path, result):
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(result, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    tmp.replace(path)


def compile_target(target, case, key, dep_hash, cache, log):
    build = cache / key
    build.mkdir(parents=True, exist_ok=True)
    top = target["top"]
    binary = build / f"V{top}"
    with build_lock(build / "build.lock"):
        marker = build / "ready"
        if marker.is_file() and binary.is_file():
            return binary, True, 0, 0
        marker.unlink(missing_ok=True)
        # 独立生成目录确保失败重试不会使用未完成的编译产物。
        obj = build / "obj"
        if obj.exists():
            shutil.rmtree(obj)
        flags = ["--binary"]
        if case["vcd"]:
            harness = build / "trace_main.cpp"
            harness.write_text(TRACE_MAIN.replace("TOP_MODEL", f"V{top}"), encoding="utf-8")
            flags = ["--cc", "--exe", "--build", "--trace-vcd", linux_path(harness)]
        args = [*flags, "--Mdir", linux_path(obj), "--top-module", top,
                "-j", "1", *target["build_args"], *case["build_args"]]
        for filelist in target["filelists"]:
            args.extend(["-F", filelist])
        started = time.monotonic()
        code = subprocess.call(command(ROOT, "verilator", *args), cwd=ROOT, stdout=log, stderr=log)
        elapsed = time.monotonic() - started
        if code == 0:
            if dependencies(target, case["build_args"])[0] != dep_hash:
                raise ValueError("编译期间依赖已变化，请重新运行")
            (obj / binary.name).replace(binary)
            marker.touch()
        return binary, False, elapsed, code


TRACE_MAIN = """#include "TOP_MODEL.h"
#include "verilated_vcd_c.h"

int main(int argc, char** argv) {
    VerilatedContext context;
    context.commandArgs(argc, argv);
    context.traceEverOn(true);
    TOP_MODEL model{&context};
    VerilatedVcdC trace;
    model.trace(&trace, 3);
    trace.open("wave.vcd");
    while (!context.gotFinish()) {
        model.eval();
        trace.dump(context.time());
        if (!model.eventsPending()) break;
        context.time(model.nextTimeSlot());
    }
    model.final();
    trace.close();
    return context.gotFinish() ? 0 : 1;
}
"""


def execute(case, target, prior, run_dir, cache, versions, git_sha, mode):
    case_dir = run_dir / f"{case['target']}_seed{case['seed']}"
    case_dir.mkdir()
    cmd = [sys.executable, str(ENTRY), "--out-dir", str(run_dir.parent),
           "--replay", str(case_dir / "result.json")]
    result = dict(case, git_sha=git_sha, tool_versions=versions, cache_hit=False, build_sec=0,
                  run_sec=0, cache_key=None, dependency_hash=None, status="BLOCKED", exit_code=1,
                  replay_cmd=subprocess.list2cmdline(cmd) if WINDOWS else shlex.join(cmd))
    with (case_dir / "transcript.log").open("wb") as log:
        try:
            dep_hash, runtime = dependencies(target, case["build_args"])
            key = digest([dep_hash, versions, target["top"], target["filelists"],
                          target["build_args"], case["build_args"], case["vcd"],
                          TRACE_MAIN if case["vcd"] else None])
            scene = Path(case["scene"]) if case["scene"] else None
            if scene and (target["top"] != "gpu_verify_tb" or scene.suffix.lower() != ".cmd"):
                raise ValueError("--scene 需要 gpu_verify_tb 的 v1 .cmd 命令流")
            scene_hash = hashlib.sha256(scene.read_bytes()).hexdigest() if scene else None
            identity = digest([case, target.get("run_args", []), target.get("run_timeout"), scene_hash])
            result.update(cache_key=key, dependency_hash=dep_hash, case_hash=identity)
            fresh_pass = (prior.get("status") == "PASS" or
                          (prior.get("status") == "SKIPPED" and prior.get("reused_pass") is True))
            if mode in {"resume", "rerun_failed"} and fresh_pass and all(
                prior.get(field) == result[field]
                for field in ("git_sha", "cache_key", "dependency_hash", "case_hash")
            ):
                result.update(status="SKIPPED", exit_code=0, reused_pass=True)
            else:
                binary, hit, build_sec, code = compile_target(target, case, key, dep_hash, cache, log)
                result.update(cache_hit=hit, build_sec=build_sec)
                if code:
                    result.update(status="FAIL", exit_code=code)
                else:
                    for resource in runtime:
                        dest = case_dir / resource.relative_to(ROOT)
                        dest.parent.mkdir(parents=True, exist_ok=True)
                        shutil.copyfile(resource, dest)
                        flat = case_dir / resource.name
                        if not flat.exists():
                            shutil.copyfile(resource, flat)
                    argv = [*target.get("run_args", []), *case["plusargs"], f"+SEED={case['seed']}"]
                    if target["top"] == "gpu_verify_tb":
                        (case_dir / "gpu").mkdir()
                        argv.append("+OUT_DIR=gpu")
                        result["gpu_result"] = "gpu/result.json"
                        if scene:
                            shutil.copyfile(scene, case_dir / "scene.cmd")
                            argv.append("+CMD_FILE=scene.cmd")
                    timeout = case["timeout"] or target.get("run_timeout", 120)
                    started = time.monotonic()
                    code = subprocess.call(
                        command(case_dir, "timeout", "--kill-after=2", str(timeout), linux_path(binary), *argv),
                        cwd=case_dir, stdout=log, stderr=log,
                    )
                    status = "PASS" if code == 0 else "TIMEOUT" if code == 124 else "FAIL"
                    result.update(status=status, exit_code=code, run_sec=time.monotonic() - started)
        except (OSError, ValueError, subprocess.SubprocessError) as exc:
            log.write(f"{exc}\n".encode())
            result["error"] = str(exc)
    write_json(case_dir / "result.json", result)
    return result


def select_cases(args, targets, parser):
    source = args.replay or args.resume or args.rerun_failed
    previous = {}
    if source:
        if source.is_dir():
            source = source / "manifest.json"
        data = json.loads(source.read_text(encoding="utf-8"))
        prior_cases = data["cases"] if "cases" in data else [data]
        for index, case in enumerate(prior_cases):
            if case["target"] not in targets or type(case["seed"]) is not int:
                parser.error("清单包含无效的目标或种子")
            if case["status"] == "NOT_RUN":
                recovered = source.parent / f"{case['target']}_seed{case['seed']}" / "result.json"
                if recovered.is_file():
                    prior_cases[index] = json.loads(recovered.read_text(encoding="utf-8"))
        previous = {(case["target"], case["seed"]): case for case in prior_cases}
    units = [name for name in targets if name.startswith("pico_gs_")]
    subsystems = [name for name in targets if name.startswith("gpu_subsystem_")]
    profiles = {
        "smoke": (["gpu_verify_smoke"], [1]),
        "unit": (units, [1]),
        "random": (["gpu_subsystem_frame_sync"], list(range(1, 5))),
        "stress": (["gpu_subsystem_frame_async"], list(range(1, 9))),
        "full": (["gpu_verify_smoke", *units, *subsystems], [1]),
    }
    names, seeds = profiles[args.profile]
    if args.targets:
        names = list(dict.fromkeys(args.targets.split(",")))
    if args.seed is not None:
        seeds = [args.seed]
    elif args.seeds:
        seeds = list(dict.fromkeys(map(int, args.seeds.split(","))))
    keys = list(previous) if source else [(name, seed) for name in names for seed in seeds]
    if source and args.targets:
        keys = [key for key in keys if key[0] in names]
    if source and (args.seed is not None or args.seeds):
        keys = [key for key in keys if key[1] in seeds]
    if set(names) - targets.keys() or any(name not in targets for name, _ in keys) or not keys:
        parser.error("目标无效或筛选后没有用例")
    cases = []
    for name, seed in keys:
        prior = previous.get((name, seed), {})
        scene = str(args.scene.resolve()) if args.scene else prior.get("scene")
        cases.append(dict(target=name, seed=seed, scene=scene, vcd=args.vcd or prior.get("vcd", False),
                          plusargs=args.plusargs or prior.get("plusargs", []),
                          timeout=args.timeout or prior.get("timeout"),
                          build_args=args.build_arg or prior.get("build_args", [])))
    return cases, previous


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", choices=["smoke", "unit", "random", "stress", "full"], default="smoke")
    parser.add_argument("--targets")
    seeds = parser.add_mutually_exclusive_group()
    seeds.add_argument("--seed", type=int)
    seeds.add_argument("--seeds", help="逗号分隔的种子")
    parser.add_argument("--timeout", type=float)
    parser.add_argument("--jobs", type=int, default=1)
    parser.add_argument("--vcd", action="store_true")
    replay = parser.add_mutually_exclusive_group()
    for option in ("replay", "rerun-failed", "resume"):
        replay.add_argument(f"--{option}", type=Path)
    parser.add_argument("--out-dir", type=Path, default=OUTPUT)
    parser.add_argument("--plusargs", action="append", help="每次传入一个仿真 plusarg，可重复")
    parser.add_argument("--scene", type=Path, help="gpu_verify_tb 使用的 v1 .cmd 命令流")
    parser.add_argument("--build-arg", action="append", help="单条额外 Verilator 编译参数，可重复")
    args = parser.parse_args()
    if args.jobs < 1 or (args.timeout is not None and not 0 < args.timeout < float("inf")):
        parser.error("--jobs 和 --timeout 必须为正数")
    targets = tomllib.loads((ROOT / "elantio.toml").read_text(encoding="utf-8-sig"))["targets"]
    try:
        cases, previous = select_cases(args, targets, parser)
        versions = {tool: tool_output(ROOT, tool, "--version") for tool in ("verilator", "g++")}
        git_sha = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as exc:
        parser.error(str(exc))
    out = args.out_dir.resolve()
    run_id = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S") + "-" + uuid4().hex[:10]
    run_dir = out / run_id
    run_dir.mkdir(parents=True)
    mode = "resume" if args.resume else "rerun_failed" if args.rerun_failed else "run"
    manifest = dict(run_id=run_id, profile=args.profile, git_sha=git_sha, tool_versions=versions,
                    cases=[dict(case, status="NOT_RUN") for case in cases])
    manifest_path = run_dir / "manifest.json"
    write_json(manifest_path, manifest)
    print(manifest_path, flush=True)
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        futures = [
            pool.submit(execute, case, targets[case["target"]], previous.get((case["target"], case["seed"]), {}),
                        run_dir, out / "build-cache", versions, git_sha, mode)
            for case in cases
        ]
        indices = {future: index for index, future in enumerate(futures)}
        for future in as_completed(futures):
            result = future.result()
            manifest["cases"][indices[future]] = result
            write_json(manifest_path, manifest)
            print(f"{result['target']} seed={result['seed']} {result['status']}", flush=True)
    return next((case["exit_code"] for case in manifest["cases"] if case["exit_code"]), 0)


if __name__ == "__main__":
    sys.exit(main())
