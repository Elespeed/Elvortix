"""生成 R2 边界场景及可重放清单。"""

import argparse
from pathlib import Path

from .scene_gen import scene_bytes
from .scene_to_cmd import CHECKER, SOLID, TEXTURED

SEED = 21


def anchor(x, y, cpp_rgb565, behavior, exact_rgb565=None):
    return dict(x=x, y=y, cpp_rgb565=cpp_rgb565, behavior=behavior, exact_rgb565=exact_rgb565)


def scene_case(case_id, category, pair_group, parameters, anchors, samples, *,
               textured=True, wraps=(0, 0), dither=False, q=32768,
               reachability="hw_reachable", exact_model_error=None):
    commands = [
        dict(op="set_render_mode", value=0x19 | (0x400 if dither else 0)),
        dict(op="set_combiner", value=TEXTURED if textured else SOLID),
    ]
    if textured:
        commands.append(dict(op="set_texture", value=CHECKER | wraps[0] << 16 | wraps[1] << 18))
    for i, (s, t, rgba) in enumerate(samples):
        x = 8 + 12 * i
        commands.append(dict(op="draw_triangle", vertices=[
            dict(x=px * 16, y=py * 16, z=8192, q=q, s=s, t=t, rgba=rgba)
            for px, py in ((x, 8), (x + 8, 8), (x, 16))
        ]))
    commands += [dict(op="flush"), dict(op="present")]
    scene = dict(
        schema_version=1, scene_id=case_id, seed=SEED, description=category,
        clock_mode="sync", clock_cfg=dict(core_half_ns=10, pixel_half_ns=20, phase_ns=0),
        backpressure=dict(mode="none", aw_delay=0, w_delay=0, b_stall=0, r_stall=0),
        textures=[dict(kind="checker", phase=0)] if textured else [],
        frames=[dict(frame_id=1, check_video=True,
                     clear=dict(color_en=True, z_en=True, rgb565=0), commands=commands)],
    )
    return dict(case_id=case_id, category=category, seed=SEED, reachability=reachability,
                pair_group=pair_group, parameter_range=parameters, hand_anchors=anchors,
                exact_model_error=exact_model_error, scene=scene)


def generate_cases():
    cases = []
    # 16×16 纹理，Q=1 时每 256 个 S/T 编码跨一个纹素。
    apparent = (-2, -1, 0, 15, 16, 17)
    for axis in ("u", "v"):
        samples = [(i * 256, 0, 0xffffffff) if axis == "u" else (0, i * 256, 0xffffffff)
                   for i in apparent]
        for mode, name, wrapped in (
            (0, "repeat", (14, 15, 0, 15, 0, 1)),
            (1, "clamp", (0, 0, 0, 15, 15, 15)),
            (2, "mirror", (1, 0, 0, 15, 15, 14)),
        ):
            wraps = (mode, 0) if axis == "u" else (0, mode)
            # 固定轴是 0。活动轴的 15 位于索引 2，取右上或左下象限。
            palette = {0: 0xf800, 1: 0x07e0 if axis == "u" else 0x001f,
                       14: 0x07e0, 15: 0x001f if axis == "u" else 0xffff}
            exact_palette = {0: 0xf800, 1: 0x001f if axis == "u" else 0x07e0,
                             14: 0x07e0, 15: 0xffff if axis == "u" else 0x001f}
            anchors = [anchor(8 + 12 * i, 8, palette[texel],
                              f"{axis}: {raw} -> {texel}",
                              exact_palette[texel] if mode == 0 else None)
                       for i, (raw, texel) in enumerate(zip(apparent, wrapped))]
            cases.append(scene_case(
                f"tex_{axis}_{name}", "tex_boundary", f"tex_{axis}",
                dict(axis=axis, apparent_texels=list(apparent), wrap_u=wraps[0], wrap_v=wraps[1]),
                anchors, samples, wraps=wraps,
                exact_model_error="unsupported texture config" if mode else None,
            ))

    # Bayer 0 保留量化结果，Bayer 8 加 (2,1,2)；黑色和白色覆盖两端。
    colors = (0x060206ff, 0x000000ff, 0xffffffff)
    for enabled in (False, True):
        cases.append(scene_case(
            f"dither_{'on' if enabled else 'off'}", "dither_boundary", "dither",
            dict(dither_en=int(enabled), rgba=list(colors), register_bit=10),
            [anchor(8, 8, 0, "Bayer 0", None if enabled else 0),
             anchor(9, 8, 0x0821 if enabled else 0, "Bayer 8 crosses RGB565 thresholds", None if enabled else 0),
             anchor(21, 8, 0, "Bayer 8 keeps black in the lowest bin", None if enabled else 0),
             anchor(33, 8, 0xffff, "Bayer 8 saturates white", None if enabled else 0xffff)],
            [(0, 0, rgba) for rgba in colors], textured=False, dither=enabled,
            exact_model_error="unsupported render mode" if enabled else None,
        ))

    # UQ1.15 的最小正数编码为 1，前三个正编码均将倒数饱和到 0x1ffff。
    # S=3 时饱和路径取 U=1，Q=32768 时取 U=0。
    # 有理数模型不饱和，前三个 Q 的 U 分别为 384、192、128，重复后均为 0。
    for q, tag, behavior, rgb in (
        (32768, "hw_reachable", "unit reciprocal, U=0", 0xf800),
        (1, "hw_reachable", "saturated reciprocal, U=1", 0x07e0),
        (2, "hw_reachable", "saturated reciprocal, U=1", 0x07e0),
        (3, "hw_reachable", "saturated reciprocal, U=1", 0x07e0),
        (0, "undefined", "zero has no mathematical reciprocal", None),
        (-1, "unsupported", "unsigned vertex field cannot encode negative Q", None),
        (65536, "unsupported", "outside the 16-bit vertex field", None),
    ):
        cases.append(scene_case(
            f"q_{q}", "perspective_q_limit", "perspective_q",
            dict(q_raw=q, q_fraction_bits=15, positive_encoding_range=[1, 65535]),
            [anchor(8, 8, rgb, behavior, 0xf800 if q > 0 and rgb is not None else None)], [(3, 0, 0xffffffff)], q=q, reachability=tag,
        ))
    return cases


def manifest_bytes():
    return scene_bytes(dict(schema_version=1, cases=generate_cases()))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.parse_args().output.write_bytes(manifest_bytes())
