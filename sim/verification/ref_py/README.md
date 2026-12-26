# GPU 验证 Python 数学模型

在仓库根目录运行，依赖 Python 3.10+ 标准库。

```text
python -m unittest sim.verification.ref_py.test_ref_py
python -m sim.verification.ref_py.scene_gen 15 directed.json
python -m sim.verification.ref_py.scene_to_cmd directed.json directed.cmd
```

生成器的可选位置参数接受一个或多个场景类别。默认生成九个定向类别，`random_mix` 按种子抽取类别。纹理扩展使用 `textures: [{"kind": "checker", "phase": 0}]` 和 `set_texture`。命令流可显式插入 `check_surface`。时钟和背压配置保存在 JSON 中。

`render_scene` 返回检查点和换页事件对应的行优先帧。覆盖掩码统计通过边函数的可见像素，包含深度测试拒绝的片元。Z 比较使用向下截断的 Z16，深度平面另保留获胜片元的有理数深度。RGB332 按视频分辨率导出。颜色路径支持 SOLID、TEXTURED、ADD_DEST 和 Bayer 抖动，纹理路径支持基线 16×16 REPEAT 棋盘纹理。

`compare_against_fixed_point` 可接收 Q12.4 和共享边择一结果，并在差异值与替代结果吻合时标记 PD-01 或 PD-02。PD-04 需要调用方提供独立验证的边界结果。单通道一量化步是诊断阈值。逐位验收由固定点基线独立执行。
