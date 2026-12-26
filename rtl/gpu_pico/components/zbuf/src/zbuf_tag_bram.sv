`default_nettype none

// [Electrix-3D Port] 源自 londey/pico-gs @ 07eaf6c4d1b221e5bf7efba1b6778a90ddd1932f (MIT)
// 原始路径: rtl/components/zbuf/src/zbuf_tag_bram.sv
// 移植说明: 移除 Lattice ECP5 硬原语 PDPW16KD，改用统一可综合 32x9 分布式 RAM
//           行为模板（仿真与综合共用同一套 RTL），保持 1 周期同步读、re=0 保持输出
//           以及同拍同址读写读旧值（read-first）语义。

module zbuf_tag_bram (
    input  wire       clk,
    // 写端口
    input  wire       we,
    input  wire [4:0] waddr,   // 32 项（5 位 set 索引）
    input  wire [8:0] wdata,   // 9 位 tag
    // 读端口（1 周期延迟，re=0 时保持输出）
    input  wire       re,
    input  wire [4:0] raddr,
    output wire [8:0] rdata
);

    (* ram_style = "distributed" *)
    logic [8:0] mem [0:31];
    logic [8:0] rdata_r;

    always_ff @(posedge clk) begin
        if (we) begin
            mem[waddr] <= wdata;
        end
    end

    always_ff @(posedge clk) begin
        if (re) begin
            rdata_r <= mem[raddr];
        end
    end

    assign rdata = rdata_r;

endmodule

`default_nettype wire
