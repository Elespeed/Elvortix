# V03 FPGA OOC 资源与时序基线复核

## 结论

- OOC 综合执行状态：**BLOCKED**。宿主可发现 Vivado 2020.2 的启动入口，但 `vivado -version` 未正常输出版本且退出码为 1；当前会话未配置 `XILINXD_LICENSE_FILE`、`LM_LICENSE_FILE` 或 `MGLS_LICENSE_FILE`。不能据此确认许可证可用，因此本报告不提供任何估算或虚构的利用率、时序、关键路径数据。
- 核查目标器件为 `xc7a200tfbg676-1`。脚本输入与 RTL / OOC 约束文件相对仓库根目录解析。
- 被核对输入相对 R2 提交 `ebcda29` 未发现变更（`rtl/gpu_subsystem`、`rtl/gpu_pico`、`fpga/vivado/ooc`）；此结论仅表示当前提交与该 R2 基线输入一致，不代表 OOC 结果或板级结果。

## 静态核查

### OOC 脚本与输入清单

- `synth_gpu_subsystem_ooc.tcl` 顶层为 `gpu_subsystem_top`，器件为 `xc7a200tfbg676-1`；读取 `rtl/gpu_subsystem/gpu_subsystem.f`，递归展开其 `-f rtl/gpu_pico/pico_gs_core.f`。展开后 35 个 SystemVerilog 文件，缺失 0 个。
- GPU 子系统脚本检查 `rtl/gpu_pico/components/rasterizer/recip_area_init.hex` 与 `recip_q_init.hex` 均可读。当前文件 SHA-256 分别为 `661FF9F8AC625EC96A2E463CEF737AE1BDFD0D400219F920FDFC9E464227B805` 和 `B8CDF423854C65F73B00B56C8CBDBF35470072796565F7123E474F194BFD8311`。
- `synth_pico_gs_core_ooc.tcl` 顶层为 `pico_gs_core_top`，器件同上；读取 `rtl/gpu_pico/pico_gs_core.f`，29 个源文件缺失 0 个。该脚本没有单独检查 ROM，但核心 RTL 引用上述两份初始化文件；两文件均存在。
- Filelist、ROM 路径依赖从仓库根目录运行。脚本没有显式切换到脚本所在目录；复现命令需从仓库根目录执行。

### 时钟与 CDC 约束

- `gpu_subsystem_ooc.xdc` 约束输入端口 `core_clk` 周期 20.000 ns（50 MHz），`pixel_clk` 周期 40.000 ns（25 MHz）。
- 两个时钟方向均有 20.000 ns `set_max_delay -datapath_only`，没有用异步时钟组把跨域路径整体豁免。
- 对 line FIFO 写/读 Gray 指针同步器和 scanout underflow 同步器各设 10.000 ns bus skew。需结合 Vivado 实际层级 cell 名称确认通配符命中；静态检查无法证明约束对象非空或报告中的 CDC 分类。
- `pico_gs_core_ooc.xdc` 仅对 `clk` 施加 20.000 ns（50 MHz）时钟约束；此 OOC 核心没有像素时钟约束或 CDC 约束。这与其当前单时钟 OOC 范围一致。
- OOC 综合运行后应检查未约束路径、CDC 详细报告、bus skew 约束对象及 WNS/TNS。当前没有报告文件，不能声称路径已满足时序或 CDC 已清零。

## 综合结果

因工具版本命令失败且许可证状态未能确认，未运行 OOC 综合。以下项目均为 **未测量**：层级 LUT、FF、BRAM36、BRAM18、DSP、剩余预算、WNS、TNS、关键路径起止寄存器与逻辑级数、CDC 告警数及未约束路径摘要。不得将历史综合或静态估计当作本次实测值。

本任务目标应明确称为独立 Out-of-Context 综合。即使完成，也不代表板级或整机布局布线、收敛或时序签核。

## 复现方法

在已安装且许可证有效的 Vivado 环境中，从仓库根目录运行；将输出放在仓库外临时目录，避免生成物进入 Git 工作区。以下为 PowerShell 形式，`<临时输出目录>` 由执行者提供：

```powershell
vivado -mode batch -nojournal -nolog -source fpga/vivado/ooc/synth_gpu_subsystem_ooc.tcl -tclargs <临时输出目录> ebcda29
vivado -mode batch -nojournal -nolog -source fpga/vivado/ooc/synth_pico_gs_core_ooc.tcl -tclargs <临时输出目录>
```

完整逻辑输入：

- GPU subsystem：`rtl/gpu_subsystem/gpu_subsystem.f`（及其嵌套引用 `rtl/gpu_pico/pico_gs_core.f`）、`fpga/vivado/ooc/synth_gpu_subsystem_ooc.tcl`、`fpga/vivado/ooc/gpu_subsystem_ooc.xdc`、两份 `rtl/gpu_pico/components/rasterizer/*_init.hex` ROM。
- Pico core：`rtl/gpu_pico/pico_gs_core.f`、`fpga/vivado/ooc/synth_pico_gs_core_ooc.tcl`、`fpga/vivado/ooc/pico_gs_core_ooc.xdc`；核心 RTL 引用的两份 ROM 也必须在仓库根目录下可读。
- 两次运行均需记录 Vivado 精确版本、实际加载 part、命令返回码，并保留临时目录中的 utilization / hierarchical utilization / RAM / timing 报告；GPU subsystem 脚本另生成 clocks、CDC、CDC details 与 bus skew 报告。

## 风险与下一步

1. 先修复或确认 Vivado 命令入口可正常启动，并提供有效许可证配置；随后重跑 GPU subsystem OOC，视时间运行 Pico core OOC。
2. 检查约束对象解析结果与时序报告中的 unconstrained paths；报告应列出真实层级资源、预算、WNS/TNS、关键路径及 CDC 发现。
3. 当前静态核查不能替代综合 elaboration；Vivado 可能揭示综合兼容性、初始化文件解析或约束对象匹配问题。
