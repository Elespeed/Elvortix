# B0 GPU 基线负载

B0 固定为未优化的 R2 Pico-GS。矩阵含 14 个单帧用例和 31 个三角形，只有 `medium` 捕获完整 scanout。场景使用同步 50 MHz 核心与 25 MHz 像素时钟。

| 负载组 | 用例 |
|---|---|
| 几何尺度 | small、medium、large |
| 极端几何 | sliver、degenerate、screen_edge |
| 覆盖与遮挡 | low_coverage、high_coverage、occlusion_zreject |
| 着色与存储 | checker_textured、blend_add_dest、locality_coherent、locality_scattered |
| 总线 | backpressure_stall |

场景字段、seed、实际提交数、预期行为与 UTF-8 场景文件 SHA-256 可通过冻结清单复核。局部性对照使用等量、等尺寸、同 Tile 对齐的三角形。遮挡对照以近层先写、远层后测来触发 Reverse-Z 拒绝。屏幕边界用例跨越可见区域，顶点保留在合法命令坐标域。

## 运行

从仓库根目录执行。实测入口在子单 D 的性能监视器集成后运行。

```powershell
python -B experiments/gpu_baseline/run_b0_benchmark.py --out-dir .elantio/runs/gpu_baseline
python -B experiments/gpu_baseline/run_b0_benchmark.py --dry-run --cases medium,backpressure_stall --out-dir .elantio/runs/gpu_baseline
python -B -m unittest discover -s experiments/gpu_baseline -v
```

入口使用共享 runner 和同一个 Verilator 编译缓存，逐例传入 seed、场景指令流、AXI 固定延迟及 `+PERF_EN=1`。实测要求 runner 和 GPU scoreboard 均通过。视频用例由 TB 校验采集结果对显存的 2× 放大与颜色量化。离线模式生成并转换场景，不启动模拟器。

输出包含 `scenes/`、`rtl/` 及 `b0_benchmark_results.csv`、`b0_benchmark_results.json`、`b0_benchmark_results.md`。每次正式采样宜使用独立输出目录。报告绑定 Git SHA、构建依赖摘要、工具版本与时钟。主指标取单帧窗口，JSON 保留顶层累计采样用于核查。同步时钟、固定种子和相同构建下以仿真周期作复现比较。宿主墙钟以 runner 的单次仿真进程耗时记录；多次重复后以中位数和范围汇总，编译时间单列。

当前 D 采样实现将 Tile 全覆盖计数标为 `unimplemented_in_rtl`，未启用视频采集的帧可能缺少 FIFO 最低水位。报告逐例列出实际空字段与 `signal_availability` 原因。缓存计数及其他信号的可用性以实测采样为准。B0 固定禁用 Hi-Z。

## R01–R03 论文对照模板

增量边函数、Tile 级遍历、Color/Z Cache 与 Reverse-Z 属于现有 Pico-GS 能力。下列三项是待验证的独立增量假设。

| 编号 | 候选增量与假设 | 首选对照 | 比较指标 |
|---|---|---|---|
| R01 | Tile 全覆盖快速路径可减少重复边测试 | high_coverage、large、sliver | Draw 周期、候选测试数、覆盖与片元数 |
| R02 | 分层粗粒度深度拒绝可减少被遮挡区域的片元工作 | occlusion_zreject、low_coverage | Draw 周期、Hi-Z 拒绝、像素级 Z 测试及 VRAM 事务 |
| R03 | 保持提交语义的 Tile 局部性调度可降低 Color/Z Cache 行替换 | locality_coherent、locality_scattered、blend_add_dest | Draw 周期、Cache 命中率、VRAM 事务与字节数 |

每个对照记录 B0 与候选 Git SHA、工具版本、场景 SHA-256、时钟配置、测量窗、B0 周期、候选周期、输出一致性、资源与时序代价。两侧完成实测与一致性校验后再填写周期比值，信号缺口保留为空。当前交付只有实验入口和对照模板，候选实现与比值待后续填写。
