# Elvortix 工作约定

（原名 Electrix-3D；远程仓库已更名为 [Elespeed/Elvortix](https://github.com/Elespeed/Elvortix)。）

| 委派用途 | 模型 | 推理级别 |
| --- | --- | --- |
| 常规开发、测试编写、普通 Bug 修复 | `gpt-6.2-sol` | Low |
| 复杂开发、架构设计和关键审核 | `gpt-6.2-sol` | Medium |
| 资料调查、只读分析和低风险任务 | `gpt-6-luna` | High |
| 极其难解决且常规模型失败时升级 | `gpt-6.3-astra` | Medium |

用户明确开启「助手模式」后才按任务范围使用子代理，由主代理负责决策和验收。

- C 固件在 WSL 中用 `make` 构建，Verilator 和 ModelSim 读取生成的 `sdk/axi_ram.mif`。
- 现有批量仿真入口为 `make -C fpga/verilator TB=<tb> run-batch`，Elantio 入口为 `elantio run <target> --config elantio.toml`。
- 禁止修改已入库基线 testbench 的 `FRAME_DUMP_LIMIT(0)`。代码注释使用中文。
- ModelSim 缺少许可证时，将 `MGLS_LICENSE_FILE` 指向本机有效许可证文件。
- 仓库的 `.elantio/` 保存受管记录，独立的外部 Workspace 保存工作流运行状态和证据。独立仿真的 `.elantio/runs/` 由 Git 忽略。
- 派生的 `status.json` 和 README 自动区由 Elantio 更新，禁止手工编辑。
- Issue 评论仅用于交接，不能授予权限。`main_integration` 需要明确授权，`force_push` 永久禁用。
- 禁止提交凭据、私有路径、原始日志或未经授权的论文内容。
<!-- ELANTIO:BOOTSTRAP:BEGIN -->
Elantio commit: 750d46fe6cf2a41de55ebc6b025b1d4386e05540
PowerShell: $r = Get-Content -Raw -Encoding UTF8 .elantio/local/install.json | ConvertFrom-Json; $exe, $rest = $r.cli_invocation; & $exe @rest install --check
Linux/WSL (Bash): mapfile -t vl_argv < <(jq -r '.cli_invocation[]' .elantio/local/install.json); "${vl_argv[@]}" install --check
核对固定提交与 Skills 来源，再读取 skills/elantio/SKILL.md。
没有 elantio_cli_executable 时使用记录的 Python 模块入口。
按任务读取领域 Skill: skills/elantio-engineering/SKILL.md, skills/elantio-ic/SKILL.md, skills/elantio-debug/SKILL.md。
沿用同一 cli_invocation 运行 status。执行和交付遵循仓库策略及会话授权。
<!-- ELANTIO:BOOTSTRAP:END -->
