# Elvortix GPU Verify R2 共享接口契约与写入者分工（Issue #23 / #18–#22）

- **基线**：`gpu-verification/v01-v02-framework @ e9982f01757f5f6731203cb8f745d245df0bd1c1`
- **工作树**：`D:\FPGA\Elvortix-gpu-verify`（严禁触碰 `D:\FPGA\Elvortex` `main`）
- **冻结旧集**：`sim/verification/spec/r1_frozen_44_manifest.json`（完整保存 R1 `campaign_v2_after_fix` 的 44 例输入，含 10 定向 + 12 随机 + 5 压力 + 17 缺口补测，不随新覆盖算法漂移）。

---

## 1. 唯一写入者分工（严禁跨界覆盖）

| 子单 | 角色 | 唯一写入文件范围 |
|---|---|---|
| #18 A | PD-05 纹理 U/V 修复 | `rtl/gpu_pico/pico_gs_core_top.sv`（仅 591–592 行）、`sim/test/gpu_subsystem/gpu_subsystem_frame_tb.sv`（仅参考模型与注释，禁改 `FRAME_DUMP_LIMIT(0)`）、`sim/verification/spec/gpu_verify_contract_v1.md`（追加 PD-05 裁决与修复说明）、`sim/verification/ref_py/vectors/uv_orientation_r2.json`、`sim/verification/runner/verify_defect02_uv.py` |
| #19 B | 硬件事件实测覆盖 | `sim/verification/sv/*.sv`（唯一 SV 写入者）、`sim/verification/coverage/hw_coverage.py`、`sim/verification/coverage/test_hw_coverage.py` |
| #20 C | 逐帧三方比对模块 | `sim/verification/ref_py/frame_comparator.py`、`sim/verification/ref_py/test_frame_comparator.py` |
| #21 D | 纹理边界/抖动/透视极限 | `sim/verification/ref_py/r2_edge_scenes.py`、`sim/verification/ref_py/test_r2_edge_scenes.py`、`sim/verification/ref_py/vectors/r2_edge_manifest.json` |
| #22 E | 统一入口与扩展回归 | `sim/verification/runner/run_r2_campaign.py`（及最终验收报告 `sim/verification/spec/gpu_verify_campaign_report_r2.md`） |

---

## 2. 冻结采样与硬件事件接口（B 产出，B/C/E 消费）

### 2.1 硬件事件日志 `hw_events.jsonl`（位于 `gpu_dir/hw_events.jsonl`）

由 `gpu_verify_tb.sv` + `gpu_axi_monitor.sv` 被动观测并写出，每行一个 JSON 对象，均包含 `event`, `cycle`, `frame_id`, `cmd_seq`：

1. **AXI 命令与实际停顿/偏斜事件（`axi_op`）**
   ```json
   {"event":"axi_op","cycle":1234,"cmd_seq":12,"frame_id":1,"op":"raw_reg","aw_wait":0,"w_wait":0,"aw_lag":3,"w_lag":0,"b_stall":4,"r_stall":0}
   ```
   - `op` ∈ `{"raw_reg","draw","clear","flush","present"}`（仅当 `COMMIT` 写响应 `OKAY` 完成时发出，其中 `RAW` 写 `KICK(0x08)` 归为 `"draw"`，其余 `RAW` 归为 `"raw_reg"`）。
   - `aw_wait`：`awvalid && !awready` 实测周期数；`w_wait`：`wvalid && !wready` 实测周期数；
   - `aw_lag`：W 握手早于 AW 握手的实测间隔周期（反映实际 `aw_delay`）；`w_lag`：AW 握手早于 W 握手的实测间隔周期（反映实际 `w_delay`）；
   - `b_stall`：`bvalid && !bready` 实测周期数；`r_stall`：自上一条命令以来轮询读通道的 `rvalid && !rready` 实测周期数。

2. **清屏事件（`clear`）**
   ```json
   {"event":"clear","cycle":1200,"cmd_seq":1,"frame_id":1,"color_en":1,"z_en":0,"color":"0x10a2"}
   ```

3. **换页生效事件（`present`）**
   ```json
   {"event":"present","cycle":5678,"cmd_seq":24,"frame_id":1,"from_page":0,"to_page":1,"clock_mode":"async","present_count":1}
   ```
   - 仅当 `PRESENT` 实际退休且观测到 `STATUS.FRONT_PAGE` 实际翻转（`from_page != to_page`）时发出。

4. **硬件接收三角形事件（`triangle`）**
   ```json
   {"event":"triangle","cycle":2345,"cmd_seq":15,"frame_id":1,"render_mode":"0x0000601d","v0":[32,320,16384],"v1":[288,320,16384],"v2":[32,576,16384]}
   ```
   - 仅当 3 个顶点（`VERTEX/VERTEX/KICK`）实际通过 AXI 提交后发出；`v0/v1/v2` 为 `[x_q12_4, y_q12_4, z16]`。几何类型（`normal/sliver/degenerate/shared_edge/subpixel/cw/ccw`）与边界位置（`interior/screen_edge/out_of_visible`）完全由这些硬件实收顶点推导，禁止读取场景 `tag`。

5. **深度比较与写回实测聚合事件（`depth_eval`）**
   ```json
   {"event":"depth_eval","cycle":2400,"cmd_seq":15,"frame_id":1,"z_test_en":1,"z_write_en":1,"z_compare":3,"relation":"gt","passed":1,"z_written":1,"count":120,"sample_frag_z":32768,"sample_buf_z":16384}
   ```
   - 被动采样 `dut.u_core.u_pixel_pipeline` 的真实深度比较（`S0_ZWAIT && zbuf_read_valid`）与实际 Z 写回（`zbuf_write_req`）。
   - `relation` ∈ `{"gt","eq","lt"}`（对应 `frag_z > buf_z`, `frag_z == buf_z`, `frag_z < buf_z`）；`passed` ∈ `{0,1}`；`z_written` ∈ `{0,1}`（本片元实际触发 `zbuf_write_req`）。按 `(frame_id, cmd_seq, z_test_en, z_write_en, z_compare, relation, passed, z_written)` 聚合计数并保留首拍 `cycle` 与样本值。

### 2.2 `gpu_dir/result.json` 与逐帧二进制导出（B 产出，C/E 消费）

- `result.json` 保留 schema v1 字段，并新增 `"hw_events_file": "hw_events.jsonl"`；
- 每帧导出：
  - `frame_<id>_rgb565.bin`（`320*240*2 = 153600` 字节）
  - `frame_<id>_z16.bin`（`320*240*2 = 153600` 字节）
  - `frame_<id>_rgb332.bin`（仅当 `check_video=true` 时导出，`640*480 = 307200` 字节）
- `frames` 数组严禁静默覆盖重复 `frame_id`（重复 `frame_id` 必须原样记录并由比对器判 FAIL）。
