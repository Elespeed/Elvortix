"""独立的有理数光栅化参考模型。"""

from dataclasses import dataclass
from fractions import Fraction
from struct import pack
from zlib import crc32

from .scene_to_cmd import (
    ADD_DEST, CHECKER, SOLID, TEXTURED, checker_phase, clear_fields, number,
    scene_to_cmd, vertex_fields,
)

WIDTH, HEIGHT = 320, 240
PIXELS = WIDTH * HEIGHT
RTL = "rtl_truncated_inclusive"
Q12 = "q12_4_exact"
DITHER_EN = 1 << 10
TEXTURE_WRAP_MASK = 0xf << 16
CHECKER_SIZE = 16
BAYER = (0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5)
PALETTE = ((128, 0, 0), (0, 128, 0), (0, 0, 128), (128, 128, 128))


@dataclass
class Frame:
    frame_id: int
    page: int
    coverage: bytes
    exact_z: tuple
    rgb565: tuple
    rgb332: bytes

    @property
    def z16(self):
        return tuple(int(z) for z in self.exact_z)

    def crcs(self):
        return {
            name: f"0x{crc32(data):08x}" for name, data in (
                ("rgb565", pack(f"<{PIXELS}H", *self.rgb565)),
                ("z16", pack(f"<{PIXELS}H", *self.z16)),
                ("rgb332", self.rgb332),
            )
        }


def edge(a, b, x, y):
    return (b[0] - a[0]) * (y - a[1]) - (b[1] - a[1]) * (x - a[0])


def channels(rgb):
    return rgb >> 11, (rgb >> 5) & 63, rgb & 31


def promote(rgb):
    r, g, b = channels(rgb)
    return ((r << 2) + (r >> 3) + (r >> 4),
            (g << 1) + 2 * (g >> 5),
            (b << 2) + (b >> 3) + (b >> 4))


def scanout(rgb):
    rows = []
    for start in range(0, PIXELS, WIDTH):
        row = bytearray()
        for value in rgb[start:start + WIDTH]:
            r, g, b = channels(value)
            sample = (r >> 2) << 5 | (g >> 3) << 2 | (b >> 3)
            row.extend((sample, sample))
        rows.extend((row, row))
    return b"".join(rows)


def wrap_texel(coord, mode):
    if mode == 1:
        # 对应有符号 Q4.12 输入，表观纹素坐标保留八位。
        coord = (coord + 8 * CHECKER_SIZE) % (16 * CHECKER_SIZE) - 8 * CHECKER_SIZE
        return min(CHECKER_SIZE - 1, max(0, coord))
    if mode == 2:
        period = 2 * CHECKER_SIZE
        coord %= period
        return min(coord, period - 1 - coord)
    return coord % CHECKER_SIZE


