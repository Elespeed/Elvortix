`default_nettype none

module gpu_scan_line_fifo (
    input  wire        core_clk, core_rst_n,
    output logic       wr_slot_ready,
    input  wire        wr_en,
    input  wire  [8:0] wr_x,
    input  wire  [7:0] wr_data,
    input  wire        wr_commit,
    input  wire  [7:0] wr_line_y,
    input  wire        wr_flush_abort,
    input  wire        pixel_clk, pixel_rst_n,
    output logic [1:0] rd_avail_lines,
    output logic [7:0] rd_slot_y,
    input  wire        rd_en,
    input  wire  [8:0] rd_x,
    output logic [7:0] rd_data,
    input  wire        rd_pop
);
    (* ram_style = "block" *) logic [7:0] pixels [0:1023];
    logic [7:0] slot_y [0:1];
    logic [1:0] wr_bin, rd_bin, wr_gray, rd_gray;
    (* ASYNC_REG = "TRUE" *) logic [1:0] wr_gray_meta, wr_gray_sync;
    (* ASYNC_REG = "TRUE" *) logic [1:0] rd_gray_meta, rd_gray_sync;
    logic [1:0] wr_bin_next, rd_bin_next, wr_bin_seen;
    logic nonempty;

    // 深度为二，回卷后同一槽的两个 Gray 位均相反。
    assign wr_slot_ready = wr_gray != ~rd_gray_sync;
    assign wr_bin_next = wr_bin + 2'd1;
    assign rd_bin_next = rd_bin + 2'd1;
    assign wr_bin_seen = {wr_gray_sync[1], ^wr_gray_sync};
    assign rd_avail_lines = wr_bin_seen - rd_bin;
    assign nonempty = wr_gray_sync != rd_gray;
    assign rd_slot_y = nonempty ? slot_y[rd_bin[0]] : 8'b0;

    // 像素 SRAM 只有同步写和同步读；发布及回收指针维护两侧所有权。
    always_ff @(posedge core_clk) begin
        if (wr_en && wr_slot_ready && !wr_flush_abort) pixels[{wr_bin[0], wr_x}] <= wr_data;
    end

    always_ff @(posedge pixel_clk) begin
        if (rd_en && nonempty) rd_data <= pixels[{rd_bin[0], rd_x}];
    end

    always_ff @(posedge core_clk or negedge core_rst_n) begin
        if (!core_rst_n) begin
            wr_bin <= 2'b0;
            wr_gray <= 2'b0;
            rd_gray_meta <= 2'b0;
            rd_gray_sync <= 2'b0;
            slot_y[0] <= 8'b0;
            slot_y[1] <= 8'b0;
        end else begin
            rd_gray_meta <= rd_gray;
            rd_gray_sync <= rd_gray_meta;
            // 取消未发布的半行只丢弃写入，下一行从同一槽的 x=0 覆盖。
            if (wr_commit && wr_slot_ready && !wr_flush_abort) begin
                slot_y[wr_bin[0]] <= wr_line_y;
                wr_bin <= wr_bin_next;
                wr_gray <= wr_bin_next ^ (wr_bin_next >> 1);
            end
        end
    end

    always_ff @(posedge pixel_clk or negedge pixel_rst_n) begin
        if (!pixel_rst_n) begin
            rd_bin <= 2'b0;
            rd_gray <= 2'b0;
            wr_gray_meta <= 2'b0;
            wr_gray_sync <= 2'b0;
        end else begin
            wr_gray_meta <= wr_gray;
            wr_gray_sync <= wr_gray_meta;
            if (rd_pop && nonempty) begin
                rd_bin <= rd_bin_next;
                rd_gray <= rd_bin_next ^ (rd_bin_next >> 1);
            end
        end
    end
endmodule

`default_nettype wire
