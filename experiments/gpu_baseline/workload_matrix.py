"""冻结 B0 单帧负载并生成可重放场景。"""

import hashlib
import json
from pathlib import Path
import random
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))

from sim.verification.ref_py.scene_to_cmd import ADD_DEST, CHECKER, SOLID, TEXTURED

# 三角形表示为三个像素坐标，编码时统一转换为 Q12.4。
def right(x, y, width, height):
    return [(x, y), (x + width, y), (x, y + height)]


LOCAL = right(24, 24, 8, 8)
CASES = {
    "small": ("小三角形", [LOCAL]),
    "medium": ("中等三角形，检查 scanout", [right(32, 32, 64, 48)]),
    "large": ("大三角形，跨多个 Tile", [right(32, 24, 192, 144)]),
    "sliver": ("细长斜三角形，边界框内覆盖稀疏", [[(16, 16), (176, 176), (177, 176)]]),
    "degenerate": ("共线，预期零片元", [[(24, 24), (32, 32), (40, 40)]]),
    "screen_edge": ("跨可见区右下边界，仍在合法坐标域", [right(306, 226, 32, 28)]),
    "low_coverage": ("屏幕与同尺寸候选框内均为稀疏覆盖", [[(16, 16), (96, 96), (97, 96)]]),
    "high_coverage": ("两三角形覆盖大部分屏幕，共享边遵从基线规则",
                      [right(8, 8, 303, 223), [(311, 231), (8, 231), (311, 8)]]),
    "occlusion_zreject": ("先近后远，后一个三角形预期被 Reverse-Z 拒绝",
                          [right(48, 48, 32, 32)] * 2),
    "checker_textured": ("棋盘纹理调色板与 UV 采样", [right(24, 24, 32, 32)]),
    "blend_add_dest": ("同区域二次绘制，读取并混合目的颜色", [LOCAL] * 2),
    "locality_coherent": ("八个等尺寸三角形反复访问相同 Tile", [LOCAL] * 8),
    "locality_scattered": ("八个等尺寸同对齐三角形访问分散 Tile",
                           [right(24 + 64 * (i % 4), 24 + 128 * (i // 4), 8, 8)
                            for i in range(8)]),
    "backpressure_stall": ("固定 AXI 通道延迟和响应反压", [LOCAL]),
}
SEEDS = dict(zip(CASES, range(2801, 2815), strict=True))
BP = dict(aw_delay=2, w_delay=3, b_stall=4, r_stall=5)


def build_scene(case):
    expected, triangles = CASES[case]
    seed = SEEDS[case]
    texture = case == "checker_textured"
    blend = case == "blend_add_dest"
    stalled = case == "backpressure_stall"
    commands = [
        dict(op="set_render_mode", value=0x601D),
        dict(op="set_combiner", value=TEXTURED if texture else SOLID),
    ]
    if texture:
        commands.append(dict(op="set_texture", value=CHECKER))
    for index, points in enumerate(triangles):
        if blend and index == 1:
            commands.append(dict(op="set_combiner", value=ADD_DEST))
        depth = 8192 if case == "occlusion_zreject" and index == 1 else 32768
        color = 0xFFFFFFFF if texture else (0x303040FF if index % 2 else 0x403020FF)
        commands.append(dict(op="draw_triangle", tag=f"tri_{index}", vertices=[
            dict(x=x * 16, y=y * 16, z=depth, q=32768, s=s, t=t, rgba=color)
            for (x, y), (s, t) in zip(points, [(0, 0), (3840, 0), (0, 3840)], strict=True)
        ]))
    commands.extend(dict(op=op) for op in ("flush", "present"))
    return dict(
        schema_version=1, scene_id=case, seed=seed, description=expected,
        clock_mode="sync", clock_cfg=dict(core_half_ns=10.0, pixel_half_ns=20.0, phase_ns=0.0),
        backpressure=dict(mode="fixed" if stalled else "none",
                          **{key: value if stalled else 0 for key, value in BP.items()}),
        textures=[dict(kind="checker", phase=random.Random(seed).randrange(2))] if texture else [],
        frames=[dict(frame_id=1, check_video=case == "medium",
                     clear=dict(color_en=True, z_en=True, rgb565=0), commands=commands)],
    )


def json_bytes(value):
    return (json.dumps(value, ensure_ascii=False, indent=2, sort_keys=True) + "\n").encode("utf-8")


def manifest():
    rows = []
    for case in CASES:
        scene = build_scene(case)
        frame = scene["frames"][0]
        rows.append(dict(case=case, seed=scene["seed"], frame_count=1,
                         triangle_count=sum(c["op"] == "draw_triangle" for c in frame["commands"]),
                         check_video=frame["check_video"], expected=scene["description"],
                         scene_sha256=hashlib.sha256(json_bytes(scene)).hexdigest()))
    return dict(schema_version=1, baseline="B0", cases=rows)


if __name__ == "__main__":
    Path(__file__).with_name("b0_workload_manifest.json").write_bytes(json_bytes(manifest()))
