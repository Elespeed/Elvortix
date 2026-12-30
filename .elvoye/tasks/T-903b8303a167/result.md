# Elvortix GPU V02b/V03 联合验收与科研基线交付报告（Issue #30）

- **总控单**：Issue #30（`msg-20261230-elvortix-v02b-v03-01`，关联子单 #24 A / #25 B / #26 C / #27 D / #28 E / #29 F，承接 #23 / `T-4e2fd0571c07` 与 #10）
- **Elvoye 任务与会话**：`T-903b8303a167`（`actor=gemini`, `runtime=t3-code`, `role=coordinator`, `session=sess-e10b73466e57`）
- **候选分支与基线**：`gpu-development/v02b-v03`（基于冻结候选 `gpu-verification/v01-v02-framework@ebcda29a078c15e6f3be6bea86cb6d5944f068ab`，未合入 `main`，未强推，未触碰 `main` 工作区，未修改生产 RTL 与 `FRAME_DUMP_LIMIT(0)`）
- **最终代码验收提交**：`93e3e576949d30530be203da96c31d180f5fcf0f`（本报告与 Elvoye 收尾提交紧随其后，不改动任何代码）

---

## 1. 六个子单交付、调度模型与提交索引（#24–#29）

本轮按「基米助手模式」与 `AGENTS.md` 分级规则实际并行调度 6 名独立 Codex 子代理（各自独占目录、独立会话线程），由基米负责共享接口冻结、验收、原子化提交与联合实测：

| 子单 | 模块 | 实际调度模型 / 推理级别 | 独立提交 SHA | 状态 | 核心产物 |
|---|---|---|---|---|---|
| 总控 #30 | 共享契约冻结 | Gemini Neon (Coordinator) | `2657d8d` | PASS | `sim/verification/spec/v02b_v03_interface_contract.md` |
| #24 A (P0) | 独立审核 R2 及基线冻结 | `gpt-6.2-sol` (Medium) | `4e2d3dd`、`f3edb63` | PASS_WITH_FINDINGS | `sim/verification/spec/r2_independent_audit_report.md` 及 4 处 R2 当前文档本机路径最小脱敏 |
| #25 B (P1) | V02b OBJ/Blender 场景桥接 | `gpt-6.2-sol` (Low) | `7cb2a21` | PASS | `tools/gpu_scene_bridge/`（含原创 `cube.obj`/`clip.obj`、6/6 单测） |
| #26 C (P1) | V02b 真实 RTL 回放与软件预览 | `gpt-6.2-sol` (Low) | `a0551b6` | PASS | `tools/gpu_viewer/`（离线 HTML 回放器、严格校验与无缺帧回填负例、13/13 单测） |
| #27 D (P0) | V03 被动性能采样与计数器 | `gpt-6.2-sol` (Medium) | `218aa9a` | PASS | `sim/verification/sv/gpu_verify_tb.sv`、`sim/verification/perf/`（`+PERF_EN=0\|1`、7/7 单测） |
| #28 E (P1) | V03 B0 负载矩阵与实验入口 | `gpt-6.2-sol` (Low) | `93e3e57` | PASS | `experiments/gpu_baseline/`（14 例分层负载、B0 runner、R01–R03 对照模板、2/2 单测） |
| #29 F (P1) | V03 FPGA OOC 资源/时序复核 | `gpt-6-luna` (High) | `6618f35` | BLOCKED（静态核查 PASS） | `fpga/vivado/ooc/ooc_baseline_report_v03.md`（Vivado 启动入口版本命令退出码 1 且无许可配置，未虚构综合数字） |

---

## 2. 联合验收与实测证据（全部绑定 `93e3e57` / Verilator 5.048）

### 2.1 A 独立审核摘要（#24）
- **裁决**：`PASS_WITH_FINDINGS`。确认 `ebcda29` 与 R2 代码验收 `58b9465` 执行代码一致，生产 RTL 仅含授权 PD-05 修复，`FRAME_DUMP_LIMIT(0)` 保持原值。
- **独立复测**：Python 单测 `39/39 PASS`、Verilator smoke `PASS`（12.30s）、双帧纹理跨页三平面与 C++ 逐位一致（24.20s，173,948 次协议检查零失败）、`pixel_flip` 故障注入双端退出 `1`。
- **正式管理状态**：明确记录历史 Task 01–03 delivery receipt 为 `incomplete`，V01 正式门禁未获证实，不以 Issue 报告 PASS 冒充正式 Elantio 门禁。
- **最小脱敏修正**：已在 `f3edb63` 对 4 个当前 R2 文档中的 5 处本机绝对路径完成最小脱敏，未改写 Git 历史。

