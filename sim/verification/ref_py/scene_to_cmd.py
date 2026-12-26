"""将冻结的场景结构转换为逐行 SV 指令。"""

import argparse
import json
from pathlib import Path

SOLID = 0x7670767076737673
TEXTURED = 0x7670767073717371
ADD_DEST = 0x7670967076737673
CHECKER = 0x00000C0000004401
REGISTERS = {"set_render_mode": 0x30, "set_combiner": 0x18, "set_texture": 0x10}
Z_MODES = (2, 3, 4, 7)


def number(value):
    return int(value, 0) if isinstance(value, str) else value


def bounded(value, lo, hi):
    value = number(value)
    if type(value) is not int or not lo <= value < hi:
        raise ValueError(f"expected integer in [{lo}, {hi}), got {value!r}")
    return value


def vertex_fields(vertex):
    return tuple(bounded(vertex[key], lo, hi) for key, lo, hi in (
        ("x", 0, 8192), ("y", 0, 4096), ("z", 0, 65536), ("q", 0, 65536),
        ("s", -32768, 32768), ("t", -32768, 32768), ("rgba", 0, 2**32),
    ))


def checker_phase(texture):
    if texture["kind"] != "checker":
        raise ValueError("UPLOAD_CHECKER requires a checker texture")
    return bounded(texture["phase"], 0, 2)


def clear_fields(clear):
    color, depth = clear["color_en"], clear["z_en"]
    if type(color) is not bool or type(depth) is not bool or not (color or depth):
        raise ValueError("clear requires boolean enables and at least one plane")
    return int(color), int(depth), bounded(clear["rgb565"], 0, 65536)


def scene_to_cmd(scene):
    if scene["schema_version"] != 1:
        raise ValueError("expected schema_version 1")
    lines = [f"UPLOAD_CHECKER {checker_phase(texture)}" for texture in scene["textures"]]

    def raw(reg, data):
        lines.append(f"RAW {reg:02x} {data:016x}")

    for frame in scene["frames"]:
        frame_id = bounded(frame["frame_id"], 0, 2**31)
        video = frame["check_video"]
        if type(video) is not bool:
            raise ValueError("check_video must be boolean")
        if frame.get("clear") is not None:
            color, depth, rgb = clear_fields(frame["clear"])
            lines.append(f"CLEAR {color} {depth} {rgb:04x}")
        for command in frame["commands"]:
            op = command["op"]
            if op in REGISTERS or op == "raw":
                reg = REGISTERS[op] if op in REGISTERS else bounded(command["reg"], 0, 128)
                value = bounded(command["value"], 0, 2**64)
                if reg == 0x30 and value & 4 and (value >> 13 & 7) not in Z_MODES:
                    raise ValueError("illegal Z compare mode")
                if reg in (6, 7, 8):
                    bounded(value & 65535, 0, 8192)
                    bounded(value >> 16 & 65535, 0, 4096)
                raw(reg, value)
            elif op == "draw_triangle":
                a, b, c = command["vertices"]
                for reg, vertex in zip((6, 6, 7), (a, b, c)):
                    x, y, z, q, s, t, rgba = vertex_fields(vertex)
                    raw(0, (rgba << 32) | 0xff)
                    raw(1, ((s & 65535) << 16) | (t & 65535))
                    raw(reg, x | y << 16 | z << 32 | q << 48)
            elif op == "flush":
                lines.append("FLUSH")
            elif op == "check_surface":
                lines.append(f"CHECK_SURFACE {frame_id}")
            elif op == "present":
                lines.append(f"PRESENT {frame_id} {int(video)}")
            elif op == "inject_neg":
                kind = command["kind"]
                if kind not in ("PIXEL_FLIP", "BAD_MMIO", "BAD_CMD", "BAD_Z_MODE", "AXI_STALL"):
                    raise ValueError(f"unknown negative injection {kind}")
                lines.append(f"INJECT_NEG {kind} {command['arg0']} {command['arg1']}")
            else:
                raise ValueError(f"unknown scene operation {op}")
    return "\n".join(lines) + ("\n" if lines else "")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("scene", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    scene = json.loads(args.scene.read_text(encoding="utf-8"))
    args.output.write_bytes(scene_to_cmd(scene).encode("ascii"))


if __name__ == "__main__":
    main()
