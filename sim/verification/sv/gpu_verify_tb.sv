`timescale 1ns/1ps
module gpu_verify_tb;
    import gpu_verify_pkg::*;

    logic core_clk = 0, pixel_clk = 0;
    realtime core_half_ns = 10.0, pixel_half_ns = 20.0, phase_ns = 0.0;
    gpu_axi_if axi(core_clk);
    gpu_video_if video(pixel_clk, axi.rst_n);
    logic [1:0] dut_bresp;
    bit corrupt_bresp;
    assign axi.bresp = dut_bresp ^ (corrupt_bresp ? 2'b10 : 2'b00);
    assign video.front_page = dut.u_scanout.pixel_front_page;

    gpu_subsystem_top dut (
        .core_clk, .pixel_clk, .rst_n(axi.rst_n),
        .s_axi_awaddr(axi.awaddr), .s_axi_awprot(axi.awprot),
        .s_axi_awvalid(axi.awvalid), .s_axi_awready(axi.awready),
        .s_axi_wdata(axi.wdata), .s_axi_wstrb(axi.wstrb),
        .s_axi_wvalid(axi.wvalid), .s_axi_wready(axi.wready),
        .s_axi_bresp(dut_bresp), .s_axi_bvalid(axi.bvalid), .s_axi_bready(axi.bready),
        .s_axi_araddr(axi.araddr), .s_axi_arprot(axi.arprot),
        .s_axi_arvalid(axi.arvalid), .s_axi_arready(axi.arready),
        .s_axi_rdata(axi.rdata), .s_axi_rresp(axi.rresp),
        .s_axi_rvalid(axi.rvalid), .s_axi_rready(axi.rready),
        .video_hsync(video.hsync), .video_vsync(video.vsync), .video_de(video.de),
        .video_clk(video.clk), .video_red(video.red), .video_green(video.green),
        .video_blue(video.blue), .debug_stall_prod(1'b0), .irq()
    );
    gpu_axi_driver host(axi);
    gpu_axi_monitor monitor(
        .bus(axi), .async_clocks(scoreboard.async_clocks),
        .depth_compare(dut.u_core.u_pixel_pipeline.s0_zwait_done),
        .z_test_en(dut.u_core.u_pixel_pipeline.z_test_en),
        .z_write_en(dut.u_core.u_pixel_pipeline.lat_z_write_en),
        .z_compare(dut.u_core.u_pixel_pipeline.z_compare),
        .depth_pass(dut.u_core.u_pixel_pipeline.z_test_pass),
        .frag_z(dut.u_core.u_pixel_pipeline.lat_z),
        .buf_z(dut.u_core.u_pixel_pipeline.zbuf_read_data),
        .z_write_req(dut.u_core.u_pixel_pipeline.zbuf_write_req),
        .pipeline_empty(dut.u_core.u_pixel_pipeline.pipeline_empty)
    );
    gpu_vram_sampler vram();
    gpu_video_monitor scanout(video);
    gpu_scoreboard scoreboard();
    gpu_perf_monitor perf(core_clk, pixel_clk, axi);

    string cmd_file, neg_mode = "none";
    bit configured, smoke, flip_pixel, negative_seen;
    int frame_id = 1;
    int flip_x = 10, flip_y = 20;
    int unsigned submitted;
    pixel_t smoke_rgb[], smoke_z[];

    initial begin
        wait (configured);
        forever #(core_half_ns) core_clk = ~core_clk;
    end

    initial begin
        wait (configured);
        #(phase_ns);
        forever #(pixel_half_ns) pixel_clk = ~pixel_clk;
    end

    initial begin
        wait (monitor.failures != 0);
        #1ps;
        finish_test();
    end

    task automatic finish_test;
        monitor.write_frame_events(scoreboard.hw_events_fd, frame_id);
        perf.finish();
        scoreboard.finish_result(monitor.checks, monitor.failures, monitor.first_error);
    endtask

    task automatic stop_test(input string reason);
        scoreboard.issue(reason);
        finish_test();
    endtask

    task automatic reset_gpu;
        logic [31:0] value;
        longint unsigned deadline;
        perf.reset_begin();
        host.reset_bus();
        submitted = 0;
        deadline = monitor.cycles + 400000;
        do begin
            repeat (128) @(posedge core_clk);
            host.read(STATUS, value);
            if (monitor.cycles > deadline) stop_test("initialization watchdog");
        end while (!value[0]);
    endtask

    task automatic command(input logic [3:0] op, input logic [6:0] index = 0,
                           input logic [63:0] data = 0);
        logic [31:0] value;
        host.submit(op, index, data);
        submitted++;
        host.read(ACCEPT_SEQ, value);
        do begin
            if (op == PRESENT) repeat (128) @(posedge core_clk);
            host.read(CMD_SEQ, value);
        end while (value != submitted);
        host.read(ERROR_STATUS, value);
    endtask

    task automatic capture_frame(input int id, input bit present_frame, check_video);
        gpu_frame_meta_t f;
        logic [31:0] value;
        pixel_t colors[], depths[], video_pixels[], video_expected[];
        logic [31:0] crc;
        int diffs;
        f = '0;
        f.id = id;
        f.video = check_video;
        if (present_frame) begin
            command(PRESENT);
            host.read(PRESENT_SEQ, value);
            host.read(FRAME_SEQ, value);
        end
        host.read(STATUS, value);
        f.page = present_frame ? value[5] : !value[5];
        f.cmd_seq = monitor.retired;
        f.render_cycles = monitor.render_cycles;
        vram.capture(f.page);
        colors = new[W*H];
        depths = new[W*H];
        foreach (colors[i]) begin
            colors[i] = vram.rgb[i];
            depths[i] = vram.z[i];
        end
        if (flip_pixel) begin
            colors[flip_y*W+flip_x] ^= 16'h0001;
            flip_pixel = 0;
            negative_seen = 1;
        end
        scoreboard.compare_plane(f, RGB565, "rgb565", W, 2, colors, smoke_rgb, crc, diffs);
        f.rgb_crc = crc;
        f.rgb_diff = diffs;
        scoreboard.compare_plane(f, Z16, "z16", W, 2, depths, smoke_z, crc, diffs);
        f.z_crc = crc;
        f.z_diff = diffs;
        if (check_video) begin
            scanout.capture(f.page);
            video_pixels = new[VW*VH];
            video_expected = new[VW*VH];
            foreach (video_pixels[i]) begin
                video_pixels[i] = {8'b0, scanout.pixels[i]};
                video_expected[i] = {8'b0, quantize(vram.rgb[(i/VW/2)*W+(i%VW)/2])};
            end
            scoreboard.compare_plane(f, RGB332, "rgb332", VW, 1,
                                     video_pixels, video_expected, crc, diffs);
            f.video_crc = crc;
            f.video_diff = diffs;
            f.timing_diff = scanout.timing_errors;
        end else f.video = 0;
        perf.frame(id);
        scoreboard.record_frame(f);
        monitor.write_frame_events(scoreboard.hw_events_fd, id);
        frame_id = id + 1;
        if (negative_seen && !f.first_diff.valid) stop_test("pixel injection escaped detection");
        if (scoreboard.failed) finish_test();
    endtask

    task automatic draw_smoke_triangle(input int x, input pixel_t z, color, input logic [31:0] rgba);
        int px, py;
        for (int i = 0; i < 3; i++) begin
            px = x + (i == 1 ? 16 : 0);
            py = 20 + (i == 2 ? 16 : 0);
            command(RAW, RGBA, {rgba, 32'h000000ff});
            command(RAW, ST, 0);
            command(RAW, i == 2 ? KICK : VERTEX, {16'h8000, z, 16'(py*16), 16'(px*16)});
        end
        // 冻结样例是整点、恒深度的直角三角形，三条边均包含。
        for (int dy = 0; dy <= 16; dy++)
            for (int dx = 0; dx <= 16-dy; dx++)
                if (z >= smoke_z[(20+dy)*W+x+dx]) begin
                    smoke_z[(20+dy)*W+x+dx] = z;
                    smoke_rgb[(20+dy)*W+x+dx] = color;
                end
    endtask

    task automatic builtin_smoke;
        smoke_rgb = new[W*H];
        smoke_z = new[W*H];
        foreach (smoke_rgb[i]) smoke_rgb[i] = 16'h10a2;
        command(CLEAR, 0, 64'h10a20003);
        command(RAW, RENDER_MODE, 64'h601d);
        command(RAW, COMBINER, 64'h7670767076737673);
        draw_smoke_triangle(2, 16'h4000, 16'hf800, 32'hff0000ff);
        draw_smoke_triangle(6, 16'h8000, 16'h001f, 32'h0000ffff);
        command(FLUSH);
        capture_frame(1, 1, 1);
    endtask

    task automatic upload_checker(input int phase);
        localparam logic [31:0] MEM_RGBA [4] =
            '{32'hff0000ff, 32'hff00ff00, 32'hffff0000, 32'hffffffff};
        logic [63:0] data;
        int x, y, offset;
        command(RAW, MEM_ADDR, 64'h30000);
        // 8×8 索引按 4×4 物理切片上传。
        for (int word_id = 0; word_id < 8; word_id++) begin
            for (int lane = 0; lane < 8; lane++) begin
                offset = word_id*8+lane;
                x = (offset/16 % 2)*4 + offset%4;
                y = (offset/32)*4 + (offset/4)%4;
                data[lane*8 +: 8] = 8'(((x ^ y ^ phase) & 1)+1);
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

    task automatic inject(input string kind, input int x, y);
        case (kind)
            "PIXEL_FLIP": begin
                if (x < 0 || x >= W || y < 0 || y >= H) stop_test("invalid pixel injection coordinates");
                if (!smoke && scoreboard.ref_dir == "") stop_test("pixel injection requires golden RGB565");
                flip_x = x;
                flip_y = y;
                flip_pixel = 1;
            end
            "BAD_MMIO": host.write(32'hfc, 0);
            "BAD_CMD": host.write(COMMIT, 32'hf00);
            "BAD_Z_MODE": host.submit(RAW, RENDER_MODE, 64'h4);
            "AXI_STALL": host.write(DATA_LO, 0, 1);
            default: stop_test({"unknown injection ", kind});
        endcase
        if (kind != "PIXEL_FLIP") stop_test({"injection escaped protocol monitor: ", kind});
    endtask

    function automatic int tokenize(input string line, ref string tokens[$]);
        int start = -1;
        tokens.delete();
        for (int i = 0; i <= line.len(); i++) begin
            byte ch;
            ch = i < line.len() ? line.getc(i) : 8'h20;
            if (ch <= 8'h20 || ch == 8'h23) begin
                if (start >= 0) tokens.push_back(line.substr(start, i-1));
                start = -1;
                if (ch == 8'h23) break;
            end else if (start < 0) start = i;
        end
        return tokens.size();
    endfunction

    task automatic number(input string token, input int base,
                          input logic [63:0] maximum, input string location,
                          output logic [63:0] value);
        int start, digit;
        byte ch;
        start = base == 16 && token.len() >= 2 &&
                token.getc(0) == 8'h30 && token.getc(1) inside {8'h58, 8'h78} ? 2 : 0;
        value = 0;
        if (token.len() == start) stop_test(location);
        for (int i = start; i < token.len(); i++) begin
            ch = token.getc(i);
            case (ch) inside
                [8'h30:8'h39]: digit = int'(ch) - 48;
                [8'h41:8'h46]: digit = int'(ch) - 55;
                [8'h61:8'h66]: digit = int'(ch) - 87;
                default: digit = base;
            endcase
            if (digit >= base || 64'(digit) > maximum ||
                value > (maximum - 64'(digit))/64'(base)) stop_test(location);
            value = value*64'(base) + 64'(digit);
        end
    endtask

    task automatic command_file;
        int fd, line_no, count, required_tokens;
        logic [63:0] a, b, data;
        string line, op, where_text, tokens[$];
        fd = $fopen(cmd_file, "r");
        if (fd == 0) stop_test({"cannot open command file ", cmd_file});
        while ($fgets(line, fd) != 0) begin
            line_no++;
            where_text = $sformatf("invalid command at line %0d", line_no);
            count = tokenize(line, tokens);
            if (count == 0) continue;
            op = tokens[0];
            case (op)
                "FLUSH", "RESET_PULSE": required_tokens = 1;
                "UPLOAD_CHECKER", "CHECK_SURFACE": required_tokens = 2;
                "RAW", "PRESENT": required_tokens = 3;
                "CLEAR", "INJECT_NEG": required_tokens = 4;
                default: stop_test(where_text);
            endcase
            if (count != required_tokens) stop_test(where_text);
            case (op)
                "UPLOAD_CHECKER": begin
                    number(tokens[1], 10, 1, where_text, a);
                    upload_checker(int'(a));
                end
                "CLEAR": begin
                    number(tokens[1], 10, 1, where_text, a);
                    number(tokens[2], 10, 1, where_text, b);
                    number(tokens[3], 16, 65535, where_text, data);
                    command(CLEAR, 0, (data << 16) | {62'b0, b[0], a[0]});
                end
                "RAW": begin
                    number(tokens[1], 16, 127, where_text, a);
                    number(tokens[2], 16, '1, where_text, data);
                    command(RAW, 7'(a), data);
                end
                "FLUSH": command(FLUSH);
                "RESET_PULSE": reset_gpu();
                "CHECK_SURFACE", "PRESENT": begin
                    number(tokens[1], 10, 64'h7fffffff, where_text, a);
                    b = 0;
                    if (op == "PRESENT") number(tokens[2], 10, 1, where_text, b);
                    capture_frame(int'(a), op == "PRESENT", b[0]);
                end
                "INJECT_NEG": begin
                    number(tokens[2], 10, 64'h7fffffff, where_text, a);
                    number(tokens[3], 10, 64'h7fffffff, where_text, b);
                    inject(tokens[1], int'(a), int'(b));
                end
                default: ;
            endcase
        end
        $fclose(fd);
    endtask

    initial begin : run
        int seed = 1;
        string vcd_file;
        smoke = !$value$plusargs("CMD_FILE=%s", cmd_file);
        if (!smoke) scoreboard.scene_id = "cmd_file_v1";
        void'($value$plusargs("SCENE_ID=%s", scoreboard.scene_id));
        void'($value$plusargs("GIT_SHA=%s", scoreboard.git_sha));
        void'($value$plusargs("OUT_DIR=%s", scoreboard.out_dir));
        void'($value$plusargs("REF_DIR=%s", scoreboard.ref_dir));
        void'($value$plusargs("SEED=%d", seed));
        void'($value$plusargs("NEG_MODE=%s", neg_mode));
        scoreboard.seed = seed;
        scoreboard.open_hw_events();
        scoreboard.async_clocks = $test$plusargs("ASYNC_CLOCKS");
        if (scoreboard.async_clocks) begin
            pixel_half_ns = 19.7;
            phase_ns = 3.1;
        end
        void'($value$plusargs("CORE_HALF_NS=%f", core_half_ns));
        void'($value$plusargs("PIXEL_HALF_NS=%f", pixel_half_ns));
        void'($value$plusargs("PHASE_NS=%f", phase_ns));
        if (core_half_ns < 0.01 || pixel_half_ns < 0.01 || phase_ns < 0)
            stop_test("invalid clock configuration");
        host.configure(seed);
        if (host.aw_delay < 0 || host.w_delay < 0 || host.b_stall < 0 || host.r_stall < 0 ||
            !(host.random_bp inside {[0:1]})) stop_test("invalid backpressure configuration");
        if ($value$plusargs("VCD_FILE=%s", vcd_file)) begin
            $dumpfile(vcd_file);
            $dumpvars(1, gpu_verify_tb);
        end
        perf.start(scoreboard.out_dir, scoreboard.async_clocks, core_half_ns, pixel_half_ns);
        configured = 1;
        reset_gpu();
        case (neg_mode)
            "none": ;
            "pixel_flip": inject("PIXEL_FLIP", 10, 20);
            "proto_bad_cmd": inject("BAD_CMD", 0, 0);
            "proto_bresp": begin
                fork
                    host.write(DATA_LO, 0, 1);
                    begin
                        wait (axi.bvalid);
                        @(posedge core_clk);
                        @(negedge core_clk);
                        corrupt_bresp = 1;
                    end
                join
                stop_test("BRESP injection escaped protocol monitor");
            end
            default: stop_test({"unknown NEG_MODE ", neg_mode});
        endcase
        if (smoke) builtin_smoke();
        else command_file();
        if (flip_pixel) stop_test("no frame captured for pixel injection");
        finish_test();
    end
endmodule


// 与 TB 同编译单元，沿用 R2 的文件清单。
`define DUT gpu_verify_tb.dut
`define CORE `DUT.u_core
`define RAST `CORE.u_rasterizer
`define EDGE `RAST.u_edge_walk
`define PIX `CORE.u_pixel_pipeline
`define COLOR `CORE.u_color_tile_cache
`define ZCACHE `CORE.u_zbuf_tile_cache
`define MEM `DUT.u_vram
`define SCAN `DUT.u_scanout

