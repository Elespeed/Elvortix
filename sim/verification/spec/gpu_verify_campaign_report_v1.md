# Elvortix GPU 验证框架与限时专项回归验收报告（v1）

- **总控单**：Issue #17（关联子单 #12 A / #13 B / #14 C / #15 D / #16 E，承接 #10 V01 与 #8 候选 `b3a90f1`）
- **候选分支**：`gpu-verification/v01-v02-framework`（基于 `main@1da249b` + `#8` GPU 技术文件 `b3a90f1`，保留新版 Elantio 0.1.0 / Elvoye V1 与基线 `FRAME_DUMP_LIMIT(0)`，未合入 `main`，未开展 SoC 集成）
- **工具链版本**：Verilator `5.048`（WSL）、`g++ 11.4.0`（WSL）、Python `3.13`（Windows）/ `3.10.12`（WSL）
- **Elvoye 任务**：`T-776f1aae9a11`（`session=sess-7b31c56b74d3`）

---

## 1. 入口说明与分级回归策略

- **唯一配置源**：`elantio.toml`（保留 `main` 原有 3 个目标，原样迁入 6 个 `pico_gs` 核心单测 + 4 个 `gpu_subsystem` 目标，新增 `gpu_verify_smoke`）。
- **日常默认 Smoke（唯一默认 Task 验收门禁）**：
  ```powershell
  python -B sim/verification/runner/run_gpu_verify.py --profile smoke --out-dir <out_dir>
  ```
  或通过 Elantio：
  ```powershell
  elantio run gpu_verify_smoke --config elantio.toml --execution-target wsl
  ```
- **独立专项/扩展入口（仅用户主动发起专项时执行）**：
  - 原 10 项全量目标：`python -B sim/verification/runner/run_gpu_verify.py --targets pico_gs_tag_bram_smoke,pico_gs_early_z_smoke,pico_gs_zbuf_uninit_smoke,pico_gs_color_tile_cache_smoke,pico_gs_dither_smoke,pico_gs_rasterizer_smoke,gpu_subsystem_vram,gpu_subsystem_axi,gpu_subsystem_frame_sync,gpu_subsystem_frame_async --jobs 2 --out-dir <out_dir>`
  - 完整限时专项（定向 + 多 seed 随机 + 双时钟多帧压力 + 2 轮覆盖缺口补测）：
    ```powershell
    python -B sim/verification/runner/run_campaign.py --out-dir <campaign_dir> --runner-out-dir <cache_runs_dir> --random-seeds 12 --stress-count 5 --gap-rounds 2 --time-budget-sec 3600
    ```
  - 失败重放（按需开启 VCD）：
    ```powershell
    python -B sim/verification/runner/run_gpu_verify.py --out-dir <out_dir> --replay <case_result.json> --vcd
    ```
  - 断点续跑 / 失败重跑（严格校验依赖哈希与 git SHA，绝不复用过期 PASS）：
    ```powershell
    python -B sim/verification/runner/run_gpu_verify.py --out-dir <out_dir> --resume <manifest.json>
    python -B sim/verification/runner/run_gpu_verify.py --out-dir <out_dir> --rerun-failed <manifest.json>
    ```

---

## 2. 子单交付状态汇总（#12–#16）

| 子单 | 模块 | 提交 SHA | 核心产物 | 验收状态 |
|---|---|---|---|---|
| #12 A | 回归入口、编译复用与断点续跑 | `5ec58f3` | `elantio.toml`, `sim/verification/runner/{run_gpu_verify.py,verify_runner.py,run_campaign.py}` | **PASS**（10/10 缓存/失效/超时/失败/续跑自测通过） |
| #13 B | SV 事务、被动协议监视与帧比对 | `19b8508` | `sim/verification/sv/*.sv`, `fpga/verilator/filelist/tb_gpu_verify_tb.f` | **PASS**（同步/异步/外部 `.cmd` + 随机反压全绿；`pixel_flip`/`proto_bresp`/`proto_bad_cmd` 负例均退出 1） |
| #14 C | C++17 独立定点参考渲染器 | `b7a4cfc` | `sim/verification/ref_cpp/{renderer.cpp,main.cpp,test_ref_cpp.cpp,SEMANTICS.md}` | **PASS**（零告警编译，8/8 组自测全绿，与 RTL/Python 冻结样例逐位一致） |
| #15 D | Python 精确数学模型与几何生成器 | `9ee73f0` | `sim/verification/ref_py/{exact_model.py,scene_gen.py,scene_to_cmd.py,test_ref_py.py,vectors/*}` | **PASS**（9/9 单测通过，种子确定性/几何多样性/手算向量全绿） |
| #16 E | 功能覆盖、压力生成与失败缩减 | `8998077` | `sim/verification/coverage/{coverage_model.py,stress_gen.py,gap_filler.py,failure_reducer.py,ppm_diff.py}` | **PASS**（7/7 单测通过；真实 RTL+C++ 缩减 `DEFECT-01` 从 6 命令缩至 3 命令） |

