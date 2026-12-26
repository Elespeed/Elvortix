# Electrix-3D Task 02 — pico_gs_core_top OOC 综合初始时钟约束
# 器件: xc7a200tfbg676-1 | 初始目标: 50 MHz（周期 20.000 ns）
# 注: 本约束仅用于 Out-of-Context (OOC) 模块级综合估算，不代表整机布局布线收敛。
create_clock -name core_clk -period 20.000 [get_ports clk]
