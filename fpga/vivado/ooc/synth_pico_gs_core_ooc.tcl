# Electrix-3D Task 02 — Vivado 2020.2 OOC 综合脚本（pico_gs_core_top）
# 用法（在仓库根目录执行）:
#   vivado -mode batch -nojournal -nolog -source fpga/vivado/ooc/synth_pico_gs_core_ooc.tcl -tclargs <out_dir>

set out_dir [lindex $argv 0]
if {$out_dir eq ""} {
    set out_dir "ooc_out"
}
file mkdir $out_dir

set part "xc7a200tfbg676-1"
set top  "pico_gs_core_top"

# 从 rtl/gpu_pico/pico_gs_core.f 读取有序 SV 源文件列表
set fl [open "rtl/gpu_pico/pico_gs_core.f" r]
set sv_files {}
while {[gets $fl line] >= 0} {
    set s [string trim $line]
    if {$s eq "" || [string match "#*" $s] || [string match "//*" $s]} {
        continue
    }
    lappend sv_files $s
}
close $fl

read_verilog -sv $sv_files
read_xdc "fpga/vivado/ooc/pico_gs_core_ooc.xdc"

synth_design -top $top -part $part -mode out_of_context

report_utilization -file "$out_dir/${top}_util.rpt"
report_utilization -hierarchical -hierarchical_depth 3 -file "$out_dir/${top}_util_hier.rpt"
report_timing_summary -delay_type max -report_unconstrained -max_paths 10 -file "$out_dir/${top}_timing.rpt"
report_ram_utilization -file "$out_dir/${top}_ram.rpt"
puts "OOC_SYNTH_DONE: top=$top part=$part out_dir=$out_dir"
