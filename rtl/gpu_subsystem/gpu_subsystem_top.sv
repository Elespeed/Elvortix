`default_nettype none

module gpu_subsystem_top (
    input  wire        core_clk, pixel_clk, rst_n,
    input  wire [31:0] s_axi_awaddr,
    input  wire [2:0]  s_axi_awprot,
    input  wire        s_axi_awvalid,
    output wire        s_axi_awready,
    input  wire [31:0] s_axi_wdata,
    input  wire [3:0]  s_axi_wstrb,
    input  wire        s_axi_wvalid,
    output wire        s_axi_wready,
    output wire [1:0]  s_axi_bresp,
    output wire        s_axi_bvalid,
    input  wire        s_axi_bready,
    input  wire [31:0] s_axi_araddr,
    input  wire [2:0]  s_axi_arprot,
    input  wire        s_axi_arvalid,
    output wire        s_axi_arready,
    output wire [31:0] s_axi_rdata,
    output wire [1:0]  s_axi_rresp,
    output wire        s_axi_rvalid,
    input  wire        s_axi_rready,
    output wire        irq,
    output wire [2:0]  video_red, video_green,
    output wire [1:0]  video_blue,
    output wire        video_hsync, video_vsync, video_de, video_clk,
    // 不需要注入欠载时，外部将此输入接低。
    input  wire        debug_stall_prod
);
    localparam logic [6:0] FB_CONFIG = 7'h40, FB_CACHE_CTRL = 7'h45;
    localparam logic [6:0] MEM_ADDR = 7'h70, MEM_DATA = 7'h71;
    localparam logic [63:0] FIXED_FB_CONFIG = 64'h0000_0089_0400_0000;
    localparam logic [3:0] OP_RAW = 4'd0, OP_FLUSH = 4'd1,
                           OP_PRESENT = 4'd2, OP_CLEAR = 4'd3;
    localparam logic [6:0] BAD_CMD = 7'h04, CORE_ERROR = 7'h10, VRAM_FAULT = 7'h20;

    // 统一异步断言，各域独立同步释放。执行器在核心域确认像素域也已释放。
    (* ASYNC_REG = "TRUE" *) logic core_reset_meta, core_rst_n;
    (* ASYNC_REG = "TRUE" *) logic pixel_reset_meta, pixel_rst_n;
    (* ASYNC_REG = "TRUE" *) logic [1:0] pixel_up_sync;
    logic pixel_up;

    always_ff @(posedge core_clk or negedge rst_n) begin
        if (!rst_n) {core_rst_n, core_reset_meta} <= '0;
        else {core_rst_n, core_reset_meta} <= {core_reset_meta, 1'b1};
    end

    always_ff @(posedge pixel_clk or negedge rst_n) begin
        if (!rst_n) {pixel_rst_n, pixel_reset_meta} <= '0;
        else {pixel_rst_n, pixel_reset_meta} <= {pixel_reset_meta, 1'b1};
    end

    always_ff @(posedge pixel_clk or negedge pixel_rst_n) begin
        if (!pixel_rst_n) pixel_up <= 1'b0;
        else pixel_up <= 1'b1;
    end

    always_ff @(posedge core_clk or negedge core_rst_n) begin
        if (!core_rst_n) pixel_up_sync <= '0;
        else pixel_up_sync <= {pixel_up_sync[0], pixel_up};
    end

    typedef enum logic [3:0] {
        INIT_START, INIT_WAIT, DISPATCH, RAW_SEND, RAW_WAIT,
        FLUSH_SEND, FLUSH_WAIT, INVALIDATE_SEND, INVALIDATE_WAIT,
        CLEAR_START, CLEAR_WAIT, PRESENT_WAIT
    } state_t;
    state_t state, next_state;

    logic fifo_push, fifo_pop, fifo_full, fifo_empty;
    logic [4:0] fifo_level;
    logic [107:0] fifo_push_data, fifo_pop_data;
    logic [3:0] active_op;
    logic active_rw;
    logic [6:0] active_addr;
    logic [63:0] active_data;
    logic [31:0] active_seq;

    logic init_done, init_mode, exec_busy;
    logic cmd_retire_pulse, draw_done_pulse, flush_done_pulse, clear_done_pulse;
    logic present_done_pulse, cmd_read_valid, exec_err_pulse;
    logic [6:0] exec_err_code, active_error, observed_error;

    logic cmd_valid, cmd_ready, cmd_rw, cmd_rvalid, cmd_error;
    logic [6:0] cmd_addr;
    logic [63:0] cmd_wdata, cmd_rdata;
    logic core_busy, core_idle, draw_done, flush_done;
    logic result_seen, result_pulse, retire;
    logic draw_command, drained;
    logic [63:0] upload_addr;
    logic upload_addr_valid;

    logic mem_req, mem_we, mem_ready, mem_ack;
    logic [23:0] mem_addr, backend_addr;
    logic [31:0] mem_wdata, mem_rdata;
    logic [7:0] mem_burst_len;
    logic mem_burst_col_step2, mem_burst_cancel, backend_reject;
    logic mem_burst_data_valid, mem_burst_wdata_req, mem_burst_done;
    logic [15:0] mem_burst_wdata, mem_rdata_16;
    logic vram_fault_pulse;

    logic clear_start, clear_busy, clear_done;
    logic scan_rd_en, scan_rd_page, scan_rd_valid;
    logic [15:0] scan_rd_addr;
    logic [31:0] scan_rd_data;
    logic front_page_core, back_page, present_pending, present_target_page, present_ack;
    logic underflow_event_core, diag_snap_req, diag_busy;
    logic [31:0] diag_underflow_cnt, diag_max_scan_lat, diag_fifo_min_level;

    assign back_page = !front_page_core;
    assign drained = core_idle && mem_ready && !mem_req;
    assign init_mode = !init_done;
    assign exec_busy = state != DISPATCH || core_busy || !mem_ready || mem_req;
    assign fifo_pop = state == DISPATCH && !fifo_empty && drained;
    assign present_pending = state == PRESENT_WAIT;

    // 只重定位核心颜色窗口。原始页 1 地址保留，并走后端的整笔拒绝路径。
    assign backend_addr = mem_req && mem_burst_col_step2 && mem_addr < 24'h040000
                        ? mem_addr + {5'b0, back_page, 18'b0} : mem_addr;
    assign backend_reject = mem_burst_cancel ||
                            (mem_req && mem_addr >= 24'h040000 && mem_addr < 24'h080000);

    // 以双字为单位比较完整地址，确保四个槽落在同一子区且高位不会回卷。
    function automatic logic upload_word_valid(input logic [63:0] address);
        return (address >= 64'h30000 && address < 64'h32000) ||
               (address >= 64'h32000 && address < 64'h32200) ||
               (address >= 64'h32200 && address < 64'h32400);
    endfunction

    assign draw_command = !active_rw && (active_addr == 7'h07 || active_addr == 7'h08);
    assign result_pulse = ((state == INIT_WAIT || state == CLEAR_WAIT) && clear_done) ||
                          (state == RAW_WAIT && draw_command && draw_done) ||
                          (state == FLUSH_WAIT && flush_done);

    // 保留首个错误。同拍完成也必须检查此拍的错误输入。
    always_comb begin
        observed_error = active_error;
        if (active_error == 0) begin
            if (cmd_error) observed_error = CORE_ERROR;
            else if (vram_fault_pulse) observed_error = VRAM_FAULT;
        end
    end

    // 命令握手后进入独立等待态，保证观察核心在接受边沿后发出的脉冲。
    always_comb begin
        next_state = state;
        cmd_valid = 1'b0;
        cmd_rw = 1'b0;
        cmd_addr = 7'b0;
        cmd_wdata = 64'b0;
        clear_start = 1'b0;
        retire = 1'b0;
        exec_err_code = observed_error;

        case (state)
            INIT_START: begin
                cmd_valid = pixel_up_sync[1] && !clear_busy;
                cmd_addr = FB_CONFIG;
                cmd_wdata = FIXED_FB_CONFIG;
                if (cmd_valid && cmd_ready) begin
                    clear_start = 1'b1;
                    next_state = INIT_WAIT;
                end
            end
            INIT_WAIT: if ((result_seen || clear_done) && drained)
                next_state = DISPATCH;
            DISPATCH: if (fifo_pop)
                next_state = fifo_pop_data[107:104] == OP_RAW ? RAW_SEND : FLUSH_SEND;
            RAW_SEND: begin
                if (!active_rw &&
                    ((active_addr == MEM_ADDR && !upload_word_valid(active_data)) ||
                     (active_addr == MEM_DATA &&
                      (!upload_addr_valid || !upload_word_valid(upload_addr))))) begin
                    retire = 1'b1;
                    exec_err_code = BAD_CMD;
                end else begin
                    cmd_valid = 1'b1;
                    cmd_rw = active_rw;
                    cmd_addr = active_addr;
                    cmd_wdata = active_data;
                    if (cmd_ready) next_state = RAW_WAIT;
                end
            end
            RAW_WAIT: begin
                if (observed_error != 0) retire = drained;
                else if (active_rw) retire = cmd_rvalid;
                else retire = drained && (!draw_command || result_seen || draw_done);
            end
            FLUSH_SEND: begin
                cmd_valid = 1'b1;
                cmd_addr = FB_CACHE_CTRL;
                cmd_wdata = 64'd1;
                if (cmd_ready) next_state = FLUSH_WAIT;
            end
            FLUSH_WAIT: if (drained && (observed_error != 0 || result_seen || flush_done)) begin
                if (observed_error != 0 || active_op == OP_FLUSH) retire = 1'b1;
                else if (active_op == OP_CLEAR && !active_data[0]) next_state = CLEAR_START;
                else next_state = INVALIDATE_SEND;
            end
            INVALIDATE_SEND: begin
                cmd_valid = 1'b1;
                cmd_addr = FB_CACHE_CTRL;
                cmd_wdata = 64'd2;
                if (cmd_ready) next_state = INVALIDATE_WAIT;
            end
            INVALIDATE_WAIT: if (drained) begin
                if (observed_error != 0) retire = 1'b1;
                else if (active_op == OP_PRESENT) next_state = PRESENT_WAIT;
                else next_state = CLEAR_START;
            end
            CLEAR_START: begin
                // 进入此态前已确认后端空闲。clear_start 本身会拉低 mem_ready。
                cmd_valid = active_data[1];
                cmd_addr = FB_CONFIG;
                cmd_wdata = FIXED_FB_CONFIG;
                if (!cmd_valid || cmd_ready) begin
                    clear_start = 1'b1;
                    next_state = CLEAR_WAIT;
                end
            end
            CLEAR_WAIT: if ((result_seen || clear_done) && drained) retire = 1'b1;
            PRESENT_WAIT: if (present_ack) retire = 1'b1;
            default: next_state = INIT_START;
        endcase
        if (retire) next_state = DISPATCH;
    end

    assign cmd_retire_pulse = retire;
    assign exec_err_pulse = retire && exec_err_code != 0;
    assign cmd_read_valid = retire && !exec_err_pulse && state == RAW_WAIT && active_rw;
    assign draw_done_pulse = retire && !exec_err_pulse && state == RAW_WAIT && draw_command;
    assign flush_done_pulse = retire && !exec_err_pulse && state == FLUSH_WAIT && active_op == OP_FLUSH;
    assign clear_done_pulse = retire && !exec_err_pulse && state == CLEAR_WAIT;
    assign present_done_pulse = retire && !exec_err_pulse && state == PRESENT_WAIT;

    always_ff @(posedge core_clk or negedge core_rst_n) begin
        if (!core_rst_n) begin
            state <= INIT_START;
            {active_op, active_rw, active_addr, active_data, active_seq} <= '0;
            init_done <= 1'b0;
            active_error <= '0;
            result_seen <= 1'b0;
            present_target_page <= 1'b0;
            upload_addr <= '0;
            upload_addr_valid <= 1'b0;
        end else begin
            state <= next_state;
            if (fifo_pop)
                {active_op, active_rw, active_addr, active_data, active_seq} <= fifo_pop_data;
            if (state == INIT_WAIT && next_state == DISPATCH) init_done <= 1'b1;

            if (state == DISPATCH) active_error <= '0;
            else active_error <= observed_error;

            if (next_state != state) result_seen <= 1'b0;
            else if (result_pulse) result_seen <= 1'b1;

            if (state == INVALIDATE_WAIT && next_state == PRESENT_WAIT)
                present_target_page <= back_page;

            if (retire && state == RAW_WAIT && !active_rw) begin
                if (active_addr == MEM_ADDR && !exec_err_pulse) begin
                    upload_addr <= active_data;
                    upload_addr_valid <= 1'b1;
                end else if (active_addr == MEM_DATA) begin
                    if (!exec_err_pulse) upload_addr <= upload_addr + 64'd1;
                    // 核心接受上传后会推进内部指针，失败时要求先重新写地址。
                    else upload_addr_valid <= 1'b0;
                end
            end
        end
    end

    gpu_axi_lite_if u_axi_if (
        .clk(core_clk),
        .rst_n(core_rst_n),
        .s_axi_awvalid(s_axi_awvalid),
        .s_axi_wvalid(s_axi_wvalid),
        .s_axi_bready(s_axi_bready),
        .s_axi_arvalid(s_axi_arvalid),
        .s_axi_rready(s_axi_rready),
        .fifo_full(fifo_full),
        .init_done(init_done),
        .exec_busy(exec_busy),
        .present_pending(present_pending),
        .front_page(front_page_core),
        .diag_busy(diag_busy),
        .cmd_retire_pulse(cmd_retire_pulse),
        .draw_done_pulse(draw_done_pulse),
        .flush_done_pulse(flush_done_pulse),
        .clear_done_pulse(clear_done_pulse),
        .present_done_pulse(present_done_pulse),
        .cmd_read_valid(cmd_read_valid),
        .exec_err_pulse(exec_err_pulse),
        .underflow_event_pulse(underflow_event_core),
        .s_axi_awprot(s_axi_awprot),
        .s_axi_arprot(s_axi_arprot),
        .s_axi_wstrb(s_axi_wstrb),
        .fifo_level(fifo_level),
        .exec_err_code(exec_err_code),
        .s_axi_awaddr(s_axi_awaddr),
        .s_axi_wdata(s_axi_wdata),
        .s_axi_araddr(s_axi_araddr),
        .cmd_retire_seq(active_seq),
        .draw_done_seq(active_seq),
        .flush_done_seq(active_seq),
        .clear_done_seq(active_seq),
        .present_done_seq(active_seq),
        .cmd_read_seq(active_seq),
        .exec_err_seq(active_seq),
        .diag_underflow_cnt(diag_underflow_cnt),
        .diag_max_scan_lat(diag_max_scan_lat),
        .diag_fifo_min_level(diag_fifo_min_level),
        .cmd_read_data(cmd_rdata),
        .s_axi_awready(s_axi_awready),
        .s_axi_wready(s_axi_wready),
        .s_axi_bvalid(s_axi_bvalid),
        .s_axi_arready(s_axi_arready),
        .s_axi_rvalid(s_axi_rvalid),
        .fifo_push(fifo_push),
        .diag_snap_req(diag_snap_req),
        .irq(irq),
        .s_axi_bresp(s_axi_bresp),
        .s_axi_rresp(s_axi_rresp),
        .s_axi_rdata(s_axi_rdata),
        .fifo_push_data(fifo_push_data)
    );

    gpu_cmd_fifo u_cmd_fifo (
        .clk(core_clk),
        .rst_n(core_rst_n),
        .push(fifo_push),
        .push_data(fifo_push_data),
        .pop(fifo_pop),
        .pop_data(fifo_pop_data),
        .full(fifo_full),
        .empty(fifo_empty),
        .level(fifo_level)
    );

    pico_gs_core_top #(.ENABLE_HIZ_REJECT(1'b0), .COLOR_LAZY_ZERO(1'b0)) u_core (
        .clk(core_clk),
        .rst_n(core_rst_n),
        .cmd_valid(cmd_valid),
        .cmd_ready(cmd_ready),
        .cmd_rw(cmd_rw),
        .cmd_addr(cmd_addr),
        .cmd_wdata(cmd_wdata),
        .cmd_rvalid(cmd_rvalid),
        .cmd_rdata(cmd_rdata),
        .cmd_error(cmd_error),
        .busy(core_busy),
        .idle(core_idle),
        .draw_done(draw_done),
        .flush_done(flush_done),
        .mem_req(mem_req),
        .mem_we(mem_we),
        .mem_addr(mem_addr),
        .mem_wdata(mem_wdata),
        .mem_rdata(mem_rdata),
        .mem_ready(mem_ready),
        .mem_ack(mem_ack),
        .mem_burst_len(mem_burst_len),
        .mem_burst_col_step2(mem_burst_col_step2),
        .mem_burst_cancel(mem_burst_cancel),
        .mem_burst_wdata(mem_burst_wdata),
        .mem_rdata_16(mem_rdata_16),
        .mem_burst_data_valid(mem_burst_data_valid),
        .mem_burst_wdata_req(mem_burst_wdata_req),
        .mem_burst_done(mem_burst_done)
    );

    gpu_vram_bram_backend u_vram (
        .core_clk(core_clk),
        .core_rst_n(core_rst_n),
        .front_page(front_page_core),
        .init_mode(init_mode),
        .mem_req(mem_req),
        .mem_we(mem_we),
        .mem_addr(backend_addr),
        .mem_wdata(mem_wdata),
        .mem_rdata(mem_rdata),
        .mem_ready(mem_ready),
        .mem_ack(mem_ack),
        .mem_burst_len(mem_burst_len),
        .mem_burst_col_step2(mem_burst_col_step2),
        .mem_burst_cancel(backend_reject),
        .mem_burst_wdata(mem_burst_wdata),
        .mem_rdata_16(mem_rdata_16),
        .mem_burst_data_valid(mem_burst_data_valid),
        .mem_burst_wdata_req(mem_burst_wdata_req),
        .mem_burst_done(mem_burst_done),
        .vram_fault_pulse(vram_fault_pulse),
        .clear_start(clear_start),
        .clear_color_en(init_mode || active_data[0]),
        .clear_color_both_pages(init_mode),
        .clear_target_page(back_page),
        .clear_color_val(init_mode ? 16'h0000 : active_data[31:16]),
        .clear_z_en(init_mode || active_data[1]),
        .clear_busy(clear_busy),
        .clear_done(clear_done),
        .scan_rd_en(scan_rd_en),
        .scan_rd_page(scan_rd_page),
        .scan_rd_addr(scan_rd_addr),
        .scan_rd_data(scan_rd_data),
        .scan_rd_valid(scan_rd_valid)
    );

    gpu_scanout_top u_scanout (
        .core_clk(core_clk),
        .core_rst_n(core_rst_n),
        .pixel_clk(pixel_clk),
        .pixel_rst_n(pixel_rst_n),
        .init_done(init_done),
        .present_req(present_pending),
        .present_target_page(present_target_page),
        .present_ack(present_ack),
        .front_page_core(front_page_core),
        .underflow_event_core(underflow_event_core),
        .diag_snap_req(diag_snap_req),
        .diag_busy(diag_busy),
        .diag_underflow_cnt(diag_underflow_cnt),
        .diag_max_scan_lat(diag_max_scan_lat),
        .diag_fifo_min_level(diag_fifo_min_level),
        .debug_stall_prod(debug_stall_prod),
        .scan_rd_en(scan_rd_en),
        .scan_rd_page(scan_rd_page),
        .scan_rd_addr(scan_rd_addr),
        .scan_rd_data(scan_rd_data),
        .scan_rd_valid(scan_rd_valid),
        .video_red(video_red),
        .video_green(video_green),
        .video_blue(video_blue),
        .video_hsync(video_hsync),
        .video_vsync(video_vsync),
        .video_de(video_de),
        .video_clk(video_clk)
    );

endmodule

`default_nettype wire
