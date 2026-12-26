# Elvortix GPU 验证契约与协议冻结规范（v1）

- **契约版本**：`1`
- **基线提交**：`main@1da249b` + GPU Task 03 技术文件 `b3a90f1`（候选分支 `gpu-verification/v01-v02-framework`）
- **适用范围**：Issue #17 总控及子单 #12(A)、#13(B)、#14(C)、#15(D)、#16(E)。不包含 SoC 集成、处理器/外存迁移或光栅化算法创新。
- **核心原则**：区分「规范」与「当前 RTL 实现」；所有冲突明确记录为待判定项，**严禁静默修改基线语义或通过放宽检查换取 PASS**。

---

## 1. 显存、坐标与帧格式

- **可见分辨率**：`320 × 240`（`76,800` 像素），逻辑表面 `512 × 256`（`FB_CONFIG = 64'h0000_0089_0400_0000`）。
- **双缓冲与深度**：
  - 颜色页 0：`[0x000000, 0x040000)`，RGB565（16-bit/px）
  - 颜色页 1：`[0x040000, 0x080000)`，RGB565（16-bit/px）
  - 单共享深度平面：`[0x080000, 0x0C0000)`，Z16（16-bit 无符号 **Reverse-Z**，`0x0000`=远，`0xFFFF`=近）
  - 纹理索引区：`[0x0C0000, 0x0C8000)`；调色板 0/1：`0x0C8000` / `0x0C8800`
- **4×4 Tile 物理映射（只读 BRAM 监视）**：
  - `q = 16 * ((y / 4) * 80 + (x / 4)) + 4 * (y % 4) + (x % 4)`
  - `word_addr = q >> 1`，`lane = q & 1`（低 16 位为偶数像素，高 16 位为奇数像素）
  - BRAM bank 0 = 颜色页 0，bank 1 = 颜色页 1，bank 2 = Z16。

---

## 2. 命令、AXI4-Lite 握手与错误契约

- **主机接口**：32-bit AXI4-Lite（`gpu_axi_lite_if.sv`、`gpu_regs.h`）。
  - AW 与 W 通道独立握手，支持任意先到顺序与 `BREADY`/`RREADY` 反压；反压期间 `BVALID`/`BRESP`、`RVALID`/`RDATA`/`RRESP` 必须保持稳定。
  - `ARREADY` 由寄存状态 `!s_axi_rvalid` 驱动，无 `RREADY -> ARREADY` 组合路径。
  - 命令提交必须先写全 8 字节 `CMD_DATA_LO(0x10)` + `CMD_DATA_HI(0x14)`（对 `OP_RAW` 写与 `OP_CLEAR`），再写 `CMD_COMMIT(0x18)`。
  - 合法操作码：`0=OP_RAW`（`raw_rw=0` 写、`raw_rw=1` 读）、`1=OP_FLUSH`、`2=OP_PRESENT`、`3=OP_CLEAR`。
  - 顶点坐标门禁（`0x06/0x07/0x08`）：无符号 `X < 8192 (512*16)` 且 `Y < 4096 (256*16)`，超限返回 `BAD_CMD` + `SLVERR`。
  - 深度比较门禁（`RENDER_MODE 0x30`）：当 `Z_TEST`（bit 2）使能时，仅允许 `Z_COMPARE[15:13] ∈ {010 EQUAL, 011 GEQUAL, 100 GREATER, 111 NEVER}`，其余返回 `BAD_Z_MODE` + `SLVERR`。
- **清屏（`OP_CLEAR`）**：
  - `data_lo[0]` = 清后页颜色为 `data_lo[31:16]`（RGB565）；`data_lo[1]` = 清共享 Z16 为 `0x0000`（`gpu_vram_bram_backend.sv:222`）。
  - 至少置位一个平面，否则 `BAD_CMD`。
- **复位与时钟**：
  - `rst_n` 异步断言，双时钟域（`core_clk` 50 MHz / `pixel_clk` 25 MHz 同步 40 ns 或异步 39.4 ns + 3.1 ns 相偏）独立同步释放；上电初始化清双页与 Z 后 `STATUS.INIT_DONE(bit 0)=1`，初始前页为 `page 0`（渲染目标后页为 `page 1`）。
  - `PRESENT` 刷新并失效核心颜色 cache，等待像素域 VSYNC 换页确认后推进 `FRAME_SEQ` 并翻转 `STATUS.FRONT_PAGE(bit 5)`。