---

## 3. 实测时间与版本绑定结果

### 3.1 单帧端到端贯通与受控负例（冻结样例 `sample_scene_v1.json`）

- **三方逐位一致 CRC32**（RTL `gpu_subsystem_top` == C++ 定点参考 == Python 精确数学参考）：
  - `RGB565 = 0xca7c8b86`、`Z16 = 0x3a202678`、`RGB332 = 0xce5d9af0`（覆盖 215 像素，视频时序差异 0）
- **冷/热构建与运行耗时**：
  - `gpu_verify_smoke` 冷构建：`build=56.52s`, `run=7.69s`（`PASS`, `exit=0`）
  - `gpu_verify_smoke` 热复用（外部 `.cmd` + C++ golden + 随机 AXI 反压）：`build=0.00s`（`cache_hit=true`）, `run=7.72s`（`PASS`, `exit=0`）
  - 受控负例 `pixel_flip`：`FAIL`（`exit=1`，精确报告 `FIRST_DIFF frame_id=1 plane=RGB565 x=10 y=20 got=0x001e expected=0x001f cmd_seq=23`）
  - 受控负例 `proto_bresp` / `proto_bad_cmd`：`FAIL`（`exit=1`，被动协议监视器捕获 `BVALID/BRESP changed under backpressure` / `write SLVERR`）

### 3.2 原 10 项基线 GPU 目标（`DEFECT-01` 修复前后均实跑）

| 目标 | 修复前 (`9a440ae`) | 修复后 (`04fddf9`) |
|---|---|---|
| `pico_gs_tag_bram_smoke` | PASS | PASS |
| `pico_gs_early_z_smoke` | PASS | PASS |
| `pico_gs_zbuf_uninit_smoke` | PASS | PASS |
| `pico_gs_color_tile_cache_smoke` | PASS | PASS |
| `pico_gs_dither_smoke` | PASS | PASS |
| `pico_gs_rasterizer_smoke` | PASS | PASS |
| `gpu_subsystem_vram` | PASS | PASS |
| `gpu_subsystem_axi` | PASS | PASS |
| `gpu_subsystem_frame_sync` | PASS | PASS |
| `gpu_subsystem_frame_async` | PASS | PASS |
| **合计** | **10/10 PASS**（74s） | **10/10 PASS** |

> 其余 3 项旧 SoC/sketch 目标（`scene_cmd_fifo_smoke`, `sketch_book_smoke`, `sketch_soc_smoke`）按范围约束标记为 **NOT_RUN**（不做 SoC 集成）。

### 3.3 限时专项回归结果（44 例：10 定向 + 12 随机 + 5 双时钟多帧压力 + 17 缺口补测）

| 阶段 | 修复前 (`9a440ae`, 261.8s) | 修复后 (`04fddf9`, 271.4s) | 说明 |
|---|---|---|---|
| 定向几何（10 例） | 7 PASS / 3 FAIL | **8 PASS / 2 FAIL** | `directed_degenerate` 修复转绿；剩余 2 例均含纹理（`DEFECT-02 / PD-05`） |
| 多 Seed 随机（12 例） | 1 PASS / 11 FAIL | **4 PASS / 8 FAIL** | 全部非纹理随机 seed 转绿；8 例失败均含纹理（`DEFECT-02 / PD-05`） |
| 双时钟多帧压力（5 例，2–5 帧） | **5 PASS / 0 FAIL** | **5 PASS / 0 FAIL** | 16 层重叠、随机反压、`clear_keep_z`、`sync/async`、复位探针全绿 |
| 覆盖缺口补测（17 例，第 1 轮即收清） | 16 PASS / 1 FAIL | **17 PASS / 0 FAIL** | `gap_r1_geometry_degenerate_screen_edge` 修复转绿 |
| **总计（44 例）** | 29 PASS / 15 FAIL | **34 PASS / 10 FAIL** | **0 协议错误**（累计百万级 AXI 握手校验）；10 例 FAIL 100% 归因于待决 `DEFECT-02 / PD-05` |

---

## 4. 需求覆盖矩阵（实测观测）

| 需求域 | 总组合数 | Hit（已执行且观测） | Passed | Uncovered | Unreachable | 不可达依据 |
|---|---:|---:|---:|---:|---:|---|
| `GPU-GEOMETRY`（7 几何 × 3 边界） | 21 | 21 | 19 | 0 | 0 | — |
| `GPU-DEPTH`（6 深度 × 2 写回） | 12 | 12 | 12 | 0 | 0 | — |
| `GPU-AXI`（6 反压 × 5 命令） | 30 | 30 | 22 | 0 | 0 | — |
| `GPU-PAGE`（2 时钟 × 4 换页/清屏） | 8 | 8 | 8 | 0 | 0 | — |
| `GPU-Z-GATE`（4 禁用深度模式） | 4 | 0 | 0 | 0 | 4 | AXI 门禁以 `BAD_Z_MODE + SLVERR` 拒绝（已在 `gpu_subsystem_axi` 与负例验证） |
| **合计** | **75** | **71 / 71 (100%)** | **61 / 71** | **0** | **4** | 剩余 10 项 `hit` 未 `passed` 均因同场景含 `DEFECT-02` 纹理命令 |

