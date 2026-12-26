`timescale 1ns/1ps
package gpu_verify_pkg;
    localparam int W = 320, H = 240, VW = 640, VH = 480;
    localparam int HT = 800, VT = 525, VSTART = 33, VEND = 513;
    localparam int AXI_TIMEOUT = 4096, CMD_TIMEOUT = 4000000;
    localparam logic [31:0] STATUS = 'h08, ERROR_STATUS = 'h0c,
        DATA_LO = 'h10, DATA_HI = 'h14, COMMIT = 'h18,
        ACCEPT_SEQ = 'h1c, CMD_SEQ = 'h20, FRAME_SEQ = 'h30, PRESENT_SEQ = 'h34;
    localparam logic [3:0] RAW = 0, FLUSH = 1, PRESENT = 2, CLEAR = 3;
    localparam logic [6:0] RGBA = 'h00, ST = 'h01, VERTEX = 'h06, KICK = 'h07, KICK_REVERSED = 'h08,
        PALETTE0 = 'h12, COMBINER = 'h18, RENDER_MODE = 'h30,
        MEM_ADDR = 'h70, MEM_DATA = 'h71;

    typedef logic [15:0] pixel_t;
    typedef struct packed {
        bit write;
        logic [31:0] addr, data;
        logic [3:0] strb;
        logic [1:0] resp;
    } gpu_axi_txn_t;
    typedef struct packed {
        logic [3:0] op;
        bit raw_read;
        logic [6:0] index;
        logic [63:0] data;
        int unsigned seq;
        longint unsigned cycle;
    } gpu_cmd_txn_t;
    typedef enum logic [1:0] {RGB565, Z16, RGB332} plane_t;
    typedef struct packed {
        bit valid;
        plane_t plane;
        int x, y;
        pixel_t got, expected;
    } gpu_first_diff_t;
    typedef struct packed {
        int id;
        bit page, video;
        int unsigned cmd_seq;
        longint unsigned render_cycles;
        logic [31:0] rgb_crc, z_crc, video_crc;
        int rgb_diff, z_diff, video_diff, timing_diff;
        gpu_first_diff_t first_diff;
    } gpu_frame_meta_t;

    function automatic logic [31:0] crc_byte(input logic [31:0] crc, input logic [7:0] data);
        crc ^= {24'b0, data};
        repeat (8) crc = (crc >> 1) ^ (crc[0] ? 32'hedb88320 : 32'b0);
        return crc;
    endfunction

    function automatic logic [31:0] crc_word(input logic [31:0] crc, input pixel_t data);
        return crc_byte(crc_byte(crc, data[7:0]), data[15:8]);
    endfunction

    function automatic logic [7:0] quantize(input pixel_t rgb);
        return {rgb[15:13], rgb[10:8], rgb[4:3]};
    endfunction
endpackage
