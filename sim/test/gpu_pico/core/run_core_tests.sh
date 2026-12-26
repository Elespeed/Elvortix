#!/usr/bin/env bash
set -euo pipefail

if (( $# != 3 )); then
    echo "Usage: $0 PICO_GS_UPSTREAM GATE_A_OUT GATE_C_OUT" >&2
    exit 2
fi
upstream=$(realpath "$1")
gate_a=$(realpath "$2")
mkdir -p "$3"
out=$(realpath "$3")
cd "$(dirname "$0")/../../../.."
case "$out/" in
    "$PWD/"*) echo "Evidence directory must be outside the worktree" >&2; exit 2 ;;
esac
test_dir="$PWD/sim/test/gpu_pico/core"
{
    verilator --version
    g++ --version
} > "$out/toolchain.log"

verilator --cc --exe --build -j "${JOBS:-4}" --assert \
    --top-module pico_gs_core_top --Mdir "$out/obj" -CFLAGS -std=c++17 \
    -F fpga/verilator/filelist/tb_pico_gs_core_top.f \
    "$test_dir/sim_pico_gs_core.cpp" > "$out/build.log" 2>&1

status=0
"$out/obj/Vpico_gs_core_top" directed 2>&1 | tee "$out/directed.log" || status=1
(
    set -e
    for test in ver_011_depth_test ver_014_textured_cube; do
        "$out/obj/Vpico_gs_core_top" golden "$upstream/integration/scripts/$test.hex" "$out" || exit 1
    done
    python3 "$test_dir/compare_golden.py" "$upstream/integration/golden" "$gate_a" "$out"
) 2>&1 | tee "$out/golden.log" || status=1
exit "$status"