def shade(vertices, weights, combiner, phase, dest, mode, x, y, wraps=(0, 0)):
    def interpolate(field):
        return sum(w * v[field] for w, v in zip(weights, vertices))

    color = [sum(w * Fraction((v[6] >> shift & 255) * 128, 255)
                 for w, v in zip(weights, vertices)) for shift in (24, 16, 8)]
    if combiner == TEXTURED:
        q = interpolate(3)
        if not q:
            raise ValueError("perspective texture requires positive interpolated Q")
        u, v = (wrap_texel(128 * interpolate(field) // q, wrap)
                for field, wrap in zip((4, 5), wraps))
        index = ((u >> 1) ^ (v >> 1) ^ phase) & 1
        # PD-05：纹理象限按 {v[0], u[0]} 编码，与 RTL/C++ 正向语义一致。
        texel = PALETTE[((v & 1) * 2 + (u & 1) + index) & 3]
        color = [a * b / 128 for a, b in zip(color, texel)]
    elif combiner == ADD_DEST:
        color = [a + b for a, b in zip(color, promote(dest))]
    if mode & (DITHER_EN | 32):
        offset = BAYER[(y % 4) * 4 + x % 4]
        color = [c + offset // divisor for c, divisor in zip(color, (4, 8, 4))]
    if mode & DITHER_EN:
        # 将色道截断到 Q4.7，再转换为四舍五入的 UNORM8 并截取高位。
        r, g, b = (((int(min(128, max(0, c))) * 255 + 64) >> 7) >> shift
                   for c, shift in zip(color, (3, 2, 3)))
    else:
        r, g, b = (int(min(128, max(0, c)) * limit / 128)
                   for c, limit in zip(color, (31, 63, 31)))
    return r << 11 | g << 5 | b


def rasterize(vertices, scale, exclusive_edges):
    points = [(v[0] if scale == 16 else v[0] >> 4,
               v[1] if scale == 16 else v[1] >> 4) for v in vertices]
    a, b, c = points
    area = edge(a, b, *c)
    if not area:
        return
    edges = ((b, c), (c, a), (a, b))
    open_edges = []
    for start, end in edges:
        dx, dy = end[0] - start[0], end[1] - start[1]
        open_edges.append((start, end) in exclusive_edges and
                          (dy * area > 0 or (dy == 0 and dx * area < 0)))
    xmin, ymin = ((min(axis) + scale - 1) // scale for axis in zip(*points))
    xmax, ymax = (max(axis) // scale for axis in zip(*points))
    for y in range(ymin, min(HEIGHT - 1, ymax) + 1):
        for x in range(xmin, min(WIDTH - 1, xmax) + 1):
            values = [edge(p, q, x * scale, y * scale) for p, q in edges]
            if all(value * area > 0 or (value == 0 and not opened)
                   for value, opened in zip(values, open_edges)):
                yield x, y, tuple(Fraction(value, area) for value in values)


def shared_edges(commands):
    directions = set()
    for command in commands:
        if command["op"] != "draw_triangle":
            continue
        a, b, c = [(v["x"] >> 4, v["y"] >> 4) for v in command["vertices"]]
        area = edge(a, b, *c)
        if area:
            edges = ((a, b), (b, c), (c, a))
            directions.update((p, q) if area > 0 else (q, p) for p, q in edges)
    return {(p, q) for p, q in directions if (q, p) in directions}


def render_scene(scene, boundary_mode=RTL, *, _shared_tie_variant=False):
    """覆盖掩码统计深度测试前的几何覆盖，深度平面保留有理数。"""
    if boundary_mode not in (RTL, Q12):
        raise ValueError(f"unknown boundary mode {boundary_mode}")
    scene_to_cmd(scene)
    scale = 16 if boundary_mode == Q12 else 1
    phase = None
    for texture in scene["textures"]:
        phase = checker_phase(texture)
    color_pages = [[0] * PIXELS for _ in range(2)]
    depth = [Fraction(0)] * PIXELS
    page, mode, combiner, texture = 1, 0, SOLID, 0
    wraps = (0, 0)
    frames = []
    for frame in scene["frames"]:
        coverage = bytearray(PIXELS)
        rgb = color_pages[page]
        if frame.get("clear") is not None:
            clear_color, clear_z, color = clear_fields(frame["clear"])
            if clear_color:
                rgb[:] = [color] * PIXELS
            if clear_z:
                depth[:] = [Fraction(0)] * PIXELS
        commands = frame["commands"]
        exclusive = shared_edges(commands) if _shared_tie_variant else ()
        for command in commands:
            op = command["op"]
            if op == "set_render_mode":
                mode = number(command["value"])
                if mode & ~(0xe000 | 0x3d | DITHER_EN) or not mode & 1:
                    raise ValueError("unsupported render mode")
            elif op == "set_combiner":
                combiner = number(command["value"])
                if combiner not in (SOLID, TEXTURED, ADD_DEST):
                    raise ValueError("unsupported combiner")
            elif op == "set_texture":
                texture = number(command["value"])
                wraps = (texture >> 16 & 3, texture >> 18 & 3)
                texture &= ~TEXTURE_WRAP_MASK
                if texture not in (0, CHECKER) or 3 in wraps or (not texture and any(wraps)):
                    raise ValueError("unsupported texture config")
            elif op == "draw_triangle":
                if not mode:
                    raise ValueError("set_render_mode required before drawing")
                if combiner == TEXTURED and (texture != CHECKER or phase is None):
                    raise ValueError("textured combiner requires an uploaded checker")
                vertices = [vertex_fields(v) for v in command["vertices"]]
                for x, y, weights in rasterize(vertices, scale, exclusive):
                    i = y * WIDTH + x
                    coverage[i] = 1
                    z = sum(w * v[2] for w, v in zip(weights, vertices))
                    if mode & 4:
                        new, old = int(z), int(depth[i])
                        passed = {2: new == old, 3: new >= old, 4: new > old, 7: False}
                        if not passed[mode >> 13 & 7]:
                            continue
                    if mode & 8:
                        depth[i] = z
                    if mode & 16:
                        rgb[i] = shade(vertices, weights, combiner, phase, rgb[i], mode, x, y, wraps)
            elif op in ("present", "check_surface"):
                frames.append(Frame(frame["frame_id"], page, bytes(coverage), tuple(depth),
                                    tuple(rgb), scanout(rgb) if op == "present"
                                    and frame["check_video"] else b""))
                if op == "present":
                    page ^= 1
                    rgb = color_pages[page]
                    coverage = bytearray(PIXELS)
            elif op != "flush":
                raise ValueError(f"unsupported model operation {op}")
    return frames


def compare_against_fixed_point(expected, actual, *, subpixel=None, shared_tie=None,
                                reciprocal_boundary=None):
    """逐平面诊断。PD-04 可传入独立验证过的倒数边界结果作为证据。"""
    differences = []
    for plane in ("coverage", "z16", "rgb565", "rgb332"):
        want, got = getattr(expected, plane), getattr(actual, plane)
        if len(want) != len(got):
            raise ValueError(f"{plane} length differs")
        alternatives = [(label, getattr(frame, plane)) for label, frame in (
            ("PD-01", subpixel), ("PD-02", shared_tie), ("PD-04", reciprocal_boundary)
        ) if frame is not None]
        for i, (a, b) in enumerate(zip(want, got)):
            if a == b:
                continue
            pd = next((label for label, values in alternatives if values[i] == b), None)
            if plane == "rgb565":
                steps = [abs(m - n) for m, n in zip(channels(a), channels(b))]
            elif plane == "rgb332":
                steps = [abs((a >> shift & mask) - (b >> shift & mask))
                         for shift, mask in ((5, 7), (2, 7), (0, 3))]
            else:
                steps = [abs(a - b)]
            covered = bool(expected.coverage[i if plane != "rgb332" else
                                             (i // 640 // 2) * WIDTH + i % 640 // 2])
            classification = "implementation_bug"
            if pd:
                classification = "semantic_undefined_or_pd"
            elif plane != "coverage" and covered and max(steps) <= 1:
                classification = "quantization_error"
            width = 640 if plane == "rgb332" else WIDTH
            differences.append(dict(plane=plane, x=i % width, y=i // width,
                                    expected=a, got=b, classification=classification, pd=pd))
    return differences
