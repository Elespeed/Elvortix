`default_nettype none

module gpu_scanout_top (
    input  wire         core_clk, core_rst_n,
    input  wire         pixel_clk, pixel_rst_n,
    input  wire         init_done,
    input  wire         present_req, present_target_page,
    output logic        present_ack, front_page_core, underflow_event_core,
    input  wire         diag_snap_req,
    output logic        diag_busy,
    output logic [31:0] diag_underflow_cnt, diag_max_scan_lat, diag_fifo_min_level,
    input  wire         debug_stall_prod,
    output logic        scan_rd_en, scan_rd_page,
    output logic [15:0] scan_rd_addr,
    input  wire  [31:0] scan_rd_data,
    input  wire         scan_rd_valid,
    output logic [2:0]  video_red, video_green,
    output logic [1:0]  video_blue,
    output logic        video_hsync, video_vsync, video_de, video_clk
);
    // RGB565 的低位按冻结格式直接舍弃。
    /* verilator lint_off UNUSEDSIGNAL */
    function automatic logic [7:0] rgb332(input logic [15:0] rgb565);
    /* verilator lint_on UNUSEDSIGNAL */
        return {rgb565[15:13], rgb565[10:8], rgb565[4:3]};
    endfunction

    (* ASYNC_REG = "TRUE" *) logic init_meta, init_sync;
    logic present_toggle, present_page, present_seen, present_inflight;
    (* ASYNC_REG = "TRUE" *) logic present_meta, present_sync;
    logic present_taken;

    // 像素域发送带页号的 OPEN 或 CLOSE。CLOSE 的确认表示旧页读已排空。
    logic frame_toggle, frame_ack, frame_cmd_open, frame_cmd_page, frame_cmd_swap;
    (* ASYNC_REG = "TRUE" *) logic frame_meta, frame_sync, frame_ack_meta, frame_ack_sync;
    logic frame_pending, close_seen, frame_mailbox_idle, frame_idle_delayed;
    logic close_due, pixel_frame_open, pixel_front_page, display_enabled;

    logic wr_slot_ready, wr_en, wr_commit;
    logic [8:0] write_x, read_x;
    logic [7:0] write_pixel, read_pixel, produced_y, head_y;
    logic [1:0] avail_lines;
    logic rd_en, rd_pop;

    logic producer_open, producing, read_gap, high_pending;
    logic [7:0] issued_words;
    logic [7:0] high_pixel;
    logic [1:0] outstanding_reads;
    logic [12:0] scan_tile;

    logic [9:0] h, v;
    logic open_frame, frame_boundary, close_boundary, display_line, active_pixel;
    logic first_line_pixel, second_line, head_matches, row_good, show_pixel, show_pixel_q;
    logic [7:0] source_y;
    logic missed_pixel, frame_underflow;
    logic [1:0] underflow_bin, underflow_gray, underflow_next, underflow_seen;
    (* ASYNC_REG = "TRUE" *) logic [1:0] underflow_meta, underflow_sync;

    logic snap_toggle, snap_ack;
    (* ASYNC_REG = "TRUE" *) logic snap_meta, snap_sync, snap_ack_meta, snap_ack_sync;
    logic [31:0] underflow_count, max_latency, latency_start [0:1], pixel_ticks;
    logic [1:0] min_level;
    logic [7:0] latency_y, credit_limit;
    logic [8:0] published_end;
    logic latency_pending, latency_row_ready;
    logic [31:0] elapsed;
    logic [31:0] snap_underflow, snap_latency;
    logic [1:0] snap_min;

    // 两侧复位由集成顶层异步断言、同步释放。
    logic core_up, pixel_up;
    (* ASYNC_REG = "TRUE" *) logic pixel_up_meta, pixel_up_sync;
    (* ASYNC_REG = "TRUE" *) logic core_up_meta, core_up_sync;
    // 属性覆盖事件和邮箱请求/确认的两级同步寄存器。
    // 标签与邮箱载荷在握手期间稳定，只有同步事件到达后才采样。
    always_ff @(posedge core_clk or negedge core_rst_n) begin
        if (!core_rst_n) begin
            core_up <= 1'b0;
            pixel_up_meta <= 1'b0;
            pixel_up_sync <= 1'b0;
        end else begin
            core_up <= 1'b1;
            pixel_up_meta <= pixel_up;
            pixel_up_sync <= pixel_up_meta;
        end
    end

    always_ff @(posedge pixel_clk or negedge pixel_rst_n) begin
        if (!pixel_rst_n) begin
            pixel_up <= 1'b0;
            core_up_meta <= 1'b0;
            core_up_sync <= 1'b0;
        end else begin
            pixel_up <= 1'b1;
            core_up_meta <= core_up;
            core_up_sync <= core_up_meta;
        end
    end

    gpu_scan_line_fifo u_line_fifo (
        .core_clk, .core_rst_n, .wr_slot_ready, .wr_en, .wr_x(write_x),
        .wr_data(write_pixel), .wr_commit, .wr_line_y(produced_y), .wr_flush_abort(close_seen),
        .pixel_clk, .pixel_rst_n, .rd_avail_lines(avail_lines), .rd_slot_y(head_y),
        .rd_en, .rd_x(read_x), .rd_data(read_pixel), .rd_pop
    );

    assign frame_pending = pixel_up_sync && frame_sync != frame_ack;
    assign close_seen = frame_pending && !frame_cmd_open;
    assign scan_rd_en = producing && !close_seen && !debug_stall_prod &&
                        !read_gap && issued_words < 8'd160;
    assign scan_rd_page = front_page_core;
    assign scan_tile = ({7'b0, produced_y[7:2]} << 6) + ({7'b0, produced_y[7:2]} << 4) +
                       {6'b0, issued_words[7:1]};
    assign scan_rd_addr = {scan_tile, produced_y[1:0], issued_words[0]};

    // 每两拍发一笔读，请求与前一字的两个 RGB332 写入重叠。
    assign wr_en = producing && !close_seen && (scan_rd_valid || high_pending);
    assign write_pixel = high_pending ? high_pixel : rgb332(scan_rd_data[15:0]);
    assign wr_commit = producing && !close_seen && !debug_stall_prod && write_x == 9'd320;

    always_ff @(posedge core_clk or negedge core_rst_n) begin
        if (!core_rst_n) begin
            frame_meta <= 1'b0;
            frame_sync <= 1'b0;
            frame_ack <= 1'b0;
            front_page_core <= 1'b0;
            present_toggle <= 1'b0;
            present_page <= 1'b0;
            present_seen <= 1'b0;
            present_inflight <= 1'b0;
            present_ack <= 1'b0;
            producer_open <= 1'b0;
            producing <= 1'b0;
            produced_y <= 8'b0;
            issued_words <= 8'b0;
            write_x <= 9'b0;
            read_gap <= 1'b0;
            high_pending <= 1'b0;
            high_pixel <= 8'b0;
            outstanding_reads <= 2'b0;
        end else begin
            frame_meta <= frame_toggle;
            frame_sync <= frame_meta;
            present_ack <= 1'b0;
            if (!present_req) present_seen <= 1'b0;
            if (present_req && !present_seen && !present_inflight) begin
                present_seen <= 1'b1;
                present_inflight <= 1'b1;
                present_page <= present_target_page;
                present_toggle <= !present_toggle;
            end

            read_gap <= scan_rd_en;
            case ({scan_rd_en, scan_rd_valid})
                2'b10: outstanding_reads <= outstanding_reads + 2'd1;
                2'b01: outstanding_reads <= outstanding_reads - 2'd1;
                default: ;
            endcase

            if (close_seen) begin
                producer_open <= 1'b0;
                producing <= 1'b0;
                high_pending <= 1'b0;
                if (outstanding_reads == 0) frame_ack <= frame_sync;
            end else if (frame_pending) begin
                frame_ack <= frame_sync;
                producer_open <= 1'b1;
                produced_y <= 8'b0;
                if (frame_cmd_swap) begin
                    front_page_core <= frame_cmd_page;
                    present_inflight <= 1'b0;
                    present_ack <= 1'b1;
                end
            end else if (wr_commit) begin
                produced_y <= produced_y + 8'd1;
                producing <= 1'b0;
            end else if (!producing && producer_open && wr_slot_ready && produced_y < 8'd240) begin
                producing <= 1'b1;
                issued_words <= 8'b0;
                write_x <= 9'b0;
            end else if (producing) begin
                if (scan_rd_en) issued_words <= issued_words + 8'd1;
                if (wr_en) write_x <= write_x + 9'd1;
                high_pending <= scan_rd_valid;
                if (scan_rd_valid) high_pixel <= rgb332(scan_rd_data[31:16]);
            end
        end
    end

    assign frame_boundary = h == 10'd799 && v == 10'd524;
    assign close_boundary = h == 0 && v == 10'd513;
    assign frame_mailbox_idle = frame_ack_sync == frame_toggle;
    assign display_line = v >= 10'd33 && v < 10'd513;
    assign active_pixel = display_line && h < 10'd640;
    assign source_y = 8'((v - 10'd33) >> 1);
    assign read_x = h[9:1];
    assign second_line = !v[0];
    assign first_line_pixel = display_line && !second_line && h == 0;
    assign head_matches = avail_lines != 0 && head_y == source_y;

    // 首像素与行同步信号同拍进入输出寄存器；第二条输出行复用锁存结果。
    assign show_pixel = display_enabled && pixel_frame_open && active_pixel &&
                        (first_line_pixel ? head_matches : row_good);
    assign rd_en = show_pixel;
    assign rd_pop = avail_lines != 0 &&
                    (!pixel_frame_open || close_boundary ||
                     (display_line && (head_y < source_y ||
                      (head_y == source_y && ((!first_line_pixel && !row_good) ||
                                             (second_line && h == 10'd639))))));
    assign video_clk = pixel_clk;
    assign {video_red, video_green, video_blue} = show_pixel_q ? read_pixel : 8'b0;

    always_ff @(posedge pixel_clk or negedge pixel_rst_n) begin
        if (!pixel_rst_n) begin
            h <= 10'd799;
            v <= 10'd524;
            video_hsync <= 1'b1;
            video_vsync <= 1'b1;
            video_de <= 1'b0;
            show_pixel_q <= 1'b0;
            init_meta <= 1'b0;
            init_sync <= 1'b0;
            present_meta <= 1'b0;
            present_sync <= 1'b0;
            present_taken <= 1'b0;
            frame_ack_meta <= 1'b0;
            frame_ack_sync <= 1'b0;
            frame_idle_delayed <= 1'b0;
            frame_toggle <= 1'b0;
            frame_cmd_open <= 1'b0;
            frame_cmd_page <= 1'b0;
            frame_cmd_swap <= 1'b0;
            close_due <= 1'b0;
            pixel_frame_open <= 1'b0;
            pixel_front_page <= 1'b0;
            display_enabled <= 1'b0;
            row_good <= 1'b0;
        end else begin
            h <= h == 10'd799 ? 10'b0 : h + 10'd1;
            if (h == 10'd799) v <= v == 10'd524 ? 10'b0 : v + 10'd1;
            video_hsync <= !(h >= 10'd656 && h < 10'd752);
            video_vsync <= v < 10'd523;
            video_de <= active_pixel;
            show_pixel_q <= show_pixel;
            init_meta <= init_done;
            init_sync <= init_meta;
            present_meta <= present_toggle;
            present_sync <= present_meta;
            frame_ack_meta <= frame_ack;
            frame_ack_sync <= frame_ack_meta;
            frame_idle_delayed <= frame_mailbox_idle;

            if (first_line_pixel) row_good <= show_pixel;
            if (close_boundary && pixel_frame_open) begin
                pixel_frame_open <= 1'b0;
                close_due <= 1'b1;
            end

            if ((close_due || (close_boundary && pixel_frame_open)) && frame_mailbox_idle) begin
                frame_cmd_open <= 1'b0;
                frame_toggle <= !frame_toggle;
                close_due <= 1'b0;
            end

            if (frame_boundary) begin
                display_enabled <= init_sync && core_up_sync;
                row_good <= 1'b0;
                if (open_frame) begin
                    pixel_frame_open <= 1'b1;
                    frame_cmd_open <= 1'b1;
                    frame_cmd_swap <= present_sync != present_taken;
                    if (present_sync != present_taken) begin
                        present_taken <= present_sync;
                        pixel_front_page <= present_page;
                        frame_cmd_page <= present_page;
                    end else begin
                        frame_cmd_page <= pixel_front_page;
                    end
                    frame_toggle <= !frame_toggle;
                end
            end
        end
    end

    assign open_frame = frame_boundary && init_sync && core_up_sync && !pixel_frame_open &&
                        !close_due && frame_mailbox_idle && frame_idle_delayed && avail_lines == 0;

    assign missed_pixel = display_enabled && active_pixel && !show_pixel;
    assign underflow_next = underflow_bin + 2'd1;

    // OPEN 授予两个信用。每次释放已发布的槽授予下一个尚未安排的逻辑行。
    // 首行从 OPEN 计时，第二个预取行从首行可见时开始独立服务。
    // 其余起点来自槽回收，只有消费者可见的完整行才完成服务。
    assign published_end = {1'b0, head_y} + {7'b0, avail_lines};
    assign latency_pending = latency_y < credit_limit;
    assign latency_row_ready = avail_lines != 0 && {1'b0, latency_y} < published_end;
    assign elapsed = pixel_ticks - latency_start[latency_y[0]];

    always_ff @(posedge pixel_clk or negedge pixel_rst_n) begin
        if (!pixel_rst_n) begin
            underflow_count <= 32'b0;
            frame_underflow <= 1'b0;
            underflow_bin <= 2'b0;
            underflow_gray <= 2'b0;
            min_level <= 2'd2;
            max_latency <= 32'b0;
            pixel_ticks <= 32'b0;
            latency_start[0] <= 32'b0;
            latency_start[1] <= 32'b0;
            latency_y <= 8'b0;
            credit_limit <= 8'b0;
            snap_meta <= 1'b0;
            snap_sync <= 1'b0;
            snap_ack <= 1'b0;
            snap_underflow <= 32'b0;
            snap_latency <= 32'b0;
            snap_min <= 2'd2;
        end else begin
            pixel_ticks <= pixel_ticks + 32'd1;
            if (frame_boundary) frame_underflow <= 1'b0;
            if (missed_pixel) begin
                if (underflow_count != 32'hffff_ffff) underflow_count <= underflow_count + 32'd1;
                if (!frame_underflow) begin
                    frame_underflow <= 1'b1;
                    underflow_bin <= underflow_next;
                    underflow_gray <= underflow_next ^ (underflow_next >> 1);
                end
            end
            if (display_enabled && first_line_pixel && avail_lines < min_level)
                min_level <= avail_lines;

            if (open_frame) begin
                latency_y <= 8'b0;
                credit_limit <= 8'd2;
                latency_start[0] <= pixel_ticks;
            end else if (pixel_frame_open) begin
                if (latency_pending && (latency_row_ready || close_boundary)) begin
                    if (elapsed > max_latency) max_latency <= elapsed;
                    latency_y <= latency_y + 8'd1;
                    if (latency_y == 0 && latency_row_ready) latency_start[1] <= pixel_ticks;
                end
                if (!close_boundary && rd_pop && credit_limit < 8'd240) begin
                    latency_start[credit_limit[0]] <= pixel_ticks;
                    credit_limit <= credit_limit + 8'd1;
                end
            end

            snap_meta <= snap_toggle;
            snap_sync <= snap_meta;
            if (core_up_sync && snap_sync != snap_ack) begin
                snap_underflow <= underflow_count;
                snap_latency <= max_latency;
                snap_min <= min_level;
                snap_ack <= snap_sync;
            end
        end
    end

    always_ff @(posedge core_clk or negedge core_rst_n) begin
        if (!core_rst_n) begin
            underflow_meta <= 2'b0;
            underflow_sync <= 2'b0;
            underflow_seen <= 2'b0;
            underflow_event_core <= 1'b0;
            snap_toggle <= 1'b0;
            snap_ack_meta <= 1'b0;
            snap_ack_sync <= 1'b0;
            diag_busy <= 1'b0;
            diag_underflow_cnt <= 32'b0;
            diag_max_scan_lat <= 32'b0;
            diag_fifo_min_level <= 32'd2;
        end else begin
            underflow_meta <= underflow_gray;
            underflow_sync <= underflow_meta;
            underflow_event_core <= pixel_up_sync && underflow_sync != underflow_seen;
            if (pixel_up_sync) underflow_seen <= underflow_sync;

            snap_ack_meta <= snap_ack;
            snap_ack_sync <= snap_ack_meta;
            if (diag_snap_req && !diag_busy) begin
                snap_toggle <= !snap_toggle;
                diag_busy <= 1'b1;
            end else if (diag_busy && pixel_up_sync && snap_ack_sync == snap_toggle) begin
                diag_underflow_cnt <= snap_underflow;
                diag_max_scan_lat <= snap_latency;
                diag_fifo_min_level <= {30'b0, snap_min};
                diag_busy <= 1'b0;
            end
        end
    end
endmodule

`default_nettype wire
