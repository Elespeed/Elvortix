# GPU 被动性能采样 v1

GPU Verify 的 Verilator 顶层接受 `+PERF_EN=1`，将 `perf_summary.json` 和 `perf_triangles.jsonl` 写入 `+OUT_DIR`。默认值和显式 `+PERF_EN=0` 都跳过性能采样与文件写入。每个计数点仅读取仿真信号。使用 `python sim/verification/perf/perf_parser.py <gpu目录>` 校验产物并输出派生量。

## 时钟、时间窗与阶段

`clock_mode` 沿用 R2 的 `+ASYNC_CLOCKS` 语义，频率根据实设的半周期换算为 MHz。核心事件按 `core_clk` 上升沿、`dut.core_rst_n=1` 时的当前状态计数。扫描事件按 `pixel_clk` 上升沿、`dut.pixel_rst_n=1` 独立计数。分帧快照使用仿真时间界线，边界时刻的采样沿归入下一窗口。复位期间相应域停止计数，复位后继续累加。该索引反映实际采样的核心周期数，复位期间经过的物理时间不计入。

第一帧从周期 0 开始，后续帧从上一帧结束处开始。结束点是 `capture_frame` 完成 surface 检查及请求的视频采集后，记录 R2 帧元数据之前。每帧以 `[start_cycle, end_cycle)` 记录，ID 使用该次 capture 的 ID。顶层包含未归入已采集帧的尾段。扫描计数按这些同一仿真时间窗口汇总，像素时钟事件无频率折算。

| 周期字段 | 状态口径，路径为 `gpu_verify_tb.dut.state` |
| --- | --- |
| `init` | `INIT_START`、`INIT_WAIT`，含像素域就绪等待及初始化清屏 |
| `clear` | `CLEAR_START`、`CLEAR_WAIT`，含清屏及收尾 |
| `draw` | `RAW_SEND`、`RAW_WAIT` 且 `dut.draw_command`，含流水线 drain |
| `flush` | `FLUSH_SEND/WAIT`、`INVALIDATE_SEND/WAIT`，含 CLEAR、PRESENT 内部缓存准备 |
| `present` | `PRESENT_WAIT`，等待 scanout 切页握手 |
| `idle` | 其余周期，含 RAW 状态配置、主机轮询或背压间隔，及验证端视频采集 |
| `core_only_cycles` | `init + clear + draw + flush` |
| `end_to_end_cycles`、`total_cycles` | 六阶段之和，帧内等于 `end_cycle - start_cycle` |

六阶段互斥。扫描、AXI、缓存与 VRAM 计数在各自事件发生时增加，可与任意核心阶段并行。AXI 各通道也可同时停顿。

## 计数点

以下路径都以 `gpu_verify_tb.dut` 为根，`core` 代表 `u_core`，`rast` 代表 `u_core.u_rasterizer`，`edge` 代表 `u_core.u_rasterizer.u_edge_walk`，`pp` 代表 `u_core.u_pixel_pipeline`。