module gpu_perf_monitor(input logic core_clk, pixel_clk, input gpu_axi_if bus);
    typedef enum int {
        INIT, CLEAR, DRAW, FLUSH, PRESENT, IDLE, TRIANGLES_SUBMITTED, TRIANGLES_ACCEPTED,
        TRIANGLES_DEGENERATE_SKIPPED, TRIANGLES_RETIRED, BBOX_CANDIDATES_TESTED, BBOX_PIXELS_COVERED,
        FRAGMENTS_EMITTED, FRAGMENTS_ACCEPTED, TILE_REJECT_COUNT, Z_TESTS, Z_PASS, Z_REJECT, Z_WRITES,
        COLOR_WRITES, BLEND_OR_DST_READS, VRAM_RD_REQ, VRAM_RD_ACCEPT, VRAM_RD_ACK, VRAM_WR_REQ, VRAM_WR_ACCEPT,
        VRAM_WR_ACK, VRAM_WR_BYTES, VRAM_RD_BYTES, VRAM_RD_BURSTS, VRAM_WR_BURSTS, VRAM_STALL_CYCLES,
        CACHE_HITS, CACHE_MISSES, CACHE_FLUSHES, FIFO_UNDERRUN_COUNT, ACTIVE_PIXELS, VALID_PIXELS,
        AW_WAIT_CYCLES, W_WAIT_CYCLES, B_STALL_CYCLES, R_STALL_CYCLES,
        COUNTER_COUNT
    } counter_t;
    typedef logic [COUNTER_COUNT-1:0][63:0] counters_t;
    typedef logic [63:0] cycle_t;

    // RTL 的局部枚举在 Verilator 层次引用中不可移植。
    localparam logic [3:0] SUB_INIT_START=0, SUB_INIT_WAIT=1, SUB_RAW_SEND=3, SUB_RAW_WAIT=4,
                           SUB_FLUSH_SEND=5, SUB_FLUSH_WAIT=6, SUB_INVALIDATE_SEND=7,
                           SUB_INVALIDATE_WAIT=8, SUB_CLEAR_START=9, SUB_CLEAR_WAIT=10,
                           SUB_PRESENT_WAIT=11;
    localparam logic [3:0] EDGE_TILE_TEST=1, EDGE_PIXEL_TEST=2, EDGE_PERSP_3=9, CACHE_TAG_RD=8;
    localparam logic [2:0] RAST_RECIP_WAIT=4;
    localparam int NO_LEVEL = 3;
    counters_t total, core_before_edge, frame_base, triangle_base;
    realtime last_core_edge;
    cycle_t pixel_active, pixel_valid, pixel_missed;
    cycle_t fifo_levels [3], frame_fifo_base [3];
    string triangle_rows[$];
    cycle_t cycles, frame_start, submit_cycle;
    int summary_fd, triangles_fd, frame_count, triangle_seq;
    int reset_epoch;
    bit enabled, triangle_open, mem_waiting;

    task automatic start(input string dir, input bit async_clocks,
                         input realtime core_half_ns, pixel_half_ns);
        int option = 0;
        string mode;
        void'($value$plusargs("PERF_EN=%d", option));
        enabled = option == 1;
        mode = async_clocks ? "async" : "sync";
        if (!enabled) return;
        summary_fd = $fopen({dir, "/perf_summary.json"}, "w");
        triangles_fd = $fopen({dir, "/perf_triangles.jsonl"}, "w");
        if (summary_fd == 0 || triangles_fd == 0)
            $fatal(1, "cannot open performance output files");
        $fwrite(summary_fd, "{\"schema_version\":1,\"perf_enabled\":true,");
        $fwrite(summary_fd, "\"clock_mode\":\"%s\",\"core_clk_mhz\":%0.9f,\"pixel_clk_mhz\":%0.9f,",
                mode, 500.0/core_half_ns, 500.0/pixel_half_ns);
        $fwrite(summary_fd, "\"frames\":[");
    endtask

    function automatic counters_t delta(input counters_t current, base);
        counters_t result;
        foreach (result[i]) result[i] = current[i] - base[i];
        return result;
    endfunction

    function automatic bit on_core_edge();
        return cycles != 0 && last_core_edge == $realtime;
    endfunction

    function automatic counters_t snapshot();
        counters_t result;
        result = on_core_edge() ? core_before_edge : total;
        result[ACTIVE_PIXELS] = pixel_active;
        result[VALID_PIXELS] = pixel_valid;
        result[FIFO_UNDERRUN_COUNT] = pixel_missed;
        return result;
    endfunction

    function automatic int min_level(input bit per_frame);
        foreach (fifo_levels[i])
            if (fifo_levels[i] > (per_frame ? frame_fifo_base[i] : 0)) return i;
        return NO_LEVEL;
    endfunction

    task automatic close_triangle(input bit retired);
        counters_t counts;
        string row;
        if (!triangle_open) return;
        counts = delta(total, triangle_base);
        row = $sformatf("\"cmd_seq\":%0d,\"reset_epoch\":%0d,\"submit_cycle\":%0d",
                        triangle_seq, reset_epoch, submit_cycle);
        if (retired)
            row = {row, $sformatf(",\"retire_cycle\":%0d,\"cycles\":%0d", cycles, cycles-submit_cycle)};
        else
            row = {row, ",\"retire_cycle\":null,\"cycles\":null"};
        row = {row, $sformatf(",\"accepted\":%0d,\"degenerate_skipped\":%0d,",
                             counts[TRIANGLES_ACCEPTED], counts[TRIANGLES_DEGENERATE_SKIPPED])};
        row = {row, $sformatf("\"candidates_tested\":%0d,\"pixels_covered\":%0d,",
                             counts[BBOX_CANDIDATES_TESTED], counts[BBOX_PIXELS_COVERED])};
        row = {row, $sformatf("\"fragments_emitted\":%0d,\"fragments_accepted\":%0d,",
                             counts[FRAGMENTS_EMITTED], counts[FRAGMENTS_ACCEPTED])};
        row = {row, $sformatf("\"z_tests\":%0d,\"z_pass\":%0d,\"z_reject\":%0d,\"vram_wr_ack\":%0d",
                             counts[Z_TESTS], counts[Z_PASS], counts[Z_REJECT], counts[VRAM_WR_ACK])};
        triangle_rows.push_back(row);
        triangle_open = 0;
    endtask

    task automatic write_triangles(input int frame_id);
        foreach (triangle_rows[i])
            $fwrite(triangles_fd, "{\"frame_id\":%0d,%s}\n", frame_id, triangle_rows[i]);
        triangle_rows.delete();
    endtask

    task automatic reset_begin;
        if (!enabled) return;
        close_triangle(0);
        reset_epoch++;
        mem_waiting = 0;
    endtask

    // 上升沿读取 RTL 在本拍消耗的握手和状态。
    always @(posedge core_clk) begin
        if (enabled && `DUT.core_rst_n) begin
            if (`DUT.fifo_push && `DUT.fifo_push_data[107:104] == gpu_verify_pkg::RAW &&
                !`DUT.fifo_push_data[103] && `DUT.fifo_push_data[102:96] inside {7'h07, 7'h08}) begin
                // R2 驱动等待每条命令退休后才提交下一条。
                close_triangle(0);
                triangle_open = 1;
                triangle_base = total;
                triangle_seq = int'(`DUT.fifo_push_data[31:0]);
                submit_cycle = cycles;
                total[TRIANGLES_SUBMITTED]++;
            end
            cycles++;
            case (`DUT.state)
                SUB_INIT_START, SUB_INIT_WAIT: total[INIT]++;
                SUB_CLEAR_START, SUB_CLEAR_WAIT: total[CLEAR]++;
                SUB_FLUSH_SEND, SUB_FLUSH_WAIT,
                SUB_INVALIDATE_SEND, SUB_INVALIDATE_WAIT: total[FLUSH]++;
                SUB_PRESENT_WAIT: total[PRESENT]++;
                SUB_RAW_SEND, SUB_RAW_WAIT:
                    if (`DUT.draw_command) total[DRAW]++;
                    else total[IDLE]++;
                default: total[IDLE]++;
            endcase

            if (`CORE.tri_valid && `CORE.rast_ready) total[TRIANGLES_ACCEPTED]++;
            if (`RAST.setup_state == RAST_RECIP_WAIT &&
                `RAST.recip_area_valid_out && `RAST.recip_area_degenerate)
                total[TRIANGLES_DEGENERATE_SKIPPED]++;
            if (`EDGE.ew_state == EDGE_TILE_TEST && `EDGE.tile_rejected)
                total[TILE_REJECT_COUNT]++;
            if (`EDGE.ew_state == EDGE_PIXEL_TEST) begin
                total[BBOX_CANDIDATES_TESTED]++;
                if (`EDGE.inside_triangle) total[BBOX_PIXELS_COVERED]++;
            end
            if (`EDGE.ew_state == EDGE_PERSP_3 && `EDGE.next_frag_valid)
                total[FRAGMENTS_EMITTED]++;
            if (`PIX.accept_fire) total[FRAGMENTS_ACCEPTED]++;
            if (`PIX.s0_zwait_done && `PIX.z_test_en) begin
                total[Z_TESTS]++;
                if (`PIX.z_test_pass) total[Z_PASS]++;
                else total[Z_REJECT]++;
            end
            if (`ZCACHE.wr_ready) total[Z_WRITES]++;
            if (`COLOR.wr_ready) total[COLOR_WRITES]++;
            if (`PIX.color_rd_req && `PIX.color_cache_ready) total[BLEND_OR_DST_READS]++;

            if (`DUT.mem_req && !mem_waiting) begin
                if (`DUT.mem_we) total[VRAM_WR_REQ]++;
                else total[VRAM_RD_REQ]++;
            end
            mem_waiting = `DUT.mem_req && !`DUT.mem_ready;
            if (mem_waiting) total[VRAM_STALL_CYCLES]++;
            if (`DUT.mem_req && `DUT.mem_ready) begin
                if (`DUT.mem_we) begin
                    total[VRAM_WR_ACCEPT]++;
                    if (`DUT.mem_burst_len != 0 && !`MEM.reject) total[VRAM_WR_BURSTS]++;
                end else begin
                    total[VRAM_RD_ACCEPT]++;
                    if (`DUT.mem_burst_len != 0 && !`MEM.reject) total[VRAM_RD_BURSTS]++;
                end
            end
            if (`DUT.mem_ack || `DUT.mem_burst_done) begin
                if (`MEM.req_we) total[VRAM_WR_ACK]++;
                else total[VRAM_RD_ACK]++;
            end
            if (`MEM.beat_access) begin
                if (`MEM.req_we) total[VRAM_WR_BYTES] += 64'($countones(`MEM.write_bytes));
                else total[VRAM_RD_BYTES] += `MEM.req_single ? 4 : 2;
            end

            if (!`COLOR.invalidate) begin
                if (`COLOR.cache_ready && (`COLOR.rd_req || `COLOR.wr_req) && `COLOR.fast_hit)
                    total[CACHE_HITS]++;
                if (`COLOR.state == CACHE_TAG_RD) begin
                    if (`COLOR.any_hit) total[CACHE_HITS]++;
                    else total[CACHE_MISSES]++;
                end
            end
            if (`COLOR.flush_done) total[CACHE_FLUSHES]++;
            if (!`ZCACHE.invalidate && !`ZCACHE.uninit_clear_req) begin
                if (`ZCACHE.cache_ready && (`ZCACHE.rd_req || `ZCACHE.wr_req) && `ZCACHE.fast_hit)
                    total[CACHE_HITS]++;
                if (`ZCACHE.state == CACHE_TAG_RD) begin
                    if (`ZCACHE.any_hit) total[CACHE_HITS]++;
                    else total[CACHE_MISSES]++;
                end
            end
            if (`ZCACHE.flush_done) total[CACHE_FLUSHES]++;

            if (bus.awvalid && !bus.awready) total[AW_WAIT_CYCLES]++;
            if (bus.wvalid && !bus.wready) total[W_WAIT_CYCLES]++;
            if (bus.bvalid && !bus.bready) total[B_STALL_CYCLES]++;
            if (bus.rvalid && !bus.rready) total[R_STALL_CYCLES]++;

            if (`DUT.draw_done_pulse) begin
                total[TRIANGLES_RETIRED]++;
                close_triangle(1);
            end else if (`DUT.cmd_retire_pulse && `DUT.draw_command) close_triangle(0);
        end
    end

    // 非阻塞更新使同一仿真时刻的帧快照位于像素采样沿之前。
    always @(posedge pixel_clk) begin
        if (enabled && `DUT.pixel_rst_n) begin
            if (`SCAN.active_pixel) pixel_active <= pixel_active + 1;
            if (`SCAN.show_pixel) pixel_valid <= pixel_valid + 1;
            if (`SCAN.missed_pixel) pixel_missed <= pixel_missed + 1;
            if (`SCAN.display_enabled && `SCAN.first_line_pixel)
                fifo_levels[`SCAN.avail_lines] <= fifo_levels[`SCAN.avail_lines] + 1;
        end
    end

    task automatic write_counts(input counters_t counts, cycle_t elapsed, int min_level);
        $fwrite(summary_fd, ",\"total_cycles\":%0d,\"core_only_cycles\":%0d,\"end_to_end_cycles\":%0d",
                elapsed, counts[INIT]+counts[CLEAR]+counts[DRAW]+counts[FLUSH], elapsed);
        $fwrite(summary_fd, ",\"phase_cycles\":{");
        $fwrite(summary_fd, "\"init\":%0d", counts[INIT]);
        $fwrite(summary_fd, ",\"clear\":%0d", counts[CLEAR]);
        $fwrite(summary_fd, ",\"draw\":%0d", counts[DRAW]);
        $fwrite(summary_fd, ",\"flush\":%0d", counts[FLUSH]);
        $fwrite(summary_fd, ",\"present\":%0d", counts[PRESENT]);
        $fwrite(summary_fd, ",\"idle\":%0d", counts[IDLE]);
        $fwrite(summary_fd, "}");

        $fwrite(summary_fd, ",\"geometry\":{");
        $fwrite(summary_fd, "\"triangles_submitted\":%0d", counts[TRIANGLES_SUBMITTED]);
        $fwrite(summary_fd, ",\"triangles_accepted\":%0d", counts[TRIANGLES_ACCEPTED]);
        $fwrite(summary_fd, ",\"triangles_degenerate_skipped\":%0d", counts[TRIANGLES_DEGENERATE_SKIPPED]);
        $fwrite(summary_fd, ",\"triangles_retired\":%0d", counts[TRIANGLES_RETIRED]);
        $fwrite(summary_fd, ",\"bbox_candidates_tested\":%0d", counts[BBOX_CANDIDATES_TESTED]);
        $fwrite(summary_fd, ",\"bbox_pixels_covered\":%0d", counts[BBOX_PIXELS_COVERED]);
        $fwrite(summary_fd, ",\"fragments_emitted\":%0d", counts[FRAGMENTS_EMITTED]);
        $fwrite(summary_fd, ",\"fragments_accepted\":%0d", counts[FRAGMENTS_ACCEPTED]);
        $fwrite(summary_fd, ",\"tile_reject_count\":%0d", counts[TILE_REJECT_COUNT]);
        $fwrite(summary_fd, ",\"tile_full_cover_count\":null");
        $fwrite(summary_fd, ",\"hiz_reject_count\":0");
        $fwrite(summary_fd, ",\"hiz_enabled\":false");
        $fwrite(summary_fd, "}");

        $fwrite(summary_fd, ",\"pixel_pipeline\":{");
        $fwrite(summary_fd, "\"z_tests\":%0d", counts[Z_TESTS]);
        $fwrite(summary_fd, ",\"z_pass\":%0d", counts[Z_PASS]);
        $fwrite(summary_fd, ",\"z_reject\":%0d", counts[Z_REJECT]);
        $fwrite(summary_fd, ",\"z_writes\":%0d", counts[Z_WRITES]);
        $fwrite(summary_fd, ",\"color_writes\":%0d", counts[COLOR_WRITES]);
        $fwrite(summary_fd, ",\"blend_or_dst_reads\":%0d", counts[BLEND_OR_DST_READS]);
        $fwrite(summary_fd, "}");

        $fwrite(summary_fd, ",\"memory\":{");
        $fwrite(summary_fd, "\"vram_rd_req\":%0d", counts[VRAM_RD_REQ]);
        $fwrite(summary_fd, ",\"vram_rd_accept\":%0d", counts[VRAM_RD_ACCEPT]);
        $fwrite(summary_fd, ",\"vram_rd_ack\":%0d", counts[VRAM_RD_ACK]);
        $fwrite(summary_fd, ",\"vram_wr_req\":%0d", counts[VRAM_WR_REQ]);
        $fwrite(summary_fd, ",\"vram_wr_accept\":%0d", counts[VRAM_WR_ACCEPT]);
        $fwrite(summary_fd, ",\"vram_wr_ack\":%0d", counts[VRAM_WR_ACK]);
        $fwrite(summary_fd, ",\"vram_wr_bytes\":%0d", counts[VRAM_WR_BYTES]);
        $fwrite(summary_fd, ",\"vram_rd_bytes\":%0d", counts[VRAM_RD_BYTES]);
        $fwrite(summary_fd, ",\"vram_rd_bursts\":%0d", counts[VRAM_RD_BURSTS]);
        $fwrite(summary_fd, ",\"vram_wr_bursts\":%0d", counts[VRAM_WR_BURSTS]);
        $fwrite(summary_fd, ",\"vram_stall_cycles\":%0d", counts[VRAM_STALL_CYCLES]);
        $fwrite(summary_fd, ",\"cache_hits\":%0d", counts[CACHE_HITS]);
        $fwrite(summary_fd, ",\"cache_misses\":%0d", counts[CACHE_MISSES]);
        $fwrite(summary_fd, ",\"cache_flushes\":%0d", counts[CACHE_FLUSHES]);
        $fwrite(summary_fd, "}");

        $fwrite(summary_fd, ",\"scanout\":{");
        $fwrite(summary_fd, "\"fifo_underrun_count\":%0d", counts[FIFO_UNDERRUN_COUNT]);
        $fwrite(summary_fd, ",\"active_pixels\":%0d", counts[ACTIVE_PIXELS]);
        $fwrite(summary_fd, ",\"valid_pixels\":%0d", counts[VALID_PIXELS]);
        if (min_level == NO_LEVEL) $fwrite(summary_fd, ",\"fifo_min_level\":null");
        else $fwrite(summary_fd, ",\"fifo_min_level\":%0d", min_level);
        $fwrite(summary_fd, "}");

        $fwrite(summary_fd, ",\"axi_backpressure\":{");
        $fwrite(summary_fd, "\"aw_wait_cycles\":%0d", counts[AW_WAIT_CYCLES]);
        $fwrite(summary_fd, ",\"w_wait_cycles\":%0d", counts[W_WAIT_CYCLES]);
        $fwrite(summary_fd, ",\"b_stall_cycles\":%0d", counts[B_STALL_CYCLES]);
        $fwrite(summary_fd, ",\"r_stall_cycles\":%0d", counts[R_STALL_CYCLES]);
        $fwrite(summary_fd, "}");
    endtask

    task automatic frame(input int frame_id);
        counters_t current;
        cycle_t frame_end;
        if (!enabled) return;
        current = snapshot();
        frame_end = cycles - (on_core_edge() ? 1 : 0);
        if (frame_count != 0) $fwrite(summary_fd, ",");
        $fwrite(summary_fd, "\n{\"frame_id\":%0d,\"start_cycle\":%0d,\"end_cycle\":%0d",
                frame_id, frame_start, frame_end);
        write_counts(delta(current, frame_base), frame_end-frame_start, min_level(1));
        write_triangles(frame_id);
        $fwrite(summary_fd, "}");
        frame_count++;
        frame_start = frame_end;
        frame_base = current;
        frame_fifo_base = fifo_levels;
    endtask

    task automatic finish;
        if (!enabled || summary_fd == 0) return;
        close_triangle(0);
        write_triangles(gpu_verify_tb.frame_id);
        $fwrite(summary_fd, "\n]");
        write_counts(snapshot(), cycles - (on_core_edge() ? 1 : 0), min_level(0));
        $fwrite(summary_fd, ",\"signal_availability\":{\"tile_full_cover_count\":\"unimplemented_in_rtl\",");
        $fwrite(summary_fd, "\"fifo_min_level\":\"observable_when_display_enabled\"},");
        $fwrite(summary_fd, "\"triangles_file\":\"perf_triangles.jsonl\"}\n");
        $fclose(summary_fd);
        $fclose(triangles_fd);
        summary_fd = 0;
    endtask
endmodule

`undef DUT
`undef CORE
`undef RAST
`undef EDGE
`undef PIX
`undef MEM
`undef SCAN
`undef COLOR
`undef ZCACHE
