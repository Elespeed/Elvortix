`timescale 1ns/1ps
`default_nettype none

module gpu_subsystem_frame_tb;
    localparam int W = 320, H = 240, N = W*H;
    localparam int HT = 800, VT = 525, VSTART = 33, VEND = 513;
    localparam logic [31:0] STATUS = 'h08, ERROR_STATUS = 'h0c,
        DATA_LO = 'h10, DATA_HI = 'h14, COMMIT = 'h18, ACCEPT_SEQ = 'h1c,
        CMD_SEQ = 'h20, DRAW_SEQ = 'h24, FLUSH_SEQ = 'h28, CLEAR_SEQ = 'h2c,
        FRAME_SEQ = 'h30, PRESENT_SEQ = 'h34, IRQ_STATUS = 'h44, IRQ_ENABLE = 'h48,
        UNDERFLOW_CNT = 'h4c, MAX_SCAN_LATENCY = 'h50, FIFO_MIN_LEVEL = 'h54,
        DIAG_SNAPSHOT = 'h58, EXEC_ERR_CODE = 'h60;
    localparam logic [6:0] RGBA = 'h00, ST = 'h01, VERTEX = 'h06, KICK = 'h07,
        TEX_CFG = 'h10, PALETTE0 = 'h12, COMBINER = 'h18, RENDER_MODE = 'h30,
        MEM_ADDR = 'h70, MEM_DATA = 'h71;
    localparam logic [3:0] RAW = 0, FLUSH = 1, PRESENT = 2, CLEAR = 3;
    localparam logic [63:0] SOLID = 64'h7670767076737673,
        TEXTURED = 64'h7670767073717371, ADD_DEST = 64'h7670967076737673;
    localparam logic [15:0] BG1 = 16'h10a2, BG2 = 16'h0210;

    logic core_clk = 0, pixel_clk = 0, rst_n = 0;
    logic [31:0] s_axi_awaddr = 0, s_axi_wdata = 0, s_axi_araddr = 0, s_axi_rdata;
    logic [2:0] s_axi_awprot = 0, s_axi_arprot = 0;
    logic [3:0] s_axi_wstrb = '1;
    logic [1:0] s_axi_bresp, s_axi_rresp;
    logic s_axi_awvalid = 0, s_axi_wvalid = 0, s_axi_arvalid = 0;
    logic s_axi_awready, s_axi_wready, s_axi_arready;
    logic s_axi_bvalid, s_axi_rvalid, s_axi_bready = 1, s_axi_rready = 1;
    logic irq, video_hsync, video_vsync, video_de, video_clk;
    logic [2:0] video_red, video_green;
    logic [1:0] video_blue;
    logic debug_stall_prod = 0;

    gpu_subsystem_top dut (.*);

    int seed = 1, failures, checks;
    bit async_clocks;
    longint unsigned core_cycles;
    int vh, vv, video_frame;
    bit video_locked, last_vsync = 1;

    always #10ns core_clk = ~core_clk;
    always @(posedge core_clk) core_cycles++;
    initial begin
        if ($test$plusargs("ASYNC_CLOCKS")) begin
            #3.1ns;
            forever #19.7ns pixel_clk = ~pixel_clk;
        end else forever #20ns pixel_clk = ~pixel_clk;
    end

    task automatic require(input bit ok, input string name);
        checks++;
        $display("CHECKLIST name=%s result=%s", name, ok ? "PASS" : "FAIL");
        if (!ok) failures++;
    endtask

    task automatic abort_test(input string reason);
        $display("FAIL seed=%0d async=%0d reason=%s", seed, async_clocks, reason);
        $fatal(1);
    endtask

    // 事务驱动器在下降沿修改信号，在上升沿分别确认 AW 与 W。
    task automatic axi_write(input logic [31:0] addr, data);
        @(negedge core_clk);
        s_axi_awaddr = addr;
        s_axi_wdata = data;
        s_axi_awvalid = 1;
        s_axi_wvalid = 1;
        while (s_axi_awvalid || s_axi_wvalid) begin
            bit aw_done, w_done;
            @(posedge core_clk);
            aw_done = s_axi_awvalid && s_axi_awready;
            w_done = s_axi_wvalid && s_axi_wready;
            @(negedge core_clk);
            if (aw_done) s_axi_awvalid = 0;
            if (w_done) s_axi_wvalid = 0;
        end
        do @(posedge core_clk); while (!s_axi_bvalid);
        if (s_axi_bresp !== 0)
            abort_test($sformatf("AXI_WRITE addr=%02h data=%08h resp=%b", addr, data, s_axi_bresp));
    endtask

    task automatic axi_read(input logic [31:0] addr, output logic [31:0] data);
        @(negedge core_clk);
        s_axi_araddr = addr;
        s_axi_arvalid = 1;
        do @(posedge core_clk); while (!s_axi_arready);
        @(negedge core_clk);
        s_axi_arvalid = 0;
        do @(posedge core_clk); while (!s_axi_rvalid);
        data = s_axi_rdata;
        if (s_axi_rresp !== 0) abort_test($sformatf("AXI_READ addr=%02h", addr));
    endtask

    logic [31:0] submitted;
    task automatic command(input logic [3:0] op, input logic [6:0] reg_id,
                           input logic [63:0] data, input logic [31:0] done_reg = CMD_SEQ);
        logic [31:0] value, code;
        if (op == RAW || op == CLEAR) begin
            axi_write(DATA_LO, data[31:0]);
            axi_write(DATA_HI, data[63:32]);
        end
        axi_write(COMMIT, {20'b0, op, 1'b0, reg_id});
        submitted++;
        axi_read(ACCEPT_SEQ, value);
        if (value !== submitted) abort_test("ACCEPT_SEQ");
        do begin
            if (op == PRESENT) repeat (64) @(posedge core_clk);
            axi_read(CMD_SEQ, value);
        end while (value != submitted);
        axi_read(ERROR_STATUS, value);
        if (value !== 0) begin
            axi_read(EXEC_ERR_CODE, code);
            abort_test($sformatf("command seq=%0d op=%0d reg=%02h error=%02h exec=%02h",
                                 submitted, op, reg_id, value, code));
        end
        if (done_reg != CMD_SEQ) begin
            axi_read(done_reg, value);
            if (value !== submitted) abort_test($sformatf("completion register %02h", done_reg));
        end
    endtask

    task automatic clear_surface(input logic [15:0] color, input bit clear_z);
        command(CLEAR, 0, {32'b0, color, 14'b0, clear_z, 1'b1}, CLEAR_SEQ);
    endtask

    task automatic present(input int frame_id, input bit page);
        logic [31:0] value;
        command(PRESENT, 0, 0, PRESENT_SEQ);
        axi_read(FRAME_SEQ, value);
        require(value == 32'(frame_id), $sformatf("frame%0d_sequence", frame_id));
        axi_read(STATUS, value);
        require(value[5] == page && !value[4], $sformatf("frame%0d_page_ack", frame_id));
    endtask

    // 软件参考只接收场景数据，按可见平面行优先存放颜色和共享深度。
    typedef struct packed {
        logic [15:0] x, y, z, q, s, t;
    } vertex_t;
    typedef struct packed {
        vertex_t a, b, c;
        logic [1:0] paint;
        bit textured, add_blue;
    } triangle_t;
    typedef logic [15:0] pixel_t;
    localparam pixel_t PAINT [4] = '{16'hf800, 16'h07e0, 16'h001f, 16'hffff};
    localparam logic [31:0] RGBA_VALUE [4] =
        '{32'hff0000ff, 32'h00ff00ff, 32'h0000ffff, 32'hffffffff};
    localparam logic [31:0] MEM_RGBA [4] =
        '{32'hff0000ff, 32'hff00ff00, 32'hffff0000, 32'hffffffff};
    pixel_t ref_color [2][N];
    pixel_t ref_z [N];
    int accepted_pixels, rejected_pixels, equal_pixels;
    bit [1:0] checker_seen;
    int texture_phase;

    function automatic triangle_t triangle(input int x, y, size, z, color);
        triangle_t shape = '0;
        shape.a.x = 16'(x*16);
        shape.a.y = 16'(y*16);
        shape.b = shape.a;
        shape.c = shape.a;
        shape.b.x = 16'((x+size)*16);
        shape.c.y = 16'((y+size)*16);
        shape.a.z = 16'(z);
        shape.b.z = 16'(z);
        shape.c.z = 16'(z);
        shape.paint = 2'(color);
        return shape;
    endfunction

    function automatic int edge_at(input vertex_t a, b, input int x, y);
        return (int'(b.x)-int'(a.x))*(y-int'(a.y)) -
               (int'(b.y)-int'(a.y))*(x-int'(a.x));
    endfunction

    function automatic int checker_index(input int u, v);
        return ((u >> 1) ^ (v >> 1) ^ texture_phase) & 1;
    endfunction

    // 以整数像素为采样点，Q12.4 顶点直接参加边函数。
    // 场景的斜率为整数，透视样本沿用 Task 02 的 Q/S/T 安全向量。
    task automatic reference_draw(input bit page, input triangle_t shape);
        int area, wa, wb, wc, u, v, index, i;
        longint q, s, t;
        pixel_t z, color;
        area = edge_at(shape.a, shape.b, int'(shape.c.x), int'(shape.c.y));
        for (int y = 0; y < H; y++) begin
            for (int x = 0; x < W; x++) begin
                wa = edge_at(shape.b, shape.c, x*16, y*16);
                wb = edge_at(shape.c, shape.a, x*16, y*16);
                wc = edge_at(shape.a, shape.b, x*16, y*16);
                if (wa < 0 || wb < 0 || wc < 0) continue;
                i = y*W+x;
                z = 16'((longint'(wa)*shape.a.z + longint'(wb)*shape.b.z +
                         longint'(wc)*shape.c.z) / longint'(area));
                if (z < ref_z[i]) begin
                    rejected_pixels++;
                    continue;
                end
                if (z == ref_z[i]) equal_pixels++;
                accepted_pixels++;
                ref_z[i] = z;
                color = PAINT[shape.paint];
                if (shape.textured) begin
                    q = longint'(wa)*shape.a.q + longint'(wb)*shape.b.q + longint'(wc)*shape.c.q;
                    s = longint'(wa)*shape.a.s + longint'(wb)*shape.b.s + longint'(wc)*shape.c.s;
                    t = longint'(wa)*shape.a.t + longint'(wb)*shape.b.t + longint'(wc)*shape.c.t;
                    u = int'(128*s/q) & 15;
                    v = int'(128*t/q) & 15;
                    index = checker_index(u, v);
                    checker_seen[index] = 1;
                    // PD-05：S 对应 U、T 对应 V，调色板象限按 {V[0], U[0]} 编号。
                    color = PAINT[(((v & 1)*2 + (u & 1)) + index) & 3];
                end
                // 此向量将全强度蓝叠加到 RGB565 目的色，蓝通道饱和。
                if (shape.add_blue) color = ref_color[page][i] | 16'h001f;
                ref_color[page][i] = color;
            end
        end
    endtask

    task automatic draw(input bit page, input triangle_t shape);
        vertex_t vertex;
        reference_draw(page, shape);
        for (int i = 0; i < 3; i++) begin
            case (i)
                0: vertex = shape.a;
                1: vertex = shape.b;
                2: vertex = shape.c;
            endcase
            command(RAW, RGBA, {RGBA_VALUE[shape.paint], 32'hff});
            command(RAW, ST, {32'b0, vertex.s, vertex.t});
            command(RAW, i == 2 ? KICK : VERTEX,
                    {vertex.q, vertex.z, vertex.y, vertex.x}, i == 2 ? DRAW_SEQ : CMD_SEQ);
        end
    endtask

    task automatic upload_checker;
        logic [63:0] data;
        int x, y, offset;
        command(RAW, MEM_ADDR, 64'h30000);
        // 16×16 表观纹理对应 8×8 索引，按 4×4 块上传。
        for (int word_id = 0; word_id < 8; word_id++) begin
            for (int lane = 0; lane < 8; lane++) begin
                offset = word_id*8+lane;
                x = (offset/16 % 2)*4 + offset%4;
                y = (offset/32)*4 + (offset/4)%4;
                // PD-05：索引块内 x 对应 U，y 对应 V。
                data[lane*8 +: 8] = 8'(checker_index(2*x, 2*y)+1);
            end
            command(RAW, MEM_DATA, data);
        end
        command(RAW, MEM_ADDR, 64'h32000);
        for (int word_id = 0; word_id < 512; word_id++) begin
            data = 0;
            if (word_id >= 2 && word_id < 6) begin
                x = word_id%2*2 + word_id/2-1;
                data = {MEM_RGBA[(x+1)&3], MEM_RGBA[x&3]};
            end
            command(RAW, MEM_DATA, data);
        end
        command(RAW, PALETTE0, 64'h10c80);
    endtask

    // BRAM 监视器在命令退休后采样，按物理切片取数据，无层级写入。
    bit sample_vram;
    logic [31:0] captured [3][38400];
    for (genvar bank = 0; bank < 3; bank++) begin : g_monitor_bank
        for (genvar slice = 0; slice < 38; slice++) begin : g_monitor_slice
            localparam int WORDS = slice == 37 ? 512 : 1024;
            always @(posedge sample_vram) begin
                for (int word_id = 0; word_id < WORDS; word_id++)
                    captured[bank][slice*1024+word_id] =
                        dut.u_vram.g_bank[bank].g_slice[slice].words[word_id];
            end
        end
    end

    function automatic logic [31:0] crc_byte(input logic [31:0] crc, input logic [7:0] data);
        crc ^= {24'b0, data};
        repeat (8) crc = (crc >> 1) ^ (crc[0] ? 32'hedb88320 : 32'b0);
        return crc;
    endfunction

    function automatic logic [31:0] crc_word(input logic [31:0] crc, input pixel_t data);
        return crc_byte(crc_byte(crc, data[7:0]), data[15:8]);
    endfunction

    logic [31:0] last_rgb_crc, last_z_crc;
    task automatic score_surface(input string phase, input bit page, input longint cycles);
        int q, i;
        int color_diff = 0, z_diff = 0;
        pixel_t color, z;
        logic [31:0] cc, zc, ec, ez;
        sample_vram = 1;
        #1ps;
        sample_vram = 0;
        cc = '1;
        zc = '1;
        ec = '1;
        ez = '1;
        for (int y = 0; y < H; y++) begin
            for (int x = 0; x < W; x++) begin
                i = y*W+x;
                q = 16*((y/4)*80+x/4)+4*(y%4)+x%4;
                color = captured[page][q/2][16*(q%2) +: 16];
                z = captured[2][q/2][16*(q%2) +: 16];
                cc = crc_word(cc, color);
                zc = crc_word(zc, z);
                ec = crc_word(ec, ref_color[page][i]);
                ez = crc_word(ez, ref_z[i]);
                if (color !== ref_color[page][i]) begin
                    if (color_diff == 0)
                        $display("FIRST_DIFF phase=%s plane=RGB565 x=%0d y=%0d got=%04h expected=%04h",
                                 phase, x, y, color, ref_color[page][i]);
                    color_diff++;
                end
                if (z !== ref_z[i]) begin
                    if (z_diff == 0)
                        $display("FIRST_DIFF phase=%s plane=Z16 x=%0d y=%0d got=%04h expected=%04h",
                                 phase, x, y, z, ref_z[i]);
                    z_diff++;
                end
            end
        end
        last_rgb_crc = ~cc;
        last_z_crc = ~zc;
        $display("SURFACE phase=%s page=%0b pixels=%0d rgb565_crc=%08h z16_crc=%08h expected_rgb565_crc=%08h expected_z16_crc=%08h rgb_diff=%0d z_diff=%0d render_cycles=%0d",
                 phase, page, N, ~cc, ~zc, ~ec, ~ez, color_diff, z_diff, cycles);
        require(color_diff == 0 && z_diff == 0, {phase, "_surface"});
    endtask

    // 从公开 VSYNC 回卷沿锁相，按输入像素拍独立计数。
    // 延后 1ps 读取监视器坐标，避免测试线程与监视器的调度竞争。
    always @(negedge pixel_clk) begin
        if (!rst_n) begin
            video_locked = 0;
            last_vsync = 1;
            vh = 0;
            vv = 0;
            video_frame = 0;
        end else begin
            if (video_locked) begin
                vh++;
                if (vh == HT) begin
                    vh = 0;
                    vv++;
                    if (vv == VT) begin
                        vv = 0;
                        video_frame++;
                    end
                end
            end else if (!last_vsync && video_vsync) video_locked = 1;
            last_vsync = video_vsync;
        end
    end

    task automatic video_tick;
        @(negedge pixel_clk);
        #1ps;
    endtask

    task automatic frame_start(input bit page);
        do video_tick(); while (!(video_locked && vh == 0 && vv == 0 &&
                                  dut.u_scanout.pixel_front_page == page));
    endtask

    function automatic logic [7:0] quantize(input pixel_t rgb);
        return {rgb[15:13], rgb[10:8], rgb[4:3]};
    endfunction

    int fault_black_pixels;
    task automatic score_video(input string phase, input bit page, input bit fault = 0);
        int i;
        int samples = 0, diff = 0, timing_diff = 0, missing = 0;
        logic [31:0] crc, expected_crc;
        logic [7:0] got, expected;
        bit active_pixel, row_black;
        realtime first_sample;
        first_sample = $realtime;
        crc = '1;
        expected_crc = '1;
        for (int y = 0; y < VT; y++) begin
            for (int x = 0; x < HT; x++) begin
                active_pixel = x < 640 && y >= VSTART && y < VEND;
                got = {video_red, video_green, video_blue};
                if (video_hsync !== !(x >= 656 && x < 752) ||
                    video_vsync !== (y < 523) || video_de !== active_pixel ||
                    video_clk !== pixel_clk ||
                    dut.u_scanout.pixel_front_page !== page) timing_diff++;
                if (video_de) samples++;
                expected = 0;
                if (active_pixel) begin
                    i = ((y-VSTART)/2)*W+x/2;
                    expected = quantize(ref_color[page][i]);
                    crc = crc_byte(crc, got);
                    expected_crc = crc_byte(expected_crc, expected);
                    if (fault) begin
                        // 后页场景所有参考像素非黑，故可从输出识别整对丢失行。
                        if (x == 0 && (y-VSTART)%2 == 0) row_black = got === 8'h00;
                        if (row_black) begin
                            if (expected == 0) abort_test("fault scene contains black");
                            expected = 0;
                            if (got === 8'h00) missing++;
                        end
                    end
                end
                if (got !== expected) begin
                    if (diff == 0)
                        $display("FIRST_DIFF phase=%s plane=RGB332 h=%0d v=%0d got=%02h expected=%02h",
                                 phase, x, y, got, expected);
                    diff++;
                end
                if (x != HT-1 || y != VT-1) video_tick();
            end
        end
        if (fault) fault_black_pixels = missing;
        $display("VIDEO phase=%s page=%0b frame=%0d samples=%0d rgb332_crc=%08h expected_rgb332_crc=%08h pixel_diff=%0d timing_diff=%0d black_pixels=%0d frame_ns=%0.1f",
                 phase, page, video_frame, samples, ~crc, ~expected_crc, diff, timing_diff,
                 missing, $realtime-first_sample+(async_clocks ? 39.4 : 40.0));
        require(diff == 0 && timing_diff == 0 && samples == 307200, {phase, "_video"});
        if (fault) require(missing > 0 && missing % 1280 == 0, "underflow_complete_black_rows");
    endtask

    task automatic snapshot(input string phase, output logic [31:0] count, latency, level);
        logic [31:0] status;
        axi_write(DIAG_SNAPSHOT, 1);
        do axi_read(STATUS, status); while (status[6]);
        axi_read(UNDERFLOW_CNT, count);
        axi_read(MAX_SCAN_LATENCY, latency);
        axi_read(FIFO_MIN_LEVEL, level);
        $display("DIAG phase=%s underflow=%0d max_scan_latency=%0d fifo_min_level=%0d",
                 phase, count, latency, level);
    endtask

    task automatic frame_one;
        triangle_t shape;
        longint start_cycles;
        start_cycles = core_cycles;
        clear_surface(BG1, 1);
        for (int i = 0; i < N; i++) begin
            ref_color[1][i] = BG1;
            ref_z[i] = 0;
        end
        score_surface("frame1_clear", 1, longint'(core_cycles)-start_cycles);
        command(RAW, RENDER_MODE, 64'h601d);
        command(RAW, COMBINER, SOLID);

        draw(1, triangle(2, 20, 16, 'h4000, 0));
        draw(1, triangle(6, 20, 16, 'h8000, 2));
        draw(1, triangle(42, 20, 16, 'h8000, 2));
        draw(1, triangle(38, 20, 16, 'h4000, 0));
        draw(1, triangle(76, 20, 16, 'h4000, 0));
        draw(1, triangle(80, 20, 16, 'h4000, 1));

        shape = triangle(102, 26, 16, 'h3000, 0);
        shape.b.z = 16'h3800;
        draw(1, shape);
        shape = triangle(102, 26, 16, 'h2f00, 1);
        shape.c.z = 16'h3700;
        draw(1, shape);

        draw(1, triangle(315, 1, 8, 'h2200, 3));
        draw(1, triangle(0, 4, 4, 'h3300, 1));
        draw(1, triangle(315, 235, 12, 'h4400, 2));
        draw(1, triangle(329, 243, 8, 'hffff, 0));

        command(RAW, TEX_CFG, 64'h0000_0c00_0000_4401);
        command(RAW, COMBINER, TEXTURED);
        shape = triangle(142, 42, 16, 'h3000, 3);
        shape.textured = 1;
        shape.a.q = 'h4000;
        shape.b.q = 'h2000;
        shape.c.q = 'h4000;
        shape.b.s = 1438;
        shape.c.t = 1308;
        draw(1, shape);
        command(RAW, TEX_CFG, 0);
        command(RAW, COMBINER, SOLID);
        command(FLUSH, 0, 0, FLUSH_SEQ);
        score_surface("frame1", 1, longint'(core_cycles)-start_cycles);
        require(ref_color[1][28*W+104] == 16'hf800 && ref_color[1][31*W+104] == 16'h07e0,
                "frame1_hiz_partial_tile_crossing");
        require(accepted_pixels > 0 && rejected_pixels > 0 && equal_pixels > 0 &&
                checker_seen == 2'b11 && ref_z[3*W+319] == 16'h2200 &&
                ref_z[4*W] == 16'h3300 && ref_z[N-1] == 16'h4400, "frame1_scene_coverage");
    endtask

    task automatic frame_two;
        triangle_t shape;
        longint start_cycles;
        int scan_frame;
        do video_tick(); while (!(vv == VSTART && vh == 0));
        start_cycles = core_cycles;
        scan_frame = video_frame;
        clear_surface(BG2, 0);
        for (int i = 0; i < N; i++) ref_color[0][i] = BG2;
        score_surface("frame2_clear_keep_z", 0, longint'(core_cycles)-start_cycles);
        draw(0, triangle(7, 21, 4, 'ha000, 1));
        draw(0, triangle(10, 20, 4, 'h1000, 0));
        command(RAW, COMBINER, ADD_DEST);
        shape = triangle(9, 177, 4, 'h5100, 2);
        shape.add_blue = 1;
        draw(0, shape);
        command(RAW, COMBINER, SOLID);
        command(FLUSH, 0, 0, FLUSH_SEQ);
        score_surface("frame2", 0, longint'(core_cycles)-start_cycles);
        require(video_frame == scan_frame && vv < VEND, "frame2_render_during_frame1_active_scan");
        require(ref_z[21*W+7] == 16'ha000 && ref_color[0][21*W+7] == 16'h07e0 &&
                ref_z[20*W+14] == 16'h8000 && ref_color[0][20*W+14] == BG2 &&
                ref_color[0][N-1] == BG2 && ref_color[0][177*W+9] == 16'h021f, "frame2_retained_z_coverage");
    endtask

    initial begin
        #130ms;
        abort_test($sformatf("watchdog submitted=%0d video_frame=%0d h=%0d v=%0d",
                             submitted, video_frame, vh, vv));
    end

    int video_done;
    int fault_frame = -1;
    bit fault_arm;

    initial begin : video_scoreboard
        frame_start(1);
        score_video("frame1", 1);
        video_done = 1;
        frame_start(0);
        score_video("frame2", 0);
        video_done = 2;
        wait (fault_arm);
        frame_start(0);
        fault_frame = video_frame;
        score_video("frame3_fault", 0, 1);
        video_done = 3;
        video_tick();
        require(vh == 0 && vv == 0 && video_frame == fault_frame+1, "recovery_next_frame");
        score_video("frame4_recovery", 0);
        video_done = 4;
    end

    initial begin : fault_injector
        wait (fault_frame >= 0);
        do video_tick(); while (!(vv == 100 && vh == 100));
        debug_stall_prod = 1;
        repeat (5000) video_tick();
        debug_stall_prod = 0;
    end

    initial begin : test_sequence
        logic [31:0] status, irq_bits, count, latency, level, normal_count;
        void'($value$plusargs("SEED=%d", seed));
        async_clocks = $test$plusargs("ASYNC_CLOCKS");
        texture_phase = seed & 1;
        $display("CONFIG seed=%0d async=%0d core_half_ns=10 pixel_half_ns=%0.1f phase_ns=%0.1f",
                 seed, async_clocks, async_clocks ? 19.7 : 20.0, async_clocks ? 3.1 : 0.0);
        repeat (5) @(negedge core_clk);
        rst_n = 1;
        do begin
            repeat (128) @(posedge core_clk);
            axi_read(STATUS, status);
        end while (!status[0]);
        require(status[2] && !status[5], "initialized_front_page0");
        upload_checker();
        frame_one();

        present(1, 1);
        frame_two();
        wait (video_done == 1);
        snapshot("frame1_concurrent_render", normal_count, latency, level);
        require(normal_count == 0 && latency <= 200 && level >= 1, "frame1_normal_scan_diagnostics");

        present(2, 0);
        wait (video_done == 2);
        snapshot("frame2_normal", normal_count, latency, level);
        require(normal_count == 0 && latency <= 200 && level >= 1, "frame2_normal_scan_diagnostics");
        axi_write(IRQ_STATUS, 32'h20);
        axi_write(IRQ_ENABLE, 32'h20);

        // 第三帧故意扣留生产超过两行信用，恢复后始终持续采集扫描输出。
        fault_arm = 1;
        wait (video_done == 3);
        snapshot("frame3_fault", count, latency, level);
        axi_read(IRQ_STATUS, irq_bits);
        require(count > normal_count && count-normal_count == 32'(fault_black_pixels) &&
                irq_bits[5] && irq, "underflow_snapshot_and_irq");
        wait (video_done == 4);

        snapshot("frame4_recovery", status, latency, level);
        require(status == count, "recovery_no_new_underflow");
        $display("FRAME_REUSE frames=3,4 page=0 rgb565_crc=%08h z16_crc=%08h render_cycles=0",
                 last_rgb_crc, last_z_crc);
        $display("SUMMARY seed=%0d async=%0d checks=%0d failures=%0d commands=%0d accepted_pixels=%0d rejected_pixels=%0d equal_pixels=%0d",
                 seed, async_clocks, checks, failures, submitted,
                 accepted_pixels, rejected_pixels, equal_pixels);
        if (failures != 0) abort_test("scoreboard");
        $display("PASS gpu_subsystem_frame_tb");
        $finish;
    end
endmodule

`default_nettype wire