---

## 5. 缺陷发现、修复与误差分析

### 5.1 已修复 RTL 缺陷：`DEFECT-01`（零面积退化三角形泄漏）

- **位置**：`rtl/gpu_pico/components/rasterizer/src/rasterizer.sv:971-978`
- **根因**：`raster_recip_area` 仅在 `S_RECIP_WAIT` 拍随 `valid_out` 同拍拉高一周期 `recip_area_degenerate`（`s1_is_zero && s1_valid`）。原状态机在 `S_RECIP_WAIT` 无条件转入 `S_RECIP_DONE`，次拍再判别 `recip_area_degenerate` 时信号已回落为 `0`，导致零面积退化三角形被写入 Setup FIFO 并沿共线段光栅化出冗余像素。
- **修复前最小复现与自动缩减**：`failure_reducer.py` 经 28 次真实 RTL+C++ 调用将 `directed_degenerate` 从 6 命令缩减至 3 命令，保留签名 `RGB565 (16, 17) got=0xf800 expected=0x0000` 并产出 `diff_frame_1.ppm`。
- **隔离修复提交**：`04fddf9`（`S_RECIP_WAIT` 收到 `recip_area_valid_out` 时直接根据 `recip_area_degenerate` 分支回 `S_IDLE`）。
- **复测证据**：最小复现由 `FAIL(exit=1)` 转为 `PASS(exit=0, rgb565_diff=0, z16_diff=0)`；`rasterizer.sv` 修改自动触发 A 的 Verilator 缓存失效重编译；原 10 项基线目标 10/10 PASS；`directed_degenerate`、`gap_r1_geometry_degenerate_screen_edge` 及全部非纹理随机用例全部转绿。

### 5.2 待决 RTL 集成缺陷：`DEFECT-02 / PD-05`（`pico_gs_core_top.sv` 纹理 U/V 对调）

- **位置**：`rtl/gpu_pico/pico_gs_core_top.sv:591-592`
- **证据**：`raster_edge_walk.sv:108,636` 明确打包 `frag_uv0 = {U[31:16], V[15:0]}`，而 `pico_gs_core_top.sv:591-592` 将 `.frag_u0` 错接 `[15:0]`、`.frag_v0` 错接 `[31:16]`，导致所有非对称纹理坐标与 2×2 象限 `{v[0], u[0]}` 转置（如 `directed_textured_blend` `(12,12) RTL=0xffff vs C++=0x001f`）。
- **为何本轮暂不静默修改**：Task 03 基线测试 `sim/test/gpu_subsystem/gpu_subsystem_frame_tb.sv:213,248` 已按对调语义编写参考模型；直接改动 `pico_gs_core_top.sv` 会破坏原 10 项基线目标中的 `gpu_subsystem_frame_sync/async`。按总控纪律，本轮不破坏基线、不放宽 C++/Python 检查，将该缺陷与建议修复（同步更正 `pico_gs_core_top.sv:591-592` 与 `gpu_subsystem_frame_tb.sv:213,248`）明确上报待宿主裁决。

### 5.3 Python 精确数学 vs 定点参考误差分布（独立诊断）

在 22 例定向+随机场景的 C++ 定点参考 vs Python 有理数精确模型比对中：
- `quantization_error`（1-LSB 量化误差）：累计 59 像素（如 `directed_occlusion_order` 1 像素 Z 斜率 1-LSB，RTL 与 C++ 逐位一致）；
- `PD-04` 倒数 LUT 边界差异：如 `random_s1002`/`random_s1003` 各 10 像素在交叉 Z 斜率等深边界受 `recip_area` LUT 1-LSB 影响翻转深度判定（RTL 与 C++ 逐位一致 PASS）；
- 未发现任何因浮点容差掩盖的隐藏定点差异。

---

## 6. 已知限制与未测空间

1. **未测空间**：未测 `dither_en=1` 大规模随机（仅单测与静态/定向路径验证）、未测 `FB_CONTROL` scissor（当前硬件悬空未导出主机接口）、未测 SoC/CPU 并发总线访问与板级综合时序、未测纹理 `CLAMP`/`MIRROR` 组合与高透视畸变极限 `Q -> 0`（除 C++ 单测外）。
2. **基线门禁与旧工具说明**：`main` 已升级至官方 Elantio 0.1.0 + Elvoye V1，历史 `#8` 的 `.verilantern` receipt 保留在 `b3a90f1` 供审计，本候选分支未改写 `.elantio/` 受管状态。
