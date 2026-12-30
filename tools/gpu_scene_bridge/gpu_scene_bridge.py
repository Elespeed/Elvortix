"""将 OBJ 和逐帧姿态转换为 GPU 验证场景。"""

import argparse
from dataclasses import asdict, dataclass
from hashlib import sha256
import json
from math import cos, isfinite, radians, sin, tan
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
if __package__ in (None, ""):
    sys.path.insert(0, str(ROOT))

from sim.verification.ref_py.scene_to_cmd import CHECKER, SOLID, TEXTURED, scene_to_cmd

WIDTH, HEIGHT = 320, 240
ASSETS = Path(__file__).with_name("assets")
DEMOS = ("rotating_cube_6f", "camera_motion", "near_clip")
PALETTE = (0xe05d46ff, 0x48be87ff, 0x589de6ff, 0xf6c65bff, 0xae77deff, 0x53c9d7ff)


@dataclass(frozen=True)
class Pose:
    rot_deg: tuple = (0.0, 0.0, 0.0)
    translate: tuple = (0.0, 0.0, 0.0)
    camera_rot_deg: tuple = (0.0, 0.0, 0.0)
    camera_translate: tuple = (0.0, 0.0, 0.0)


def parse_obj(contents):
    """返回三角形列表，每项由三个 (位置, UV) 顶点组成。"""
    positions, uvs, triangles = [], [], []

    def index(token, values):
        i = int(token)
        if i == 0 or not -len(values) <= i <= len(values):
            raise ValueError(f"OBJ 索引越界: {i}")
        return values[i - 1 if i > 0 else i]

    for line_number, line in enumerate(contents.splitlines(), 1):
        fields = line.partition("#")[0].split()
        if not fields:
            continue
        kind, *args = fields
        try:
            if kind in ("v", "vt"):
                count = 3 if kind == "v" else 2
                values = tuple(map(float, args[:count]))
                if kind == "vt" and len(values) == 1:
                    values += (0.0,)
                if len(values) != count or not all(map(isfinite, values)):
                    raise ValueError("顶点坐标或 UV 无效")
                (positions if kind == "v" else uvs).append(values)
            elif kind == "f":
                if len(args) < 3:
                    raise ValueError("面至少需要三个顶点")
                corners = []
                for token in args:
                    parts = token.split("/")
                    if len(parts) > 3:
                        raise ValueError("面顶点格式无效")
                    position = index(parts[0], positions)
                    uv = index(parts[1], uvs) if len(parts) > 1 and parts[1] else None
                    corners.append((position, uv))
                triangles.extend((corners[0], a, b) for a, b in zip(corners[1:], corners[2:]))
        except ValueError as exc:
            raise ValueError(f"OBJ 第 {line_number} 行: {exc}") from exc
    if not triangles:
        raise ValueError("OBJ 缺少可用面")
    return triangles


def rotate(point, degrees, inverse=False):
    axes = ((1, 2), (2, 0), (0, 1))
    components = list(point)
    for (a, b), angle in (reversed(list(zip(axes, degrees))) if inverse else zip(axes, degrees)):
        theta = radians(-angle if inverse else angle)
        x, y = components[a], components[b]
        components[a] = x * cos(theta) - y * sin(theta)
        components[b] = x * sin(theta) + y * cos(theta)
    return components


def project(vertex, pose, near, far, focal):
    point, uv = vertex
    model = rotate(point, pose.rot_deg)
    relative = tuple(p + t - c for p, t, c in zip(model, pose.translate, pose.camera_translate))
    x, y, w = rotate(relative, pose.camera_rot_deg, inverse=True)
    z = near * (far - w) / (far - near)
    return (x * focal * HEIGHT / WIDTH, y * focal, z, w, *(uv or (0.0, 0.0)))


def clip_polygon(polygon):
    # 先裁近、远面，再在透视除法前裁四个侧面。
    planes = (
        lambda v: v[3] - v[2], lambda v: v[2],
        lambda v: v[3] + v[0], lambda v: v[3] - v[0],
        lambda v: v[3] + v[1], lambda v: v[3] - v[1],
    )
    for distance in planes:
        result = []
        if not polygon:
            break
        previous = polygon[-1]
        d0 = distance(previous)
        for current in polygon:
            d1 = distance(current)
            if (d0 < 0 < d1) or (d1 < 0 < d0):
                # 统一交点插值方向，使共享边反向遍历也得到相同结果。
                outside, inside, d_out, d_in = (
                    (previous, current, d0, d1) if d0 < 0 else (current, previous, d1, d0)
                )
                ratio = d_out / (d_out - d_in)
                result.append(tuple(a + ratio * (b - a) for a, b in zip(outside, inside)))
            if d1 >= 0:
                result.append(current)
            previous, d0 = current, d1
        polygon = result
    return polygon


def quantize(vertex, rgba):
    x, y, z, w, u, v = vertex
    if w <= 0:
        raise ValueError("裁剪后 W 必须为正")

    def clamp(value, high):
        return min(high, max(0, round(value)))

    q = round(32768 / w)
    s, t = round(4096 * u / w), round(4096 * v / w)
    if not 1 <= q <= 65535 or not all(-32768 <= st <= 32767 for st in (s, t)):
        raise ValueError("Q 或 ST 超出固定点编码范围，请调整近平面、远平面或 UV")
    return dict(x=clamp((1 + x / w) * WIDTH * 8, WIDTH * 16 - 1),
                y=clamp((1 - y / w) * HEIGHT * 8, HEIGHT * 16 - 1),
                z=clamp(z / w * 65535, 65535), q=q, s=s, t=t, rgba=rgba)


