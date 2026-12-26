"""生成可重放的 v1 定向几何场景。"""

import argparse
import json
import random
from pathlib import Path

from .scene_to_cmd import ADD_DEST, CHECKER, SOLID, TEXTURED

CATEGORIES = (
    "sliver", "degenerate", "shared_edge", "subpixel", "winding", "screen_edge",
    "equal_depth", "occlusion_order", "textured_blend",
)
RED, GREEN, BLUE, WHITE = "0xff0000ff", "0x00ff00ff", "0x0000ffff", "0xffffffff"


def generate_scene(seed, categories=CATEGORIES):
    rng = random.Random(seed)
    categories = tuple(categories)
    if any(c not in (*CATEGORIES, "random_mix") for c in categories):
        raise ValueError("unknown geometry category")
    selected = []
    for category in categories:
        if category == "random_mix":
            selected.extend(rng.sample(CATEGORIES, rng.randint(2, len(CATEGORIES))))
        else:
            selected.append(category)

    commands = []

    def set_value(op, value):
        commands.append(dict(op=op, value=f"0x{value:016x}"))

    def mode(compare=3, test=True):
        set_value("set_render_mode", 0x19 | (compare << 13) | (4 if test else 0))

    def draw(tag, points, z=8192, rgba=RED, uv=None):
        if isinstance(z, int):
            z = (z,) * 3
        if uv is None:
            uv = ((0, 0),) * 3
        commands.append(dict(op="draw_triangle", tag=tag, vertices=[
            dict(x=x, y=y, z=depth, q=32768, s=s, t=t, rgba=rgba)
            for (x, y), depth, (s, t) in zip(points, z, uv)
        ]))

    set_value("set_combiner", SOLID)
    for i, category in enumerate(selected):
        x = (10 + i % 5 * 60 + rng.randrange(8)) * 16
        y = (10 + i // 5 % 5 * 44 + rng.randrange(8)) * 16
        n = (6 + rng.randrange(10)) * 16
        a, b, c, d = (x, y), (x+n, y), (x, y+n), (x+n, y+n)
        triangle = a, b, c
        mode()
        if category == "sliver":
            draw(category, (a, (x+2*n, y), (x+n, y+16)))
        elif category == "degenerate":
            draw("degenerate_collinear", (a, (x+n, y), (x+2*n, y)))
            draw("degenerate_coincident", (a, a, b))
        elif category == "shared_edge":
            draw(category, triangle)
            draw(category, (b, d, c), rgba=BLUE)
        elif category == "subpixel":
            dx, dy = rng.randint(1, 15), rng.randint(1, 15)
            draw(category, [(px+dx, py+dy) for px, py in triangle])
        elif category == "winding":
            draw("winding_ccw", triangle)
            draw("winding_cw", (d, b, c), rgba=GREEN)
        elif category == "screen_edge":
            edge_x, edge_y = (310 + rng.randrange(8))*16, (230 + rng.randrange(8))*16
            draw("screen_edge_crossing", ((edge_x, edge_y), (336*16, edge_y),
                                          (edge_x, 250*16)))
            draw("screen_edge_outside", ((330*16, 243*16), (511*16, 243*16),
                                         (330*16, 255*16)))
        elif category == "equal_depth":
            for j, compare in enumerate((3, 2, 4)):
                points = [(px + j*17*16, py) for px, py in triangle]
                mode(3, test=False)
                draw("equal_depth_base", points)
                mode(compare)
                draw(f"equal_depth_{compare}", points, rgba=BLUE)
        elif category == "occlusion_order":
            for j, depths in enumerate(((16000, 8000), (8000, 16000),
                                         ((8000, 16000, 8000), (16000, 8000, 16000)))):
                points = [(px + j*17*16, py) for px, py in triangle]
                draw("occlusion_base", points, depths[0])
                draw("occlusion_overlap", points, depths[1], BLUE)
        elif category == "textured_blend":
            set_value("set_texture", CHECKER)
            set_value("set_combiner", TEXTURED)
            draw("textured_checker", triangle, rgba=WHITE, uv=((0, 0), (3840, 0), (0, 3840)))
            set_value("set_texture", 0)
            set_value("set_combiner", ADD_DEST)
            draw("textured_blend_add_dest", triangle, rgba=BLUE)
            set_value("set_combiner", SOLID)

    commands.extend(dict(op=op) for op in ("flush", "present"))
    return dict(
        schema_version=1, scene_id=f"geometry_v1_{seed}", seed=seed,
        description="Seeded directed geometry", clock_mode="sync",
        clock_cfg=dict(core_half_ns=10.0, pixel_half_ns=20.0, phase_ns=0.0),
        backpressure=dict(mode="none", aw_delay=0, w_delay=0, b_stall=0, r_stall=0),
        textures=[dict(kind="checker", phase=rng.randrange(2))]
        if "textured_blend" in selected else [],
        frames=[dict(frame_id=1, check_video=True,
                     clear=dict(color_en=True, z_en=True, rgb565="0x0000"),
                     commands=commands)],
    )


def scene_bytes(scene):
    return (json.dumps(scene, ensure_ascii=True, indent=2) + "\n").encode("ascii")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("seed", type=int)
    parser.add_argument("output", type=Path)
    parser.add_argument("categories", nargs="*", choices=(*CATEGORIES, "random_mix"))
    args = parser.parse_args()
    args.output.write_bytes(scene_bytes(generate_scene(args.seed, args.categories or CATEGORIES)))


if __name__ == "__main__":
    main()
