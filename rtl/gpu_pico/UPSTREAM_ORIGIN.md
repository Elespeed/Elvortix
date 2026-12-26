# `rtl/gpu_pico/` 上游来源、许可与移植清单

- **上游仓库**：`https://github.com/londey/pico-gs`
- **固定提交（Pinned SHA）**：`07eaf6c4d1b221e5bf7efba1b6778a90ddd1932f`
- **许可证**：MIT License（完整文本见同目录 [`LICENSE.pico-gs`](./LICENSE.pico-gs)，版权归 Nicholas Londey, 2026）
- **移植方式**：择模块复用（仅导入独立固定功能 3D 像素核心所需的 28 个 `.sv` 与 2 个 `.hex` 文件），**不整仓 Fork**。

## 1. 排除项（显式不导入）

- Lattice ECP5 板级/外设：`spi_slave.sv`、`pll_core.sv`、`pll_core_sim.sv`、`reset_sync.sv`、`sdram_controller.sv`、`sram_controller.sv`、`mem_dma.sv`、`dvi_output.sv`、`tmds_encoder.sv`、`display_controller.sv`、`timing_generator.sv`、`command_fifo.sv`、`async_fifo.sv`、`sync_fifo.sv`、`gpu_top.sv`
- 未审计子模块与第三方素材：`external/icepi-zero`、`.claude/skills/*`、第三方像素画/纹理素材、golden PNG、Rust 数字孪生
- `ToNi3141/RasterIX`（GPL-3.0-or-later）：零代码复制，严格隔离。

## 2. 逐文件来源与移植修改记录

