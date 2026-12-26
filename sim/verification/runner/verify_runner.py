"""在 WSL Verilator 上验证 runner 的缓存、续跑和返回码。"""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
from uuid import uuid4

from run_gpu_verify import ENTRY, OUTPUT, ROOT


def main():
    out = OUTPUT / f"self-check-{uuid4().hex[:8]}"

    def check(label, expected, status, *args):
        execution = subprocess.run(
            [sys.executable, str(ENTRY), "--out-dir", str(out), *args],
            cwd=ROOT, text=True, stdout=subprocess.PIPE,
        )
        manifest = Path(execution.stdout.splitlines()[0])
        case, = json.loads(manifest.read_text(encoding="utf-8"))["cases"]
        correct_code = execution.returncode != 0 if expected is None else execution.returncode == expected
        assert correct_code and case["status"] == status, (label, case)
        print(label, execution.returncode, case["cache_hit"],
              f"{case['build_sec']:.3f}s/{case['run_sec']:.3f}s", manifest.parent.name)
        return str(manifest), case

    target = ["--targets", "pico_gs_tag_bram_smoke"]
    cold, case = check("cold", 0, "PASS", *target)
    assert not case["cache_hit"] and case["build_sec"] > 0
    assert not case["vcd"] and not list(Path(cold).parent.rglob("*.vcd"))
    _, case = check("hot", 0, "PASS", *target, "--seed", "2")
    assert case["cache_hit"] and case["build_sec"] == 0
    check("resume-fresh", 0, "SKIPPED", "--resume", cold)
    timeout, _ = check("timeout", 124, "TIMEOUT", *target, "--timeout", "0.000001")
    check("resume-timeout", 0, "PASS", "--resume", timeout, "--timeout", "5")
    trace, _ = check("trace", 0, "PASS", "--replay", cold, "--vcd")
    assert list(Path(trace).parent.rglob("wave.vcd"))

    # 在临时目录绑定测试模块，覆盖嵌套清单、传递头文件和真实仿真失败。
    with tempfile.TemporaryDirectory(dir=ENTRY.parent) as temporary:
        probe = Path(temporary)
        relative = probe.relative_to(ROOT).as_posix()
        (probe / "outer.f").write_text("-f inner.f\n", encoding="utf-8")
        (probe / "inner.f").write_text(f"+incdir+{relative}\n{relative}/probe.sv\n", encoding="utf-8")
        header = probe / "probe.svh"
        header.write_text("`define PROBE_DELAY 1\n", encoding="utf-8")
        (probe / "probe.sv").write_text(
            '`include "probe.svh"\n'
            "module issue12_probe;\n"
            "  initial begin\n"
            "    #`PROBE_DELAY;\n"
            '    if ($test$plusargs("ISSUE12_FAIL")) $fatal(1, "ISSUE12_FAIL");\n'
            "  end\n"
            "endmodule\n"
            "bind tb_tag_bram issue12_probe issue12_probe_i();\n",
            encoding="utf-8",
        )
        build = ["--build-arg=-F", f"--build-arg={relative}/outer.f"]
        clean, before = check("nested-cold", 0, "PASS", *target, *build)
        header.write_text("`define PROBE_DELAY 2\n", encoding="utf-8")
        _, after = check("resume-stale-header", 0, "PASS", "--resume", clean)
        assert not after["cache_hit"] and before["dependency_hash"] != after["dependency_hash"]
        failed, failure = check("runtime-fail", None, "FAIL", *target, *build, "--plusargs=+ISSUE12_FAIL")
        assert failure["cache_hit"] and failure["run_sec"] > 0
        check("rerun-failed", failure["exit_code"], "FAIL", "--rerun-failed", failed)


if __name__ == "__main__":
    main()
