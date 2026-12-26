"""逐帧核对硬件导出与独立参考结果。"""

import argparse
from dataclasses import replace
import json
from pathlib import Path
import struct
from zlib import crc32

from . import exact_model

PLANES = {"rgb565": (320, 240, 2), "z16": (320, 240, 2), "rgb332": (640, 480, 1)}
CLASSES = ("quantization_error", "semantic_undefined_or_pd", "implementation_bug")


def _error(errors, code, frame_id, **details):
    errors.append(dict(code=code, frame_id=frame_id, **details))


def _read_result(directory, source, errors):
    path = directory / "result.json"
    try:
        result = json.loads(path.read_text(encoding="utf-8"))
        if not isinstance(result, dict) or not isinstance(result.get("frames"), list):
            raise ValueError("expected a frames array")
    except (OSError, ValueError) as exc:
        _error(errors, "invalid_result", None, source=source, path=str(path), message=str(exc))
        return {}

    frames = {}
    for frame in result["frames"]:
        frame_id = frame.get("frame_id") if isinstance(frame, dict) else None
        if type(frame_id) is not int:
            _error(errors, "invalid_frame_id", frame_id, source=source)
        elif frame_id in frames:
            _error(errors, "duplicate_frame_id", frame_id, source=source)
        else:
            frames[frame_id] = frame
        if source == "rtl" and isinstance(frame, dict):
            timing = frame.get("video_timing_diff_count")
            if type(timing) is not int or timing != 0:
                _error(errors, "video_timing_diff_count", frame_id, source=source, got=timing)
    return frames


def _read_plane(path, source, frame_id, plane, size, errors):
    try:
        with path.open("rb") as stream:
            data = stream.read(size + 1)
    except FileNotFoundError:
        _error(errors, "missing_plane", frame_id, source=source, plane=plane.upper(), path=str(path))
        return None
    except OSError as exc:
        _error(errors, "unreadable_plane", frame_id, source=source, plane=plane.upper(),
               path=str(path), message=str(exc))
        return None
    if len(data) != size:
        _error(errors, "invalid_plane_size", frame_id, source=source, plane=plane.upper(),
               path=str(path), expected_bytes=size, observed_bytes_at_least=len(data))
        return None
    return data


