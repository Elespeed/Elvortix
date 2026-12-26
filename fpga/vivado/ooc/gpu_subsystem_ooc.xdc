# Electrix-3D Gate B/C — 双时钟 OOC 物理时序与异步 CDC 约束。
# 不使用 set_clock_groups -asynchronous 掩盖跨时钟路径，改为显式 datapath_only 最大延迟
# 与 Gray 指针总线偏斜约束，确保同步器、Gray 指针与握手门控邮箱载荷在采样前到达。
# 系统集成若使用同源分频时钟，由整机约束按实际 MMCM/BUFG 关系覆盖或细化。

create_clock -name core_clk -period 20.000 [get_ports core_clk]
create_clock -name pixel_clk -period 40.000 [get_ports pixel_clk]

# 跨时钟域数据路径延迟上界 <= 1 个快时钟周期（20.0 ns），覆盖单 bit 同步器、Gray 指针及握手门控邮箱载荷。
set_max_delay -datapath_only -from [get_clocks core_clk] -to [get_clocks pixel_clk] 20.000
set_max_delay -datapath_only -from [get_clocks pixel_clk] -to [get_clocks core_clk] 20.000

# Gray 编码指针与事件计数器的位间偏斜严格限制在半个快时钟周期（10.0 ns）内。
# 源端按源时钟域匹配，避免 Vivado 将 Gray 高位归并至二进制计数器寄存器（如 rd_bin_reg[1]）时漏选端点。
set_bus_skew -from [get_clocks core_clk] -to [get_cells -hier -filter {NAME =~ *u_line_fifo/wr_gray_meta_reg*}] 10.000
set_bus_skew -from [get_clocks pixel_clk] -to [get_cells -hier -filter {NAME =~ *u_line_fifo/rd_gray_meta_reg*}] 10.000
set_bus_skew -from [get_clocks pixel_clk] -to [get_cells -hier -filter {NAME =~ *u_scanout/underflow_meta_reg*}] 10.000
