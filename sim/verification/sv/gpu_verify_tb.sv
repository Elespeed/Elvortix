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
        scoreboard.finish_result(monitor.checks, monitor.failures, monitor.first_error);
    endtask

    task automatic stop_test(input string reason);
        scoreboard.issue(reason);
        finish_test();
    endtask

    task automatic reset_gpu;
        logic [31:0] value;
        longint unsigned deadline;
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
