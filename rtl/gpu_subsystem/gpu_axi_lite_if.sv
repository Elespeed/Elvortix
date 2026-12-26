`default_nettype none
module gpu_axi_lite_if (
    input wire clk,
    input wire rst_n,
    input wire s_axi_awvalid,
    input wire s_axi_wvalid,
    input wire s_axi_bready,
    input wire s_axi_arvalid,
    input wire s_axi_rready,
    input wire fifo_full,
    input wire init_done,
    input wire exec_busy,
    input wire present_pending,
    input wire front_page,
    input wire diag_busy,
    input wire cmd_retire_pulse,
    input wire draw_done_pulse,
    input wire flush_done_pulse,
    input wire clear_done_pulse,
    input wire present_done_pulse,
    input wire cmd_read_valid,
    input wire exec_err_pulse,
    input wire underflow_event_pulse,
    input wire [2:0] s_axi_awprot,
    input wire [2:0] s_axi_arprot,
    input wire [3:0] s_axi_wstrb,
    input wire [4:0] fifo_level,
    input wire [6:0] exec_err_code,
    input wire [31:0] s_axi_awaddr,
    input wire [31:0] s_axi_wdata,
    input wire [31:0] s_axi_araddr,
    input wire [31:0] cmd_retire_seq,
    input wire [31:0] draw_done_seq,
    input wire [31:0] flush_done_seq,
    input wire [31:0] clear_done_seq,
    input wire [31:0] present_done_seq,
    input wire [31:0] cmd_read_seq,
    input wire [31:0] exec_err_seq,
    input wire [31:0] diag_underflow_cnt,
    input wire [31:0] diag_max_scan_lat,
    input wire [31:0] diag_fifo_min_level,
    input wire [63:0] cmd_read_data,
    output logic s_axi_awready,
    output logic s_axi_wready,
    output logic s_axi_bvalid,
    output logic s_axi_arready,
    output logic s_axi_rvalid,
    output logic fifo_push,
    output logic diag_snap_req,
    output logic irq,
    output logic [1:0] s_axi_bresp,
    output logic [1:0] s_axi_rresp,
    output logic [31:0] s_axi_rdata,
    output logic [107:0] fifo_push_data
);
    localparam logic [31:0] REG_VERSION = 32'h00;
    localparam logic [31:0] REG_CAPS = 32'h04;
    localparam logic [31:0] REG_STATUS = 32'h08;
    localparam logic [31:0] REG_ERROR_STATUS = 32'h0c;
    localparam logic [31:0] REG_CMD_DATA_LO = 32'h10;
    localparam logic [31:0] REG_CMD_DATA_HI = 32'h14;
    localparam logic [31:0] REG_CMD_COMMIT = 32'h18;
    localparam logic [31:0] REG_ACCEPT_SEQ = 32'h1c;
    localparam logic [31:0] REG_CMD_SEQ = 32'h20;
    localparam logic [31:0] REG_DRAW_SEQ = 32'h24;
    localparam logic [31:0] REG_FLUSH_SEQ = 32'h28;
    localparam logic [31:0] REG_CLEAR_SEQ = 32'h2c;
    localparam logic [31:0] REG_FRAME_SEQ = 32'h30;
    localparam logic [31:0] REG_PRESENT_SEQ = 32'h34;
    localparam logic [31:0] REG_CMD_READ_LO = 32'h38;
    localparam logic [31:0] REG_CMD_READ_HI = 32'h3c;
    localparam logic [31:0] REG_CMD_READ_SEQ = 32'h40;
    localparam logic [31:0] REG_IRQ_STATUS = 32'h44;
    localparam logic [31:0] REG_IRQ_ENABLE = 32'h48;
    localparam logic [31:0] REG_UNDERFLOW_CNT = 32'h4c;
    localparam logic [31:0] REG_MAX_SCAN_LATENCY = 32'h50;
    localparam logic [31:0] REG_FIFO_MIN_LEVEL = 32'h54;
    localparam logic [31:0] REG_DIAG_SNAPSHOT = 32'h58;
    localparam logic [31:0] REG_EXEC_ERR_SEQ = 32'h5c;
    localparam logic [31:0] REG_EXEC_ERR_CODE = 32'h60;

    localparam logic [6:0] BAD_MMIO = 7'h01, FIFO_FULL = 7'h02,
                           BAD_CMD = 7'h04, BAD_Z_MODE = 7'h08, NOT_READY = 7'h40;
    logic aw_pending, w_pending, write_fire, read_fire, busy;
    logic [31:0] aw_buffer, w_buffer, wr_addr, wr_data;
    logic [3:0] strb_buffer, wr_strb;
    logic [31:0] data_lo, data_hi, byte_mask, rd_data;
    logic [3:0] valid_lo, valid_hi;
    logic [31:0] accept_seq, retired, drawn, flushed, cleared, frame, presented;
    logic [63:0] read_result;
    logic [31:0] read_seq, err_seq;
    logic [6:0] errors, irq_status, irq_enable, err_code;
    logic [6:0] wr_error, error_events, irq_events, error_clear, irq_clear;
    logic rd_error;
    logic [3:0] op;
    logic raw_rw;
    logic [6:0] index;
    logic bad_cmd, bad_z;
    logic [3:0] tex_w, tex_h;
    logic [4:0] tex_shift;
    logic [24:0] tex_start, tex_end;
    logic unused_prot;

    assign unused_prot = ^{s_axi_awprot, s_axi_arprot};
    assign busy = !init_done || exec_busy || (fifo_level != 0);
    assign irq = |(irq_status & irq_enable);

    // 空缓冲可直接使用当前握手载荷，响应阻塞时独立暂存地址和数据。
    // ARREADY 严格由寄存状态驱动，避免 s_axi_rready -> s_axi_arready 组合路径（AMBA AXI §A3.1.1）。
    assign s_axi_awready = !aw_pending;
    assign s_axi_wready = !w_pending;
    assign s_axi_arready = !s_axi_rvalid;
    assign write_fire = (!s_axi_bvalid || s_axi_bready) &&
                        (aw_pending || s_axi_awvalid) && (w_pending || s_axi_wvalid);
    assign read_fire = s_axi_arready && s_axi_arvalid;
    assign wr_addr = aw_pending ? aw_buffer : s_axi_awaddr;
    assign wr_data = w_pending ? w_buffer : s_axi_wdata;
    assign wr_strb = w_pending ? strb_buffer : s_axi_wstrb;
    assign byte_mask = {{8{wr_strb[3]}}, {8{wr_strb[2]}},
                        {8{wr_strb[1]}}, {8{wr_strb[0]}}};
    assign {op, raw_rw, index} = wr_data[11:0];
    assign fifo_push = rst_n && write_fire && wr_addr == REG_CMD_COMMIT && wr_error == 0;
    // 命令记录从高位到低位依次为 OP、读写位、索引、数据、序号。
    assign fifo_push_data = {op, raw_rw, index, data_hi, data_lo, accept_seq + 32'd1};
    assign diag_snap_req = rst_n && write_fire && wr_addr == REG_DIAG_SNAPSHOT &&
                           wr_error == 0 && wr_data[0];

    // 纹理窗口统一按半字槽检查，保留尾地址进位。
    assign tex_w = data_lo[11:8];
    assign tex_h = data_lo[15:12];
    assign tex_shift = 5'(tex_w > 3 ? tex_w - 4'd3 : 4'd0) +
                       5'(tex_h > 3 ? tex_h - 4'd3 : 4'd0);
    assign tex_start = {1'b0, data_hi[15:0], 8'b0};
    assign tex_end = tex_start + (25'd8 << tex_shift);

    always_comb begin
        bad_cmd = 1'b0;
        bad_z = 1'b0;
        case (op)
            4'd0: begin
                if (raw_rw) begin
                    case (index)
                        7'h00, 7'h01, 7'h10, 7'h18, 7'h19, 7'h30,
                        7'h31, 7'h32, 7'h40, 7'h70, 7'h7f: ;
                        default: bad_cmd = 1'b1;
                    endcase
                end else begin
                    bad_cmd = {valid_hi, valid_lo} != 8'hff;
                    case (index)
                        7'h00, 7'h01, 7'h18, 7'h19, 7'h31, 7'h32, 7'h70, 7'h71: ;
                        7'h06, 7'h07, 7'h08:
                            bad_cmd |= data_lo[15:0] >= 16'd8192 || data_lo[31:16] >= 16'd4096;
                        7'h10:
                            bad_cmd |= data_lo[0] && (tex_w == 0 || tex_w > 9 ||
                                tex_h == 0 || tex_h > 9 || tex_start < 25'h0c0000 ||
                                tex_end > 25'h0c8000);
                        7'h12: bad_cmd |= {data_hi, data_lo} != 64'h0001_0c80;
                        7'h13: bad_cmd |= {data_hi, data_lo} != 64'h0001_0c88;
                        7'h30: begin
                            case (data_lo[15:13])
                                3'b010, 3'b011, 3'b100, 3'b111: ;
                                default: bad_z = data_lo[2];
                            endcase
                        end
                        default: bad_cmd = 1'b1;
                    endcase
                end
            end
            4'd1, 4'd2: bad_cmd = wr_data[7:0] != 0;
            4'd3: bad_cmd = (wr_data[7:0] != 0) || ({valid_hi, valid_lo} != 8'hff) ||
                            (data_hi != 0) || (data_lo[15:2] != 0) || (data_lo[1:0] == 0);
            default: bad_cmd = 1'b1;
        endcase
    end

    always_comb begin
        wr_error = '0;
        case (wr_addr)
            REG_ERROR_STATUS, REG_CMD_DATA_LO, REG_CMD_DATA_HI, REG_IRQ_STATUS, REG_IRQ_ENABLE: ;
            REG_DIAG_SNAPSHOT:
                if (wr_strb != 4'hf || wr_data[31:1] != 0 || (wr_data[0] && diag_busy))
                    wr_error = BAD_MMIO;
            REG_CMD_COMMIT:
                if (wr_strb != 4'hf || wr_data[31:12] != 0) wr_error = BAD_MMIO;
                else if (!init_done) wr_error = NOT_READY;
                else if (bad_cmd) wr_error = BAD_CMD;
                else if (bad_z) wr_error = BAD_Z_MODE;
                else if (fifo_full) wr_error = FIFO_FULL;
            default: wr_error = BAD_MMIO;
        endcase
    end

    always_comb begin
        rd_data = '0;
        rd_error = 1'b0;
        case (s_axi_araddr)
            REG_VERSION: rd_data = 32'h00010000;
            REG_CAPS: rd_data = 32'h00003f10;
            REG_STATUS: rd_data = {19'b0, fifo_level, 1'b0, diag_busy, front_page, present_pending, fifo_full, !busy, busy, init_done};
            REG_ERROR_STATUS: rd_data = {25'b0, errors};
            REG_CMD_DATA_LO: rd_data = data_lo;
            REG_CMD_DATA_HI: rd_data = data_hi;
            REG_ACCEPT_SEQ: rd_data = accept_seq;
            REG_CMD_SEQ: rd_data = retired;
            REG_DRAW_SEQ: rd_data = drawn;
            REG_FLUSH_SEQ: rd_data = flushed;
            REG_CLEAR_SEQ: rd_data = cleared;
            REG_FRAME_SEQ: rd_data = frame;
            REG_PRESENT_SEQ: rd_data = presented;
            REG_CMD_READ_LO: rd_data = read_result[31:0];
            REG_CMD_READ_HI: rd_data = read_result[63:32];
            REG_CMD_READ_SEQ: rd_data = read_seq;
            REG_IRQ_STATUS: rd_data = {25'b0, irq_status};
            REG_IRQ_ENABLE: rd_data = {25'b0, irq_enable};
            REG_UNDERFLOW_CNT: rd_data = diag_underflow_cnt;
            REG_MAX_SCAN_LATENCY: rd_data = diag_max_scan_lat;
            REG_FIFO_MIN_LEVEL: rd_data = diag_fifo_min_level;
            REG_EXEC_ERR_SEQ: rd_data = err_seq;
            REG_EXEC_ERR_CODE: rd_data = {25'b0, err_code};
            default: rd_error = 1'b1;
        endcase
    end

    assign error_events = (write_fire ? wr_error : 7'b0) |
                          (read_fire && rd_error ? BAD_MMIO : 7'b0) |
                          (exec_err_pulse ? exec_err_code : 7'b0);
    assign irq_events = {cmd_retire_pulse, underflow_event_pulse,
                         (|error_events) || exec_err_pulse, clear_done_pulse,
                         present_done_pulse, flush_done_pulse, draw_done_pulse};
    assign error_clear = write_fire && wr_addr == REG_ERROR_STATUS && wr_strb[0] ?
                         wr_data[6:0] : 7'b0;
    assign irq_clear = write_fire && wr_addr == REG_IRQ_STATUS && wr_strb[0] ?
                       wr_data[6:0] : 7'b0;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            aw_pending <= 0;
            w_pending <= 0;
            aw_buffer <= '0;
            w_buffer <= '0;
            strb_buffer <= '0;
            s_axi_bvalid <= 0;
            s_axi_rvalid <= 0;
            s_axi_bresp <= '0;
            s_axi_rresp <= '0;
            s_axi_rdata <= '0;
            data_lo <= '0;
            data_hi <= '0;
            valid_lo <= '0;
            valid_hi <= '0;
            accept_seq <= '0;
            retired <= '0;
            drawn <= '0;
            flushed <= '0;
            cleared <= '0;
            frame <= '0;
            presented <= '0;
            read_result <= '0;
            read_seq <= '0;
            err_seq <= '0;
            err_code <= '0;
            errors <= '0;
            irq_status <= '0;
            irq_enable <= '0;
        end else begin
            if (s_axi_awready && s_axi_awvalid) begin
                aw_buffer <= s_axi_awaddr;
                aw_pending <= 1;
            end
            if (s_axi_wready && s_axi_wvalid) begin
                w_buffer <= s_axi_wdata;
                strb_buffer <= s_axi_wstrb;
                w_pending <= 1;
            end

            if (s_axi_bready) s_axi_bvalid <= 0;
            if (write_fire) begin
                aw_pending <= 0;
                w_pending <= 0;
                s_axi_bvalid <= 1;
                s_axi_bresp <= wr_error == 0 ? 2'b00 : 2'b10;
                case (wr_addr)
                    REG_CMD_DATA_LO: begin
                        data_lo <= (data_lo & ~byte_mask) | (wr_data & byte_mask);
                        valid_lo <= valid_lo | wr_strb;
                    end
                    REG_CMD_DATA_HI: begin
                        data_hi <= (data_hi & ~byte_mask) | (wr_data & byte_mask);
                        valid_hi <= valid_hi | wr_strb;
                    end
                    REG_IRQ_ENABLE: if (wr_strb[0]) irq_enable <= wr_data[6:0];
                    default: ;
                endcase
            end
            if (fifo_push) begin
                accept_seq <= accept_seq + 1'b1;
                valid_lo <= '0;
                valid_hi <= '0;
            end

            if (s_axi_rready) s_axi_rvalid <= 0;
            if (read_fire) begin
                s_axi_rvalid <= 1;
                s_axi_rresp <= rd_error ? 2'b10 : 2'b00;
                s_axi_rdata <= rd_data;
            end

            // 清除旧事件后合并同一边沿产生的新事件。
            errors <= (errors & ~error_clear) | error_events;
            irq_status <= (irq_status & ~irq_clear) | irq_events;
            if (cmd_retire_pulse) retired <= cmd_retire_seq;
            if (draw_done_pulse) drawn <= draw_done_seq;
            if (flush_done_pulse) flushed <= flush_done_seq;
            if (clear_done_pulse) cleared <= clear_done_seq;
            if (present_done_pulse) begin
                presented <= present_done_seq;
                frame <= frame + 1'b1;
            end
            if (cmd_read_valid) begin
                read_result <= cmd_read_data;
                read_seq <= cmd_read_seq;
            end
            if (exec_err_pulse) begin
                err_seq <= exec_err_seq;
                err_code <= exec_err_code;
            end
        end
    end
endmodule
`default_nettype wire
