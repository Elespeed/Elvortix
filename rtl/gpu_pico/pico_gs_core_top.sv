`default_nettype none

// 独立单时钟渲染核心，寄存器映射和渲染模块接线源于 pico-gs。
// 上游许可证见 LICENSE.pico-gs。
module pico_gs_core_top #(
    // 默认保持上游 Hi-Z 整块拒绝与颜色 cache lazy-zero 行为；子系统实例可按规范关闭。
    parameter bit ENABLE_HIZ_REJECT = 1'b1,
    parameter bit COLOR_LAZY_ZERO   = 1'b1
) (
    input  wire        clk,
    input  wire        rst_n,
    // 在 valid 和 ready 同时为高的上升沿采样命令。rw 为 1 表示读。
    input  wire        cmd_valid,
    output wire        cmd_ready,
    input  wire        cmd_rw,
    input  wire [6:0]  cmd_addr,
    input  wire [63:0] cmd_wdata,
    output reg         cmd_rvalid,
    output reg  [63:0] cmd_rdata,
    output reg         cmd_error,
    output wire        busy,
    output wire        idle,
    output reg         draw_done,
    output reg         flush_done,

    // 地址为 16 位槽索引。颜色和深度沿用间隔为 2 的平铺布局，
    // 纹理和调色板使用连续槽。单字访问占用两个连续槽，低半字在前。
    // req 与 ready 同时为高时接收描述符，突发期间不会发出新描述符。
    output wire        mem_req,
    output wire        mem_we,
    output wire [23:0] mem_addr,
    output wire [31:0] mem_wdata,
    input  wire [31:0] mem_rdata,
    input  wire        mem_ready,
    input  wire        mem_ack,
    output wire [7:0]  mem_burst_len,
    output wire        mem_burst_col_step2,
    output wire        mem_burst_cancel,
    output wire [15:0] mem_burst_wdata,
    input  wire [15:0] mem_rdata_16,
    input  wire        mem_burst_data_valid,
    // 写请求在采样当前半字时推进数据，最后一个半字保持且无需推进。
    input  wire        mem_burst_wdata_req,
    // 接收后的周期才开始数据传输或返回完成。单字用 ack，突发用 done。
    // 读突发完成信号在末拍后的周期给出。
    input  wire        mem_burst_done
);
    wire        tri_valid ;
    wire [2:0][15:0] tri_x;
    wire [2:0][15:0] tri_y;
    wire [2:0][15:0] tri_z;
    wire [2:0][15:0] tri_q;
    wire [2:0][31:0] tri_color0;
    wire [2:0][31:0] tri_color1;
    wire [2:0][31:0] tri_st0;
    wire [2:0][31:0] tri_st1;
    wire        mode_z_test;
    wire        mode_z_write;
    wire        mode_color_write;
    wire        mode_dither_en;
    wire [1:0]  mode_dither_pattern;
    wire [2:0]  mode_z_compare;
    wire        mode_stipple_en;
    wire [1:0]  mode_alpha_test;
    wire [7:0]  mode_alpha_ref;
    wire [15:0] z_range_min;
    wire [15:0] z_range_max;
    wire [63:0] stipple_pattern;
    wire [15:0] fb_color_base;
    wire [15:0] fb_z_base;
    wire [3:0]  fb_width_log2;
    wire [3:0]  fb_height_log2;
    wire        fb_config_trigger;
    wire        mem_fill_trigger;
    wire [23:0] mem_fill_base;
    wire [15:0] mem_fill_value;
    wire [19:0] mem_fill_count;
    wire [63:0] cc_mode;
    wire [63:0] const_color;
    wire [63:0] tex0_cfg;
    wire        tex0_cache_inv;
    wire        palette0_load_trigger;
    wire [15:0] palette0_base_addr;
    wire        palette1_load_trigger;
    wire [15:0] palette1_base_addr;
    wire [63:0] mem_data_out;
    wire        mem_data_wr;
    wire [21:0] mem_data_dword_addr;
    wire        ts_mem_wr;
    wire [22:0] ts_mem_addr;
    wire [31:0] ts_mem_data;
    wire rast_ready;
    wire        rast_frag_valid;
    wire        rast_frag_ready;
    wire [9:0]  rast_frag_x;
    wire [9:0]  rast_frag_y;
    wire [15:0] rast_frag_z;
    wire [63:0] rast_frag_color0;
    wire [63:0] rast_frag_color1;
    wire [31:0] rast_frag_uv0;
    wire [7:0]  rast_frag_lod;
    wire        pp_cc_valid;
    wire [63:0] pp_cc_tex_color0;
    wire [63:0] pp_cc_shade0;
    wire [63:0] pp_cc_shade1;
    wire [9:0]  pp_cc_frag_x;
    wire [9:0]  pp_cc_frag_y;
    wire [15:0] pp_cc_frag_z;
    wire [63:0] pp_cc_dst_color;
    wire        cc_out_valid;
    wire        cc_in_ready;
    wire [63:0] cc_out_color;
    wire [15:0] cc_out_frag_x;
    wire [15:0] cc_out_frag_y;
    wire [15:0] cc_out_frag_z;
    wire        pp_pipeline_empty;
    wire        pp_hiz_wr_en;
    wire [13:0] pp_hiz_wr_tile_index;
    wire [8:0]  pp_hiz_wr_new_z;
    wire        hiz_clear_req;
    wire        rast_hiz_clear_busy;

    wire        pp_color_wr_req;
    wire [13:0] pp_color_wr_tile_idx;
    wire [3:0]  pp_color_wr_pixel_off;
    wire [15:0] pp_color_wr_data;
    wire        pp_color_rd_req;
    wire [13:0] pp_color_rd_tile_idx;
    wire [3:0]  pp_color_rd_pixel_off;
    wire [15:0] ctcache_rd_data;
    wire        ctcache_rd_valid;
    wire        ctcache_wr_ready;
    wire        ctcache_ready;
    wire        ctcache_sdram_rd_req;
    wire [23:0] ctcache_sdram_rd_addr;
    wire        ctcache_sdram_wr_req;
    wire [23:0] ctcache_sdram_wr_addr;
    wire [15:0] ctcache_sdram_wr_data;
    wire        rf_fb_cache_flush_trigger;
    wire        rf_fb_cache_invalidate_trigger;
    wire        ctcache_flush_done;
    wire        ctcache_invalidate_done;
    wire        pp_zb_read_req;
    wire [13:0] pp_zb_read_tile_idx;
    wire [3:0]  pp_zb_read_pixel_off;
    wire        pp_zb_write_req;
    wire [13:0] pp_zb_write_tile_idx;
    wire [3:0]  pp_zb_write_pixel_off;
    wire [15:0] pp_zb_write_data;
    wire [31:0] render_mode_packed = {
        16'b0,
        mode_z_compare,
        mode_dither_pattern,
        mode_alpha_test,
        mode_alpha_ref[0],
        mode_color_write,
        mode_z_write,
        mode_dither_en,
        3'b0,
        mode_z_test,
        mode_stipple_en
    };
    wire [31:0] fb_config_packed = {
        12'b0,
        fb_width_log2,
        fb_color_base
    };
    wire [31:0] fb_control_packed = {
        16'b0,
        fb_z_base
    };
    wire [31:0] z_range_packed = {z_range_max, z_range_min};
    wire        pp_tex_sram_req;
    wire [23:0] pp_tex_sram_addr;
    wire [7:0]  pp_tex_sram_burst_len;
    wire        zcache_ready;
    wire        zcache_sdram_rd_req;
    wire [23:0] zcache_sdram_rd_addr;
    wire        zcache_sdram_wr_req;
    wire [23:0] zcache_sdram_wr_addr;
    wire [15:0] zcache_sdram_wr_data;
    wire        zcache_hiz_fb_valid;
    wire [13:0] zcache_hiz_fb_tile_idx;
    wire [7:0]  zcache_hiz_fb_min_z_hi;

    wire rast_drained;
    wire zcache_flush_done;
    wire [15:0] zcache_rd_data;
    wire zcache_rd_valid;
    wire [63:0] rf_rdata;

    wire arb_port1_req, arb_port1_we, arb_port1_ready;
    wire [23:0] arb_port1_addr;
    wire [31:0] arb_port1_wdata;
    wire [7:0] arb_port1_burst_len;
    wire [15:0] arb_port1_burst_wdata, arb_port1_burst_rdata;
    wire arb_port1_burst_data_valid, arb_port1_burst_wdata_req;

    wire arb_port2_req, arb_port2_we, arb_port2_ready;
    wire [23:0] arb_port2_addr;
    wire [31:0] arb_port2_wdata;
    wire [7:0] arb_port2_burst_len;
    wire [15:0] arb_port2_burst_wdata, arb_port2_burst_rdata;
    wire arb_port2_burst_data_valid, arb_port2_burst_wdata_req;

    wire arb_port3_ack, arb_port3_ready;
    wire [15:0] arb_port3_burst_rdata;
    wire arb_port3_burst_data_valid, arb_port3_burst_wdata_req;

    wire arb_mem_req;
    reg mem_admitted;
    assign mem_req = arb_mem_req && !mem_admitted;
    wire arb_mem_ack = mem_admitted &&
                       ((mem_burst_len == 0) ? mem_ack : mem_burst_done);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            mem_admitted <= 1'b0;
        else if (arb_mem_ack)
            mem_admitted <= 1'b0;
        else if (mem_req && mem_ready)
            mem_admitted <= 1'b1;
    end

    // 命令串行退休，避免在旧图元仍使用渲染状态时重配寄存器。
    wire cmd_accept = cmd_valid && cmd_ready;
    reg draw_pending, flush_pending, color_flushed, z_flushed;
    wire draw_drained = !tri_valid && rast_ready && rast_drained &&
                        pp_pipeline_empty && ctcache_ready && zcache_ready && !arb_mem_req;
    reg [11:0] palette_words_pending;
    reg palette_commit_wait;
    wire upload_active;
    assign idle = rst_n && draw_drained && !draw_pending && !flush_pending &&
                  !rf_fb_cache_flush_trigger && !fb_config_trigger && !rf_fb_cache_invalidate_trigger &&
                  !rast_hiz_clear_busy && !tex0_cache_inv &&
                  (palette_words_pending == 0) && !palette_commit_wait &&
                  !upload_active && !mem_data_wr && !mem_fill_trigger && !ts_mem_wr;
    assign busy = !idle;
    assign cmd_ready = idle;

    // 支持独立核心可执行的寄存器。错误与读返回均为单周期脉冲。
    reg cmd_supported;
    always_comb begin
        case (cmd_addr)
            7'h00, 7'h01, 7'h10, 7'h18, 7'h19, 7'h30, 7'h31, 7'h32,
            7'h40, 7'h43, 7'h50, 7'h70: cmd_supported = 1'b1;
            7'h06, 7'h07, 7'h08, 7'h12, 7'h13, 7'h44, 7'h71:
                cmd_supported = !cmd_rw;
            7'h45: cmd_supported = cmd_rw || (cmd_wdata[1:0] != 2'b11);
            7'h7f: cmd_supported = cmd_rw;
            default: cmd_supported = 1'b0;
        endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cmd_rvalid <= 1'b0;
            cmd_rdata <= '0;
            cmd_error <= 1'b0;
            draw_pending <= 1'b0;
            draw_done <= 1'b0;
            flush_pending <= 1'b0;
            color_flushed <= 1'b0;
            z_flushed <= 1'b0;
            flush_done <= 1'b0;
            palette_words_pending <= '0;
            palette_commit_wait <= 1'b0;
        end else begin
            cmd_rvalid <= cmd_accept && cmd_rw && cmd_supported;
            cmd_error <= cmd_accept && !cmd_supported;
            if (cmd_accept && cmd_rw && cmd_supported)
                cmd_rdata <= rf_rdata;

            draw_done <= draw_pending && draw_drained;
            if (tri_valid)
                draw_pending <= 1'b1;
            else if (draw_drained)
                draw_pending <= 1'b0;

            flush_done <= 1'b0;
            if (rf_fb_cache_flush_trigger) begin
                flush_pending <= 1'b1;
                color_flushed <= 1'b0;
                z_flushed <= 1'b0;
            end else if (flush_pending) begin
                color_flushed <= color_flushed || ctcache_flush_done;
                z_flushed <= z_flushed || zcache_flush_done;
                if ((color_flushed || ctcache_flush_done) &&
                    (z_flushed || zcache_flush_done) && !arb_mem_req) begin
                    flush_pending <= 1'b0;
                    flush_done <= 1'b1;
                end
            end

            // 调色板加载占用端口 3。按确认的突发累计整个槽的 2048 个半字，
            // 最后再留出一个周期给上游加载状态机提交调色板。
            palette_commit_wait <= 1'b0;
            if (cmd_accept && !cmd_rw && (cmd_addr == 7'h12 || cmd_addr == 7'h13)
                && cmd_wdata[16])
                palette_words_pending <= 12'd2048;
            else if (palette_words_pending != 0 && arb_port3_ack) begin
                palette_words_pending <= palette_words_pending - {4'b0, mem_burst_len};
                palette_commit_wait <= palette_words_pending == {4'b0, mem_burst_len};
            end
        end
    end

    // GPU 指针单位保持与上游脚本一致。上传以小突发推进，块头地址
    // 使用与采样器相同的槽索引，颜色及深度清空使用偶数槽。
    reg [23:0] upload_addr;
    reg [63:0] upload_data;
    reg [19:0] fill_remaining;
    reg [1:0] upload_word;
    reg upload_data_pending, upload_timestamp;
    wire upload_fill = fill_remaining != 0;
    wire [7:0] upload_length = upload_fill ?
        ((fill_remaining > 20'd32) ? 8'd32 : fill_remaining[7:0]) : 8'd4;
    assign upload_active = upload_fill || upload_data_pending || upload_timestamp;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            upload_addr <= '0;
            upload_data <= '0;
            fill_remaining <= '0;
            upload_word <= '0;
            upload_data_pending <= 1'b0;
            upload_timestamp <= 1'b0;
        end else if (mem_data_wr) begin
            upload_addr <= {mem_data_dword_addr, 2'b0};
            upload_data <= mem_data_out;
            upload_word <= '0;
            upload_data_pending <= 1'b1;
        end else if (mem_fill_trigger) begin
            upload_addr <= {mem_fill_base[22:0], 1'b0};
            upload_data <= {48'b0, mem_fill_value};
            fill_remaining <= mem_fill_count;
        end else if (ts_mem_wr) begin
            upload_addr <= {ts_mem_addr, 1'b0};
            upload_data <= {32'b0, ts_mem_data};
            upload_timestamp <= 1'b1;
        end else if (upload_active) begin
            if (arb_port3_ack) begin
                upload_addr <= upload_addr + {15'b0, upload_length, 1'b0};
                fill_remaining <= fill_remaining - (upload_fill ? {12'b0, upload_length} : 20'b0);
                upload_data_pending <= 1'b0;
                upload_timestamp <= 1'b0;
            end else if (arb_port3_burst_wdata_req && upload_data_pending) begin
                upload_word <= upload_word + 2'd1;
            end
        end
    end

    assign hiz_clear_req = fb_config_trigger;
    assign arb_port1_req = ctcache_sdram_rd_req || ctcache_sdram_wr_req;
    assign arb_port1_we = ctcache_sdram_wr_req;
    assign arb_port1_addr = arb_port1_we ? ctcache_sdram_wr_addr : ctcache_sdram_rd_addr;
    assign arb_port1_wdata = {16'b0, ctcache_sdram_wr_data};
    assign arb_port1_burst_len = 8'd16;
    assign arb_port1_burst_wdata = ctcache_sdram_wr_data;

    assign arb_port2_req = zcache_sdram_rd_req || zcache_sdram_wr_req;
    assign arb_port2_we = zcache_sdram_wr_req;
    assign arb_port2_addr = arb_port2_we ? zcache_sdram_wr_addr : zcache_sdram_rd_addr;
    assign arb_port2_wdata = {16'b0, zcache_sdram_wr_data};
    assign arb_port2_burst_len = 8'd16;
    assign arb_port2_burst_wdata = zcache_sdram_wr_data;

    // 端口 3 的上游地址已经是连续半字槽索引，不能再次按字节移位。
    wire arb_port3_req = upload_active || pp_tex_sram_req;
    wire arb_port3_we = upload_active;
    wire [23:0] arb_port3_addr = upload_active ? upload_addr : pp_tex_sram_addr;
    wire [31:0] arb_port3_wdata = upload_data[31:0];
    wire [7:0] arb_port3_burst_len = upload_timestamp ? 8'b0 :
                                     upload_active ? upload_length : pp_tex_sram_burst_len;
    wire arb_port3_burst_col_step2 = upload_fill;
    wire [15:0] arb_port3_burst_wdata = upload_fill ? upload_data[15:0] :
                                        upload_data[{upload_word, 4'b0} +: 16];

    register_file u_register_file (
        .clk(clk),
        .rst_n(rst_n),
        .cmd_valid(cmd_accept && cmd_supported),
        .cmd_rw(cmd_rw),
        .cmd_addr(cmd_addr),
        .cmd_wdata(cmd_wdata),
        .cmd_rdata(rf_rdata),
        .tri_valid(tri_valid),
        .tri_x(tri_x),
        .tri_y(tri_y),
        .tri_z(tri_z),
        .tri_q(tri_q),
        .tri_color0(tri_color0),
        .tri_color1(tri_color1),
        .tri_st0(tri_st0),
        .tri_st1(tri_st1),
        .rect_valid(),
        .mode_gouraud(),
        .mode_z_test(mode_z_test),
        .mode_z_write(mode_z_write),
        .mode_color_write(mode_color_write),
        .mode_cull(),
        .mode_dither_en(mode_dither_en),
        .mode_dither_pattern(mode_dither_pattern),
        .mode_z_compare(mode_z_compare),
        .mode_stipple_en(mode_stipple_en),
        .mode_alpha_test(mode_alpha_test),
        .mode_alpha_ref(mode_alpha_ref),
        .z_range_min(z_range_min),
        .z_range_max(z_range_max),
        .stipple_pattern(stipple_pattern),
        .fb_color_base(fb_color_base),
        .fb_z_base(fb_z_base),
        .fb_width_log2(fb_width_log2),
        .fb_height_log2(fb_height_log2),
        .scissor_x(),
        .scissor_y(),
        .scissor_width(),
        .scissor_height(),
        .fb_config_trigger(fb_config_trigger),
        .mem_fill_trigger(mem_fill_trigger),
        .mem_fill_base(mem_fill_base),
        .mem_fill_value(mem_fill_value),
        .mem_fill_count(mem_fill_count),
        .fb_lut_addr(),
        .fb_display_addr(),
        .fb_display_width_log2(),
        .fb_line_double(),
        .color_grade_enable(),
        .cc_mode(cc_mode),
        .const_color(const_color),
        .tex0_cfg(tex0_cfg),
        .tex0_cache_inv(tex0_cache_inv),
        .tex0_palette_idx(),
        .palette0_load_trigger(palette0_load_trigger),
        .palette0_base_addr   (palette0_base_addr),
        .palette1_load_trigger(palette1_load_trigger),
        .palette1_base_addr   (palette1_base_addr),
        .mem_addr_out(),
        .mem_data_out(mem_data_out),
        .mem_data_wr(mem_data_wr),
        .mem_data_dword_addr(mem_data_dword_addr),
        .mem_data_rd(),
        .mem_data_in(64'h0),
        .ts_mem_wr(ts_mem_wr),
        .ts_mem_addr(ts_mem_addr),
        .ts_mem_data(ts_mem_data),
        .fb_cache_flush_trigger(rf_fb_cache_flush_trigger),
        .fb_cache_invalidate_trigger(rf_fb_cache_invalidate_trigger),
        .flush_done(ctcache_flush_done),
        .invalidate_done(ctcache_invalidate_done),
        .gpu_busy(busy),
        .vblank(1'b0),
        .vsync_edge(1'b0),
        .fifo_depth(8'b0)
    );

    sram_arbiter #(.ALLOW_BURST_PREEMPTION(1'b0)) u_sram_arbiter (
        .clk(clk),
        .rst_n(rst_n),
        .port0_req(1'b0),
        .port0_we(1'b0),
        .port0_addr(24'b0),
        .port0_wdata(32'b0),
        .port0_burst_len(8'b0),
        .port0_rdata(),
        .port0_burst_rdata(),
        .port0_burst_data_valid(),
        .port0_burst_wdata_req(),
        .port0_ack(),
        .port0_ready(),
        .port1_req(arb_port1_req),
        .port1_we(arb_port1_we),
        .port1_addr(arb_port1_addr),
        .port1_wdata(arb_port1_wdata),
        .port1_burst_len(arb_port1_burst_len),
        .port1_burst_col_step2(1'b1),
        .port1_burst_wdata(arb_port1_burst_wdata),
        .port1_rdata(),
        .port1_burst_rdata(arb_port1_burst_rdata),
        .port1_burst_data_valid(arb_port1_burst_data_valid),
        .port1_burst_wdata_req(arb_port1_burst_wdata_req),
        .port1_ack(),
        .port1_ready(arb_port1_ready),
        .port2_req(arb_port2_req),
        .port2_we(arb_port2_we),
        .port2_addr(arb_port2_addr),
        .port2_wdata(arb_port2_wdata),
        .port2_burst_len(arb_port2_burst_len),
        .port2_burst_col_step2(1'b1),
        .port2_burst_wdata(arb_port2_burst_wdata),
        .port2_rdata(),
        .port2_burst_rdata(arb_port2_burst_rdata),
        .port2_burst_data_valid(arb_port2_burst_data_valid),
        .port2_burst_wdata_req(arb_port2_burst_wdata_req),
        .port2_ack(),
        .port2_ready(arb_port2_ready),
        .port3_req(arb_port3_req),
        .port3_we(arb_port3_we),
        .port3_addr(arb_port3_addr),
        .port3_wdata(arb_port3_wdata),
        .port3_burst_len(arb_port3_burst_len),
        .port3_burst_col_step2(arb_port3_burst_col_step2),
        .port3_burst_wdata(arb_port3_burst_wdata),
        .port3_rdata(),
        .port3_burst_rdata(arb_port3_burst_rdata),
        .port3_burst_data_valid(arb_port3_burst_data_valid),
        .port3_burst_wdata_req(arb_port3_burst_wdata_req),
        .port3_ack(arb_port3_ack),
        .port3_ready(arb_port3_ready),
        .mem_req(arb_mem_req),
        .mem_we(mem_we),
        .mem_addr(mem_addr),
        .mem_wdata(mem_wdata),
        .mem_rdata(mem_rdata),
        .mem_ack(arb_mem_ack),
        .mem_ready(1'b1),
        .mem_burst_len(mem_burst_len),
        .mem_burst_col_step2(mem_burst_col_step2),
        .mem_burst_wdata(mem_burst_wdata),
        .mem_burst_cancel(mem_burst_cancel),
        .mem_burst_data_valid(mem_admitted && mem_burst_data_valid),
        .mem_burst_wdata_req(mem_admitted && mem_burst_wdata_req),
        .mem_burst_done(mem_burst_done),
        .mem_rdata_16(mem_rdata_16)
    );

    rasterizer u_rasterizer (
        .clk(clk),
        .rst_n(rst_n),
        .tri_valid(tri_valid),
        .tri_ready(rast_ready),
        .drained(rast_drained),
        .v0_x(tri_x[0]),
        .v0_y(tri_y[0]),
        .v0_z(tri_z[0]),
        .v0_color0(tri_color0[0]),
        .v0_color1(tri_color1[0]),
        .v0_st0(tri_st0[0]),
        .v0_st1(tri_st1[0]),
        .v0_q(tri_q[0]),
        .v1_x(tri_x[1]),
        .v1_y(tri_y[1]),
        .v1_z(tri_z[1]),
        .v1_color0(tri_color0[1]),
        .v1_color1(tri_color1[1]),
        .v1_st0(tri_st0[1]),
        .v1_st1(tri_st1[1]),
        .v1_q(tri_q[1]),
        .v2_x(tri_x[2]),
        .v2_y(tri_y[2]),
        .v2_z(tri_z[2]),
        .v2_color0(tri_color0[2]),
        .v2_color1(tri_color1[2]),
        .v2_st0(tri_st0[2]),
        .v2_st1(tri_st1[2]),
        .v2_q(tri_q[2]),
        .frag_valid(rast_frag_valid),
        .frag_ready(rast_frag_ready),
        .frag_x(rast_frag_x),
        .frag_y(rast_frag_y),
        .frag_z(rast_frag_z),
        .frag_color0(rast_frag_color0),
        .frag_color1(rast_frag_color1),
        .frag_uv0(rast_frag_uv0),
        .frag_lod(rast_frag_lod),
        .frag_tile_start(),
        .frag_tile_end(),
        .frag_hiz_uninit(),
        .z_test_en(ENABLE_HIZ_REJECT && mode_z_test),
        .fb_width_log2(fb_width_log2),
        .fb_height_log2(fb_height_log2),
        .hiz_wr_en(pp_hiz_wr_en),
        .hiz_wr_tile_index(pp_hiz_wr_tile_index),
        .hiz_wr_new_z(pp_hiz_wr_new_z),
        .hiz_auth_wr_en(zcache_hiz_fb_valid),
        .hiz_auth_wr_tile_index(zcache_hiz_fb_tile_idx),
        .hiz_auth_wr_min_z({zcache_hiz_fb_min_z_hi, 1'b0}),
        .hiz_clear_req(hiz_clear_req),
        .hiz_clear_busy(rast_hiz_clear_busy),
        .hiz_rejected_tiles()
    );

    pixel_pipeline u_pixel_pipeline (
        .clk(clk),
        .rst_n(rst_n),
        .frag_valid(rast_frag_valid),
        .frag_ready(rast_frag_ready),
        .frag_x(rast_frag_x),
        .frag_y(rast_frag_y),
        .frag_z(rast_frag_z),
        .frag_u0(rast_frag_uv0[31:16]),
        .frag_v0(rast_frag_uv0[15:0]),
        .frag_shade0(rast_frag_color0),
        .frag_shade1(rast_frag_color1),
        .frag_lod(rast_frag_lod),
        .reg_render_mode(render_mode_packed),
        .reg_z_range(z_range_packed),
        .reg_stipple(stipple_pattern),
        .reg_tex0_cfg(tex0_cfg),
        .reg_fb_config(fb_config_packed),
        .reg_fb_control(fb_control_packed),
        .reg_cc_mode(cc_mode),
        .palette0_load_trigger(palette0_load_trigger),
        .palette0_base_addr   (palette0_base_addr),
        .palette1_load_trigger(palette1_load_trigger),
        .palette1_base_addr   (palette1_base_addr),
        .cc_valid(pp_cc_valid),
        .cc_tex_color0(pp_cc_tex_color0),
        .cc_shade0(pp_cc_shade0),
        .cc_shade1(pp_cc_shade1),
        .cc_frag_x(pp_cc_frag_x),
        .cc_frag_y(pp_cc_frag_y),
        .cc_frag_z(pp_cc_frag_z),
        .cc_dst_color(pp_cc_dst_color),
        .cc_in_valid(cc_out_valid),
        .cc_in_ready(cc_in_ready),
        .cc_in_color(cc_out_color),
        .cc_in_frag_x(cc_out_frag_x),
        .cc_in_frag_y(cc_out_frag_y),
        .cc_in_frag_z(cc_out_frag_z),
        .zbuf_read_req(pp_zb_read_req),
        .zbuf_read_tile_idx(pp_zb_read_tile_idx),
        .zbuf_read_pixel_off(pp_zb_read_pixel_off),
        .zbuf_read_data(zcache_rd_data),
        .zbuf_read_valid(zcache_rd_valid),
        .zbuf_ready(zcache_ready),
        .zbuf_write_req(pp_zb_write_req),
        .zbuf_write_tile_idx(pp_zb_write_tile_idx),
        .zbuf_write_pixel_off(pp_zb_write_pixel_off),
        .zbuf_write_data(pp_zb_write_data),
        .color_wr_req(pp_color_wr_req),
        .color_wr_tile_idx(pp_color_wr_tile_idx),
        .color_wr_pixel_off(pp_color_wr_pixel_off),
        .color_wr_data(pp_color_wr_data),
        .color_rd_req(pp_color_rd_req),
        .color_rd_tile_idx(pp_color_rd_tile_idx),
        .color_rd_pixel_off(pp_color_rd_pixel_off),
        .color_rd_data(ctcache_rd_data),
        .color_rd_valid(ctcache_rd_valid),
        .color_wr_ready(ctcache_wr_ready),
        .color_cache_ready(ctcache_ready),
        .tex0_cache_inv(tex0_cache_inv),
        .tex_sram_req(pp_tex_sram_req),
        .tex_sram_we(),
        .tex_sram_addr(pp_tex_sram_addr),
        .tex_sram_wdata(),
        .tex_sram_burst_len(pp_tex_sram_burst_len),
        .tex_sram_burst_wdata(),
        .tex_sram_burst_rdata(arb_port3_burst_rdata),
        .tex_sram_burst_data_valid(arb_port3_burst_data_valid && !upload_active),
        .tex_sram_ack(arb_port3_ack && !upload_active),
        .tex_sram_ready(arb_port3_ready && !upload_active),
        .hiz_wr_en(pp_hiz_wr_en),
        .hiz_wr_tile_index(pp_hiz_wr_tile_index),
        .hiz_wr_new_z(pp_hiz_wr_new_z),
        .pipeline_empty(pp_pipeline_empty)
    );

    color_tile_cache #(
        .COLOR_LAZY_ZERO(COLOR_LAZY_ZERO)
    ) u_color_tile_cache (
        .clk(clk),
        .rst_n(rst_n),
        .rd_req(pp_color_rd_req),
        .rd_tile_idx(pp_color_rd_tile_idx),
        .rd_pixel_off(pp_color_rd_pixel_off),
        .rd_data(ctcache_rd_data),
        .rd_valid(ctcache_rd_valid),
        .wr_req(pp_color_wr_req),
        .wr_tile_idx(pp_color_wr_tile_idx),
        .wr_pixel_off(pp_color_wr_pixel_off),
        .wr_data(pp_color_wr_data),
        .wr_ready(ctcache_wr_ready),
        .cache_ready(ctcache_ready),
        .flush(rf_fb_cache_flush_trigger),
        .flush_done(ctcache_flush_done),
        .invalidate(rf_fb_cache_invalidate_trigger),
        .invalidate_done(ctcache_invalidate_done),
        .sdram_rd_req(ctcache_sdram_rd_req),
        .sdram_rd_addr(ctcache_sdram_rd_addr),
        .sdram_rd_data(arb_port1_burst_rdata),
        .sdram_rd_valid(arb_port1_burst_data_valid),
        .sdram_wr_req(ctcache_sdram_wr_req),
        .sdram_wr_addr(ctcache_sdram_wr_addr),
        .sdram_wr_data(ctcache_sdram_wr_data),
        .sdram_ready(arb_port1_ready),
        .sdram_burst_wdata_req(arb_port1_burst_wdata_req),
        .fb_color_base(fb_color_base),
        .fb_width_log2(fb_width_log2)
    );

    zbuf_tile_cache u_zbuf_tile_cache (
        .clk(clk),
        .rst_n(rst_n),
        .rd_req(pp_zb_read_req),
        .rd_tile_idx(pp_zb_read_tile_idx),
        .rd_pixel_off(pp_zb_read_pixel_off),
        .rd_data(zcache_rd_data),
        .rd_valid(zcache_rd_valid),
        .wr_req(pp_zb_write_req),
        .wr_tile_idx(pp_zb_write_tile_idx),
        .wr_pixel_off(pp_zb_write_pixel_off),
        .wr_data(pp_zb_write_data),
        .wr_ready(),
        .cache_ready(zcache_ready),
        .flush(rf_fb_cache_flush_trigger),
        .flush_done(zcache_flush_done),
        .sdram_rd_req(zcache_sdram_rd_req),
        .sdram_rd_addr(zcache_sdram_rd_addr),
        .sdram_rd_data(arb_port2_burst_rdata),
        .sdram_rd_valid(arb_port2_burst_data_valid),
        .sdram_wr_req(zcache_sdram_wr_req),
        .sdram_wr_addr(zcache_sdram_wr_addr),
        .sdram_wr_data(zcache_sdram_wr_data),
        .sdram_ready(arb_port2_ready),
        .sdram_burst_wdata_req(arb_port2_burst_wdata_req),
        .fb_z_base(fb_z_base),
        .fb_width_log2(fb_width_log2),
        .invalidate(fb_config_trigger),
        .uninit_clear_req(hiz_clear_req),
        .hiz_fb_valid(zcache_hiz_fb_valid),
        .hiz_fb_tile_idx(zcache_hiz_fb_tile_idx),
        .hiz_fb_min_z_hi(zcache_hiz_fb_min_z_hi)
    );

    color_combiner u_color_combiner (
        .clk(clk),
        .rst_n(rst_n),
        .tex_color0(pp_cc_tex_color0),
        .shade0(pp_cc_shade0),
        .shade1(pp_cc_shade1),
        .frag_x({6'b0, pp_cc_frag_x}),
        .frag_y({6'b0, pp_cc_frag_y}),
        .frag_z(pp_cc_frag_z),
        .frag_valid(pp_cc_valid),
        .cc_mode(cc_mode),
        .dst_color(pp_cc_dst_color),
        .const_color(const_color),
        .combined_color(cc_out_color),
        .out_frag_x(cc_out_frag_x),
        .out_frag_y(cc_out_frag_y),
        .out_frag_z(cc_out_frag_z),
        .out_frag_valid(cc_out_valid),
        .in_ready(),
        .out_ready(cc_in_ready)
    );
endmodule

`default_nettype wire
