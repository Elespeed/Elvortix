# GPU 覆盖率与失败缩减

使用 Python 3.10+ 标准库。从仓库根目录执行以下命令。

```sh
python -m sim.verification.coverage.coverage_model --run scene_v1.json result.json --out-dir out/coverage
python -m sim.verification.coverage.stress_gen --seed 42 --out-dir out/stress
python -m sim.verification.coverage.gap_filler out/coverage/coverage_report.json --max-rounds 2 --time-budget-sec 30 --out-dir out/directed
python -m sim.verification.coverage.failure_reducer scene_v1.json --oracle-cmd 'python oracle.py {scene}' --out-dir out/failure
python -m unittest discover -s sim/verification/coverage -v
```

## 覆盖证据

`result.json` 保留 v1 字段。结果生产器可以在完成具体检查后附加如下记录，并为目标帧提供正常的帧结果。生产器应根据执行记录和检查结果填写这些字段。仅生成场景、匹配场景标签或得到整场 PASS 都不足以认定单项命中。

```json
{
  "coverage_observations": [
    {
      "bin_id": "axi/r_stall/present",
      "frame_id": 1,
      "executed": true,
      "observed": true,
      "passed": true
    }
  ]
}
```

- 几何和深度证据来自场景对应区域的像素或片元检查。对退化、裁剪和深度拒绝，检查应确保相关区域未写入。对共享边，需要检查共享像素的写入顺序或结果。
- AXI 证据应关联实际命令事务。AW/W 的延期和 B/R 的反压需由握手记录确认。`r_stall` 应关联该命令的状态或完成读取。随机反压需有该操作实际遭遇反压的记录。
- 换页证据来自 PRESENT 及 VSYNC 确认后的前页状态。对 `multi_frame_flip` 记录最后一个确认的帧。对 `clear_keep_z` 比较颜色清除和原有深度保留。
- 报告按场景与结果的版本、ID、种子和时钟模式配对，只接收最终状态为 PASS 或 FAIL 且带目标帧结果的记录。每个运行对每个 bin 最多计一次命中和一次通过。失败检查仍能命中，同一运行中该 bin 的所有有效检查通过才计为通过。

## 场景与运行

`stress_suite.json` 给出压力场景的执行顺序，每次从复位启动并等待 `INIT_DONE`。第二个及后续场景在首帧保留复位后的 Z 平面，并用 EQUAL 零深度三角形探测初始化。v1 没有帧中复位命令，因此这里的复位发生在独立场景启动之间。

定向生成默认只写场景和 `gap_manifest.json`，可传入 `--runner-cmd 'python runner.py {scene} {result}'` 进行最多两轮重放。执行器将 v1 结果写到 `{result}`，有实际命中证据的缺口会从清单中移除。命令按照 shell 引号规则拆成参数后直接启动。Windows 路径可用正斜杠。

## 失败重放

Oracle 每次接收独立场景文件路径，并向标准输出写一个 JSON 对象。用 `status: "FAIL"` 和 `failure_signature` 报告失败，其中包含 `frame_id`、`plane`、`x`、`y`、`got`、`expected`、`error_kind`。使用 v1 帧结果中的 `first_diff` 时，缺省的 `error_kind` 记为 `pixel_mismatch`。Oracle 可附带 `tool_versions` 与 `git_sha`。缩减保留失败帧 ID 及完整签名，结束前重新运行一次缩减后的场景。

`failure_bundle.json` 记录原始场景、时钟、反压和重放参数。可选的 `diff_artifacts: {"got": "got.bin", "expected": "expected.bin"}` 指向与候选场景同目录的 v1 行优先二进制平面。提供两个平面时输出完整三栏 P6 PPM，依次为实际值、期望值、品红色差异掩码。只有首个差异值时输出这个像素的三栏裁片，并在报告中记录原坐标。
