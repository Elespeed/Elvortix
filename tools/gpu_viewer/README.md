# GPU 帧预览与回放

从仓库根目录执行。需要 Python 3.10+，使用标准库。每次运行建议使用单独的输出目录。

```powershell
python -B tools/gpu_scene_bridge/gpu_scene_bridge.py --demo rotating_cube_6f --output tools/gpu_viewer/out/cube
python -B tools/gpu_viewer/gpu_viewer.py --mode preview --manifest tools/gpu_viewer/out/cube/frame_manifest.json --output tools/gpu_viewer/out/preview
python -B tools/gpu_viewer/gpu_viewer.py --mode rtl --manifest tools/gpu_viewer/out/cube/frame_manifest.json --result path/to/runner-case/result.json --output tools/gpu_viewer/out/rtl
python -B tools/gpu_viewer/gpu_viewer.py --mode compare --manifest tools/gpu_viewer/out/cube/frame_manifest.json --result path/to/runner-case/result.json --output tools/gpu_viewer/out/compare
python -B -m unittest discover -s tools/gpu_viewer -v
```

直接打开输出目录中的 `viewer.html`。颜色、深度和 Scanout 可分别查看；对照模式用同一个帧号并排显示两份独立输出。PNG 和 PPM 按来源存放，`viewer_report.json` 记录校验、来源和指标。RGB565 和 Z16 来自 FLUSH 完成后的后页，RGB332 来自启用 `check_video` 的帧的 PRESENT/scanout。参考模型对应视图显示软件生成的像素。

传入 runner 外层 `result.json`，它需与保存的 `scene.cmd` 和 `gpu/` 同目录。工具将命令流与清单关联的场景逐字节对照，并核对外层和 GPU 的 PASS 状态。当前 SV 在未传入 `+GIT_SHA` 时写全零，外层结果提供运行时 Git SHA；传入 `--expected-git-sha` 可进一步固定预期提交。只传入独立 GPU 结果时，需要该结果记录原始场景 JSON 的 `scene_sha256` 和有效 `git_sha`。独立结果缺少墙钟字段时报告为 null。

任一 RTL 校验失败时，CLI 返回 1，并生成标记为 FAIL 的 HTML 和 JSON，其中没有回放帧。使用新输出目录可避免混淆以往运行遗留的图片。

`software_fps` 按整段场景的软件渲染时间计算。`host_wall_seconds` 为 runner 的运行墙钟秒数，`render_cycles` 为 SV 逐帧计数之和，`export_seconds` 按来源记录 PNG/PPM 编码与写入及 HTML 图片数据准备耗时。可用 `--fps` 调整离线播放速度，默认 6，界面以「离线播放 FPS，非 RTL 实时 FPS」标注。
