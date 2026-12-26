# 上游 `pico-gs` 验证复现补丁与最小运行说明

本目录仅存放许可允许的自研兼容头与针对上游仿真导出器的最小差异补丁，不包含任何上游未审计素材、二进制或原始日志。

- **上游仓库**：`https://github.com/londey/pico-gs`（MIT 许可证）
- **固定提交**：`07eaf6c4d1b221e5bf7efba1b6778a90ddd1932f`

## 文件说明

1. `compat_include/format`：供 Ubuntu 22.04 默认 `g++ 11.4.0` 编译上游 `rtl/tb/harness.cpp` 使用的轻量 C++20 `<format>` 兼容头，不修改上游源码、不污染全局工具链。
2. `harness_zbuf_32set_export.patch`：修正上游 `rtl/tb/harness.cpp` 中 Z-buffer 导出器按旧版 128 组重建缓存地址的缺陷（实际 RTL `zbuf_tile_cache` 为 32 组、9 位 tag、`bram_base = (way << 9) | (set << 4)`），同时写出原始 16 位小端 `.z16` 平面用于与移植核心逐位比对。

## 隔离目录最小复现步骤

在仓库外的隔离工作目录（例如 `<OUT_DIR>`）执行：

```bash
# 1. 在隔离目录获取上游固定提交
git clone https://github.com/londey/pico-gs.git "<OUT_DIR>/pico-gs"
git -C "<OUT_DIR>/pico-gs" checkout 07eaf6c4d1b221e5bf7efba1b6778a90ddd1932f

# 2. 使用轻量 <format> 兼容头（可选：应用 32-set Z-exporter 补丁）
git -C "<OUT_DIR>/pico-gs" apply "<REPO_ROOT>/sim/test/gpu_pico/upstream_compat/harness_zbuf_32set_export.patch"
export CPLUS_INCLUDE_PATH="<REPO_ROOT>/sim/test/gpu_pico/upstream_compat/compat_include:<OUT_DIR>/pico-gs/rtl/tb${CPLUS_INCLUDE_PATH:+:$CPLUS_INCLUDE_PATH}"

# 3. 经上游构建入口（integration/Makefile 或 Verilator 5.048）编译上游 harness 并运行 golden 场景
#    （具体 SV 源清单以固定提交 07eaf6c4 内的 integration/ 构建脚本为准）
cd "<OUT_DIR>/pico-gs/integration"
# 编译生成 Vgpu_top 后，分别运行两条 golden 场景：
# "<OUT_DIR>/obj/Vgpu_top" depth_test "<OUT_DIR>/ver_011_depth_test.png" --zbuf "<OUT_DIR>/ver_011_depth_test_zbuf.png"
# "<OUT_DIR>/obj/Vgpu_top" textured_cube "<OUT_DIR>/ver_014_textured_cube.png" --zbuf "<OUT_DIR>/ver_014_textured_cube_zbuf.png"
```

## 预期原始 Z16 参考校验（固定提交 `07eaf6c4`）

- `ver_011_depth_test`（512×480）：`.z16` SHA-256 = `c6070868db9275b658de3435d03663182039aa982c7f2e0be89f15d94ceac108`
- `ver_014_textured_cube`（512×512）：`.z16` SHA-256 = `c131d2acbd0db01b6559798b627008841bfc7b330eee78aa9d0240e72ebf29b9`
