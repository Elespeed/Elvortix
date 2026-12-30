# Issue #30 总控任务：GPU 可视化与科研性能基线（V02b + V03）

- 承接：#23 / `T-4e2fd0571c07`，关联 #10
- 来源消息：`msg-20261230-elvortix-v02b-v03-01` (`dragon` -> `gemini`)
- 基线分支与提交：`gpu-verification/v01-v02-framework@ebcda29a078c15e6f3be6bea86cb6d5944f068ab`（R2 代码验收 `58b9465837f3e026e5f6e025f9c36e0945cd3683`）
- 独立工作树与候选分支：`D:\FPGA\Elvortix-gpu-v02b-v03` (`gpu-development/v02b-v03`)
- 子任务清单：
  - #24 A (P0) 独立审核 R2 及基线冻结
  - #25 B (P1) V02b Blender/OBJ 场景桥接及动画烘焙 (`tools/gpu_scene_bridge/`)
  - #26 C (P1) V02b 软件预览与真实 RTL 逐帧回放 (`tools/gpu_viewer/`)
  - #27 D (P0) V03 被动硬件性能计数与指标契约 (`sim/verification/sv/`, `sim/verification/perf/`)
  - #28 E (P1) V03 毕设基线场景与 benchmark 数据报告 (`experiments/gpu_baseline/`)
  - #29 F (P1) V03 FPGA 资源/时序基线复核 (`fpga/vivado/ooc/` 只读/最小脚本核验)
