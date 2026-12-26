`default_nettype none

// [Electrix-3D Port] 源自 londey/pico-gs @ 07eaf6c4d1b221e5bf7efba1b6778a90ddd1932f (MIT)
// 原始路径: rtl/components/pixel-write/src/color_tile_tag_bram.sv
// 移植说明: 移除 Lattice ECP5 硬原语 PDPW16KD，改用统一可综合 32x9 分布式 RAM
//           行为模板（仿真与综合共用同一套 RTL），保留 clkr 端口（与 clk 同源），
//           保持常开 1 周期同步读与同拍同址读写读旧值（read-first）语义。

module color_tile_tag_bram (
    input  wire       clk,
    input  wire       clkr,    // 读端口时钟（与 clk 同接，无跨时钟域）
    // 写端口
    input  wire       wr_en,
    input  wire [4:0] wr_addr, // 32 项（5 位 set 索引）
    input  wire [8:0] wr_data, // 9 位 tag (tile_idx[13:5])
    // 读端口（1 周期延迟，常开读）
    input  wire [4:0] rd_addr,
    output wire [8:0] rd_data
);

    (* ram_style = "distributed" *)
    logic [8:0] mem [0:31];
    logic [8:0] rd_data_r;

    always_ff @(posedge clk) begin
        if (wr_en) begin
            mem[wr_addr] <= wr_data;
        end
    end

    always_ff @(posedge clkr) begin
        rd_data_r <= mem[rd_addr];
    end

    assign rd_data = rd_data_r;

endmodule

`default_nettype wire
