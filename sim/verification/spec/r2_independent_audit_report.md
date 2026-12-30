# Issue #24 · R2 独立审核与可复现基线

## 裁决

**PASS_WITH_FINDINGS。** 冻结候选 `ebcda29a078c15e6f3be6bea86cb6d5944f068ab` 可作为 V02b/V03 的隔离技术基线。独立验证覆盖最小 smoke、一个双帧纹理跨页场景、一次故障注入及 39 项 Python 单测。RTL 与独立编译的 C++ 定点参考在双帧的所有导出平面上逐位一致。Python 精确诊断、独立帧目录校验和 Campaign 续跑证据存在下述限制。正式 Elantio 验收及全量历史运行的独立复核仍缺对应原始回执或运行清单。

审核对象为共享接口契约 `v02b_v03_interface_contract.md`、R2 接口、R2 报告及冻结代码。仿真采用 Verilator 5.048 和 WSL g++ 11.4.0，由 Windows Python 3.13 调用。WSL 默认 Python 缺少 `tomllib`，改由 Windows Python 调用后复测成功。临时目录保存编译产物与运行结果，两个只读工作树均未修改。全量随机回归、SoC、板级时序、ModelSim 和四态行为均在本次独立实测范围之外。[Issue #24](https://github.com/Elespeed/Elvortix/issues/24)

## 1. 候选与基线差异

- `git ls-remote` 核对远端候选与本地 HEAD 一致，远端和本地 `main` 均为 `1da249b2b14fdcf3001a084a80922bebf219be64`，也是 merge-base。候选领先 25 个提交，涉及 134 个文件，56,301 行新增，包含导入 Task 03 GPU 技术基线、R1 验证框架和后续 R2。
- 以 R2 入口 `e9982f0` 或 R1 技术点 `04fddf9` 为比较基准，生产 RTL 的唯一 R2 差异是 `rtl/gpu_pico/pico_gs_core_top.sv:591–592` 的 PD-05 接线修改，U 取高半字，V 取低半字。由导入点 `f3b35ea` 比较还可见 R1 的 `rasterizer.sv` 零面积退化修复，来自 `04fddf9`。R2 改动范围与 Issue 授权相符。[Issue #23](https://github.com/Elespeed/Elvortix/issues/23)
- `58b9465837f3e026e5f6e025f9c36e0945cd3683` 到冻结 HEAD 仅新增 R2 报告与三份 Elvoye 任务收尾文件，执行代码和依赖输入无差异。GPU 基线帧 TB 中的两处期望变更分别同步象限及纹理索引方向。对 `main...HEAD` 的 SV 差异扫描未发现 `FRAME_DUMP_LIMIT` 变化，已有 `FRAME_DUMP_LIMIT(0)` 保持原值。

## 2. 数据来源与检查路径

| 项目 | 独立核查结果 |
| --- | --- |
| 被动事件 | `gpu_axi_monitor.sv` 从总线采样 AW/W/B、AR/R 与实际停顿，按成功提交解码命令、清屏和三角形。PRESENT 结合退休信息与 STATUS 前页翻转。覆盖率由这些事件和帧比对结果计算，几何类别及共享边从已收顶点算出。场景的 `explicit_bins` 计入 planned，随机反压和时钟的配置用于区分运行条件。随机反压命中仍要求实际停顿或偏斜，clear 的时钟可取运行配置。 |
| 深度事件 | `gpu_verify_tb.sv:30–40` 连到 `pixel_pipeline.sv:848–850` 的 `s0_zwait_done` 与 `z_test_pass`，使用 `lat_z`、`zbuf_read_data`、深度使能/模式和真实 `zbuf_write_req`。监视器在比较后等待写请求或流水线空再记该片元。当前 `frag_ready` 受 `pipeline_busy` 约束，单片元在途支持这一关联。计数表示 Z 写请求，适用范围为当前串行片元实现。 |
| 逐帧数据 | TB 从模拟 VRAM 读取当帧页的 RGB565 与共享 Z16，RGB332 从视频接口监视器采样，scoreboard 导出二进制并追加帧元数据。Python 比对器读 RTL/C++ 两份独立文件，按场景所列帧及页检查，要求 RGB565 和 Z16 各 153600 字节，启用视频时 RGB332 为 307200 字节。缺帧、重复生产者帧号、缺平面、长度异常、错页、非零视频时序差与像素差均记录错误。单测覆盖缺帧等路径，本次还在临时副本中复测了重复帧号与缺失 Z16，分别准确定位到帧 1、帧 2。 |
| 故障注入 | `gpu_verify_tb.sv:367–381` 支持像素、非法命令和 B 响应稳定性三类负例，scoreboard 写结果后用 `$fatal(1)` 结束失败。Campaign 要求 runner 和模拟器均非零、两层 FAIL 以及指定首错证据，捕获成功时负例判 PASS。 |
| 指纹及缓存 | `run_gpu_verify.py:45–103,133–163,201–218` 对 filelist、源码、include 及运行资源计算内容摘要，构建键包含工具版本、top、参数及 trace 设置。构建有锁及 ready 标记，成功构建前复核依赖。底层续跑复用 PASS 时比对 Git SHA、构建/依赖键及包含命令流内容的运行指纹。独立实测一次冷构建，两个后续用例命中同份可执行文件并实际仿真。R2 上层检查点原子写入，复用条件见发现 3。 |

## 3. 最小独立复测

| 用例 | 结果 | 耗时与证据 |
| --- | --- | --- |
| Python 五组单测 | 39/39 PASS | unittest 16.804 秒，外层 17.379 秒。coverage 14 项，ref_py 25 项。 |
| `gpu_verify_smoke` seed 1 | PASS，退出 0 | 冷构建 79.211 秒，仿真 12.301 秒，79,464 项协议检查、零失败。帧 1 三个平面的 CRC 依次为 `ca7c8b86 / 3a202678 / ce5d9af0`。 |
| 冻结 #10 纹理场景双帧派生，seed 209 | RTL/C++ 两帧全部逐位一致，退出 0 | 复制原场景帧为 ID 2，两帧均打开视频。页为 1、0，仿真 24.202 秒，用例 26.279 秒，C++ 临时编译另耗 3.588 秒。173,948 项协议检查、零失败，两帧三平面 CRC 均为 `9fa27f30 / 4f81c8ca / ecfc50e3`。两帧像素相同，跨页证据来自独立页元数据与实时 PRESENT 事件。Python 诊断结果见发现 1。 |
| `pixel_flip` seed 1 | 注入捕获 PASS，模拟器和 runner 均退出 1 | 仿真 12.263 秒，用例 12.938 秒。帧 1 RGB565 (10,20)，命令 23，实测 `0x001e`，期望 `0x001f`。 |

输出的双帧事件有 579 条 `axi_op`、4 条 `triangle`、4 条 `depth_eval`、2 条 `clear`、2 条 `present`。PRESENT 分别在周期 840046 和 3360065 观测到 0→1 和 1→0。四组深度事件合计 544 次比较，第一帧抽样记录包括 136 次 `8192 > 0` 及 136 次 `8192 == 8192`，均通过并发出 Z 写请求。三个用例均未生成 VCD 或 PPM，二进制帧正常生成。临时取证目录下，三个 runner 子目录 ID 依次为 `20261230T151205-7e6212b7d3`、`20261230T151324-55d394683d`、`20261230T151350-6848add234`。

## 4. 覆盖率分母与样本数

- `coverage_model.py:7–37` 的矩阵为几何 7×3＝21、深度 6×2＝12、AXI 6×5＝30、页/时钟 2×4＝8，合计 71，再加 4 项禁用的深度模式即 75。LESS、LEQUAL、ALWAYS、NOTEQUAL 在 `z_test_en=1` 时由 `gpu_axi_lite_if.sv:157–163,187` 拒绝，返回 BAD_Z_MODE 和 SLVERR，基线 `gpu_subsystem_axi_tb.sv:326` 有定向检查。71/71 的分母适用于这份矩阵。
- 用冻结代码独立展开计划，确认 44 例含 10 个 R1 FAIL，12 个边界场景可达，排除 Q=0、−1、65536 三例。随机种子 20001–20200 可生成 200 个不同完整场景摘要，也独立确认其编译后的命令流均不同。正例共 44+12+200＝256。10 个旧 GPU 目标、3 个注入负例和 39 项 Python 单测各自计数。
- 原 R2 报告列出基线 10/10、冻结 44/44、边界 12/12、随机 200/200、负例 3/3、44,446,552 次协议检查及两个口径的 71/71。审核核对了计划、分母、原报告与 Issue 记录。本工作树没有找到相应完整 Campaign 清单和逐例事件源，以上历史运行数据沿用原报告等级。39/39 和本报告列出的三个仿真有独立证据。[R2 Issue 交付记录](https://github.com/Elespeed/Elvortix/issues/23)

## 5. 正式门禁与历史回执

| 任务 | 历史证据 | 正式记录 |
| --- | --- | --- |
| Task 01 `upstream-gpu-selection` | `b9d4caa` 的历史 `.verilantern` delivery receipt，冻结 `9e9dec5`，Round 3 技术评审带限制同意，规划方批准选型 | receipt `incomplete`，执行 `pending_acceptance`，验收 `pending`，远端发布未核验，未获主线集成授权 |
| Task 02 `gpu-core-port` | `b4ab569` 的 receipt，候选 `6e4097c`，冻结 `379b5cf`。Round 2 技术复核 Gate A/C/OOC，Round 3 复核差异，原始 128-set Z 导出问题保留在记录中 | receipt `incomplete`，执行 `planned`，验收与集成 `unknown`，受控验证回执表为空，远端发布未核验 |
| Task 03 `gpu-std-if-and-frame-verif` | `b3a90f1` 的 receipt，冻结 `0c816ff`，Round 4 `approve_with_limitations`。10/10 属本地技术证据 | receipt `incomplete`，执行 `planned`，验收与集成 `unknown`，受控验证回执表为空，远端发布未核验 |
| V01 `verification-infrastructure` | Issue #10 Gate A 记录前序回执与平台限制，Gate B 规定日常唯一默认仿真门禁为轻量 smoke，Gate C 要求真实 smoke 与最小复现 | 候选 `.elantio/managed/projects/elvortix/status.json` 仅有 onboarding，项目 `planned`，任务 `draft`，验收 `unknown`，gate_ids 和 evidence_index 为空。V01 正式门禁状态未获证实。 |

候选相对 main 无 `.elantio` 变更。Elvoye 的 `T-776f1aae9a11` 和 `T-4e2fd0571c07` 标为 completed，记录的是 Issue 协作收尾。独立 runner 的退出码证明本次模拟执行结果。正式门禁仍需与任务绑定的受控证据及发布核验。[V01 Gate A/B/C](https://github.com/Elespeed/Elvortix/issues/10)

## 6. 风险及最小重放

1. **中 · Python 精确诊断容易被总览误读。** 双帧派生场景逐帧诊断各有 520 个 `implementation_bug` 分类，首例帧 1 RGB565 (11,12)，Python 为 31，RTL 为 2047。同时 `py_exact_status=PASS`、Campaign 返回 PASS。源码 `frame_comparator.py:104–115,162–179` 中顶层 Python 状态主要反映成功执行，单帧 Python FAIL 不进入总体位比对判决。现有结果尚不能归因到生产 RTL，R2 证据应仅按 RTL/C++ 位一致与 Python 诊断分别解读。最小重放为下方双帧命令，读取 `frames[*].rtl_vs_py_exact` 与顶层状态对照。
2. **中 · 独立帧比较 CLI 接受失败状态及错误声明 CRC。** 在临时目录复制实测 RTL 帧，保持二进制，与 C++ 比较前将 RTL `result.json` 顶层 status 改为 FAIL、首帧 `rgb565_crc32` 改为 `0xdeadbeef`，直接调用比较器仍得到 PASS。其计算实际 CRC 并报告，但未校验声明值或顶层 producer 状态，额外 ID 也未出现在按场景遍历的错误检查中。统一 Campaign 对 RTL/C++ producer 状态另行检查。V02b 消费方需按共享契约独立校验状态、精确帧集合及 CRC。重放为修改临时副本后运行下方 comparator 命令。
3. **中 · R2 上层续跑证据复用条件偏弱。** `run_r2_campaign.py:284–319` 接受同 HEAD、用例键、场景摘要和 Python 开关相同的 PASS 或 FAIL 行，未比较当前工具、工作树内容、C++ 可执行文件或已保存帧/结果摘要。底层运行指纹也未哈希 `+REF_DIR` 所指文件。静态重放步骤是在已有成功的 Campaign 临时输出中移走帧/比对产物，保留事件及 checkpoint，使用原 `resume_cmd`，检查是否沿用旧行。冻结审计应使用新输出目录与新编译参考。R2 的正例入口还假定仓库相对路径处已有 C++ 可执行文件，正式重放说明应明确参考编译与 SHA 证据。
4. **低 · Campaign PASS 可与覆盖缺口并存。** `run_r2_campaign.py:372–397` 中覆盖报告生成异常会触发 FAIL，正常生成但存在 unobserved/untested 不触发失败。因此完整覆盖须核对两份覆盖汇总和逐点证据。几何观测表示 AXI 实收顶点的分类，不能外推为每个顶点组合都产生了光栅片元。
5. **低 · 历史证据与披露。** 正式门禁回执缺失影响正式签收判断，历史全量运行产物缺失影响计数的独立复核。原报告的宿主路径问题见下节。

### 重放入口

从候选仓库根目录运行。以下 Bash 示例需 Python 3.11+、Verilator 与 g++，所有输出位于新建临时目录。Windows 可由 Python 3.13 调用同一 runner，由 WSL 编译参考程序并用 `wslpath` 传入对应临时路径。

```bash
export AUDIT_OUT="$(mktemp -d)"
python3 -B -m unittest sim/verification/coverage/test_coverage.py sim/verification/coverage/test_hw_coverage.py sim/verification/ref_py/test_ref_py.py sim/verification/ref_py/test_frame_comparator.py sim/verification/ref_py/test_r2_edge_scenes.py
python3 -B sim/verification/runner/run_gpu_verify.py --targets gpu_verify_smoke --seed 1 --out-dir "$AUDIT_OUT/runner"
python3 -B - <<'PY'
import copy, json, os
from pathlib import Path
from sim.verification.ref_py.scene_to_cmd import scene_to_cmd
out = Path(os.environ["AUDIT_OUT"])
manifest = Path("sim/verification/spec/r1_frozen_44_manifest.json")
cases = json.loads(manifest.read_text(encoding="utf-8-sig"))["cases"]
scene = next(case["scene"] for case in cases if case["name"] == "directed_textured_blend")
scene["frames"].append(copy.deepcopy(scene["frames"][0]))
scene["frames"][1]["frame_id"] = 2
for frame in scene["frames"]:
    frame["check_video"] = True
(out / "scene.json").write_text(json.dumps(scene), encoding="utf-8")
(out / "scene.cmd").write_bytes(scene_to_cmd(scene).encode("ascii"))
PY
g++ -O2 -std=c++17 "-DGPU_REF_GIT_SHA=\"$(git rev-parse HEAD)\"" sim/verification/ref_cpp/main.cpp sim/verification/ref_cpp/renderer.cpp -o "$AUDIT_OUT/gpu_ref_cpp"
mkdir "$AUDIT_OUT/ref_cpp"
"$AUDIT_OUT/gpu_ref_cpp" --scene "$AUDIT_OUT/scene.json" --out-dir "$AUDIT_OUT/ref_cpp" --hex-dir rtl/gpu_pico/components/rasterizer
python3 -B sim/verification/runner/run_gpu_verify.py --targets gpu_verify_smoke --seed 209 --timeout 300 --scene "$AUDIT_OUT/scene.cmd" --plusargs="+REF_DIR=$AUDIT_OUT/ref_cpp" --plusargs=+CORE_HALF_NS=10.0 --plusargs=+PIXEL_HALF_NS=20.0 --plusargs=+PHASE_NS=0.0 --out-dir "$AUDIT_OUT/runner"
# 将 RTL_GPU 指到上一步 manifest 同目录下的 gpu_verify_smoke_seed209/gpu。
python3 -B -m sim.verification.ref_py.frame_comparator --scene "$AUDIT_OUT/scene.json" --rtl-dir "$RTL_GPU" --cpp-dir "$AUDIT_OUT/ref_cpp" --out "$AUDIT_OUT/frame_comparison.json"
python3 -B sim/verification/runner/run_gpu_verify.py --targets gpu_verify_smoke --seed 1 --plusargs=+NEG_MODE=pixel_flip --out-dir "$AUDIT_OUT/runner"
```

最后一条预期退出 1。核对模拟器结果坐标和实际/期望像素，区分预期注入与启动错误。

## 7. 最小脱敏修正方案

以下行号来自冻结 HEAD。四处共出现五个本机路径，修正仅需调整当前文本。

| 文件及行号 | 最小修正 |
| --- | --- |
| `sim/verification/spec/gpu_verify_campaign_report_r2.md:4` | 删除工作树位置或写 `<r2-worktree>`，保留分支和冻结点。 |
| `.elvoye/tasks/T-4e2fd0571c07/result.md:4` | 与 R2 报告同步替换为 `<r2-worktree>`。 |
| `sim/verification/spec/r2_interface_contract.md:4` | 两处分别替换为 `<r2-worktree>` 与 `<main-worktree>`，保留原隔离约束。 |
| `sim/verification/spec/r1_frozen_44_manifest.json:4` | 将 source_summary 改为 `<external-workspace>/gpu-verify-campaign/campaign_v2_after_fix/campaign_summary.json`，保留历史来源与案例输入。 |

候选扫描覆盖 R2 规范、参考模型及报告关联的任务记录。通用临时目录示例可改用临时目录变量。以上修正由总控决定，本次仅交付审核文档。
