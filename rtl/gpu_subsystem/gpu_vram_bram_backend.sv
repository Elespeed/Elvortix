`default_nettype none

module gpu_vram_bram_backend (
    input  wire         core_clk, core_rst_n,
    input  wire         front_page, init_mode,
    input  wire         mem_req, mem_we,
    input  wire  [23:0] mem_addr,
    input  wire  [31:0] mem_wdata,
    output logic [31:0] mem_rdata,
    output logic        mem_ready, mem_ack,
    input  wire  [7:0]  mem_burst_len,
    input  wire         mem_burst_col_step2, mem_burst_cancel,
    input  wire  [15:0] mem_burst_wdata,
    output logic [15:0] mem_rdata_16,
    output logic        mem_burst_data_valid, mem_burst_wdata_req, mem_burst_done,
    output logic        vram_fault_pulse,
    input  wire         clear_start, clear_color_en, clear_color_both_pages,
    input  wire         clear_target_page,
    input  wire  [15:0] clear_color_val,
    input  wire         clear_z_en,
    output logic        clear_busy, clear_done,
    input  wire         scan_rd_en, scan_rd_page,
    input  wire  [15:0] scan_rd_addr,
    output logic [31:0] scan_rd_data,
    output logic        scan_rd_valid
);

    localparam logic [15:0] LAST_SURFACE_WORD = 16'd38399;
    typedef enum logic [2:0] {COLOR0, COLOR1, DEPTH, TEXTURE, PALETTE0, PALETTE1, INVALID} region_t;
    typedef enum logic [2:0] {IDLE, BEAT, READ_RETURN, SINGLE_ACK, BURST_DONE} state_t;

    function automatic region_t decode_region(input logic [24:0] slot);
        if (slot < 25'h040000) return COLOR0;
        if (slot < 25'h080000) return COLOR1;
        if (slot < 25'h0c0000) return DEPTH;
        if (slot < 25'h0c8000) return TEXTURE;
        if (slot < 25'h0c8800) return PALETTE0;
        if (slot < 25'h0c9000) return PALETTE1;
        return INVALID;
    endfunction

    state_t state;
    region_t start_region, req_region;
    logic [24:0] tail_slot;
    logic [7:0] tail_offset, remaining;
    logic start_surface, reject, req_fault, req_we, req_single;
    logic [17:0] slot_offset;
    logic [31:0] single_wdata;
    logic [1:0] bank;
    logic [6:0] tx;
    logic [5:0] ty;
    logic [12:0] dense_tile;
    logic [15:0] word_addr;
    logic lane, visible_beat, beat_access, read_access;
    logic [31:0] write_word, read_word;
    logic [3:0] write_bytes;
    logic read_zero;

    logic [15:0] clear_addr;
    logic [31:0] clear_word;
    logic [2:0] clear_banks;
    logic scan_fire, scan_page_q;
    logic [31:0] bank_read [0:3];
    logic [31:0] scan_read [0:1];

    assign start_region = decode_region({1'b0, mem_addr});
    assign start_surface = start_region <= DEPTH;
    assign tail_offset = mem_burst_len == 0 ? 8'd1 : mem_burst_len - 8'd1;
    assign tail_slot = {1'b0, mem_addr} +
                       (mem_burst_col_step2 ? {16'b0, tail_offset, 1'b0} : {17'b0, tail_offset});

    // 在接收时检查整笔事务，拒绝项仍按原始拍数退休。
    assign reject = start_region == INVALID || decode_region(tail_slot) != start_region ||
                    mem_burst_len > 8'd32 || mem_burst_cancel ||
                    (mem_burst_len == 0 && (start_surface || mem_addr[0])) ||
                    (mem_burst_col_step2 != start_surface) ||
                    (start_surface && mem_addr[0]) ||
                    (!init_mode && start_region == (front_page ? COLOR1 : COLOR0));

    assign bank = req_region <= DEPTH ? req_region[1:0] : 2'd3;
    assign tx = slot_offset[11:5];
    assign ty = slot_offset[17:12];
    assign dense_tile = ({7'b0, ty} << 6) + ({7'b0, ty} << 4) + {6'b0, tx};
    assign word_addr = req_region <= DEPTH ? {dense_tile, slot_offset[4:2]} :
                                                           {1'b0, slot_offset[15:1]};
    assign lane = req_region <= DEPTH ? slot_offset[1] : slot_offset[0];
    assign visible_beat = req_region > DEPTH || (tx < 7'd80 && ty < 6'd60);
    assign beat_access = state == BEAT && !req_fault && visible_beat;
    assign read_access = beat_access && !req_we;
    assign write_word = req_single ? single_wdata : {2{mem_burst_wdata}};
    assign write_bytes = req_single ? 4'b1111 : (lane ? 4'b1100 : 4'b0011);
    assign read_word = read_zero ? 32'b0 : bank_read[bank];

    assign mem_ready = core_rst_n && state == IDLE && !clear_busy && !clear_start;
    assign mem_ack = state == SINGLE_ACK || (state == READ_RETURN && req_single);
    assign mem_rdata = state == READ_RETURN && req_single ? read_word : 32'b0;
    assign mem_burst_data_valid = state == READ_RETURN && !req_single;
    assign mem_rdata_16 = mem_burst_data_valid ? (lane ? read_word[31:16] : read_word[15:0]) : 16'b0;
    assign mem_burst_wdata_req = state == BEAT && req_we && !req_single && remaining > 8'd1;
    assign mem_burst_done = state == BURST_DONE;

    always_ff @(posedge core_clk or negedge core_rst_n) begin
        if (!core_rst_n) begin
            state <= IDLE;
            req_region <= INVALID;
            req_fault <= 1'b0;
            req_we <= 1'b0;
            req_single <= 1'b0;
            single_wdata <= 32'b0;
            slot_offset <= 18'b0;
            remaining <= 8'b0;
            read_zero <= 1'b0;
            vram_fault_pulse <= 1'b0;
            clear_addr <= 16'b0;
            clear_word <= 32'b0;
            clear_banks <= 3'b0;
            clear_busy <= 1'b0;
            clear_done <= 1'b0;
        end else begin
            vram_fault_pulse <= 1'b0;
            clear_done <= 1'b0;

            if (clear_busy) begin
                if (clear_addr == LAST_SURFACE_WORD) begin
                    clear_busy <= 1'b0;
                    clear_done <= 1'b1;
                end else begin
                    clear_addr <= clear_addr + 16'd1;
                end
            end else if (state == IDLE && clear_start) begin
                clear_addr <= 16'b0;
                clear_word <= {2{clear_color_val}};
                clear_banks[0] <= clear_color_en &&
                                  (init_mode || front_page) &&
                                  (clear_color_both_pages || !clear_target_page);
                clear_banks[1] <= clear_color_en &&
                                  (init_mode || !front_page) &&
                                  (clear_color_both_pages || clear_target_page);
                clear_banks[2] <= clear_z_en;
                clear_busy <= 1'b1;
                vram_fault_pulse <= clear_color_en && !init_mode &&
                                    (clear_color_both_pages || clear_target_page == front_page);
            end

            case (state)
                IDLE: if (mem_req && mem_ready) begin
                    req_region <= start_region;
                    req_fault <= reject;
                    req_we <= mem_we;
                    req_single <= mem_burst_len == 0;
                    single_wdata <= mem_wdata;
                    slot_offset <= mem_addr[17:0];
                    remaining <= mem_burst_len;
                    vram_fault_pulse <= reject;
                    state <= BEAT;
                end
                BEAT: begin
                    if (!req_we) begin
                        read_zero <= !read_access;
                        state <= READ_RETURN;
                    end else if (req_single) begin
                        state <= SINGLE_ACK;
                    end else if (remaining == 8'd1) begin
                        state <= BURST_DONE;
                    end else begin
                        remaining <= remaining - 8'd1;
                        slot_offset <= slot_offset + (req_region <= DEPTH ? 18'd2 : 18'd1);
                    end
                end
                READ_RETURN: begin
                    if (req_single) begin
                        state <= IDLE;
                    end else if (remaining == 8'd1) begin
                        state <= BURST_DONE;
                    end else begin
                        remaining <= remaining - 8'd1;
                        slot_offset <= slot_offset + (req_region <= DEPTH ? 18'd2 : 18'd1);
                        state <= BEAT;
                    end
                end
                SINGLE_ACK, BURST_DONE: state <= IDLE;
                default: state <= IDLE;
            endcase
        end
    end

    // 第二端口只接收已确认前页的请求，初始化清屏期间保持关闭。
    assign scan_fire = core_rst_n && scan_rd_en && !init_mode &&
                       scan_rd_page == front_page && scan_rd_addr <= LAST_SURFACE_WORD;
    assign scan_rd_data = scan_rd_valid ? scan_read[scan_page_q] : 32'b0;
    always_ff @(posedge core_clk or negedge core_rst_n) begin
        if (!core_rst_n) begin
            scan_rd_valid <= 1'b0;
            scan_page_q <= 1'b0;
        end else begin
            scan_rd_valid <= scan_fire;
            if (scan_fire) scan_page_q <= scan_rd_page;
        end
    end

    // 仿真 monitor 在 FLUSH/CLEAR 后只读
    // g_bank[bank].g_slice[word_addr >> 10].words[word_addr & 1023]。
    // bank 顺序为色页 0、色页 1、Z16、纹理及调色板，低半字存偶数像素/槽。
    for (genvar i = 0; i < 4; i++) begin : g_bank
        localparam int SLICES = i == 3 ? 18 : 38;
        localparam int SLICE_BITS = $clog2(SLICES);
        logic clear_select, port_a_en;
        logic [15:0] port_a_addr;
        logic [31:0] port_a_data;
        logic [3:0] port_a_we;
        logic [SLICE_BITS-1:0] gpu_slice_q;
        logic [31:0] gpu_words [0:SLICES-1];

        if (i < 3) begin : g_clear
            assign clear_select = clear_busy && clear_banks[i];
        end else begin : g_no_clear
            assign clear_select = 1'b0;
        end

        assign port_a_en = core_rst_n && (clear_select || (beat_access && bank == 2'(i)));
        assign port_a_addr = clear_select ? clear_addr : word_addr;
        assign port_a_data = clear_select ? (i == 2 ? 32'b0 : clear_word) : write_word;
        assign port_a_we = clear_select ? 4'b1111 : (req_we ? write_bytes : 4'b0000);

        always_ff @(posedge core_clk) begin
            if (port_a_en) gpu_slice_q <= SLICE_BITS'(port_a_addr[15:10]);
        end
        assign bank_read[i] = gpu_words[gpu_slice_q];

        /* verilator lint_off UNUSEDSIGNAL */
        logic [31:0] scan_words [0:SLICES-1];
        /* verilator lint_on UNUSEDSIGNAL */
        if (i < 2) begin : g_scan_bank
            logic [SLICE_BITS-1:0] scan_slice_q;
            always_ff @(posedge core_clk) begin
                if (scan_fire && scan_rd_page == 1'(i)) scan_slice_q <= scan_rd_addr[15:10];
            end
            assign scan_read[i] = scan_words[scan_slice_q];
        end

        // 按 1024×32 切片，兼容 7 系列 1024×36 模式的字节写使能。
        // 色/Z 末片保留 512 个不可寻址字，接口容量仍为 38,400 字。
        for (genvar j = 0; j < SLICES; j++) begin : g_slice
            (* ram_style = "block" *) logic [31:0] words [0:1023];
            logic [31:0] gpu_word;

            always_ff @(posedge core_clk) begin
                if (port_a_en && port_a_addr[15:10] == 6'(j)) begin
                    for (int b = 0; b < 4; b++) begin
                        if (port_a_we[b]) words[port_a_addr[9:0]][8*b +: 8] <= port_a_data[8*b +: 8];
                    end
                    gpu_word <= words[port_a_addr[9:0]];
                end
            end
            assign gpu_words[j] = gpu_word;

            if (i < 2) begin : g_scan
                logic [31:0] scan_word;
                always_ff @(posedge core_clk) begin
                    if (scan_fire && scan_rd_page == 1'(i) && scan_rd_addr[15:10] == 6'(j))
                        scan_word <= words[scan_rd_addr[9:0]];
                end
                assign scan_words[j] = scan_word;
            end else begin : g_no_scan
                assign scan_words[j] = 32'b0;
            end
        end
    end
endmodule

`default_nettype wire