| 本仓路径（`rtl/gpu_pico/` 下） | 上游路径（`pico-gs@07eaf6c4`） | 许可 | 移植状态与说明 |
| --- | --- | --- | --- |
| `LICENSE.pico-gs` | `LICENSE` | MIT | 原样保留 |
| `pkg/fp_types_pkg.sv` | `rtl/pkg/fp_types_pkg.sv` | MIT | 原样导入 |
| `components/spi/src/register_file.sv` | `rtl/components/spi/src/register_file.sv` | MIT | 原样导入 |
| `components/memory/src/sram_arbiter.sv` | `rtl/components/memory/src/sram_arbiter.sv` | MIT | `[Electrix-3D Port]` 增加 `parameter bit ALLOW_BURST_PREEMPTION = 1'b1`（独立核心置 `0` 避免打断缓存突发中间拍） |
| `components/rasterizer/src/rasterizer.sv` | `rtl/components/rasterizer/src/rasterizer.sv` | MIT | `[Electrix-3D Port]` 导出 `drained` 信号（`setup_state == S_IDLE && fifo_empty && iter_state == I_IDLE`） |
| `components/rasterizer/src/raster_dsp_mul.sv` | `rtl/components/rasterizer/src/raster_dsp_mul.sv` | MIT | 原样导入 |
| `components/rasterizer/src/raster_shift_mul_47x11.sv` | `rtl/components/rasterizer/src/raster_shift_mul_47x11.sv` | MIT | 原样导入 |
| `components/rasterizer/src/raster_deriv.sv` | `rtl/components/rasterizer/src/raster_deriv.sv` | MIT | 原样导入 |
| `components/rasterizer/src/raster_attr_accum.sv` | `rtl/components/rasterizer/src/raster_attr_accum.sv` | MIT | 原样导入 |
| `components/rasterizer/src/raster_edge_walk.sv` | `rtl/components/rasterizer/src/raster_edge_walk.sv` | MIT | 原样导入 |
| `components/rasterizer/src/raster_recip_area.sv` | `rtl/components/rasterizer/src/raster_recip_area.sv` | MIT | `[Electrix-3D Port]` 适配 `$readmemh` 路径（支持仓库根路径与 `PICO_GS_HEX_BASENAME`） |
| `components/rasterizer/src/raster_recip_q.sv` | `rtl/components/rasterizer/src/raster_recip_q.sv` | MIT | `[Electrix-3D Port]` 适配 `$readmemh` 路径（支持仓库根路径与 `PICO_GS_HEX_BASENAME`） |
| `components/rasterizer/src/raster_hiz_meta.sv` | `rtl/components/rasterizer/src/raster_hiz_meta.sv` | MIT | 原样导入 |
| `components/rasterizer/src/raster_setup_fifo.sv` | `rtl/components/rasterizer/src/raster_setup_fifo.sv` | MIT | 原样导入 |
| `components/rasterizer/recip_area_init.hex` | `rtl/components/rasterizer/recip_area_init.hex` | MIT | 原样导入（512×36 倒数查找表） |
| `components/rasterizer/recip_q_init.hex` | `rtl/components/rasterizer/recip_q_init.hex` | MIT | 原样导入（1024×18 倒数查找表） |
| `components/early-z/src/early_z.sv` | `rtl/components/early-z/src/early_z.sv` | MIT | 原样导入 |
| `components/pixel-write/src/pixel_pipeline.sv` | `rtl/components/pixel-write/src/pixel_pipeline.sv` | MIT | 原样导入 |
| `components/pixel-write/src/color_tile_cache.sv` | `rtl/components/pixel-write/src/color_tile_cache.sv` | MIT | 原样导入 |
| `components/pixel-write/src/color_tile_tag_bram.sv` | `rtl/components/pixel-write/src/color_tile_tag_bram.sv` | MIT | `[Electrix-3D Port]` 移除 ECP5 `PDPW16KD`，改为统一可综合 32×9 `(* ram_style = "distributed" *)` 同步读模板 |
| `components/pixel-write/src/fb_promote.sv` | `rtl/components/pixel-write/src/fb_promote.sv` | MIT | 原样导入 |
| `components/zbuf/src/zbuf_tile_cache.sv` | `rtl/components/zbuf/src/zbuf_tile_cache.sv` | MIT | `[Electrix-3D Port]` 修复 `flush_at_last` 位宽截断（`SET_BITS'(NUM_SETS - 1)`），避免 Z 缓存 flush 扫描永久回绕 |
| `components/zbuf/src/zbuf_tag_bram.sv` | `rtl/components/zbuf/src/zbuf_tag_bram.sv` | MIT | `[Electrix-3D Port]` 移除 ECP5 `PDPW16KD`，改为统一可综合 32×9 `(* ram_style = "distributed" *)` `re` 门控同步读模板 |
| `components/texture/src/texture_sampler.sv` | `rtl/components/texture/src/texture_sampler.sv` | MIT | 原样导入 |
| `components/texture/detail/uv-coord/src/texture_uv_coord.sv` | `rtl/components/texture/detail/uv-coord/src/texture_uv_coord.sv` | MIT | 原样导入 |
| `components/texture/detail/l1-cache/src/texture_index_cache.sv` | `rtl/components/texture/detail/l1-cache/src/texture_index_cache.sv` | MIT | 原样导入 |
| `components/texture/detail/palette-lut/src/texture_palette_lut.sv` | `rtl/components/texture/detail/palette-lut/src/texture_palette_lut.sv` | MIT | 原样导入 |
| `components/texture/detail/palette-lut/src/palette_slot_bram.sv` | `rtl/components/texture/detail/palette-lut/src/palette_slot_bram.sv` | MIT | 原样导入 |
| `components/color-combiner/src/color_combiner.sv` | `rtl/components/color-combiner/src/color_combiner.sv` | MIT | 原样导入 |
| `components/dither/src/dither.sv` | `rtl/components/dither/src/dither.sv` | MIT | `[Electrix-3D Port]` 将 Vivado 2020.2 忽略的 `initial` 矩阵赋值改为纯组合可综合 4×4 Bayer 查找表 |
| `components/stipple/src/stipple.sv` | `rtl/components/stipple/src/stipple.sv` | MIT | 原样导入 |
| `pico_gs_core_top.sv` | 新增（Electrix-3D 独立无 CPU 核心包装） | MIT/项目 | Task 02 新建单时钟独立像素核心顶层 |
| `pico_gs_core.f` | 新增（Electrix-3D 源文件清单） | MIT/项目 | Task 02 新建有序编译/综合清单 |

## 3. 复用上游单元测试平台来源（`sim/test/gpu_pico/unit/`）

| 本仓路径（`sim/test/gpu_pico/unit/` 下） | 上游路径（`pico-gs@07eaf6c4`） | 许可 | 移植说明 |
| --- | --- | --- | --- |
| `tb_early_z.sv` | `rtl/components/early-z/tests/tb_early_z.sv` | MIT | 适配本仓文件清单路径 |
| `tb_zbuf_uninit.sv` | `rtl/components/zbuf/tests/tb_zbuf_uninit.sv` | MIT | 适配本仓文件清单路径 |
| `tb_color_tile_cache.sv` | `rtl/components/pixel-write/tests/tb_color_tile_cache.sv` | MIT | 适配本仓文件清单路径 |
| `tb_dither.sv` | `rtl/components/dither/tests/tb_dither.sv` | MIT | 适配本仓文件清单路径 |
| `tb_rasterizer.sv` | `rtl/components/rasterizer/tests/tb_rasterizer.sv` | MIT | 保留原 15a 非权威 lazy-fill 保护场景，新增 `hiz_auth_wr_en` 权威拒绝与 15b 回归 |
| `tb_tag_bram.sv` | 新增（Electrix-3D） | MIT/项目 | Task 02 新建两处 Tag RAM 定向测试台 |
