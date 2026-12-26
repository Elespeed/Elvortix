`timescale 1ns/1ps
module tb_tag_bram;
    bit clk = 0;
    always #5 clk = ~clk;
    bit we, re;
    bit [4:0] waddr, raddr;
    bit [8:0] wdata;
    wire [8:0] z_data, color_data;
    int passed, failed;

    zbuf_tag_bram zbuf (.clk, .we, .waddr, .wdata, .re, .raddr, .rdata(z_data));
    color_tile_tag_bram color_cache (
        .clk, .clkr(clk), .wr_en(we), .wr_addr(waddr), .wr_data(wdata),
        .rd_addr(raddr), .rd_data(color_data)
    );

    function automatic bit [8:0] tag(input bit [4:0] addr);
        return {addr, ~addr[3:0]};
    endfunction

    task automatic check(input string label, input logic [8:0] actual, expected);
        if (actual === expected) passed++;
        else begin
            failed++;
            $display("FAIL: %s: expected %h, got %h", label, expected, actual);
        end
    endtask

    task automatic drive(input bit write_en, read_en,
                         input bit [4:0] write_addr, read_addr,
                         input bit [8:0] value);
        @(negedge clk);
        we = write_en;
        re = read_en;
        waddr = write_addr;
        raddr = read_addr;
        wdata = value;
    endtask

    task automatic sample(input logic [8:0] expected_z, expected_color);
        @(posedge clk);
        #1;
        check($sformatf("zbuf raddr=%0d", raddr), z_data, expected_z);
        check($sformatf("color raddr=%0d", raddr), color_data, expected_color);
    endtask

    initial begin
        // 连续写满 32 项，随后逐项检查采样沿前后的输出。
        for (int i = 0; i < 32; i++)
            drive(1, 0, 5'(i), 0, tag(5'(i)));
        drive(0, 1, 0, 31, 0);
        sample(tag(31), tag(31));
        for (int i = 0; i < 32; i++) begin
            drive(0, 1, 0, 5'(i), 0);
            #1;
            check("zbuf before read edge", z_data, tag(5'(i-1)));
            check("color before read edge", color_data, tag(5'(i-1)));
            sample(tag(5'(i)), tag(5'(i)));
        end

        // 禁读时改变地址，并改写当前读地址。
        drive(0, 0, 0, 5, 0);
        sample(tag(31), tag(5));
        drive(1, 0, 5, 5, 9'h1FD);
        sample(tag(31), tag(5));
        drive(0, 1, 0, 5, 0);
        sample(9'h1FD, 9'h1FD);

        // 连续执行同址冲突，随后切换写地址并读回。
        drive(1, 1, 7, 7, 9'h1FE);
        sample(tag(7), tag(7));
        drive(1, 1, 7, 7, 9'h1FF);
        sample(9'h1FE, 9'h1FE);
        drive(1, 1, 8, 7, 9'h155);
        sample(9'h1FF, 9'h1FF);
        drive(0, 1, 0, 8, 0);
        sample(9'h155, 9'h155);

        $display("=== Results: %0d passed, %0d failed ===", passed, failed);
        if (failed != 0) $fatal(1, "RESULT: FAIL");
        $display("RESULT: PASS");
        $finish;
    end
endmodule