### 2.2 V02b（B → 真实 RTL → C）多帧与 Scanout 联合实测（#25 + #26）
- **场景**：B 生成的确定性 6 帧旋转立方体动画 `rotating_cube_6f`（72 三角形，`scene_sha256 = 60120355cb0a29dce0fa7e185a6eb93088a564076cebc34b0ff9cbd109ccc542`，第 1 帧启用完整 RGB332 scanout 检查）。
- **逐帧逐位比对（真实 RTL vs 独立 C++ 定点参考）**：**6/6 帧全零差异（`PASS`）**：
  - Frame 1：RGB565 `0x3202a794` (`diff=0`)、Z16 `0x4d399d19` (`diff=0`)、**RGB332 640×480 Scanout `0x7d4453c0` (`diff=0`)**
  - Frame 2–6：全部 RGB565 / Z16 `diff=0`（CRC32 与 C++ 逐位一致）。
- **C 双源回放器（`gpu_viewer.py --mode compare`）**：**`PASS`**
  - `rtl_simulation`：6 帧严格校验全过（字节数/CRC32/页属/命令流一致），`render_cycles = 2,027,160`，宿主仿真墙钟 `30.03s`，导出开销 `0.33s`，离线播放 `6 FPS`（**离线播放 FPS，非 RTL 实时 FPS**）。
  - `software_reference`：6 帧参考预览渲染 `2.94s`（软件 `2.04 FPS`），导出 `0.33s`；与真实 RTL 来源严格分离，负例单测验证缺帧/错字节/错 CRC/重复帧/非 PASS 均退出 `1` 且绝不回填参考帧。
- **同步多帧性能采样（D）**：72 个三角形全部捕获，候选像素效率 `78.14%`，Cache 命中率 `94.87%`，Z 拒绝率 `25.80%`。

### 2.3 V03（D → E）被动性能采样与 14 例 B0 实测基线（#27 + #28）
- **D 逐字节等价与锚点验证**：
  - `+PERF_EN=0` vs `+PERF_EN=1` 的 `rgb565.bin` / `z16.bin` / `rgb332.bin` / `hw_events.jsonl` / `result.json` **逐字节完全一致**（各 73,730 项 R2 协议检查零失败）。
  - 手算锚点与异步双帧（271,733 项检查）全部吻合；`tile_full_cover_count` 如实标 `null`（`unimplemented_in_rtl`），`hiz_enabled = false`、`hiz_reject_count = 0`。
- **E 首轮 B0 14 例真实 RTL 性能基线**（绑定 `93e3e57`，50 MHz core / 25 MHz pixel，总耗时 `1m28s`，**14/14 PASS**，完整表格见 `experiments/gpu_baseline/results/b0_benchmark_results.csv` 与 `b0_benchmark_results.md`）：

| 用例 | 三角形数 | Draw 周期 | Core-Only 周期 | End-to-End 周期 | 候选效率 | 有效片元/Draw周期 | Z 拒绝率 | Cache 命中率 | 宿主秒 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `small` | 1 | 1,015 | 127,619 | 840,058 | 46.88% | 0.0443 | 0.0% | 91.11% | 3.535 |
| `medium` (scanout) | 1 | 29,533 | 158,310 | 2,520,004 | 88.55% | 0.0542 | 0.0% | 95.29% | 10.788 |
| `large` | 1 | 266,146 | 397,752 | 840,050 | 95.95% | 0.0527 | 0.0% | 95.66% | 4.047 |
| `sliver` | 1 | 7,684 | 135,719 | 840,098 | **24.70%** | 0.0211 | 0.0% | 83.13% | 3.685 |
| `degenerate` | 1 | **10** | 126,368 | 840,107 | N/A (0) | 0.0000 | N/A | N/A | 3.740 |
| `screen_edge` | 1 | 9,909 | 137,497 | 840,057 | 81.25% | 0.0485 | 0.0% | 93.90% | 3.659 |
| `low_coverage` | 1 | 3,144 | 130,363 | 840,073 | **24.40%** | 0.0261 | 0.0% | 82.93% | 3.495 |
| `high_coverage` | 2 | 1,309,200 | 1,440,806 | 1,680,074 | 97.71% | 0.0520 | 0.0% | 95.74% | 6.974 |
| `occlusion_zreject` | 2 | 16,362 | 143,531 | 840,139 | 77.92% | 0.0686 | **50.0%** | 94.43% | 3.773 |
| `checker_textured` | 1 | 13,891 | 141,479 | 840,143 | 77.92% | 0.0404 | 0.0% | 94.65% | 3.628 |
| `blend_add_dest` | 2 | 1,914 | 128,518 | 840,095 | 46.88% | 0.0470 | 0.0% | 96.19% | 3.797 |
| `locality_coherent` | 8 | **6,426** | 133,030 | 840,089 | 46.88% | 0.0560 | 0.0% | **98.89%** | 3.529 |
| `locality_scattered` | 8 | **9,128** | 136,426 | 840,090 | 46.88% | 0.0394 | 0.0% | **91.11%** | 3.692 |
| `backpressure_stall` | 1 | 1,015 | 127,619 | 840,153 | 46.88% | 0.0443 | 0.0% | 91.11% | 3.553 |

