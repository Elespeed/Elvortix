# GPU 回归

从仓库根目录运行。Windows 端需要 Python 3.11 或以上版本，默认 WSL 发行版需要 Verilator、g++、make 和 GNU coreutils。在 Linux 上可用 Python 3.11 或以上版本直接运行。

```powershell
$runner = "sim/verification/runner/run_gpu_verify.py"
python $runner
python $runner --profile unit --targets pico_gs_tag_bram_smoke --seeds 1,2 --jobs 2
python $runner --targets gpu_verify_smoke --scene path/to/scene.cmd --seed 42 --plusargs=+AW_DELAY=2
elantio run pico_gs_tag_bram_smoke --config elantio.toml --execution-target wsl
```

目标的顶层、文件清单和编译参数来自 `elantio.toml`。

| Profile | 默认用例 |
| --- | --- |
| `smoke` | 统一 testbench 的内建单帧场景，种子 1 |
| `unit` | 六个 pico-gs 单元目标，种子 1 |
| `random` | 同步帧级 GPU 子系统目标，种子 1 至 4 |
| `stress` | 异步帧级 GPU 子系统目标，种子 1 至 8 |
| `full` | 统一 testbench、六个单元和四个子系统目标，种子 1 |

`--targets` 可覆盖 profile 的目标列表，`--seed` 和 `--seeds` 可覆盖默认种子。`--timeout` 指定单用例仿真秒数。`--jobs` 控制并行用例数。`--plusargs` 每次接受一个参数，可重复使用。`--scene` 接收冻结契约的 v1 `.cmd` 命令流。统一 testbench 默认使用内建场景，其帧数据与契约结果位于用例目录的 `gpu/`。

默认输出根目录为 `.elantio/runs/gpu-verify`，可通过 `--out-dir` 改写。每次运行创建唯一目录，其中包含 `manifest.json` 和逐用例的 `transcript.log`、`result.json`。可复用编译产物存放在同一输出根目录下的 `build-cache/`。仿真失败、超时及依赖缺失都会返回非零。仿真超时通常返回 124。

```powershell
python $runner --resume path/to/manifest.json
python $runner --rerun-failed path/to/manifest.json
python $runner --replay path/to/run_dir --vcd
```

续跑和失败重跑会核对 Git 提交、当前依赖、编译键及用例输入，保留匹配的 PASS，并执行其他用例。可用 `--targets` 或种子选项缩小范围。续跑写入新的运行目录，可用 `--out-dir` 指向原运行的输出根目录以共享缓存。重放接受运行目录、清单或单用例结果。默认关闭波形，调试时用 `--vcd` 在用例目录生成 `wave.vcd`。

## 定向验收

```powershell
python -B sim/verification/runner/verify_runner.py
```

验收只使用真实 Tag RAM RTL。脚本为本次证明创建独立缓存，并在临时编译清单中绑定探针模块，验证嵌套文件清单、传递头文件变更导致重新编译，以及真实 `$fatal` 的退出码传播。运行结束后临时源文件会被清理，清单、日志及波形留在 `.elantio/runs/gpu-verify/self-check-*/`。
