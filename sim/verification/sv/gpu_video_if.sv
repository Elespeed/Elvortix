`timescale 1ns/1ps
interface gpu_video_if(input logic pixel_clk, rst_n);
    logic hsync, vsync, de, clk, front_page;
    logic [2:0] red, green;
    logic [1:0] blue;
    modport observe(input pixel_clk, rst_n, hsync, vsync, de, clk, front_page, red, green, blue);
endinterface
