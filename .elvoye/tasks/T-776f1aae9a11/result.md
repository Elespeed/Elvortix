# Issue #17 GPU 验证框架与限时专项回归交付结果

- **候选分支**：`gpu-verification/v01-v02-framework`（未合入 main，未开展 SoC 集成）
- **子单验收**：#12(A) PASS / #13(B) PASS / #14(C) PASS / #15(D) PASS / #16(E) PASS
- **端到端单帧贯通**：RTL == C++ 定点参考 == Python 精确数学三方逐位一致（RGB565=0xca7c8b86, Z16=0x3a202678, RGB332=0xce5d9af0）；冷构建 56.52s+7.69s，热缓存 0.00s+7.72s；pixel_flip 与 proto_bresp 受控负例均退出 1。
- **原 10 项基线 GPU 目标**：10/10 PASS（修复 DEFECT-01 前后均全绿）；3 项 SoC/sketch 目标 NOT_RUN。
- **限时专项（44 例）**：修复 DEFECT-01（提交 04fddf9，rasterizer.sv 退化三角形泄漏）后 34/44 PASS，覆盖率 71/71 hit（100%）、61/71 passed、0 uncovered、4 unreachable，0 协议错误；剩余 10 例 FAIL 100% 归因于待决缺陷 DEFECT-02 / PD-05（pico_gs_core_top.sv:591-592 纹理 U/V 对调，与 Task 03 基线 TB 耦合，待宿主裁决）。
- **详细报告**：`sim/verification/spec/gpu_verify_campaign_report_v1.md`