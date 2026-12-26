# Electrix-3D Gate B — Vivado 2020.2 双时钟 OOC 综合。
# 用法（在仓库根目录执行）：
#   vivado -mode batch -nojournal -nolog -source fpga/vivado/ooc/synth_gpu_subsystem_ooc.tcl -tclargs <out_dir>

set out_dir [lindex $argv 0]
if {$out_dir eq ""} {
    set out_dir "ooc_out"
}
file mkdir $out_dir

set part "xc7a200tfbg676-1"
set top "gpu_subsystem_top"

# 和 Verilator 一样，从仓库根目录解析嵌套清单与其中的源文件路径。
proc read_sv_filelist {path} {
    set fl [open $path r]
    set contents [read $fl]
    close $fl
    set sv_files {}
    foreach line [split $contents "\n"] {
        set entry [string trim $line]
        if {$entry eq "" || [string match "#*" $entry] || [string match "//*" $entry]} {
            continue
        }
        if {[regexp {^-f\s+(.+)$} $entry -> nested]} {
            lappend sv_files {*}[read_sv_filelist $nested]
        } else {
            lappend sv_files $entry
        }
    }
    return $sv_files
}

# 核心的 $readmemh 在综合时从仓库根目录读取这两份 ROM。
foreach rom {
    rtl/gpu_pico/components/rasterizer/recip_area_init.hex
    rtl/gpu_pico/components/rasterizer/recip_q_init.hex
} {
    if {![file isfile $rom] || ![file readable $rom]} {
        error "无法读取 ROM 初始化文件：$rom"
    }
}

read_verilog -sv [read_sv_filelist "rtl/gpu_subsystem/gpu_subsystem.f"]
read_xdc "fpga/vivado/ooc/gpu_subsystem_ooc.xdc"

synth_design -top $top -part $part -mode out_of_context

report_utilization -file "$out_dir/${top}_util.rpt"
report_utilization -hierarchical -hierarchical_depth 3 -file "$out_dir/${top}_util_hier.rpt"
report_ram_utilization -file "$out_dir/${top}_ram.rpt"
report_timing_summary -delay_type max -report_unconstrained -max_paths 10 -file "$out_dir/${top}_timing.rpt"
report_clocks -file "$out_dir/${top}_clocks.rpt"
report_cdc -file "$out_dir/${top}_cdc.rpt"
report_cdc -details -file "$out_dir/${top}_cdc_details.rpt"
report_bus_skew -file "$out_dir/${top}_bus_skew.rpt"
set git_sha [lindex $argv 1]
if {$git_sha eq ""} {
    if {[catch {exec git rev-parse HEAD} git_sha]} {
        if {[catch {exec wsl git rev-parse HEAD} git_sha]} {
            set git_sha "unknown"
        }
    }
}
set git_sha [string trim $git_sha]
puts "OOC_SYNTH_DONE: top=$top part=$part git_sha=$git_sha out_dir=$out_dir"
