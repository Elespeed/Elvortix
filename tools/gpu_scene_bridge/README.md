# GPU 场景桥接

使用 Python 3.10+，无需第三方包。以下命令从仓库根目录运行，输出目录由调用方选择，每条序列使用独立目录。

```powershell
python -B tools/gpu_scene_bridge/gpu_scene_bridge.py --demo rotating_cube_6f --output tools/gpu_scene_bridge/out/cube
python -B tools/gpu_scene_bridge/gpu_scene_bridge.py --demo camera_motion --checker --output tools/gpu_scene_bridge/out/camera
python -B tools/gpu_scene_bridge/gpu_scene_bridge.py --demo near_clip --output tools/gpu_scene_bridge/out/clip
python -B tools/gpu_scene_bridge/gpu_scene_bridge.py --obj tools/gpu_scene_bridge/assets/cube.obj --output tools/gpu_scene_bridge/out/custom
python -B -m unittest discover -s tools/gpu_scene_bridge -v
```

## 子单 C 调用接口

生成器输出 `<sequence_id>_scene.json`、`<sequence_id>.cmd` 和 `frame_manifest.json`。从清单同目录解析 `scene_file`，对文件原始字节核对 `scene_sha256`，按 `frames` 的顺序消费帧。序号从 1 开始，`triangle_count` 统计裁剪及整数像素退化过滤后的实际提交数，`check_video` 控制扫描校验，默认首帧启用。清单描述烘焙输入，实际像素输出的 `source_kind` 由软件预览或 RTL 回放器设置。

Python 入口为 `from tools.gpu_scene_bridge.gpu_scene_bridge import Pose, demo_samples, parse_obj, write_sequence`。调用 `write_sequence(output_path, sequence_id, source_asset, samples, textured=False)` 返回清单路径。每个 sample 为 `(mesh, Pose(...))`，mesh 来自 `parse_obj(text)`，同一网格可配合多个模型或相机姿态。测试使用仓库原版命令转换器和 `exact_model.render_scene` 验证所有演示帧。

## 几何和材质约定

OBJ 支持 `v`、`vt`、`f` 和正负索引。凸多边形使用扇形三角化，凹多边形请先三角化。世界坐标 Y 向上，相机朝 +Z，欧拉角按 X、Y、Z 顺序应用。默认垂直视场 60°、近远面 1 和 16。齐次裁剪使用六平面 Sutherland–Hodgman，在齐次空间插值 UV。透视除法后映射到 320×240，右下边界钳位到 Q12.4 编码 5119、3839，满足 512×256 逻辑表面的坐标门禁。

Reverse-Z 使用 `near * (far / W - 1) / (far - near)` 映射到 0–65535。Q 为 UQ1.15 的 `1/W`，S/T 为 signed Q4.12 的 `U/W`、`V/W`。超出编码范围会报错。纯色使用 SOLID，`--checker` 使用 TEXTURED 和协议自带 checker，并要求每个面顶点有 UV。复杂材质、任意纹理和骨骼蒙皮属于当前 GPU 原生未支持项。动画由主机烘焙逐帧姿态或求值后的顶点。

## Blender 可选导出

Blender 将指定时间轴帧的求值网格、世界变换及活动 UV 层导出为三角化 OBJ。世界坐标 `(X,Y,Z)` 映射为桥接坐标 `(X,Z,Y)`，场景相机由桥接端独立设置。按导出顺序重复传入 `--obj`。已沿 +Z 摆好桥接坐标的输入可使用 `--translate 0 0 0`。

```powershell
blender --background original.blend --python-exit-code 1 --python tools/gpu_scene_bridge/blender_export_mesh.py -- --output tools/gpu_scene_bridge/out/obj --frames 1 12
python -B tools/gpu_scene_bridge/gpu_scene_bridge.py --obj tools/gpu_scene_bridge/out/obj/frame_0001.obj --obj tools/gpu_scene_bridge/out/obj/frame_0002.obj --output tools/gpu_scene_bridge/out/blender
```

未安装 Blender 时可直接运行上述纯 Python OBJ 演示。直接用普通 Python 调用 Blender 导出脚本会提示所需环境。