| 字段 | 真实信号及采样单位 |
| --- | --- |
| `triangles_submitted` | `fifo_push`，且 `fifo_push_data[107:104]` 为 RAW、位 103 为写、地址 `[102:96]` 为 `07h` 或 `08h`。每次成功收单计一条 |
| `triangles_accepted` | `core.tri_valid && core.rast_ready`，每次握手一个三角形 |
| `triangles_degenerate_skipped` | `rast.setup_state == S_RECIP_WAIT && rast.recip_area_valid_out && rast.recip_area_degenerate`，每次面积退化决策计一条 |
| `triangles_retired` | `draw_done_pulse`，成功终止的 KICK 命令，含接受后退化跳过的命令 |
| `bbox_candidates_tested` | `edge.ew_state == EW_EDGE_TEST`，每次实际逐点边函数测试。扫描以 4×4 tile 为粒度，包含进入逐点测试的 tile 内候选点 |
| `bbox_pixels_covered` | 同拍 `edge.inside_triangle` 的候选点，位于三条边内或边上 |
| `fragments_emitted` | `edge.ew_state == EW_PERSP_3 && edge.next_frag_valid`，写入有效输出一次。持续 valid 等待时只计一次 |
| `fragments_accepted` | `pp.accept_fire`，即 `frag_valid && frag_ready` |
| `tile_reject_count` | `edge.ew_state == EW_TILE_TEST && edge.tile_rejected`，每个实际几何拒绝的 4×4 tile 计一次 |
| `tile_full_cover_count` | `null`，`unimplemented_in_rtl`。现有四角比较支持整 tile 排除 |
| `hiz_enabled`、`hiz_reject_count` | `false`、`0`。子系统把 `core.ENABLE_HIZ_REJECT` 固定为 0 |
| `z_tests` | `pp.s0_zwait_done && pp.z_test_en`，每次完成真实深度比较计一片元。深度旁路不进入此计数 |
| `z_pass`、`z_reject` | 在 `z_tests` 计数同拍按 `pp.z_test_pass` 分类 |
| `z_writes`、`color_writes` | `core.u_zbuf_tile_cache.wr_ready`、`core.u_color_tile_cache.wr_ready`，完成 cache 像素更新时各计一次 |
| `blend_or_dst_reads` | `pp.color_rd_req && pp.color_cache_ready`，每次接受供后续混合使用的目标颜色读取计一次 |
| `vram_{rd,wr}_req` | `mem_req` 首次提出的周期，前一拍若为 `mem_req && !mem_ready` 则同一等待请求只计一次。以 `mem_we` 分类 |
| `vram_{rd,wr}_accept` | `mem_req && mem_ready` 接单拍，按 `mem_we` 分类 |
| `vram_{rd,wr}_ack` | `mem_ack || mem_burst_done` 完成单字或 burst，每笔合计一次。按 `u_vram.req_we` 分类；含故障响应 |
| `vram_{rd,wr}_bursts` | 接单拍且 `mem_burst_len != 0 && !u_vram.reject` |
| `vram_{rd,wr}_bytes` | `u_vram.beat_access`；读由 `req_single` 选择 4 或 2 字节，写取 `$countones(u_vram.write_bytes)`。后端屏蔽的 beat、旁路清屏写及 scanout 独立端口流量不进入此接口计数 |
| `vram_stall_cycles` | `mem_req && !mem_ready`，请求端等待核心周期。接单后内部服务延迟和仲裁前等待使用各自的信号，均不计入此值 |
| `cache_hits` | 颜色 cache 与 Z cache 汇总。两者的 `cache_ready && (rd_req || wr_req) && fast_hit` 计一次；或者 `state == S_TAG_RD && any_hit` 计一次。屏蔽 invalidate，Z 另屏蔽 `uninit_clear_req` |
| `cache_misses` | 同一组 cache 的 `state == S_TAG_RD && !any_hit`，按标签查找计数，含 lazy fill |
| `cache_flushes` | 同一组 cache 的 `flush_done` 脉冲总数，每个 cache 分别计数；空 flush 也完成一次 |
| `fifo_min_level` | `u_scanout.display_enabled && u_scanout.first_line_pixel` 时采样 `avail_lines`，取窗口最小已发布行数（0–2）。窗口内无样本时为 `null`，可用性标记为 `observable_when_display_enabled` |
| `fifo_underrun_count` | `u_scanout.missed_pixel` 为真的像素周期数 |
| `active_pixels`、`valid_pixels` | 分别按 `u_scanout.active_pixel` 与 `u_scanout.show_pixel`。前者包含启动阶段的活动视频时隙；后者只计实际由 FIFO 供数的有效像素 |
| `aw_wait_cycles`、`w_wait_cycles` | TB 接口 `axi.awvalid && !axi.awready`、`axi.wvalid && !axi.wready` |
| `b_stall_cycles`、`r_stall_cycles` | TB 接口 `axi.bvalid && !axi.bready`、`axi.rvalid && !axi.rready`，含轮询读响应背压 |

缓存标签统计覆盖颜色和 Z cache。纹理 cache 处于独立采样路径。写回像素数反映 cache 内容更新，VRAM ack 和字节数反映实际后端流量。

## 三角形记录和派生量

R2 驱动串行提交命令，等待每条退休后才提交下一条。记录按 KICK 收单顺序写出，`cmd_seq` 取提交时的 `fifo_push_data[31:0]`，从第一次复位开始的 `reset_epoch` 用于识别复位后重复的命令序号。每条记录聚合从该次提交拍（含）到成功退休拍（含）的计数。提交周期是提交拍之前的周期索引，退休周期是退休拍之后的索引，`cycles` 为两者差。错误终止或被复位中断的记录保留已观测的计数，其 `retire_cycle` 和 `cycles` 为 `null`。未采集的尾段记录使用当时 TB 的待采集帧 ID。单个三角形的 `vram_wr_ack` 可含该命令引发的脏 cache 行逐出；显式后续 FLUSH 的写回归于对应帧。

| 派生量 | 分子 / 分母 |
| --- | --- |
| 候选效率 | `bbox_pixels_covered / bbox_candidates_tested` |
| 片元吞吐 | `fragments_accepted / draw` 或 `fragments_accepted / end_to_end_cycles` |
| 每退休三角形的绘制周期 | `draw / triangles_retired` |
| VRAM 与各 AXI 通道背压率 | 对应 stall 或 wait 周期 / `end_to_end_cycles` |
| 深度拒绝率 | `z_reject / z_tests` |
| cache 命中率 | `cache_hits / (cache_hits + cache_misses)` |

分母为零或所用计数不可用时派生值为 `null`。三角形退休量包含退化三角形，比较场景时可以同时看 `triangles_degenerate_skipped`。

## 定向复现

```powershell
$perfRunDir = '.elantio/runs/issue27'
New-Item -ItemType Directory -Force $perfRunDir | Out-Null
python sim/verification/perf/test_perf_monitor.py --write-anchor "$perfRunDir/anchor.cmd"
foreach ($perfEnabled in 0, 1) {
    python sim/verification/runner/run_gpu_verify.py --targets gpu_verify_smoke --out-dir $perfRunDir --scene "$perfRunDir/anchor.cmd" --plusargs="+PERF_EN=$perfEnabled" --plusargs=+B_STALL=4
}
python -m unittest discover -s sim/verification/perf
```

从两次 runner manifest 中取对应的 `gpu_verify_smoke_seed1/gpu` 目录，按关闭、开启的顺序传给 `test_perf_monitor.py --check-anchor`。该检查对两组 R2 产物做逐字节比较，验证 4×4 tile 内的 16 次逐点测试与 6 个覆盖像素，检查退化三角形、已知 AXI B 停顿、深度遮挡、VRAM 读写和缓存标签统计。
