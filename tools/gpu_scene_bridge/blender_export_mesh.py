"""在 Blender 后台导出逐帧求值的网格和 UV。"""

import argparse
from pathlib import Path
import sys


def export_frame(bpy, path):
    graph = bpy.context.evaluated_depsgraph_get()
    lines = []
    position_count = uv_count = 0
    for obj in sorted(bpy.context.scene.objects, key=lambda item: item.name):
        if obj.type != "MESH":
            continue
        evaluated = obj.evaluated_get(graph)
        mesh = evaluated.to_mesh()
        try:
            mesh.calc_loop_triangles()
            uv_layer = mesh.uv_layers.active
            for vertex in mesh.vertices:
                x, y, z = evaluated.matrix_world @ vertex.co
                lines.append(f"v {x:.9g} {z:.9g} {y:.9g}")
            if uv_layer:
                for item in uv_layer.data:
                    u, v = item.uv
                    lines.append(f"vt {u:.9g} {v:.9g}")
            for triangle in mesh.loop_triangles:
                corners = []
                for vertex, loop in zip(reversed(triangle.vertices), reversed(triangle.loops)):
                    corner = str(position_count + vertex + 1)
                    if uv_layer:
                        corner += f"/{uv_count + loop + 1}"
                    corners.append(corner)
                lines.append("f " + " ".join(corners))
            position_count += len(mesh.vertices)
            if uv_layer:
                uv_count += len(uv_layer.data)
        finally:
            evaluated.to_mesh_clear()
    if not any(line.startswith("f ") for line in lines):
        raise ValueError("当前 Blender 场景没有可导出的三角形")
    path.write_bytes(("\n".join(lines) + "\n").encode("ascii"))


def main():
    try:
        import bpy
    except ImportError:
        raise SystemExit("此脚本需要 Blender。已有 OBJ 可直接交给 gpu_scene_bridge.py。")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--frames", type=int, nargs="+", required=True)
    args = parser.parse_args(sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else [])
    args.output.mkdir(parents=True, exist_ok=True)
    for index, frame in enumerate(args.frames, 1):
        bpy.context.scene.frame_set(frame)
        export_frame(bpy, args.output / f"frame_{index:04d}.obj")


if __name__ == "__main__":
    main()