def draw_commands(mesh, pose, textured, near, far, focal):
    for index, triangle in enumerate(mesh):
        if textured and any(uv is None for _, uv in triangle):
            raise ValueError("checker 模式要求每个面顶点提供 vt")
        polygon = clip_polygon([project(v, pose, near, far, focal) for v in triangle])
        rgba = 0xffffffff if textured else PALETTE[index // 2 % len(PALETTE)]
        points = [quantize(v, rgba) for v in polygon]
        for part, (b, c) in enumerate(zip(points[1:], points[2:])):
            vertices = [points[0], b, c]
            (ax, ay), (bx, by), (cx, cy) = [(v["x"] >> 4, v["y"] >> 4) for v in vertices]
            if (bx - ax) * (cy - ay) != (by - ay) * (cx - ax):
                yield dict(op="draw_triangle", tag=f"tri_{index}_{part}", vertices=vertices)


def bake(sequence_id, samples, *, textured=False, near=1.0, far=16.0, fov_y=60.0):
    """samples 按帧提供 (mesh, Pose)，返回 (scene, manifest 帧条目)。"""
    if not (0.5 < near < far < 65536 and 0 < fov_y < 180):
        raise ValueError("要求 0.5 < near < far < 65536 且 0 < fov_y < 180")
    focal = 1 / tan(radians(fov_y) / 2)
    scene = dict(schema_version=1, scene_id=sequence_id, seed=1,
                 description="GPU scene bridge baked geometry", clock_mode="sync",
                 clock_cfg=dict(core_half_ns=10.0, pixel_half_ns=20.0, phase_ns=0.0),
                 backpressure=dict(mode="none", aw_delay=0, w_delay=0, b_stall=0, r_stall=0),
                 textures=[dict(kind="checker", phase=0)] if textured else [], frames=[])
    frames = []
    for frame_id, (mesh, pose) in enumerate(samples, 1):
        draws = list(draw_commands(mesh, pose, textured, near, far, focal))
        commands = [dict(op="set_render_mode", value=0x601d),
                    dict(op="set_combiner", value=TEXTURED if textured else SOLID)]
        if textured:
            commands.append(dict(op="set_texture", value=CHECKER))
        commands.extend(draws)
        commands.extend([dict(op="flush"), dict(op="present")])
        check_video = frame_id == 1
        scene["frames"].append(dict(frame_id=frame_id, check_video=check_video, commands=commands,
                                    clear=dict(color_en=True, z_en=True, rgb565=0x10a2)))
        frames.append(dict(frame_id=frame_id, pose=asdict(pose), triangle_count=len(draws),
                           check_video=check_video,
                           notes="scanout verification" if check_video else ""))
    if not frames:
        raise ValueError("至少需要一帧")
    return scene, frames


def json_bytes(value):
    return (json.dumps(value, indent=2, ensure_ascii=False, allow_nan=False) + "\n").encode("utf-8")


def write_sequence(output, sequence_id, source_asset, samples, **options):
    if not sequence_id or not sequence_id.isascii() or not sequence_id.replace("_", "").isalnum():
        raise ValueError("sequence_id 仅允许 ASCII 字母、数字和下划线")
    scene, frames = bake(sequence_id, samples, **options)
    payload = json_bytes(scene)
    commands = scene_to_cmd(scene).encode("ascii")
    scene_file = f"{sequence_id}_scene.json"
    manifest = dict(schema_version=1, sequence_id=sequence_id, scene_file=scene_file,
                    scene_sha256=sha256(payload).hexdigest(), source_asset=source_asset,
                    frame_count=len(frames), resolution=[WIDTH, HEIGHT],
                    scanout_resolution=[WIDTH * 2, HEIGHT * 2], frames=frames)
    output.mkdir(parents=True, exist_ok=True)
    (output / scene_file).write_bytes(payload)
    (output / f"{sequence_id}.cmd").write_bytes(commands)
    path = output / "frame_manifest.json"
    path.write_bytes(json_bytes(manifest))
    return path


def demo_samples(name):
    asset = "clip.obj" if name == "near_clip" else "cube.obj"
    mesh = parse_obj((ASSETS / asset).read_text(encoding="utf-8"))
    if name == "rotating_cube_6f":
        poses = [Pose((float(i * 9), float(i * 17), float(i * 4)), ((i - 2) * 0.12, 0.0, 3.0))
                 for i in range(6)]
    elif name == "camera_motion":
        poses = [Pose(translate=(0.0, 0.0, 3.0), camera_rot_deg=(0.0, float(i * 3), 0.0),
                      camera_translate=(i * 0.14, 0.0, 0.0)) for i in range(3)]
    else:
        poses = [Pose()]
    return f"assets/{asset}", [(mesh, pose) for pose in poses]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--demo", choices=DEMOS)
    source.add_argument("--obj", type=Path, action="append", help="可重复，按出现顺序逐帧烘焙")
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--sequence-id")
    parser.add_argument("--translate", nargs=3, type=float, default=(0.0, 0.0, 3.0))
    parser.add_argument("--checker", action="store_true")
    args = parser.parse_args()
    try:
        if args.demo:
            source_asset, samples = demo_samples(args.demo)
        else:
            source_asset = args.obj[0].name if len(args.obj) == 1 else "OBJ frame sequence"
            pose = Pose(translate=tuple(args.translate))
            samples = [(parse_obj(path.read_text(encoding="utf-8-sig")), pose) for path in args.obj]
        path = write_sequence(args.output, args.sequence_id or args.demo or "obj_scene",
                              source_asset, samples, textured=args.checker)
    except (ValueError, OSError) as exc:
        parser.error(str(exc))
    print(path)


if __name__ == "__main__":
    main()
