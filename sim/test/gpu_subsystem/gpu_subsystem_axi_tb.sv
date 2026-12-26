`timescale 1ns/1ps
module gpu_subsystem_axi_tb;
    localparam logic [31:0] VERSION='h00, CAPS='h04, STATUS='h08,
        ERR='h0c, LO='h10, HI='h14, COMMIT='h18, ACCEPT='h1c, RETIRED='h20,
        FLUSH_SEQ='h28, CLEAR_SEQ='h2c, FRAME_SEQ='h30, PRESENT_SEQ='h34,
        READ_LO='h38, READ_HI='h3c, READ_SEQ='h40, IRQ_STATUS='h44,
        IRQ_ENABLE='h48, EXEC_SEQ='h5c, EXEC_CODE='h60;
    localparam logic [31:0] BAD_MMIO=1, FIFO_FULL=2, BAD_CMD=4,
        BAD_Z_MODE=8, NOT_READY=64, ERROR_IRQ=16;
    localparam logic [1:0] OKAY=0, SLVERR=2;

    logic core_clk=0, pixel_clk=0, rst_n=0;
    always #10 core_clk = ~core_clk;
    always #20 pixel_clk = ~pixel_clk;
    logic [31:0] awaddr, wdata, araddr, rdata;
    logic [3:0] wstrb;
    logic awvalid=0, wvalid=0, arvalid=0, bready=0, rready=0;
    logic awready, wready, arready, bvalid, rvalid, irq;
    logic [1:0] bresp, rresp;

    gpu_subsystem_top dut (
        .core_clk, .pixel_clk, .rst_n, .irq, .debug_stall_prod(1'b0),
        .s_axi_awaddr(awaddr), .s_axi_awprot(3'b0),
        .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(wstrb),
        .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bvalid(bvalid), .s_axi_bready(bready), .s_axi_bresp(bresp),
        .s_axi_araddr(araddr), .s_axi_arprot(3'b0),
        .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(rdata), .s_axi_rresp(rresp),
        .s_axi_rvalid(rvalid), .s_axi_rready(rready),
        .video_red(), .video_green(), .video_blue(), .video_hsync(),
        .video_vsync(), .video_de(), .video_clk()
    );

    int checks;
    string phase;
    logic [31:0] accepted;
    logic [31:0] retired_sample;
    bit check_fifo_payloads;
    int fifo_payloads;

    // 无侵入地核对每一条排队命令送入核心时的快照与顺序。
    always @(posedge core_clk) begin
        if (check_fifo_payloads && dut.cmd_valid && dut.cmd_ready && dut.cmd_addr == 7'h30) begin
            check(fifo_payloads < 16 && !dut.cmd_rw &&
                  dut.cmd_wdata == (64'h11 | (64'(fifo_payloads) << 19)),
                  "wrong FIFO payload or order");
            fifo_payloads++;
        end
    end

    task automatic check(input logic condition, input string description);
        if (condition !== 1'b1)
            $fatal(1, "FAIL phase=%s check=%0d: %s", phase, checks+1, description);
        checks++;
    endtask

    // 在下降沿驱动，在上升沿判定握手与背压期间的响应。
    task automatic wr(input logic [31:0] addr, data,
                      input logic [1:0] expected=OKAY,
                      input logic [3:0] strb=4'hf,
                      input int gap=0, stall=0, align_clear=0);
        int aw_delay, w_delay;
        bit aw_done, w_done;
        aw_delay = gap < 0 ? -gap : 0;
        w_delay = gap > 0 ? gap : 0;
        aw_done = 0;
        w_done = 0;
        @(negedge core_clk);
        // 用完成脉冲对齐 W1C，覆盖同拍新事件优先。
        if (align_clear != 0)
            while (!dut.clear_done_pulse) @(negedge core_clk);
        awaddr = addr;
        wdata = data;
        wstrb = strb;
        while (!aw_done || !w_done) begin
            awvalid = !aw_done && aw_delay == 0;
            wvalid = !w_done && w_delay == 0;
            @(posedge core_clk);
            if (!aw_done || !w_done)
                check(!bvalid, "B response before both write handshakes");
            aw_done |= awvalid && awready;
            w_done |= wvalid && wready;
            if (aw_delay > 0) aw_delay--;
            if (w_delay > 0) w_delay--;
            @(negedge core_clk);
        end
        awvalid = 0;
        wvalid = 0;
        do @(posedge core_clk); while (!bvalid);
        check(bresp === expected, $sformatf("write %08h data=%08h BRESP=%0d expected=%0d",
                                          addr, data, bresp, expected));
        repeat (stall) begin
            @(posedge core_clk);
            check(bvalid && bresp === expected, "B response changed under backpressure");
        end
        @(negedge core_clk);
        bready = 1;
        @(posedge core_clk);
        check(bvalid && bresp === expected, "B response missing at handshake");
        @(negedge core_clk);
        bready = 0;
        check(!bvalid, "duplicate B response");
    endtask

    task automatic rd(input logic [31:0] addr, output logic [31:0] data,
                      input logic [1:0] expected=OKAY, input int stall=0);
        @(negedge core_clk);
        araddr = addr;
        arvalid = 1;
        do @(posedge core_clk); while (!arready);
        @(negedge core_clk);
        arvalid = 0;
        do @(posedge core_clk); while (!rvalid);
        data = rdata;
        check(rresp === expected, $sformatf("read %08h RRESP=%0d expected=%0d",
                                          addr, rresp, expected));
        repeat (stall) begin
            @(posedge core_clk);
            check(rvalid && rresp === expected && rdata === data,
                  "R response changed under backpressure");
        end
        @(negedge core_clk);
        rready = 1;
        #1;
        check(!arready, "RREADY must not combinationally raise ARREADY while RVALID is high");
        @(posedge core_clk);
        check(rvalid && rresp === expected && rdata === data, "R response missing at handshake");
        @(negedge core_clk);
        rready = 0;
        check(!rvalid, "duplicate R response");
    endtask

    // 验证旧读响应阻塞、释放当拍及连续读请求接收（无 RREADY->ARREADY 组合路径、无丢包/重复）。
    task automatic check_back_to_back_read_no_comb;
        logic [31:0] first_data, second_data;
        @(negedge core_clk);
        araddr = VERSION;
        arvalid = 1;
        do @(posedge core_clk); while (!arready);
        @(negedge core_clk);
        // 立刻发起第二笔连续读请求（CAPS），此时第一笔响应尚未消费。
        araddr = CAPS;
        arvalid = 1;
        do @(posedge core_clk); while (!rvalid);
        first_data = rdata;
        check(first_data === 32'h00010000 && rresp === OKAY, "first back-to-back read mismatch");
        check(!arready, "ARREADY must stay low while previous R response is pending");
        // 保持阻塞两拍，确认第二笔地址不被提前接收。
        repeat (2) begin
            @(posedge core_clk);
            check(rvalid && rdata === first_data && !arready, "pending R response or ARREADY violated");
        end
        // 拉高 RREADY 消费第一笔响应，同拍 ARREADY 仍须为 0（无组合路径）。
        @(negedge core_clk);
        rready = 1;
        #1;
        check(!arready, "RREADY->ARREADY combinational path detected during back-to-back read");
        @(posedge core_clk);
        check(rvalid && rdata === first_data && !arready, "first R handshake must not simultaneously accept second AR");
        // 释放后下一拍 ARREADY 拉高，精准接收第二笔地址 CAPS。
        @(negedge core_clk);
        rready = 0;
        #1;
        check(!rvalid && arready, "ARREADY must assert after R response retires");
        @(posedge core_clk);
        @(negedge core_clk);
        arvalid = 0;
        do @(posedge core_clk); while (!rvalid);
        second_data = rdata;
        check(second_data === 32'h00003f10 && rresp === OKAY, "second back-to-back read data mismatch");
        @(negedge core_clk);
        rready = 1;
        @(posedge core_clk);
        @(negedge core_clk);
        rready = 0;
        check(!rvalid, "duplicate second R response");
    endtask

    task automatic expect_reg(input logic [31:0] addr, expected,
                              input logic [31:0] mask='1, input int stall=0);
        logic [31:0] actual;
        rd(addr, actual, OKAY, stall);
        check((actual & mask) === expected,
              $sformatf("read %08h data=%08h expected=%08h mask=%08h",
                        addr, actual, expected, mask));
    endtask

    task automatic expect_error(input logic [31:0] error_bits);
        expect_reg(ERR, error_bits);
        wr(ERR, error_bits);
        expect_reg(ERR, 0);
    endtask

    task automatic bad_read(input logic [31:0] addr);
        logic [31:0] actual;
        rd(addr, actual, SLVERR, 5);
        check(actual === 0, "failed read must return zero");
        expect_error(BAD_MMIO);
    endtask

    task automatic stage(input logic [63:0] payload);
        wr(LO, payload[31:0]);
        wr(HI, payload[63:32]);
    endtask

    task automatic submit(input logic [31:0] command);
        wr(COMMIT, command);
        accepted++;
        expect_reg(ACCEPT, accepted);
    endtask

    task automatic reject(input logic [31:0] command, error_bits);
        wr(COMMIT, command, SLVERR);
        expect_reg(ACCEPT, accepted);
        expect_error(error_bits);
    endtask

    task automatic drain;
        logic [31:0] actual;
        // 序号允许在轮询之间跳跃，但不能倒退或越过已接收序号。
        do begin
            rd(RETIRED, actual);
            check(actual >= retired_sample && actual <= accepted, "invalid retirement sequence");
            retired_sample = actual;
            if (actual != accepted) repeat (64) @(posedge core_clk);
        end while (actual != accepted);
    endtask

    task automatic raw_read(input logic [6:0] index, input logic [63:0] expected);
        submit(32'h80 | {25'b0, index});
        drain();
        expect_reg(READ_SEQ, accepted);
        expect_reg(READ_LO, expected[31:0]);
        expect_reg(READ_HI, expected[63:32]);
    endtask

    initial begin
        repeat (4_000_000) @(posedge core_clk);
        $fatal(1, "TIMEOUT phase=%s checks=%0d accepted=%0d retired=%0d",
               phase, checks, accepted, retired_sample);
    end

    initial begin : scenarios
        logic [31:0] actual, word_addr, pattern, assembled, mode_value, last_mode;
        logic [31:0] clear_command, last_flush, last_present;
        phase = "reset gate";
        repeat (5) @(negedge core_clk);
        rst_n = 1;
        repeat (4) @(negedge core_clk);
        expect_reg(STATUS, 0, 1);
        reject('hff, NOT_READY);
        do begin
            repeat (64) @(posedge core_clk);
            rd(STATUS, actual);
        end while (!actual[0]);
        expect_reg(STATUS, 5, 7);
        check_back_to_back_read_no_comb();
        expect_reg(VERSION, 'h00010000);
        expect_reg(CAPS, 'h00003f10);
        expect_reg(RETIRED, 0);
        expect_reg(FLUSH_SEQ, 0);
        expect_reg(CLEAR_SEQ, 0);
        expect_reg(PRESENT_SEQ, 0);
        expect_reg(FRAME_SEQ, 0);

        phase = "independent AXI channels";
        for (int gap=-3; gap<=3; gap++) begin
            pattern = 32'habc00000 | (gap+3);
            wr(LO, pattern, OKAY, 4'hf, gap, 6);
            expect_reg(LO, pattern, '1, 7);
        end

        phase = "WSTRB and MMIO errors";
        for (int word_index=0; word_index<2; word_index++) begin
            word_addr = LO + 4*word_index;
            wr(word_addr, 0);
            assembled = 0;
            pattern = word_index == 0 ? 32'h78563412 : 32'hefcdab89;
            for (int lane=0; lane<4; lane++) begin
                wr(word_addr, pattern, OKAY, 4'b1 << lane);
                assembled[lane*8 +: 8] = pattern[lane*8 +: 8];
                expect_reg(word_addr, assembled);
            end
        end
        wr(COMMIT, 'hff, SLVERR, 4'b0111);
        expect_error(BAD_MMIO);
        wr(VERSION, 0, SLVERR);
        expect_error(BAD_MMIO);
        bad_read(COMMIT);
        wr('h64, 0, SLVERR);
        expect_error(BAD_MMIO);
        bad_read('h64);
        wr(LO+1, 0, SLVERR);
        expect_error(BAD_MMIO);
        bad_read(LO+1);
        bad_read('h1000);

        phase = "staging retention and command validation";
        // 成功的 RAW 读清空有效位图，然后只补写一个 staging 字。
        raw_read(7'h7f, 64'h00000b00_00006702);
        wr(LO, 'h6015);
        reject('h30, BAD_CMD);
        expect_reg(LO, 'h6015);
        expect_reg(HI, 'hefcdab89);
        wr(HI, 0);
        submit('h30);
        raw_read(7'h30, 64'h6015);
        stage(64'h00002000);
        reject('h06, BAD_CMD);
        stage(64'h10000000);
        reject('h06, BAD_CMD);
        for (int op=4; op<16; op++) reject(op << 8, BAD_CMD);
        reject('h40, BAD_CMD);
        reject('h44, BAD_CMD);
        reject('h45, BAD_CMD);

        phase = "reverse-Z compare validation";
        last_mode = 'h6015;
        for (int enabled=1; enabled>=0; enabled--) begin
            for (int comparison=0; comparison<8; comparison++) begin
                mode_value = (comparison << 13) | (enabled << 2) | 32'h11;
                stage({32'b0, mode_value});
                if (enabled != 0 && comparison inside {0, 1, 5, 6}) begin
                    reject('h30, BAD_Z_MODE);
                end else begin
                    submit('h30);
                    last_mode = mode_value;
                end
                raw_read(7'h30, {32'b0, last_mode});
            end
        end
        $display("CHECKPOINT depth checks=%0d accepted=%0d", checks, accepted);

        phase = "CLEAR and FIFO saturation";
        stage(64'h00000000_12340003);
        submit('h300);
        clear_command = accepted;
        // 占满期间反复改写 staging，排空后以 RAW 回读校验已入队快照。
        check_fifo_payloads = 1;
        for (int index=0; index<16; index++) begin
            stage({32'b0, (32'h11 | (index << 19))});
            submit('h30);
        end
        expect_reg(STATUS, 'h100a, 'h1f0e);
        reject('hff, FIFO_FULL);
        drain();
        check_fifo_payloads = 0;
        check(fifo_payloads == 16, "all FIFO payloads must reach the core");
        expect_reg(CLEAR_SEQ, clear_command);
        expect_reg(STATUS, 5, 'h1f0f);
        raw_read(7'h30, 64'h00780011);
        $display("CHECKPOINT fifo checks=%0d level=16 clear_seq=%0d", checks, clear_command);

        phase = "execution error and IRQ W1C";
        wr(IRQ_STATUS, 'h7f);
        stage(64'hfedcba98_76543210);
        submit('h71);
        drain();
        expect_reg(EXEC_SEQ, accepted);
        expect_reg(EXEC_CODE, BAD_CMD);
        expect_reg(ERR, BAD_CMD);
        expect_reg(IRQ_STATUS, ERROR_IRQ | 32'h40, ERROR_IRQ | 32'h40);
        check(!irq, "IRQ must be masked after reset");
        wr(IRQ_ENABLE, 1);
        check(!irq, "unrelated IRQ mask must not assert IRQ");
        wr(IRQ_ENABLE, ERROR_IRQ);
        check(irq, "enabling pending error must assert IRQ");
        wr(IRQ_STATUS, ERROR_IRQ);
        check(!irq, "IRQ W1C must deassert IRQ");
        expect_reg(ERR, BAD_CMD);
        expect_reg(IRQ_STATUS, 'h40, 'h50);
        stage(64'h1);
        submit('h71);
        drain();
        wr(ERR, BAD_CMD, OKAY, 4'b0010);
        expect_reg(ERR, BAD_CMD);
        wr(ERR, BAD_CMD);
        check(irq, "ERROR_STATUS W1C must preserve IRQ");
        expect_reg(ERR, 0);
        wr(IRQ_STATUS, ERROR_IRQ);
        check(!irq, "error IRQ must stay cleared");
        raw_read(7'h7f, 64'h00000b00_00006702);
        raw_read(7'h40, 64'h00000089_04000000);

        phase = "completion sequences";
        last_flush = 0;
        last_present = 0;
        for (int frame=1; frame<=2; frame++) begin
            submit('h100);
            drain();
            expect_reg(FLUSH_SEQ, accepted);
            check(accepted > last_flush, "FLUSH_SEQ must advance");
            last_flush = accepted;
            submit('h200);
            drain();
            expect_reg(PRESENT_SEQ, accepted);
            check(accepted > last_present, "PRESENT_SEQ must advance");
            last_present = accepted;
            expect_reg(FRAME_SEQ, 32'(frame));
            expect_reg(CLEAR_SEQ, clear_command);
        end
        wr(IRQ_STATUS, 'h08);
        stage(64'h2);
        submit('h300);
        wr(IRQ_STATUS, 'h08, OKAY, 4'hf, 0, 0, 1);
        expect_reg(IRQ_STATUS, 'h08, 'h08);
        drain();
        expect_reg(CLEAR_SEQ, accepted);
        check(accepted > clear_command, "CLEAR_SEQ must advance");
        expect_reg(ERR, 0);
        $display("PASS gpu_subsystem_axi checks=%0d accepted=%0d retired=%0d frames=2",
                 checks, accepted, retired_sample);
        $finish;
    end
endmodule
