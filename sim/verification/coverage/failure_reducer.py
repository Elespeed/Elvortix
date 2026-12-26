import argparse
from copy import deepcopy
import json
from pathlib import Path
import shlex
import subprocess
import sys
from tempfile import TemporaryDirectory

try:
    from .coverage_model import load_json, write_json
    from .ppm_diff import write_diff
except ImportError:
    from coverage_model import load_json, write_json
    from ppm_diff import write_diff


SIGNATURE_FIELDS = ("plane", "x", "y", "got", "expected", "error_kind")


def failure(result, default_kind=None):
    if result.get("status") != "FAIL":
        return None
    explicit_signature = result.get("failure_signature")
    difference = explicit_signature or result.get("first_diff")
    if difference is None:
        difference = next((dict(frame["first_diff"], frame_id=frame["frame_id"])
                           for frame in result.get("frames", []) if frame.get("first_diff")), None)
    if difference is None:
        return None
    difference = dict(difference)
    difference.setdefault("error_kind", result.get("error_kind") or (None if explicit_signature else default_kind))
    if difference["error_kind"] is None or any(field not in difference for field in SIGNATURE_FIELDS):
        return None
    frame_id = difference.get("frame_id", result.get("frame_id"))
    if frame_id is None and len(result.get("frames", [])) == 1:
        frame_id = result["frames"][0]["frame_id"]
    return frame_id, {field: difference[field] for field in SIGNATURE_FIELDS}


def command_for(template, path):
    return [arg.replace("{scene}", str(path.resolve())) for arg in template]


class Oracle:
    def __init__(self, argv, directory, timeout):
        self.argv = argv
        self.directory = directory
        self.timeout = timeout
        self.calls = 0
        self.invalid = 0

    def run(self, path):
        self.calls += 1
        try:
            run = subprocess.run(command_for(self.argv, path), capture_output=True, encoding="utf-8",
                                 errors="replace", timeout=self.timeout, check=False)
            result = json.loads(run.stdout)
        except (subprocess.TimeoutExpired, json.JSONDecodeError):
            self.invalid += 1
            return None
        if not isinstance(result, dict):
            self.invalid += 1
            return None
        return result

    def matches(self, candidate, target):
        # 每次执行使用独立目录，防止陈旧差分文件影响重放。
        with TemporaryDirectory(dir=self.directory) as attempt:
            path = Path(attempt) / "scene_v1.json"
            write_json(path, candidate)
            result = self.run(path)
            return result is not None and signature_key(result) == target


def signature_key(result):
    match = failure(result, default_kind="pixel_mismatch")
    return json.dumps(match, sort_keys=True) if match else None


def ddmin(scene, items, remove, accepts):
    original = scene
    removed = set()
    granularity = 2
    while items:
        size = (len(items) + granularity - 1) // granularity
        for start in range(0, len(items), size):
            subset = set(items[start:start + size])
            candidate = deepcopy(original)
            remove(candidate, removed | subset)
            if accepts(candidate):
                scene = candidate
                removed.update(subset)
                items = [item for item in items if item not in subset]
                granularity = max(2, granularity - 1)
                break
        else:
            if granularity >= len(items):
                break
            granularity = min(len(items), granularity * 2)
    return scene


def remove_frames(scene, frame_ids):
    scene["frames"] = [frame for frame in scene["frames"] if frame["frame_id"] not in frame_ids]


def remove_commands(scene, positions):
    for frame_index, command_index in sorted(positions, reverse=True):
        del scene["frames"][frame_index]["commands"][command_index]