def _compare_plane(frame_id, plane, actual, reference, sources):
    width, _, stride = PLANES[plane]
    diff_count, first_diff = 0, None
    if actual != reference:
        fmt = "<H" if stride == 2 else "<B"
        for index, ((got,), (expected,)) in enumerate(
            zip(struct.iter_unpack(fmt, actual), struct.iter_unpack(fmt, reference))
        ):
            if got != expected:
                diff_count += 1
                if first_diff is None:
                    first_diff = dict(frame_id=frame_id, plane=plane.upper(), x=index % width,
                                      y=index // width, got=got, expected=expected)
    return dict(comparison_pair="rtl_vs_cpp", sources=sources, diff_count=diff_count,
                first_diff=first_diff, crc32={"actual": f"0x{crc32(actual):08x}",
                                             "reference": f"0x{crc32(reference):08x}"})


def _diagnose(expected, subpixel, rtl_data, page, frame_id):
    video = rtl_data.get("rgb332", b"")
    # 覆盖掩码仅供分类器定位边缘，硬件导出没有覆盖平面。
    actual = exact_model.Frame(frame_id, page, expected.coverage,
                               struct.unpack("<76800H", rtl_data["z16"]),
                               struct.unpack("<76800H", rtl_data["rgb565"]), video)
    if not video:
        expected = replace(expected, rgb332=b"")
        subpixel = replace(subpixel, rgb332=b"")
    diffs = exact_model.compare_against_fixed_point(expected, actual, subpixel=subpixel)
    counts = dict.fromkeys(CLASSES, 0)
    for diff in diffs:
        counts[diff["classification"]] += 1
    return dict(comparison_pair="rtl_vs_py_exact", status="PASS" if not counts["implementation_bug"]
                else "FAIL", counts=counts, total_diffs=len(diffs), sample_diffs=diffs[:5])


def compare_case_frames(scene: dict, rtl_dir: Path, cpp_dir: Path, *, run_py_exact: bool = True) -> dict:
    """依照场景顺序报告二进制差异及独立的精确模型诊断。"""
    errors, frames = [], []
    dirs = {"rtl": rtl_dir, "cpp": cpp_dir}
    metadata = {source: _read_result(directory, source, errors) for source, directory in dirs.items()}
    py_status, models = "SKIPPED", None
    if run_py_exact:
        try:
            # 同一场景帧可先检查后提交，按最后一次采样对齐导出。
            models = [
                {frame.frame_id: frame for frame in exact_model.render_scene(scene, boundary_mode=mode)}
                for mode in (exact_model.RTL, exact_model.Q12)
            ]
            py_status = "PASS"
        except Exception as exc:
            py_status = "ERROR"
            _error(errors, "py_exact_error", None, message=f"{type(exc).__name__}: {exc}")

    back_page = 1
    for declared in scene["frames"]:
        frame_id = exact_model.number(declared["frame_id"])
        expected_page = back_page
        for command in declared["commands"]:
            if command["op"] in ("check_surface", "present"):
                expected_page = back_page
                if command["op"] == "present":
                    back_page ^= 1

        planes = list(PLANES) if declared["check_video"] else ["rgb565", "z16"]
        frame = dict(frame_id=frame_id, expected_page=expected_page, rtl_vs_cpp={},
                     rtl_vs_py_exact=None)
        frames.append(frame)
        pages, binaries = {}, {}
        for source, directory in dirs.items():
            record = metadata[source].get(frame_id)
            if record is None:
                _error(errors, "missing_frame", frame_id, source=source)
            else:
                page = record.get("page")
                pages[source] = page
                if type(page) is not int or page != expected_page:
                    _error(errors, "wrong_page", frame_id, source=source, got=page,
                           expected=expected_page)
            binaries[source] = {}
            for plane in planes:
                width, height, stride = PLANES[plane]
                path = directory / f"frame_{frame_id}_{plane}.bin"
                data = _read_plane(path, source, frame_id, plane, width * height * stride, errors)
                if data is not None:
                    binaries[source][plane] = (path, data)

        for plane in planes:
            if plane not in binaries["rtl"] or plane not in binaries["cpp"]:
                continue
            rtl_path, actual = binaries["rtl"][plane]
            cpp_path, reference = binaries["cpp"][plane]
            cmp = _compare_plane(frame_id, plane, actual, reference,
                                 {"actual": str(rtl_path), "reference": str(cpp_path)})
            frame["rtl_vs_cpp"][plane] = cmp
            if cmp["diff_count"]:
                _error(errors, "pixel_mismatch", frame_id, **{
                    key: value for key, value in cmp["first_diff"].items() if key != "frame_id"
                })

        if models is not None:
            try:
                expected, subpixel = (model[frame_id] for model in models)
                if "rtl" in pages and len(binaries["rtl"]) == len(planes):
                    rtl_data = {plane: data for plane, (_, data) in binaries["rtl"].items()}
                    diagnosis = _diagnose(expected, subpixel, rtl_data, pages["rtl"], frame_id)
                    frame["rtl_vs_py_exact"] = diagnosis
                    if diagnosis["counts"]["implementation_bug"]:
                        _error(errors, "py_exact_implementation_bug", frame_id,
                               diff_count=diagnosis["counts"]["implementation_bug"])
            except Exception as exc:
                py_status = "ERROR"
                _error(errors, "py_exact_error", frame_id, message=f"{type(exc).__name__}: {exc}")

    status = "FAIL" if errors else "PASS"
    return dict(status=status, overall_status=status, py_exact_status=py_status,
                frames=frames, errors=errors)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for argument in ("scene", "rtl-dir", "cpp-dir", "out"):
        parser.add_argument(f"--{argument}", required=True, type=Path)
    args = parser.parse_args()
    scene = json.loads(args.scene.read_text(encoding="utf-8"))
    result = compare_case_frames(scene, args.rtl_dir, args.cpp_dir)
    args.out.write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return int(result["status"] == "FAIL")


if __name__ == "__main__":
    raise SystemExit(main())
