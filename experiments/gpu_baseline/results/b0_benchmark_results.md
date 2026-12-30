# B0 GPU 性能实测

Git SHA、时钟模式、频率、相偏及各帧起止周期见 CSV / JSON。

内核窗口为 init + clear + draw + flush。端到端窗口还包含 present 与 idle；仅启用视频检查的用例包含完整 scanout 检查等待。端点按 [start_cycle, end_cycle) 计。

同一 Verilator 构建、同步时钟、场景和固定种子下，仿真周期预期可重复。宿主时间取 runner 的单次 run_sec，包含仿真进程启动与运行，编译单独记录。多次重复时分别保留原始时间并报告中位数与范围。

空值或空单元格表示不可观测或分母为零。

| 用例 | 内核周期 | 端到端周期 | Draw 周期 | 视频检查 | 宿主秒 |
|---|---:|---:|---:|---|---:|
| small | 127619 | 840058 | 1015 | False | 3.535 |
| medium | 158310 | 2520004 | 29533 | True | 10.788 |
| large | 397752 | 840050 | 266146 | False | 4.047 |
| sliver | 135719 | 840098 | 7684 | False | 3.685 |
| degenerate | 126368 | 840107 | 10 | False | 3.740 |
| screen_edge | 137497 | 840057 | 9909 | False | 3.659 |
| low_coverage | 130363 | 840073 | 3144 | False | 3.495 |
| high_coverage | 1440806 | 1680074 | 1309200 | False | 6.974 |
| occlusion_zreject | 143531 | 840139 | 16362 | False | 3.773 |
| checker_textured | 141479 | 840143 | 13891 | False | 3.628 |
| blend_add_dest | 128518 | 840095 | 1914 | False | 3.797 |
| locality_coherent | 133030 | 840089 | 6426 | False | 3.529 |
| locality_scattered | 136426 | 840090 | 9128 | False | 3.692 |
| backpressure_stall | 127619 | 840153 | 1015 | False | 3.553 |

## 信号缺口

- `small` · `frame.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `small` · `frame.scanout.fifo_min_level` · observable_when_display_enabled
- `small` · `summary.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `small` · `summary.scanout.fifo_min_level` · observable_when_display_enabled
- `medium` · `frame.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `medium` · `summary.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `large` · `frame.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `large` · `frame.scanout.fifo_min_level` · observable_when_display_enabled
- `large` · `summary.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `large` · `summary.scanout.fifo_min_level` · observable_when_display_enabled
- `sliver` · `frame.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `sliver` · `frame.scanout.fifo_min_level` · observable_when_display_enabled
- `sliver` · `summary.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `sliver` · `summary.scanout.fifo_min_level` · observable_when_display_enabled
- `degenerate` · `frame.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `degenerate` · `frame.scanout.fifo_min_level` · observable_when_display_enabled
- `degenerate` · `summary.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `degenerate` · `summary.scanout.fifo_min_level` · observable_when_display_enabled
- `screen_edge` · `frame.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `screen_edge` · `frame.scanout.fifo_min_level` · observable_when_display_enabled
- `screen_edge` · `summary.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `screen_edge` · `summary.scanout.fifo_min_level` · observable_when_display_enabled
- `low_coverage` · `frame.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `low_coverage` · `frame.scanout.fifo_min_level` · observable_when_display_enabled
- `low_coverage` · `summary.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `low_coverage` · `summary.scanout.fifo_min_level` · observable_when_display_enabled
- `high_coverage` · `frame.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `high_coverage` · `summary.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `occlusion_zreject` · `frame.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `occlusion_zreject` · `frame.scanout.fifo_min_level` · observable_when_display_enabled
- `occlusion_zreject` · `summary.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `occlusion_zreject` · `summary.scanout.fifo_min_level` · observable_when_display_enabled
- `checker_textured` · `frame.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `checker_textured` · `frame.scanout.fifo_min_level` · observable_when_display_enabled
- `checker_textured` · `summary.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `checker_textured` · `summary.scanout.fifo_min_level` · observable_when_display_enabled
- `blend_add_dest` · `frame.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `blend_add_dest` · `frame.scanout.fifo_min_level` · observable_when_display_enabled
- `blend_add_dest` · `summary.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `blend_add_dest` · `summary.scanout.fifo_min_level` · observable_when_display_enabled
- `locality_coherent` · `frame.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `locality_coherent` · `frame.scanout.fifo_min_level` · observable_when_display_enabled
- `locality_coherent` · `summary.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `locality_coherent` · `summary.scanout.fifo_min_level` · observable_when_display_enabled
- `locality_scattered` · `frame.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `locality_scattered` · `frame.scanout.fifo_min_level` · observable_when_display_enabled
- `locality_scattered` · `summary.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `locality_scattered` · `summary.scanout.fifo_min_level` · observable_when_display_enabled
- `backpressure_stall` · `frame.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `backpressure_stall` · `frame.scanout.fifo_min_level` · observable_when_display_enabled
- `backpressure_stall` · `summary.geometry.tile_full_cover_count` · unimplemented_in_rtl
- `backpressure_stall` · `summary.scanout.fifo_min_level` · observable_when_display_enabled