def simplify(scene, accepts):
    if scene.get("textures"):
        candidate = deepcopy(scene)
        candidate["textures"] = []
        if accepts(candidate):
            scene = candidate
    for frame_index, frame in enumerate(scene["frames"]):
        if frame.get("check_video"):
            candidate = deepcopy(scene)
            candidate["frames"][frame_index]["check_video"] = False
            if accepts(candidate):
                scene = candidate
        for command_index, command in enumerate(frame["commands"]):
            if command["op"] != "draw_triangle":
                continue
            for vertex_index in range(len(command["vertices"])):
                for field in ("x", "y", "s", "t"):
                    vertex = scene["frames"][frame_index]["commands"][command_index]["vertices"][vertex_index]
                    value = int(vertex[field], 0) if isinstance(vertex[field], str) else vertex[field]
                    choices = dict.fromkeys((0, value // 2, value & ~15) if field in {"x", "y"}
                                            else (0, int(value / 2)))
                    for simpler in choices:
                        if abs(simpler) >= abs(value):
                            continue
                        candidate = deepcopy(scene)
                        candidate["frames"][frame_index]["commands"][command_index]["vertices"][vertex_index][field] = simpler
                        if accepts(candidate):
                            scene = candidate
                            break
    return scene


def counts(scene):
    return {"frames": len(scene["frames"]), "commands": sum(len(frame["commands"]) for frame in scene["frames"])}


def reduce_failure(scene_path, directory, oracle_cmd, timeout):
    argv = shlex.split(oracle_cmd)
    if not any("{scene}" in arg for arg in argv) or not timeout > 0:
        raise ValueError("oracle 命令必须包含 {scene}，且超时必须为正数")
    scene = load_json(scene_path)
    original_bytes = Path(scene_path).read_bytes()
    directory.mkdir(parents=True, exist_ok=True)
    original = directory / "scene_v1.json"
    original.write_bytes(original_bytes)
    oracle = Oracle(argv, directory, timeout)
    baseline = oracle.run(original)
    if baseline is None or not (target := signature_key(baseline)):
        raise ValueError("原始场景未产生可识别的 FAIL 签名")
    failing_frame, signature = failure(baseline, default_kind="pixel_mismatch")
    frame_ids = [frame["frame_id"] for frame in scene["frames"]]
    if failing_frame not in frame_ids:
        raise ValueError("oracle 必须提供场景中的失败 frame_id")

    revision = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, text=True, check=True)
    git_version = subprocess.run(["git", "--version"], capture_output=True, text=True, check=True)
    replay = {"argv": command_for(argv, original), "cwd": str(Path.cwd()), "timeout_sec": timeout}
    write_json(directory / "failure_bundle.json", {
        "original_scene": original.name,
        "backpressure": scene["backpressure"],
        "clock_mode": scene["clock_mode"],
        "clock_cfg": scene["clock_cfg"],
        "tool_versions": {"reducer_python": sys.version, "git": git_version.stdout.strip(),
                          "oracle": baseline.get("tool_versions")},
        "git_sha": baseline.get("git_sha") or revision.stdout.strip(),
        "reducer_git_sha": revision.stdout.strip(),
        "replay": replay,
        "frame_id": failing_frame,
        "failure_signature": signature,
    })
    write_json(directory / "original_result.json", baseline)

    def accepts(candidate):
        return oracle.matches(candidate, target)

    reduced = ddmin(scene, [frame_id for frame_id in frame_ids if frame_id != failing_frame],
                    remove_frames, accepts)
    positions = [(i, j) for i, frame in enumerate(reduced["frames"]) for j in range(len(frame["commands"]))]
    reduced = ddmin(reduced, positions, remove_commands, accepts)
    reduced = simplify(reduced, accepts)
    with TemporaryDirectory(dir=directory) as attempt:
        attempt_dir = Path(attempt)
        path = attempt_dir / "scene_v1.json"
        write_json(path, reduced)
        final = oracle.run(path)
        if final is None or signature_key(final) != target:
            raise ValueError("缩减结果复验时未复现相同签名")
        image = f"diff_frame_{failing_frame}.ppm"
        layout = write_diff(directory / image, signature, attempt_dir, final.get("diff_artifacts"))
    write_json(directory / "reduced_scene.json", reduced)
    report = {"original": counts(scene), "reduced": counts(reduced), "oracle_calls": oracle.calls,
              "invalid_oracle_results": oracle.invalid, "frame_id": failing_frame, "failure_signature": signature,
              "diff_image": {"file": image, **layout}}
    write_json(directory / "reduction_report.json", report)
    return report


def main():
    parser = argparse.ArgumentParser(description="重放和缩减 GPU 场景失败")
    parser.add_argument("scene", type=Path)
    parser.add_argument("--out-dir", required=True, type=Path)
    parser.add_argument("--oracle-cmd", required=True)
    parser.add_argument("--oracle-timeout-sec", type=float, default=60.0)
    args = parser.parse_args()
    reduce_failure(args.scene, args.out_dir, args.oracle_cmd, args.oracle_timeout_sec)


if __name__ == "__main__":
    main()
