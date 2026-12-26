`timescale 1ns/1ps
module gpu_axi_driver(gpu_axi_if.host bus);
    import gpu_verify_pkg::*;
    int aw_delay, w_delay, b_stall, r_stall, random_bp;
    int unsigned random_state = 1;

    task automatic configure(input int seed);
        random_state = seed == 0 ? 1 : unsigned'(seed);
        void'($value$plusargs("AW_DELAY=%d", aw_delay));
        void'($value$plusargs("W_DELAY=%d", w_delay));
        void'($value$plusargs("B_STALL=%d", b_stall));
        void'($value$plusargs("R_STALL=%d", r_stall));
        void'($value$plusargs("RAND_BP=%d", random_bp));
    endtask

    function automatic int delay_cycles(input int base);
        if (!random_bp) return base;
        // 使用独立随机状态，避免其他测试组件影响主机时序。
        random_state ^= random_state << 13;
        random_state ^= random_state >> 17;
        random_state ^= random_state << 5;
        return base + int'(random_state % 8);
    endfunction

    task automatic reset_bus;
        @(negedge bus.clk);
        bus.rst_n = 0;
        bus.awvalid = 0;
        bus.wvalid = 0;
        bus.arvalid = 0;
        bus.bready = 0;
        bus.rready = 0;
        bus.awprot = 0;
        bus.arprot = 0;
        repeat (5) @(negedge bus.clk);
        bus.rst_n = 1;
    endtask

    task automatic write(input logic [31:0] addr, data, input bit hold_response = 0);
        int aw, w, stall, cycle;
        bit aw_done, w_done;
        aw = delay_cycles(aw_delay);
        w = delay_cycles(w_delay);
        stall = hold_response ? -1 : delay_cycles(b_stall);
        @(negedge bus.clk);
        bus.awaddr = addr;
        bus.wdata = data;
        bus.wstrb = '1;
        bus.bready = stall == 0;
        // 地址和数据分别计时，并各自保持至握手。
        while (!aw_done || !w_done) begin
            bus.awvalid = !aw_done && cycle >= aw;
            bus.wvalid = !w_done && cycle >= w;
            @(posedge bus.clk);
            aw_done |= bus.awvalid && bus.awready;
            w_done |= bus.wvalid && bus.wready;
            @(negedge bus.clk);
            cycle++;
        end
        bus.awvalid = 0;
        bus.wvalid = 0;
        forever begin
            @(posedge bus.clk);
            if (bus.bvalid && bus.bready) break;
            if (bus.bvalid && stall > 0) stall--;
            @(negedge bus.clk);
            bus.bready = stall == 0;
        end
        @(negedge bus.clk);
        bus.bready = 0;
    endtask

    task automatic read(input logic [31:0] addr, output logic [31:0] data);
        int stall;
        stall = delay_cycles(r_stall);
        @(negedge bus.clk);
        bus.araddr = addr;
        bus.arvalid = 1;
        bus.rready = stall == 0;
        do @(posedge bus.clk); while (!bus.arready);
        @(negedge bus.clk);
        bus.arvalid = 0;
        forever begin
            @(posedge bus.clk);
            if (bus.rvalid && bus.rready) break;
            if (bus.rvalid && stall > 0) stall--;
            @(negedge bus.clk);
            bus.rready = stall == 0;
        end
        data = bus.rdata;
        @(negedge bus.clk);
        bus.rready = 0;
    endtask

    task automatic submit(input logic [3:0] op, input logic [6:0] index,
                          input logic [63:0] data);
        if (op == RAW || op == CLEAR) begin
            write(DATA_LO, data[31:0]);
            write(DATA_HI, data[63:32]);
        end
        write(COMMIT, {20'b0, op, 1'b0, index});
    endtask
endmodule
