`timescale 1ns/1ps
module gpu_video_monitor(gpu_video_if.observe video);
    import gpu_verify_pkg::*;
    int h, v;
    bit locked, previous_vsync = 1;
    int clock_errors, timing_errors;
    logic [7:0] pixels [VW*VH];

    always @(posedge video.pixel_clk or negedge video.pixel_clk) begin
        #1ps;
        if (!video.rst_n) clock_errors = 0;
        else if (video.clk !== video.pixel_clk) clock_errors++;
    end

    // 从公开 VSYNC 的上升沿锁定坐标，此后按固定行长和场长计数。
    always @(negedge video.pixel_clk) begin
        if (!video.rst_n) begin
            locked = 0;
            previous_vsync = 1;
            h = 0;
            v = 0;
        end else begin
            if (locked) begin
                h++;
                if (h == HT) begin
                    h = 0;
                    v = (v == VT-1) ? 0 : v+1;
                end
            end else if (!previous_vsync && video.vsync) locked = 1;
            previous_vsync = video.vsync;
        end
    end

    task automatic tick;
        @(negedge video.pixel_clk);
        #2ps;
    endtask

    task automatic capture(input bit page);
        int start_clock_errors, wait_ticks;
        start_clock_errors = clock_errors;
        timing_errors = 0;
        do begin
            tick();
            wait_ticks++;
            if (wait_ticks == 2*HT*VT) begin
                timing_errors = 1;
                return;
            end
        end while (!(locked && h == 0 && v == 0 && video.front_page == page));
        for (int y = 0; y < VT; y++) begin
            for (int x = 0; x < HT; x++) begin
                bit active_pixel;
                logic [7:0] rgb;
                active_pixel = x < VW && y >= VSTART && y < VEND;
                rgb = {video.red, video.green, video.blue};
                if (video.hsync !== !(x >= 656 && x < 752) ||
                    video.vsync !== (y < 523) || video.de !== active_pixel ||
                    video.front_page !== page || (!active_pixel && rgb !== 0))
                    timing_errors++;
                if (active_pixel) pixels[(y-VSTART)*VW+x] = rgb;
                if (x != HT-1 || y != VT-1) tick();
            end
        end
        timing_errors += clock_errors - start_clock_errors;
    endtask
endmodule
