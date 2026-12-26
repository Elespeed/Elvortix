# Elvortix GPU 验证第二轮专项回归验收报告（R2）

- **总控单**：Issue #23（关联子单 #18 A / #19 B / #20 C / #21 D / #22 E，承接第一轮 #17 与 `T-776f1aae9a11`）
- **候选分支**：`gpu-verification/v01-v02-framework`（工作树 `D:\FPGA\Elvortix-gpu-verify`，保留历史报告 `gpu_verify_campaign_report_v1.md`、Elantio 0.1.0 / Elvoye V1 与基线 `FRAME_DUMP_LIMIT(0)`；未合入 `main`，未强推，未触碰 `main` 工作区，未开展 SoC 集成）
- **Elvoye 任务**：`T-4e2fd0571c07`（`actor=gemini`, `runtime=t3-code`, `role=architect`, `session=sess-095da748904b`）
- **最终验收代码提交**：`58b9465837f3e026e5f6e025f9c36e0945cd3683`（文档与 Elvoye 收尾提交紧随其后，不改动 RTL/SV/参考模型）

---

## 1. 子单交付与提交索引（#18–#22）

| 子单 | 模块 | 提交 SHA | 核心产物与验收结论 | 状态 |
|---|---|---|---|---|
| #23 准备 | 冻结旧集与 R2 契约 | `0cb8e39` | `sim/verification/spec/{r1_frozen_44_manifest.json,r2_interface_contract.md}` | **PASS** |
| #18 A | PD-05 / DEFECT-02 纹理 U/V 修复 | `afd3dfd` | `rtl/gpu_pico/pico_gs_core_top.sv:591-592`、`sim/test/gpu_subsystem/gpu_subsystem_frame_tb.sv:213,248`、`gpu_verify_contract_v1.md`、`verify_defect02_uv.py`、`uv_orientation_r2.json`；修前红、修后绿、故意对调捕获三证齐全 | **PASS** |
| #19 B | 硬件事件实测覆盖率 | `c44ef2b`, `1186c98` | `sim/verification/sv/{gpu_axi_monitor.sv,gpu_verify_tb.sv,gpu_scoreboard.sv,gpu_verify_pkg.sv}` 输出 `hw_events.jsonl`；`sim/verification/coverage/{hw_coverage.py,test_hw_coverage.py}` 7/7 单测通过（含缺事件、零停顿反压、命中但比对失败三类负例） | **PASS** |
| #20 C | 逐帧三方比对与精确诊断 | `1f23cc3`, `58b9465` | `sim/verification/ref_py/{frame_comparator.py,test_frame_comparator.py}` 11/11 单测通过（跨页多帧正例、第二帧单像素翻转、末帧缺失、重复帧、错页、缺平面、截断、视频时序差、Python 异常不吞错） | **PASS** |
| #21 D | 纹理边界、抖动与透视极限场景 | `dc27776`, `173fbf1`, `58b9465` | `sim/verification/ref_py/{r2_edge_scenes.py,test_r2_edge_scenes.py,exact_model.py,vectors/r2_edge_manifest.json}`；15 场景（12 硬件可达 + 3 未定义/超限），48/48 手算锚点与 RTL/C++/Python 校验一致，5/5 单测通过 | **PASS** |
| #22 E | 统一入口、旧集复测与扩展随机 | `b363497` | `sim/verification/runner/run_r2_campaign.py`（冻结 44 例 + 12 边界 + 3 负例 + 200 独立随机种子，场景哈希去重、断点续跑与非零退出码） | **PASS** |

---

## 2. 实测计数总览（单一最终候选 `58b9465`）

| 分组 | 计划/总数 | 已通过 (PASS) | 失败 (FAIL) | 阻塞 (BLOCKED) | 未运行 (NOT_RUN) | 耗时 | 备注 |
|---|---:|---:|---:|---:|---:|---:|---|
| 原 10 项基线 GPU 目标 | 10 | **10** | 0 | 0 | 0 | 66.0s | `afd3dfd` 后 RTL 与基线 TB 未再改动，依赖有效 |
| 冻结 R1 44 例专项（`frozen44`） | 44 | **44** | 0 | 0 | 0 | 275.4s | 原 10 例纹理失败 **10/10 全部转绿**，`directed_degenerate` 保持 PASS |
| 新增 R2 边界场景（`edge` 硬件可达） | 12 | **12** | 0 | 0 | 0 | 99.7s | 另 3 例（`q_0` undefined，`q_-1`/`q_65536` unsupported）明确标为非硬件可达 |
| 受控故障注入负例（`neg`） | 3 | **3** | 0 | 0 | 0 | 9.8s | `pixel_flip` / `proto_bresp` / `proto_bad_cmd` 全部退出码 1 被捕获 |
| 扩展随机种子（`ext_random`, 20001–20200） | 200 | **200** | 0 | 0 | 0 | 816.2s | **200 个唯一场景哈希 / 0 重复**，未运行种子 **0** |
| Python 单元测试（5 组） | 39 | **39** | 0 | 0 | 0 | 8.6s | `coverage` 14 项 + `ref_py` 25 项 |
| 旧 SoC / sketch 目标（范围外） | 3 | 0 | 0 | 0 | **3** | — | `scene_cmd_fifo_smoke`, `sketch_book_smoke`, `sketch_soc_smoke`（不做 SoC 集成） |

