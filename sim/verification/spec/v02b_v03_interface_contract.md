# Elvortix GPU V02b/V03 共享接口契约与写入者分工（Issue #30 / #24–#29）

- **契约版本**：`1`（沿用并扩展 `gpu_verify_contract_v1.md` 与 `r2_interface_contract.md`，不破坏已有 R2 语义）
- **基线提交**：`gpu-verification/v01-v02-framework @ ebcda29a078c15e6f3be6bea86cb6d5944f068ab`（R2 代码验收 `58b9465837f3e026e5f6e025f9c36e0945cd3683`）
- **独立工作树与分支**：独立工作树（分支 `gpu-development/v02b-v03`），严禁触碰原 `main` 工作区、不合入 `main`、不强推、不修改 `FRAME_DUMP_LIMIT(0)`、不修改生产 RTL 算法。

---

## 1. 唯一写入者与目录归属（严禁跨界覆写）

| 子单 | 角色 | 模型分级 | 唯一写入范围 |
|---|---|---|---|
| 总控 (#30) | 基米（Coordinator） | Gemini Neon | `sim/verification/spec/v02b_v03_interface_contract.md`、共享 runner 集成配置（`sim/verification/runner/`）、`.elvoye/tasks/`、集成分支合入与验收 |
| #24 A (P0) | 独立审核 R2 及基线冻结 | `gpt-6.2-sol` (Medium) | **仅写独立审核文档**：`sim/verification/spec/r2_independent_audit_report.md`（不修改生产 RTL、不修改 SV/Python 实现；如发现缺陷先提报基米） |
| #25 B (P1) | Blender/OBJ 场景桥接与动画烘焙 | `gpt-6.2-sol` (Low) | 独占 `tools/gpu_scene_bridge/`（含单元测试、原创小型几何资产、文档） |
| #26 C (P1) | 真实 RTL 帧回放与软件预览 | `gpt-6.2-sol` (Low) | 独占 `tools/gpu_viewer/`（含单元测试、离线 HTML/轻量回放器、一键演示脚本与文档；不改共享 SV） |
| #27 D (P0) | 被动性能采样与微架构计数器 | `gpt-6.2-sol` (Medium) | 唯一修改 `sim/verification/sv/`（保持默认等价、不降级 R2 检查），独占 `sim/verification/perf/`（含契约说明、解析器与单测） |
| #28 E (P1) | 毕设基线负载矩阵与性能实验入口 | `gpt-6.2-sol` (Low) | 独占 `experiments/gpu_baseline/`（含场景生成器、B0 实验 runner、perf 报告生成器与单测；不改 D 的 SV） |
| #29 F (P1) | FPGA 资源与时序基线复核 | `gpt-6-luna` (High) | 仅写分析/基线报告 `fpga/vivado/ooc/ooc_baseline_report_v03.md`（必要时仅做最小脚本兼容修正 `fpga/vivado/ooc/*.tcl`，禁止为达标改 RTL 或掩盖路径） |

---

## 2. B → C 共享接口：`scene v1` + `frame_manifest v1`

1. **场景格式**：沿用 `sim/verification/spec/sample_scene_v1.json`（`schema_version: 1`），经现有 `sim/verification/ref_py/scene_to_cmd.py` 转为 `.cmd`。
2. **帧清单 `frame_manifest.json`（`schema_version: 1`）**：由 B 产出，C 消费：
   ```json
   {
     "schema_version": 1,
     "sequence_id": "rotating_cube_6f",
     "scene_file": "rotating_cube_6f_scene.json",
     "scene_sha256": "<hex>",
     "source_asset": "assets/cube.obj",
     "frame_count": 6,
     "resolution": [320, 240],
     "scanout_resolution": [640, 480],
     "frames": [
       {
         "frame_id": 1,
         "pose": {"rot_deg": [0.0, 0.0, 0.0], "translate": [0.0, 0.0, 3.0]},
         "triangle_count": 12,
         "check_video": true,
         "notes": "frame 1 with scanout verification"
       }
     ]
   }
   ```
3. **来源严格区分（C 强制要求）**：
   - `source_kind` 必须显式区分 `"software_reference"`（参考模型快预览）与 `"rtl_simulation"`（真实 Verilator RTL 导出 `frame_<id>_rgb565.bin` / `z16.bin` / `rgb332.bin`）。
   - **禁止缺帧回填**：若 `rtl_simulation` 缺少某帧、字节数不匹配（RGB565/Z16 ≠ `153600`、RGB332 ≠ `307200`）、CRC32 不匹配、帧序号重复/缺失或 `result.json` 状态非 `PASS`，必须明确判错并高亮，禁止用参考模型帧填补。

---

## 3. D → E 共享接口：被动性能采样 `perf_summary.json`（`schema_version: 1`）

1. **仿真开关与逐位等价**：
   - `gpu_verify_tb.sv` 增加被动性能监视开关 `+PERF_EN=0|1`（默认 `0` 保持零额外开销，置 `1` 时启用被动只读采样并写出 `perf_summary.json` 与可选 `perf_triangles.jsonl` 到 `+OUT_DIR`）。
   - 必须通过同一场景 `+PERF_EN=0` 与 `+PERF_EN=1` 的 `rgb565.bin` / `z16.bin` / `rgb332.bin` / `hw_events.jsonl` 逐位等价测试。
2. **输出文件与最小字段（`gpu_dir/perf_summary.json`）**：
   ```json
   {
     "schema_version": 1,
     "perf_enabled": true,
     "clock_mode": "sync",
     "core_clk_mhz": 50.0,
     "pixel_clk_mhz": 25.0,
     "total_cycles": 0,
     "phase_cycles": {
       "init": 0,
       "clear": 0,
       "draw": 0,
       "flush": 0,
       "present": 0,
       "idle": 0
     },
     "geometry": {
       "triangles_submitted": 0,
       "triangles_accepted": 0,
       "triangles_degenerate_skipped": 0,
       "triangles_retired": 0,
       "bbox_candidates_tested": 0,
       "bbox_pixels_covered": 0,
       "fragments_emitted": 0,
       "fragments_accepted": 0,
       "tile_reject_count": null,
       "tile_full_cover_count": null,
       "hiz_reject_count": 0,
       "hiz_enabled": false
     },
     "pixel_pipeline": {
       "z_tests": 0,
       "z_pass": 0,
       "z_reject": 0,
       "z_writes": 0,
       "color_writes": 0,
       "blend_or_dst_reads": 0
     },
     "memory": {
       "vram_rd_req": 0,
       "vram_rd_ack": 0,
       "vram_wr_req": 0,
       "vram_wr_ack": 0,
       "vram_wr_bytes": 0,
       "vram_rd_bytes": 0,
       "vram_stall_cycles": 0,
       "cache_hits": null,
       "cache_misses": null,
       "cache_flushes": null
     },
     "scanout": {
       "fifo_min_level": null,
       "fifo_underrun_count": 0,
       "active_pixels": 0
     },
     "axi_backpressure": {
       "aw_wait_cycles": 0,
       "w_wait_cycles": 0,
       "b_stall_cycles": 0,
       "r_stall_cycles": 0
     },
     "signal_availability": {},
     "frames": [],
     "triangles_file": "perf_triangles.jsonl"
   }
   ```
   - **口径铁律**：任何在当前 RTL 中没有真实可观测信号的字段，值必须为 `null` 并在 `signal_availability` 中注明原因（如 `"unimplemented_in_rtl"` 或 `"not_observable"`），禁止伪造估算值；`hiz_enabled` 固定为 `false`，不得将几何/Tile 剔除冒充 Hi-Z reject。
   - `frames` 数组按帧记录与顶层同结构的分帧计数器与周期窗（`frame_id`, `start_cycle`, `end_cycle`, `core_only_cycles`, `end_to_end_cycles`, `phase_cycles`, `geometry`, `pixel_pipeline`, `memory`, `scanout`）。
   - `perf_triangles.jsonl` 按三角形记录 `cmd_seq`, `frame_id`, `submit_cycle`, `retire_cycle`, `cycles`, `candidates_tested`, `pixels_covered`, `fragments_emitted`, `z_tests`, `z_reject`, `vram_wr_ack` 等。

---

## 4. 仿真与编译资源纪律

- 默认复用同一份 Verilator 构建产物，禁止多个子代理同时触发重型全量 Verilator 重编译。
- 本轮未授权全量随机 Campaign，仅运行轻量 smoke 与必要的小规模定向验证/性能基准。
- 所有提交均在独立工作树的 `gpu-development/v02b-v03` 分支上完成。
