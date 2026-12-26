`timescale 1ns/1ps
interface gpu_axi_if(input logic clk);
    logic rst_n = 0;
    logic [31:0] awaddr, wdata, araddr, rdata;
    logic [2:0] awprot, arprot;
    logic [3:0] wstrb;
    logic [1:0] bresp, rresp;
    logic awvalid, awready, wvalid, wready, bvalid, bready;
    logic arvalid, arready, rvalid, rready;

    modport host(input clk, awready, wready, bvalid, bresp, arready, rvalid, rresp, rdata,
                 output rst_n, awaddr, awprot, awvalid, wdata, wstrb, wvalid, bready,
                        araddr, arprot, arvalid, rready);
    modport observe(input clk, rst_n, awaddr, awprot, awvalid, awready, wdata, wstrb,
                    wvalid, wready, bresp, bvalid, bready, araddr, arprot, arvalid, arready,
                    rdata, rresp, rvalid, rready);
endinterface
