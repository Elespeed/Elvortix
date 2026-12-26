#!/usr/bin/env bash
set -euo pipefail

# 从仓库根目录解析文件清单与光栅化查找表。
cd -- "$(dirname -- "$(realpath -- "$0")")/../../../.."
repo_root=$PWD
out_dir=$(realpath -m -- "${OUT_DIR:-/tmp/electrix3d_pico_gs_unit}")
case "$out_dir/" in
    "$repo_root/"*) echo 'OUT_DIR must be outside the git worktree' >&2; exit 2 ;;
esac
version=$(verilator --version)
if [[ $version != "Verilator 5.048 "* ]]; then
    echo "Expected Verilator 5.048, received: $version" >&2
    exit 2
fi
echo "$version"

mkdir -p -- "$out_dir"
passed=0
failed=0
for name in tag_bram early_z zbuf_uninit color_tile_cache dither rasterizer; do
    top="tb_$name"
    build_dir="$out_dir/$name"
    mkdir -p -- "$build_dir"
    if verilator --binary --timing -Wall -Wno-fatal -j "${JOBS:-4}" \
        --top-module "$top" --Mdir "$build_dir" \
        -F "fpga/verilator/filelist/tb_pico_gs_$name.f" >"$build_dir/build.log" 2>&1 &&
        "$build_dir/V$top" >"$build_dir/run.log" 2>&1 &&
        grep -Eq '^(RESULT: PASS|ALL TESTS PASSED)$' "$build_dir/run.log"; then
        printf 'PASS %s\n' "$name"
        grep -E '^=== Results:|^  (Passed|Failed):' "$build_dir/run.log"
        ((passed += 1))
    else
        printf 'FAIL %s (logs: %s)\n' "$name" "$build_dir"
        ((failed += 1))
    fi
done
printf 'Gate C unit suites: %d passed, %d failed\n' "$passed" "$failed"
((failed == 0))