### 2.4 最终集成回归门禁（绑定 `93e3e57`）
- **全量 Python 单元测试**：**67/67 PASS**（32s：`B=6/6`, `C=13/13`, `D=7/7`, `E=2/2`, 原有 `R2=39/39`）。
- **轻量 Smoke 门禁**：`gpu_verify_smoke seed=1` **PASS**（exit 0）。
- **故障注入负例门禁**：`gpu_verify_smoke seed=1 +NEG_MODE=pixel_flip` **如期捕获**（exit 1）。

---

## 3. 现有 Pico-GS 能力、实测瓶颈与下一步 R01–R03 / Task 04 推荐排序

### 3.1 现有 B0（Pico-GS）已具备能力
- 增量边函数光栅化、4×4 Tile 级几何拒绝（`EW_TILE_TEST && tile_rejected`）、零面积退化三角形快速跳过（10 cycles）、Reverse-Z 16-bit 深度缓冲、4×4 Tile 物理映射的 Color/Z Cache（高局部性下命中率达 95%–99%）、双周期 Combiner 与棋盘纹理/透视校正。

### 3.2 B0 实测核心瓶颈
1. **单片元串行像素流水线瓶颈（首要瓶颈）**：大/高覆盖三角形下有效吞吐仅 `0.052–0.054 frag/draw_cycle`（约 18–19 cycles/像素），成为帧绘制周期的绝对主导项。
2. **细长/稀疏三角形扫描低效**：`sliver` / `low_coverage` 候选效率跌至 `24.4%–24.7%`，且硬件尚未实现 Tile 全覆盖快速路径（`tile_full_cover_count = unimplemented_in_rtl`）。
3. **无早期深度剔除（Hi-Z 关闭）**：`occlusion_zreject` 50% 被拒片元仍需进入串行像素流水线完成逐像素 Z 读/比较。
4. **跨 Tile 局部性敏感**：相同 8 三角形，分散访问较聚集访问使 Cache 命中率从 `98.89%` 降至 `91.11%`，draw 周期增加 `+42.0%`。

### 3.3 下一步推荐排序（暂不提前启动）
1. **优先项 1（R01 / 像素流水线与光栅化吞吐解耦）**：解除 `pixel_pipeline` 单片元在途串行阻塞并结合 Span/Tile 全覆盖快速路径，直接解决 18–19 cycles/px 的首要吞吐瓶颈与细长三角形 24% 候选效率问题。
2. **优先项 2（R02 / 轻量级 Tile Hi-Z 早期剔除）**：利用现有 4×4 Tile 结构在光栅化/片元发射前拦截被遮挡 Tile，避免 50% 无效片元消耗像素流水线与 Z-cache 带宽。
3. **优先项 3（R03 / Tile 调度与存储局部性优化 + F 补跑 OOC 综合）**：在修复本机 Vivado 2020.2 启动/许可环境后先补齐 B0 的真实 OOC 资源/时序基线，再以 B0/R01/R02 实测对比推进存储与 SoC 集成（Task 04）。

---

## 4. 未测范围与已知限制
- **FPGA OOC 综合（#29 F）**：当前宿主 Vivado 2020.2 `vivado -version` 退出码 1 且未配置许可变量，实际综合状态为 `BLOCKED`，无实测资源/时序数字。
- **Blender 实机导出**：`blender_export_mesh.py` 已验证缺少 Blender 时的清晰提示，未在真实 Blender 进程内执行导出。
- **未授权范围**：本轮未跑全量随机 Campaign（沿用 R2 冻结基线与本轮小规模定向验证）、未跑 ModelSim/四态仿真、未接入 SoC、未做 CPU/DDR 迁移、未合入 `main`。
