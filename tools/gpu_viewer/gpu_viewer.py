"""GPU 软件参考预览和 RTL 离线回放。"""
import argparse
import base64
import hashlib
import json
import math
import re
import struct
import sys
import time
import zlib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from sim.verification.ref_py import exact_model
from sim.verification.ref_py.scene_to_cmd import scene_to_cmd

PLANES = {"rgb565": (320, 240, 2), "z16": (320, 240, 2), "rgb332": (640, 480, 1)}
LABELS = {"software_reference": "软件参考预览", "rtl_simulation": "真实 RTL 输出"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def read_json(path):
    value = json.loads(path.read_bytes())
    require(isinstance(value, dict), f"{path.name} 必须是 JSON 对象")
    return value


def check_ids(frames, count, source):
    require(isinstance(frames, list) and all(isinstance(f, dict) for f in frames),
            f"{source} 缺少有效 frames 数组")
    ids = [f.get("frame_id") for f in frames]
    require(all(type(i) is int for i in ids), f"{source} frame_id 类型错误")
    require(len(set(ids)) == len(ids), f"{source} 重复 frame_id")
    require(ids == list(range(1, count + 1)), f"{source} 缺帧或帧序号不连续: {ids}")


def load_inputs(path):
    manifest = read_json(path)
    scene_name = manifest["scene_file"]
    require(Path(scene_name).name == scene_name, "scene_file 必须是同目录文件名")
    raw = (path.parent / scene_name).read_bytes()
    require(hashlib.sha256(raw).hexdigest() == manifest["scene_sha256"], "场景 SHA256 不匹配")
    scene = json.loads(raw)
    count = manifest["frame_count"]
    require(type(count) is int and count > 0, "无效 frame_count")
    require(manifest["schema_version"] == scene["schema_version"] == 1, "要求 schema_version 1")
    require(manifest["resolution"] == [320, 240] and manifest["scanout_resolution"] == [640, 480],
            "帧清单分辨率不匹配")
    require(manifest["sequence_id"] == scene["scene_id"], "场景序列 ID 不匹配")
    check_ids(manifest["frames"], count, "清单")
    check_ids(scene["frames"], count, "场景")
    for record, frame in zip(manifest["frames"], scene["frames"]):
        require(type(record["check_video"]) is bool and record["check_video"] is frame["check_video"],
                f"帧 {frame['frame_id']} check_video 不匹配")
    return manifest, scene


def preview(scene):
    started = time.perf_counter()
    frames = exact_model.render_scene(scene)
    elapsed = time.perf_counter() - started
    output = []
    for frame, declared in zip(frames, scene["frames"]):
        planes = {"rgb565": struct.pack("<76800H", *frame.rgb565),
                  "z16": struct.pack("<76800H", *frame.z16)}
        if declared["check_video"]:
            planes["rgb332"] = frame.rgb332
        output.append((dict(frame_id=frame.frame_id, page=frame.page), planes))
    return output, dict(software_render_seconds=elapsed, software_fps=len(frames) / elapsed)


def rtl(path, manifest, scene, expected_sha=None):
    result = read_json(path)
    require(result.get("status") == "PASS", f"result.json 状态 {result.get('status')}，要求 PASS")
    runner = None
    if "gpu_result" in result:
        runner = result
        require(runner["gpu_result"] == "gpu/result.json", "未知 runner GPU 结果路径")
        require((path.parent / "scene.cmd").read_bytes() == scene_to_cmd(scene).encode("utf-8"),
                "runner 保存的 scene.cmd 与清单场景不匹配")
        path = path.parent / runner["gpu_result"]
        result = read_json(path)
        require(result.get("status") == "PASS", f"GPU result.json 状态 {result.get('status')}，要求 PASS")
    else:
        require(result.get("scene_sha256") == manifest["scene_sha256"],
                "独立 GPU 结果需明确记录匹配的 scene_sha256，请优先传入 runner 外层结果")
    require(result.get("producer") == "sv" and result.get("schema_version") == 1, "要求 SV v1 结果")
    sha = runner.get("git_sha") if runner else result.get("git_sha")
    require(isinstance(sha, str) and re.fullmatch(r"[0-9a-f]{40}", sha) and int(sha, 16),
            "无效来源 Git SHA")
    require(result.get("git_sha") in (sha, "0" * 40) if runner else result.get("git_sha") == sha,
            "GPU 与 runner 来源 Git SHA 不匹配")
    require(expected_sha is None or sha == expected_sha, "来源 Git SHA 与预期不匹配")
    check_ids(result.get("frames"), manifest["frame_count"], "RTL")
    output = []
    expected_files = set()
    page = 1
    for record, declared in zip(result["frames"], scene["frames"]):
        frame_id = record["frame_id"]
        sampled_page = page
        for command in declared["commands"]:
            if command["op"] in ("check_surface", "present"):
                sampled_page = page
                if command["op"] == "present":
                    page ^= 1
        require(type(record.get("page")) is int and record["page"] == sampled_page,
                f"帧 {frame_id} 页号错误，预期 {sampled_page}")
        cycles = record.get("render_cycles")
        require(type(cycles) is int and cycles >= 0, f"帧 {frame_id} render_cycles 无效")
        planes = {}
        for plane, (width, height, stride) in PLANES.items():
            crc = record.get(f"{plane}_crc32")
            if plane == "rgb332" and not declared["check_video"]:
                require(crc is None, f"帧 {frame_id} 有未声明 RGB332")
                continue
            filename = f"frame_{frame_id}_{plane}.bin"
            expected_files.add(filename)
            binary = path.parent / filename
            require(binary.is_file(), f"缺帧文件 {filename}")
            data = binary.read_bytes()
            require(len(data) == width * height * stride, f"{filename} 字节数错误: {len(data)}")
            require(isinstance(crc, str) and re.fullmatch(r"0x[0-9a-fA-F]{8}", crc)
                    and int(crc, 16) == zlib.crc32(data), f"{filename} CRC32 不匹配")
            planes[plane] = data
        output.append((dict(frame_id=frame_id, page=sampled_page, render_cycles=cycles), planes))
    require({p.name for p in path.parent.glob("frame_*.bin")} == expected_files, "发现额外帧文件")
    wall = runner.get("run_sec") if runner else result.get("run_sec")
    require(wall is None or (type(wall) in (float, int) and math.isfinite(wall) and wall >= 0),
            "宿主墙钟时间无效")
    return output, dict(git_sha=sha, render_cycles=sum(f["render_cycles"] for f, _ in output),
                        host_wall_seconds=wall)


def pixels(plane, data):
    colors = bytearray()
    if plane == "rgb332":
        for value in data:
            colors.extend(((value >> 5) * 255 // 7, ((value >> 2) & 7) * 255 // 7,
                           (value & 3) * 85))
    else:
        for value, in struct.iter_unpack("<H", data):
            if plane == "z16":
                colors.extend((value >> 8,) * 3)
            else:
                r, g, b = exact_model.channels(value)
                colors.extend((r * 255 // 31, g * 255 // 63, b * 255 // 31))
    return bytes(colors)


def png(width, height, rgb):
    def chunk(name, data):
        return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))

    stride = width * 3
    rows = b"".join(b"\0" + rgb[start:start + stride] for start in range(0, len(rgb), stride))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def export(folder, kind, frames, metrics, manifest, fps):
    started = time.perf_counter()
    target = folder / kind
    target.mkdir(exist_ok=True)
    records = []
    for info, planes in frames:
        images = {}
        checksums = {}
        for plane, data in planes.items():
            width, height, _ = PLANES[plane]
            rgb = pixels(plane, data)
            encoded = png(width, height, rgb)
            name = target / f"frame_{info['frame_id']}_{plane}"
            name.with_suffix(".png").write_bytes(encoded)
            name.with_suffix(".ppm").write_bytes(f"P6\n{width} {height}\n255\n".encode() + rgb)
            images[plane] = "data:image/png;base64," + base64.b64encode(encoded).decode("ascii")
            checksums[plane] = f"0x{zlib.crc32(data):08x}"
        records.append(dict(info, crc32=checksums, images=images))
    return dict(source_kind=kind, status="PASS", scene_sha256=manifest["scene_sha256"],
                frames=records, metrics=dict(metrics, offline_playback_fps=fps,
                                            export_seconds=time.perf_counter() - started))


def write_view(folder, sources, fps, error=None):
    report = dict(status="FAIL" if error else "PASS", error=error, sources=[
        dict(source, frames=[{key: value for key, value in frame.items() if key != "images"}
                             for frame in source["frames"]]) for source in sources])
    (folder / "viewer_report.json").write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    template = Path(__file__).with_name("viewer_template.html").read_text(encoding="utf-8")
    data = json.dumps(dict(sources=sources, labels=LABELS, fps=fps, error=error),
                      ensure_ascii=False).replace("<", "\\u003c")
    (folder / "viewer.html").write_text(template.replace("__DATA__", data), encoding="utf-8")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=("preview", "rtl", "compare"), required=True)
    parser.add_argument("--manifest", type=Path, required=True)
    parser.add_argument("--result", type=Path)
    parser.add_argument("--expected-git-sha")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--fps", type=float, default=6)
    args = parser.parse_args(argv)
    if not math.isfinite(args.fps) or not 0 < args.fps <= 120:
        parser.error("--fps 必须大于 0 且不超过 120")
    if args.mode != "preview" and args.result is None:
        parser.error("rtl/compare 必须指定 --result")
    try:
        args.output.mkdir(parents=True, exist_ok=True)
        manifest, scene = load_inputs(args.manifest)
        datasets = {}
        if args.mode != "preview":
            datasets["rtl_simulation"] = rtl(args.result, manifest, scene, args.expected_git_sha)
        if args.mode != "rtl":
            datasets["software_reference"] = preview(scene)
        sources = [export(args.output, kind, frames, metrics, manifest, args.fps)
                   for kind, (frames, metrics) in datasets.items()]
        write_view(args.output, sources, args.fps)
    except (OSError, ValueError, TypeError, KeyError, AttributeError) as exc:
        message = str(exc)
        kind = "software_reference" if args.mode == "preview" else "rtl_simulation"
        try:
            write_view(args.output, [dict(source_kind=kind, status="FAIL", frames=[])],
                       args.fps, message)
        except OSError as write_error:
            print(f"无法写入失败报告: {write_error}", file=sys.stderr)
        print(f"FAIL: {message}", file=sys.stderr)
        return 1
    print(args.output / "viewer.html")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
