# Elvortix

Elvortix（原名 Electrix-3D）是基于 LoongArch 的 FPGA SoC，集成 3D 图形渲染与显示。

## 当前研发方向与项目规划

- **已暂停**：旧 Scene Controller 论文专项实验矩阵已暂停，不再作为当前工程门禁或主线开发目标。
- **工程基础（`engineering-foundation`）**：冻结干净基线、接入官方 Elantio 工作流与冒烟入口，并保持历史与实测证据可追溯。
- **后续方向**：`frame-verification`（面向高阶 3D 处理器的自动帧验证）与 `advanced-3d-renderer`（首要方向为 **Z-buffer / 深度缓冲**；下一阶段先完成公开开源方案、许可证与架构选型调查，再行移植与验证）。

> **Windows / WSL 使用说明**：托管管理命令（`elantio status` / `elantio doctor` / `elantio project schedule` / `elantio task context` / `elantio policy show`）在 Windows 主宿主直接运行；真实 Verilator 5.048 仿真（`elantio run ... --execution-target wsl` / `make -C fpga/verilator ...`）按需调用 WSL 执行。

| 目录 | 内容 |
| --- | --- |
| `rtl/` | SoC 与图形硬件 RTL |
| `sim/` | 仿真 testbench、监视器和帧输出 |
| `fpga/` | FPGA 工程与 Verilator 批量仿真 |
| `sdk/` | 固件、示例与工具链配置 |
| `tools/` | 帧检查、图形资产与回归工具 |
| `assets/` | 图形资产和测试素材 |
| `experiments/` | 可复现的实验配置与汇总 |
| `doc/` | 工程资料 |
| `.elantio/` | Elantio 受管记录与策略 |

## 快速开始

在 Windows 主宿主使用全局安装的官方 [Elespeed/Elantio](https://github.com/Elespeed/Elantio) CLI（`elantio version` 核验固定内核），Linux/WSL 中准备 GNU Make、支持协程的 C++ 编译器与 Verilator 5.048+ 用于仿真。

```sh
elantio install --check --repo .
elantio run scene_cmd_fifo_smoke --config elantio.toml --execution-target wsl
elantio run sketch_book_smoke --config elantio.toml --execution-target wsl
make -C fpga/verilator TB=scene_cmd_fifo_tb run-batch
python tools/frame_output_check.py --help
```

查看 [帧检查说明](tools/README.md)、[仓库工作约定](AGENTS.md)、[仿真目标配置](elantio.toml)和[受管项目入口](.elantio/managed.yaml)。

### 帧与固件路径

SketchBook 的 PPM 和元数据直接写入本次 Elantio 运行目录 `.elantio/runs/sketch_book_smoke/<run_id>/`。Make 批处理的帧目录为 `sim/frame_output/`。

SoC 冒烟测试需要先在 WSL 中构建 Sketch OS。默认运行目录下，testbench 的 `../../sdk/axi_ram.mif` 指向 `.elantio/runs/sdk/axi_ram.mif`，需在运行前复制生成的映像。

```sh
make -C sdk/software/examples/sk_os
mkdir -p .elantio/runs/sdk
cp sdk/axi_ram.mif .elantio/runs/sdk/axi_ram.mif
elantio run sketch_soc_smoke --config elantio.toml --execution-target wsl
```
