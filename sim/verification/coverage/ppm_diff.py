from pathlib import Path


PLANES = {"RGB565": (320, 240, 2), "Z16": (320, 240, 2), "RGB332": (640, 480, 1)}


def rgb(plane, value):
    if plane == "RGB332":
        return bytes(((value >> 5) * 255 // 7, ((value >> 2) & 7) * 255 // 7, (value & 3) * 255 // 3))
    if plane == "Z16":
        return bytes([value * 255 // 65535] * 3)
    return bytes(((value >> 11) * 255 // 31, ((value >> 5) & 63) * 255 // 63, (value & 31) * 255 // 31))


def write_diff(path, signature, artifact_dir, artifacts=None):
    plane = signature["plane"].upper()
    width, height, stride = PLANES.get(plane, (1, 1, 1))
    if artifacts:
        got = (artifact_dir / artifacts["got"]).read_bytes()
        expected = (artifact_dir / artifacts["expected"]).read_bytes()
        if len(got) != width * height * stride or len(expected) != len(got):
            raise ValueError("差分二进制平面的尺寸不符合 v1 契约")
        layout = {"scope": "full_frame", "origin": [0, 0]}
    else:
        # 只有 first_diff 时，输出该像素的裁片，避免给其余像素填入虚构的观测值。
        width, height = 1, 1
        values = [int(value, 0) if isinstance(value, str) else int(value)
                  for value in (signature["got"], signature["expected"])]
        got, expected = (value.to_bytes(stride, "little") for value in values)
        layout = {"scope": "first_diff_pixel", "origin": [signature["x"], signature["y"]]}
    row_bytes = width * stride
    rows = []
    for row in range(height):
        left, middle, right = bytearray(), bytearray(), bytearray()
        for offset in range(row * row_bytes, (row + 1) * row_bytes, stride):
            actual = int.from_bytes(got[offset:offset + stride], "little")
            reference = int.from_bytes(expected[offset:offset + stride], "little")
            left.extend(rgb(plane, actual))
            middle.extend(rgb(plane, reference))
            right.extend(b"\xff\x00\xff" if actual != reference else b"\x00\x00\x00")
        rows.extend((left, middle, right))
    Path(path).write_bytes(f"P6\n{width * 3} {height}\n255\n".encode("ascii") + b"".join(rows))
    return layout