- **累计周期级被动 AXI4-Lite 协议检查**：**44,446,552 次检查，0 次失败（0 协议错误）**。
- **单次总控回归总耗时**：**1202.74s（20 分 03 秒）**，复用单份 Verilator 编译缓存（热缓存构建耗时 `0.00s`）。

---

## 3. 原 10 例 R1 失败复测去向（冻结清单 `r1_frozen_44_manifest.json`）

| 冻结序号 | 用例名 | Seed | R1 状态 (`04fddf9`) | R2 状态 (`58b9465`) | RTL 退出码 | AXI 协议检查数 | 归因说明 |
|---:|---|---:|---|---|---:|---:|---|
| #01 | `directed_all_categories` | 15 | FAIL | **PASS** | 0 | 160,861 | PD-05/DEFECT-02 修复后逐位一致 |
| #10 | `directed_textured_blend` | 209 | FAIL | **PASS** | 0 | 93,969 | PD-05/DEFECT-02 修复后逐位一致 |
| #14 | `random_s1004` | 1004 | FAIL | **PASS** | 0 | 130,572 | PD-05/DEFECT-02 修复后逐位一致 |
| #15 | `random_s1005` | 1005 | FAIL | **PASS** | 0 | 276,131 | PD-05/DEFECT-02 修复后逐位一致 |
| #16 | `random_s1006` | 1006 | FAIL | **PASS** | 0 | 295,304 | PD-05/DEFECT-02 修复后逐位一致 |
| #18 | `random_s1008` | 1008 | FAIL | **PASS** | 0 | 149,980 | PD-05/DEFECT-02 修复后逐位一致 |
| #19 | `random_s1009` | 1009 | FAIL | **PASS** | 0 | 135,315 | PD-05/DEFECT-02 修复后逐位一致 |
| #20 | `random_s1010` | 1010 | FAIL | **PASS** | 0 | 159,183 | PD-05/DEFECT-02 修复后逐位一致 |
| #21 | `random_s1011` | 1011 | FAIL | **PASS** | 0 | 197,011 | PD-05/DEFECT-02 修复后逐位一致 |
| #22 | `random_s1012` | 1012 | FAIL | **PASS** | 0 | 331,967 | PD-05/DEFECT-02 修复后逐位一致 |

> 同步核验：`#03 directed_degenerate`（seed=202）与 `#30 gap_r1_geometry_degenerate_screen_edge`（seed=5103）均保持 **PASS**，`DEFECT-01` 无回退。

---

## 4. 硬件事件实测覆盖率汇总（#19 B，禁止继承旧结论）

所有命中均由 SV 被动监视器写出的 `hw_events.jsonl`（`axi_op`、`clear`、`present`、`triangle`、`depth_eval`）实测推导，场景仅声明意图：

| 统计口径 | 总映射点 | 场景意图 (`planned`) | 硬件实测命中 (`hw_hit`) | 校验通过 (`passed`) | 失败 (`failed`) | 未测 (`untested`) | 未观测 (`unobserved`) | 不可达 (`unreachable`) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 冻结 44 例 (`coverage_frozen44`) | 75 | 17 | **71** | **71** | 0 | 0 | 0 | 4 |
| 全量 256 正例 (`coverage_all`) | 75 | 17 | **71** | **71** | 0 | 0 | 0 | 4 |

- **4 项不可达点依据**：`depth_gate/{less,lequal,always,notequal}/z_test_on` — `RENDER_MODE` 写入由 `gpu_axi_lite_if` 门禁以 `BAD_Z_MODE + SLVERR` 拒绝，硬件不会执行比较（已由 `gpu_subsystem_axi` 与负例验证）。

---

## 5. 可复现入口、重放与断点恢复命令

- **日常轻量门禁（唯一默认 Task 验收门禁）**：
  ```powershell
  python -B sim/verification/runner/run_gpu_verify.py --profile smoke --out-dir <out_dir>
  ```
- **DEFECT-02 / PD-05 方向性专项证明（含故意对调检查）**：
  ```powershell
  python -B sim/verification/runner/verify_defect02_uv.py --out-dir <out_dir>
  python -B sim/verification/runner/verify_defect02_uv.py --directed-textured-blend --out-dir <out_dir>
  python -B sim/verification/runner/verify_defect02_uv.py --deliberate-swap-check --out-dir <out_dir>
  ```
- **R2 全量专项回归（冻结 44 + 12 边界 + 3 负例 + 200 随机种子，支持 `--resume` 断点续跑）**：
  ```powershell
  python -B sim/verification/runner/run_r2_campaign.py --out-dir <campaign_dir> --runner-out-dir <cache_runs_dir> --stages frozen44,edge,neg,ext_random --ext-random-seeds 200 --time-budget-sec 5400
  ```
- **全套 Python 单元测试**：
  ```powershell
  python -B -m unittest sim/verification/coverage/test_coverage.py sim/verification/coverage/test_hw_coverage.py sim/verification/ref_py/test_ref_py.py sim/verification/ref_py/test_frame_comparator.py sim/verification/ref_py/test_r2_edge_scenes.py
  ```