---

## 3. 光栅化、深度、颜色与扫描位级语义（当前 RTL 冻结基线）

1. **采样点与坐标量化**：
   - 主机顶点 X/Y 为无符号 Q12.4。
   - **当前 RTL 实现**（`rasterizer.sv:889-908`）：直接截断取 `px = v_x[13:4]`、`py = v_y[13:4]`（丢弃低 4 位小数与高 2 位），采样点为整数像素坐标 `(x, y)`，无半像素偏移。
2. **边函数、绕序与退化三角形**：
   - `raster_edge_walk.sv:196-198`：CCW（`area > 0`）要求三边 `e0 >= 0 && e1 >= 0 && e2 >= 0`；CW（`area < 0`）要求三边 `e0 <= 0 && e1 <= 0 && e2 <= 0`。正反绕序均光栅化（无背面剔除）。
   - 面积为 0（含截断后共线）时 `recip_area_degenerate=1`（`rasterizer.sv:983`），直接跳过不产生片元。
   - 边界框钳位到逻辑表面 `[0, 511] × [0, 255]`，可见区 `[0, 319] × [0, 239]` 外像素由后端逐拍裁剪。
3. **共享边规则**：
   - **当前 RTL 实现**：三边全包含（`>= 0` / `<= 0`），**不是** top-left fill rule。共享边像素会被相邻两个三角形依次光栅化，最终结果由深度比较与提交顺序决定。
4. **深度插值与比较**：
   - 导数与累加器为 32-bit signed Q16.16，输出 `z_acc[31:16]`（直接截断，不舍入）。
   - 子系统顶层固定 `.ENABLE_HIZ_REJECT(1'b0), .COLOR_LAZY_ZERO(1'b0)`。
   - 相等深度：`GEQUAL(011)` 与 `EQUAL(010)` 通过（后提交覆盖先提交）；`GREATER(100)` 与 `NEVER(111)` 不通过。
5. **颜色组合、抖动与 RGB565 写回**：
   - 内部颜色通道为 11-bit signed Q4.7（UNORM 范围 `[0x000, 0x080]`）。
   - 双周期 Combiner：`(A - B) * C + D`，乘积取 `[17:7]`，饱和加并钳位到 `[0x000, 0x080]`。
   - 常用基线模式：
     - `SOLID    = 64'h7670_7670_7673_7673`（直通 `SHADE0`）
     - `TEXTURED = 64'h7670_7670_7371_7371`（`TEX0 * SHADE0`）
     - `ADD_DEST = 64'h7670_9670_7673_7673`（pass1 加 `DST_COLOR`，目的 RGB565 经 `fb_promote.sv` 提升至 Q4.7）
   - `dither_en=0` 透传；`dither_en=1` 施加 4×4 Bayer 偏移（`dither.sv:93-118`）。
6. **纹理与透视**：
   - `S = U/W`、`T = V/W` 为 signed Q4.12，`Q = 1/W` 经 `raster_recip_q`（1024 项 LUT + 线性插值）还原 `1/Q`（UQ7.10）。
   - `texture_uv_coord.sv`：wrap 模式 `0=REPEAT, 1=CLAMP, 2=MIRROR`；apparent 坐标右移 1 位得 `u_idx/v_idx`，`{v[0], u[0]}` 选 2×2 象限。
7. **视频扫描（Scanout）**：
   - 640×480@60Hz：`HT=800, VT=525, VSTART=33, VEND=513`，`HSYNC = !(656 <= h < 752)`，`VSYNC = (v < 523)`，`DE = (h < 640 && 33 <= v < 513)`。
   - 320×240 → 640×480 采用 2× 最近邻放大：`sx = h / 2, sy = (v - 33) / 2`。
   - RGB565 → RGB332 直接截低位：`{rgb565[15:13], rgb565[10:8], rgb565[4:3]}`。

---

## 4. 规范与当前实现的待判定差异（Pending Decisions）

