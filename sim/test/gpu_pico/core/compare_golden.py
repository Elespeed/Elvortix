import hashlib
from pathlib import Path
import struct
import sys

from PIL import Image


def compare(got, expected):
    with Image.open(got) as actual, Image.open(expected) as reference:
        if (actual.mode, actual.size) != (reference.mode, reference.size):
            print(f"FAIL {got.name} incompatible image dimensions or mode")
            return False
        actual_pixels = actual.tobytes()
        reference_pixels = reference.tobytes()
        stride = len(actual.getbands())
        diffs = [
            i // stride for i in range(0, len(actual_pixels), stride)
            if actual_pixels[i:i + stride] != reference_pixels[i:i + stride]
        ]
        if diffs:
            i = diffs[0]
            first = (i % actual.width, i // actual.width,
                     actual.getpixel((i % actual.width, i // actual.width)),
                     reference.getpixel((i % actual.width, i // actual.width)))
        else:
            first = None
    print(f"{'FAIL' if diffs else 'PASS'} {got.name} diff_pixels={len(diffs)} first_diff={first}")
    for label, path, pixels in (("got", got, actual_pixels), ("ref", expected, reference_pixels)):
        print(f"  {label}_png_sha256={hashlib.sha256(path.read_bytes()).hexdigest()}")
        print(f"  {label}_pixels_sha256={hashlib.sha256(pixels).hexdigest()}")
    return not diffs


def expand_rgb565(word):
    r, g, b = word >> 11, (word >> 5) & 63, word & 31
    return (r << 3) | (r >> 2), (g << 2) | (g >> 4), (b << 3) | (b >> 2)


def export_and_check(name, golden, gate_a, out):
    width, height = map(int, (out / f"{name}.size").read_text().split())
    pixels = width * height
    color = struct.unpack(f"<{pixels}H", (out / f"{name}.rgb565").read_bytes())
    z = struct.unpack(f"<{pixels}H", (out / f"{name}.z16").read_bytes())
    rgb = bytes(channel for word in color for channel in expand_rgb565(word))
    color_path = out / f"{name}.png"
    Image.frombytes("RGB", (width, height), rgb).save(color_path)

    # 使用 Gate A 的灰阶映射保留图像比较，同时导出原始 16 位深度。
    z_min = min((value for value in z if value), default=0)
    span = max(1, max(z) - z_min)
    gray = bytes((value - z_min) * 255 // span if value else 0 for value in z)
    z_path = out / f"{name}_zbuf.png"
    Image.frombytes("L", (width, height), gray).save(z_path)
    Image.frombytes("I;16", (width, height), (out / f"{name}.z16").read_bytes()).save(
        out / f"{name}_z16.png"
    )
    color_ok = compare(color_path, golden / color_path.name)
    z_ok = compare(z_path, gate_a / z_path.name)
    ref_z16 = gate_a / f"{name}_zbuf.png.z16"
    if not ref_z16.is_file():
        ref_z16 = gate_a / f"{name}.z16"
    if not ref_z16.is_file():
        print(f"FAIL {name}.z16 missing reference z16 in {gate_a}")
        raw_z_ok = False
    else:
        got_z16_bytes = (out / f"{name}.z16").read_bytes()
        ref_z16_bytes = ref_z16.read_bytes()
        raw_z_ok = (got_z16_bytes == ref_z16_bytes)
        diff_z16 = sum(
            1 for a, b in zip(
                struct.unpack(f"<{pixels}H", got_z16_bytes),
                struct.unpack(f"<{pixels}H", ref_z16_bytes),
            ) if a != b
        ) if len(got_z16_bytes) == len(ref_z16_bytes) else pixels
        print(f"{'PASS' if raw_z_ok else 'FAIL'} {name}.z16 diff_z16={diff_z16}")
        print(f"  got_z16_sha256={hashlib.sha256(got_z16_bytes).hexdigest()}")
        print(f"  ref_z16_sha256={hashlib.sha256(ref_z16_bytes).hexdigest()}")
    return color_ok and z_ok and raw_z_ok


if __name__ == "__main__":
    golden, gate_a, out = map(Path, sys.argv[1:])
    checks = [export_and_check(name, golden, gate_a, out)
              for name in ("ver_011_depth_test", "ver_014_textured_cube")]
    sys.exit(0 if all(checks) else 1)
