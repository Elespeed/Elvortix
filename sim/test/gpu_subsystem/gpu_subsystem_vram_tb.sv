`timescale 1ns/1ps
`default_nettype none

module gpu_subsystem_vram_tb;
    localparam logic [23:0] COLOR1 = 24'h040000;
    localparam logic [23:0] DEPTH = 24'h080000;
    localparam logic [23:0] TEXTURE = 24'h0c0000;
    localparam logic [23:0] PALETTE0 = 24'h0c8000;
    localparam logic [23:0] PALETTE1 = 24'h0c8800;
    localparam logic [23:0] SURFACE [3] = '{24'h0, COLOR1, DEPTH};
    localparam logic [23:0] SLOT [4] = '{24'h0, 24'h09fe, 24'h1000, 24'h3b9fe};
    localparam int Q [4] = '{0, 1279, 1280, 76799};

    logic core_clk = 0;
    logic core_rst_n = 0;
    logic front_page = 0, init_mode = 1;
    logic mem_req = 0, mem_we = 0;
    logic [23:0] mem_addr = 0;
    logic [31:0] mem_wdata = 0, mem_rdata;
    logic mem_ready, mem_ack;
    logic [7:0] mem_burst_len = 0;
    logic mem_burst_col_step2 = 0, mem_burst_cancel = 0;
    logic [15:0] mem_burst_wdata = 0, mem_rdata_16;
    logic mem_burst_data_valid, mem_burst_wdata_req, mem_burst_done;
    logic vram_fault_pulse;
    logic clear_start = 0, clear_color_en = 0, clear_color_both_pages = 0;
    logic clear_target_page = 0, clear_z_en = 0, clear_busy, clear_done;
    logic [15:0] clear_color_val = 0;
    logic scan_rd_en = 0, scan_rd_page = 0, scan_rd_valid;
    logic [15:0] scan_rd_addr = 0;
    logic [31:0] scan_rd_data;
    wire [15:0] physical_pixel [3][4];
    int checks = 0;
    int fault_pulses = 0;

    gpu_vram_bram_backend dut (.*);
    always #5 core_clk = ~core_clk;
    always @(negedge core_clk)
        if (core_rst_n && vram_fault_pulse) fault_pulses++;

    // 固定物理探针独立验证密集映射，防止读写共同用错地址仍然通过。
    for (genvar bank = 0; bank < 3; bank++) begin : g_probe_bank
        for (genvar point = 0; point < 4; point++) begin : g_probe_point
            localparam int WORD = Q[point] / 2;
            localparam int BIT_OFFSET = (Q[point] % 2) * 16;
            assign physical_pixel[bank][point] =
                dut.g_bank[bank].g_slice[WORD / 1024].words[WORD % 1024][BIT_OFFSET +: 16];
        end
    end

    task automatic check(input logic ok, input string detail);
        if (ok !== 1'b1) $fatal(1, "FAIL after %0d checks: %s", checks, detail);
        checks++;
    endtask

    function automatic logic [15:0] pattern(input logic [15:0] seed, input int beat);
        return seed + 16'(beat * 257);
    endfunction

    // 下降沿驱动和检查，上升沿由后端采样。事务退休即发下一笔。
    task automatic access(
        input logic wr, input logic [23:0] addr, input int len, input logic step2,
        input logic [31:0] value, input logic fault = 0, input logic clipped = 0
    );
        string label_text;
        logic [15:0] expected;
        label_text = $sformatf("wr=%b slot=%06h len=%0d step2=%b", wr, addr, len, step2);
        check(mem_ready && !mem_ack && !mem_burst_done &&
              !mem_burst_data_valid && !mem_burst_wdata_req, {label_text, " ready"});
        mem_req = 1;
        mem_we = wr;
        mem_addr = addr;
        mem_burst_len = 8'(len);
        mem_burst_col_step2 = step2;
        mem_wdata = value;
        mem_burst_wdata = value[15:0];
        @(negedge core_clk);
        mem_req = 0;
        check(vram_fault_pulse === fault, {label_text, " fault on acceptance"});
        if (len == 0) begin
            check(!mem_ready && !mem_ack && !mem_burst_done &&
                  !mem_burst_wdata_req && !mem_burst_data_valid, {label_text, " single pending"});
            @(negedge core_clk);
            check(mem_ack && !mem_ready && !mem_burst_done && !mem_burst_wdata_req &&
                  !mem_burst_data_valid && !vram_fault_pulse, {label_text, " single ack"});
            if (!wr)
                check(mem_rdata === (fault ? 32'b0 : value),
                      $sformatf("%s single data got=%08h expected=%08h",
                                label_text, mem_rdata, fault ? 32'b0 : value));
        end else begin
            for (int beat = 0; beat < len; beat++) begin
                check(!mem_ready && !mem_ack && !mem_burst_done && !mem_burst_data_valid &&
                      (mem_burst_wdata_req == (wr && beat < len-1)) &&
                      (vram_fault_pulse == (fault && beat == 0)),
                      $sformatf("%s beat %0d handshake", label_text, beat));
                if (wr) mem_burst_wdata = pattern(value[15:0], beat);
                @(negedge core_clk);
                if (!wr) begin
                    expected = fault || clipped ? 16'b0 : pattern(value[15:0], beat);
                    check(mem_burst_data_valid && !mem_ack && !mem_burst_done &&
                          !mem_ready && !mem_burst_wdata_req && !vram_fault_pulse,
                          $sformatf("%s beat %0d read valid", label_text, beat));
                    check(mem_rdata_16 === expected,
                          $sformatf("%s beat %0d got=%04h expected=%04h",
                                    label_text, beat, mem_rdata_16, expected));
                    @(negedge core_clk);
                end
            end
            check(mem_burst_done && !mem_ready && !mem_ack && !mem_burst_wdata_req &&
                  !mem_burst_data_valid && !vram_fault_pulse, {label_text, " burst done"});
        end
        @(negedge core_clk);
        check(mem_ready && !mem_ack && !mem_burst_done && !mem_burst_data_valid &&
              !mem_burst_wdata_req && !vram_fault_pulse, {label_text, " retired"});
    endtask

    task automatic sweep(input logic color, input logic both_pages, input logic page,
                         input logic z, input logic [15:0] fill);
        check(mem_ready && !clear_busy && !clear_done, "clear idle");
        clear_color_en = color;
        clear_color_both_pages = both_pages;
        clear_target_page = page;
        clear_z_en = z;
        clear_color_val = fill;
        clear_start = 1;
        @(negedge core_clk);
        clear_start = 0;
        for (int word_index = 0; word_index < 38400; word_index++) begin
            check(clear_busy && !clear_done && !mem_ready && !vram_fault_pulse,
                  $sformatf("clear busy word=%0d", word_index));
            @(negedge core_clk);
        end
        check(clear_done && !clear_busy && mem_ready && !vram_fault_pulse, "clear completed");
        @(negedge core_clk);
        check(!clear_done && mem_ready, "clear done pulse");
    endtask

    initial begin : watchdog
        #3000000;
        $fatal(1, "FAIL watchdog after %0d checks", checks);
    end

    initial begin : test_sequence
        logic [15:0] value;
        repeat (3) @(negedge core_clk);
        core_rst_n = 1;
        @(negedge core_clk);

        // 各 bank 使用不同哨兵，裁剪写入后复查可见区。
        for (int bank = 0; bank < 3; bank++) begin
            for (int point = 0; point < 4; point++) begin
                value = 16'h6100 + 16'(bank * 16 + point);
                access(1, SURFACE[bank] + SLOT[point], 1, 1, {16'b0, value});
            end
            access(1, SURFACE[bank] + 24'h0a00, 1, 1, 32'hdead);
            access(0, SURFACE[bank] + 24'h0a00, 1, 1, 0, 0, 1);
            access(1, SURFACE[bank] + 24'h3c000, 1, 1, 32'hbeef);
            access(0, SURFACE[bank] + 24'h3c000, 1, 1, 0, 0, 1);
        end
        for (int bank = 0; bank < 3; bank++)
            for (int point = 0; point < 4; point++) begin
                value = 16'h6100 + 16'(bank * 16 + point);
                access(0, SURFACE[bank] + SLOT[point], 1, 1, {16'b0, value});
                check(physical_pixel[bank][point] === value,
                      $sformatf("physical bank=%0d q=%0d", bank, Q[point]));
            end

        for (int bank = 0; bank < 3; bank++) begin
            access(1, SURFACE[bank] + 24'h1020, 16, 1, 32'h9200 + 32'(bank));
            access(0, SURFACE[bank] + 24'h1020, 16, 1, 32'h9200 + 32'(bank));
        end
        access(1, TEXTURE, 8, 0, 32'h124a);
        access(0, TEXTURE, 8, 0, 32'h124a);
        access(1, PALETTE0, 4, 0, 32'h347c);
        access(0, PALETTE0, 4, 0, 32'h347c);
        access(1, PALETTE1, 32, 0, 32'h56ae);
        access(0, PALETTE1, 32, 0, 32'h56ae);

        access(1, TEXTURE, 0, 0, 32'h0123_4567);
        access(0, TEXTURE, 0, 0, 32'h0123_4567);
        access(1, PALETTE0, 0, 0, 32'h89ab_cdef);
        access(0, PALETTE0, 0, 0, 32'h89ab_cdef);
        access(1, PALETTE1, 0, 0, 32'h2468_ace0);
        access(0, PALETTE1, 0, 0, 32'h2468_ace0);

        // 半字交替更新，利用整字读回核对相邻半字和字节顺序。
        access(1, TEXTURE, 1, 0, 32'h7654);
        access(1, TEXTURE, 1, 0, 32'hfec1);
        access(0, TEXTURE, 0, 0, 32'h0123_fec1);
        access(1, TEXTURE + 1, 1, 0, 32'h369a);
        access(1, TEXTURE + 1, 1, 0, 32'hb582);
        access(0, TEXTURE, 0, 0, 32'hb582_fec1);

        access(1, PALETTE0 - 2, 0, 0, 32'h1357_9bdf);
        for (int wr = 0; wr < 2; wr++) begin
            access(1'(wr), PALETTE0 - 1, 0, 0, 32'hdead_beef, 1);
            access(1'(wr), TEXTURE + 1, 0, 0, 32'hdead_beef, 1);
            access(1'(wr), COLOR1, 0, 0, 32'hdead_beef, 1);
            access(1'(wr), COLOR1 + 1, 1, 1, 32'hdead, 1);
            access(1'(wr), COLOR1, 4, 0, 32'hdead, 1);
            access(1'(wr), TEXTURE, 4, 1, 32'hdead, 1);
            access(1'(wr), 24'h0c9000, 4, 0, 32'hdead, 1);
            access(1'(wr), 24'hfffffe, 4, 0, 32'hdead, 1);
            access(1'(wr), PALETTE0 - 2, 4, 0, 32'hdead, 1);
            access(1'(wr), COLOR1 - 2, 2, 1, 32'hdead, 1);
            access(1'(wr), TEXTURE, 33, 0, 32'hdead, 1);
        end
        access(0, PALETTE0 - 2, 0, 0, 32'h1357_9bdf);
        access(0, PALETTE0, 0, 0, 32'h89ab_cdef);
        access(0, TEXTURE, 0, 0, 32'hb582_fec1);
        access(0, COLOR1, 1, 1, 32'h6110);

        init_mode = 0;
        access(1, 0, 1, 1, 32'hdead, 1);
        access(0, 0, 1, 1, 0, 1);
        sweep(1, 0, 1, 0, 16'h35a7);
        front_page = 1;
        for (int point = 0; point < 4; point++)
            access(0, SLOT[point], 1, 1, 32'h6100 + 32'(point));
        front_page = 0;
        for (int point = 0; point < 4; point++) begin
            access(0, COLOR1 + SLOT[point], 1, 1, 32'h35a7);
            access(0, DEPTH + SLOT[point], 1, 1, 32'h6120 + 32'(point));
        end

        init_mode = 1;
        sweep(1, 1, 0, 1, 16'h5ba4);
        for (int bank = 0; bank < 3; bank++)
            for (int point = 0; point < 4; point++)
                access(0, SURFACE[bank] + SLOT[point], 1, 1, bank == 2 ? 0 : 32'h5ba4);
        access(1, DEPTH, 1, 1, 32'h197f);
        sweep(0, 0, 0, 1, 16'hffff);
        access(0, DEPTH, 1, 1, 0);
        access(0, COLOR1, 1, 1, 32'h5ba4);

        // 前页首 tile 使用独立像素值，其余保留清屏值，扫描覆盖整页。
        access(1, 0, 16, 1, 32'h2601);
        init_mode = 0;
        fork
            begin
                for (int tile = 0; tile < 2133; tile++)
                    access(1, COLOR1 + 24'((tile / 80) * 4096 + (tile % 80) * 32),
                           16, 1, 32'h8000 + 32'(tile));
            end
            begin
                logic [31:0] expected_word;
                scan_rd_en = 1;
                for (int word_index = 0; word_index < 38400; word_index++) begin
                    scan_rd_addr = 16'(word_index);
                    expected_word = word_index < 8
                        ? {pattern(16'h2601, 2*word_index+1), pattern(16'h2601, 2*word_index)}
                        : 32'h5ba4_5ba4;
                    @(negedge core_clk);
                    check(scan_rd_valid && scan_rd_data === expected_word,
                          $sformatf("scan word=%0d got=%08h expected=%08h",
                                    word_index, scan_rd_data, expected_word));
                end
                scan_rd_page = 1;
                @(negedge core_clk);
                check(!scan_rd_valid, "scan rejects back page");
                scan_rd_en = 0;
            end
        join
        access(0, COLOR1, 16, 1, 32'h8000);
        check(fault_pulses == 24, $sformatf("total fault pulses=%0d expected=24", fault_pulses));
        $display("PASS gpu_subsystem_vram_tb checks=%0d fault_pulses=%0d scan_pixels=76800",
                 checks, fault_pulses);
        $finish;
    end
endmodule

`default_nettype wire