| ID | 主题 | 当前 RTL 行为 | 规范/常规图形学预期 | 处理策略 |
|---|---|---|---|---|
| PD-01 | 亚像素坐标截断 | `rasterizer.sv:889-894` 丢弃 `v_x/y[3:0]` | Q12.4 参与子像素边函数或半像素中心采样 | 冻结当前 RTL 截断为 C 位精确基线；D 高精度模型显式报告截断导致的覆盖差异 |
| PD-02 | 共享边规则 | 三边全包含 `>= 0` / `<= 0` | Top-left fill rule 避免共享边双写 | 冻结全包含规则为当前基线；不静默改为 top-left |
| PD-03 | Dither 与参考模型 | `dither.sv` 注释称上游 digital twin 忽略 `dither_en` | 启用 dither 时应与硬件 Bayer 偏移一致 | C 模型实现精确 `dither_en=0/1` 两条路径并分别标注 |
| PD-04 | 倒数近似误差 | `raster_recip_area` / `raster_recip_q` 使用 LUT 近似 | 精确有理数/浮点除法 | C 复现硬件定点契约，D 给出精确数学误差分布与分类 |
| PD-05 | 纹理 U/V 连线对调（`DEFECT-02`） | `pico_gs_core_top.sv:591-592` 将 `rast_frag_uv0[15:0]` 接 `frag_u0`、`[31:16]` 接 `frag_v0`，与 `raster_edge_walk.sv:636`（`{U[31:16], V[15:0]}`）相反；Task 03 基线 `gpu_subsystem_frame_tb.sv:213,248` 已按对调语义编写 | `frag_u0=rast_frag_uv0[31:16]`, `frag_v0=rast_frag_uv0[15:0]` | 本轮保留原 10 项基线目标不破坏，不降低 C/D 检查强度，单独上报待宿主裁决同步修复 RTL 与基线 TB |

> **本轮已修复缺陷**：`DEFECT-01`（`rtl/gpu_pico/components/rasterizer/src/rasterizer.sv:971-978`：`S_RECIP_WAIT` 未在 `recip_area_valid_out` 同拍判别单周期脉冲 `recip_area_degenerate`，导致零面积退化三角形写入 Setup FIFO 并光栅化出冗余像素）已于隔离提交 `04fddf9` 修复并通过先失败后通过复测。

---

## 5. 共享版本化场景与结果格式（v1）

- 场景样例：`sim/verification/spec/sample_scene_v1.json`
- 结果样例：`sim/verification/spec/sample_result_v1.json`
- 统一二进制帧导出（行优先，little-endian）：
  - `frame_<id>_rgb565.bin`：`320 * 240 * 2 = 153,600` 字节
  - `frame_<id>_z16.bin`：`320 * 240 * 2 = 153,600` 字节
  - `frame_<id>_rgb332.bin`（当 `check_video=true`）：`640 * 480 = 307,200` 字节
- 统一 SV 命令流格式（`.cmd`，每行一条指令）：
  - `UPLOAD_CHECKER <phase_0_or_1>`
  - `CLEAR <color_en_0_1> <z_en_0_1> <rgb565_hex4>`
  - `RAW <reg_hex2> <data_hex16>`
  - `FLUSH`
  - `CHECK_SURFACE <frame_id>`
  - `PRESENT <frame_id> <check_video_0_1>`
  - `INJECT_NEG <kind> <arg0> <arg1>`（仅受控负例使用：`PIXEL_FLIP` / `BAD_MMIO` / `BAD_CMD` / `BAD_Z_MODE` / `AXI_STALL`）

## R2 裁决：PD-05（DEFECT-02）

主机顶点 `ST` 按 `{32'b0, S[15:0], T[15:0]}` 打包。`rasterizer.sv` 分别从高、低半字取 S、T，`raster_edge_walk.sv` 完成透视除法后输出 `{U[31:16], V[15:0]}`。R2 修复 `pico_gs_core_top.sv`，使像素流水线接收 `frag_u0=rast_frag_uv0[31:16]` 和 `frag_v0=rast_frag_uv0[15:0]`。

纹理采样将包裹后的 U、V 各右移一位作为索引块坐标。U 选择块内列和字节通道，V 选择块内行。调色板象限使用 `{V[0], U[0]}`，与 C++ 定点模型的 `2*(v&1)+(u&1)` 一致。

`gpu_subsystem_frame_tb.sv` 的期望来自顶点 S/T/Q 插值得出的 U/V、按 U 列 V 行上传的棋盘纹理及同一象限编码。R2 用独立的非对称索引纹理与手算 RGB565 锚点验证方向，并与 C++ 定点模型逐帧比对。
