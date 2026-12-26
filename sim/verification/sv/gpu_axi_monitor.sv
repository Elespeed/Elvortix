`timescale 1ns/1ps
module gpu_axi_monitor(gpu_axi_if.observe bus);
    import gpu_verify_pkg::*;
    typedef struct packed {
        logic [31:0] data;
        logic [3:0] strb;
    } write_data_t;
    logic [31:0] addresses[$], reads[$];
    write_data_t writes[$];
    gpu_cmd_txn_t pending[$];
    logic [31:0] lo, hi;
    logic [7:0] data_lanes;
    int unsigned committed, retired, presents, last_present_seq;
    int unsigned accept_seen;
    bit b_wait, r_wait, aw_wait, w_wait, ar_wait;
    logic [1:0] old_bresp;
    logic [33:0] old_r;
    logic [34:0] old_aw, old_ar;
    logic [35:0] old_w;
    int write_age, read_age;
    longint unsigned cycles, render_start, render_cycles;
    bit rendering;

    longint unsigned checks, failures;
    string first_error;

    task automatic check(input bit ok, input string name);
        checks++;
        if (!ok) begin
            failures++;
            if (first_error == "") begin
                first_error = name;
                $display("PROTOCOL_ERROR cycle=%0d cmd_seq=%0d reason=%s", cycles, retired, name);
            end
        end
    endtask

    task automatic observe_write(input gpu_axi_txn_t txn);
        gpu_cmd_txn_t decoded;
        if (txn.resp !== 0) begin
            check(0, $sformatf("write SLVERR addr=0x%02h data=0x%08h resp=%0d",
                              txn.addr, txn.data, txn.resp));
            return;
        end
        case (txn.addr)
            DATA_LO, DATA_HI: for (int i = 0; i < 4; i++) begin
                if (!txn.strb[i]) continue;
                if (txn.addr == DATA_LO) lo[i*8 +: 8] = txn.data[i*8 +: 8];
                else hi[i*8 +: 8] = txn.data[i*8 +: 8];
                data_lanes[(txn.addr == DATA_LO ? 0 : 4)+i] = 1;
            end
            COMMIT: begin
                {decoded.op, decoded.raw_read, decoded.index} = txn.data[11:0];
                decoded.data = {hi, lo};
                check(decoded.op <= CLEAR && txn.strb == 4'hf && txn.data[31:12] == 0,
                      "illegal command acknowledged");
                if (decoded.op == CLEAR || (decoded.op == RAW && !decoded.raw_read))
                    check(data_lanes == '1, "command acknowledged without full payload");
                data_lanes = 0;
                committed++;
                decoded.seq = committed;
                decoded.cycle = cycles;
                pending.push_back(decoded);
                if (!rendering && decoded.op != PRESENT) begin
                    rendering = 1;
                    render_start = cycles;
                end
            end
            default: ;
        endcase
    endtask

    task automatic observe_read(input gpu_axi_txn_t txn);
        gpu_cmd_txn_t decoded;
        check(txn.resp === 0, $sformatf("read error addr=0x%02h resp=%0d", txn.addr, txn.resp));
        if (txn.resp !== 0) return;
        case (txn.addr)
            ACCEPT_SEQ: begin
                check(txn.data >= accept_seen && txn.data <= committed &&
                      (addresses.size() != 0 || txn.data == committed),
                      "ACCEPT_SEQ disagrees with acknowledged commits");
                accept_seen = txn.data;
            end
            CMD_SEQ: begin
                check(txn.data >= retired && txn.data <= committed, "CMD_SEQ out of order");
                while (pending.size() != 0 && pending[0].seq <= txn.data) begin
                    decoded = pending.pop_front();
                    if (decoded.op == PRESENT) begin
                        presents++;
                        last_present_seq = decoded.seq;
                        rendering = 0;
                    end else if (rendering) render_cycles = cycles - render_start;
                end
                retired = txn.data;
            end
            FRAME_SEQ: check(txn.data == presents, "FRAME_SEQ disagrees with retired PRESENT");
            PRESENT_SEQ: check(txn.data == last_present_seq, "PRESENT_SEQ disagrees with retirement");
            STATUS: if (txn.data[0] && !txn.data[4] && pending.size() == 0)
                check(txn.data[5] == presents[0], "STATUS.FRONT_PAGE did not flip on PRESENT");
            ERROR_STATUS: check(txn.data === 0, $sformatf("ERROR_STATUS=0x%08h", txn.data));
            default: ;
        endcase
    endtask

    // 仅从接口取样。先消费旧响应，再独立登记当拍请求。
    always @(posedge bus.clk) begin
        gpu_axi_txn_t txn;
        write_data_t payload;
        cycles++;
        if (!bus.rst_n) begin
            check(bus.bvalid === 0 && bus.rvalid === 0, "response valid during reset");
            addresses.delete();
            writes.delete();
            reads.delete();
            pending.delete();
            lo = 0;
            hi = 0;
            data_lanes = 0;
            committed = 0;
            retired = 0;
            presents = 0;
            last_present_seq = 0;
            accept_seen = 0;
            write_age = 0;
            read_age = 0;
            rendering = 0;
            render_cycles = 0;
            b_wait = 0;
            r_wait = 0;
            aw_wait = 0;
            w_wait = 0;
            ar_wait = 0;
        end else begin
            if (b_wait) check(bus.bvalid === 1 && bus.bresp === old_bresp,
                              "BVALID/BRESP changed under backpressure");
            if (r_wait) check(bus.rvalid === 1 && {bus.rresp, bus.rdata} === old_r,
                              "RVALID/RRESP/RDATA changed under backpressure");
            if (aw_wait) check(bus.awvalid === 1 && {bus.awprot, bus.awaddr} === old_aw,
                               "AW payload changed under backpressure");
            if (w_wait) check(bus.wvalid === 1 && {bus.wstrb, bus.wdata} === old_w,
                              "W payload changed under backpressure");
            if (ar_wait) check(bus.arvalid === 1 && {bus.arprot, bus.araddr} === old_ar,
                               "AR payload changed under backpressure");
            if (bus.bvalid) begin
                check(addresses.size() != 0 && writes.size() != 0,
                      "BVALID without prior AW and W handshakes");
                if (bus.bready && addresses.size() != 0 && writes.size() != 0) begin
                    txn.addr = addresses.pop_front();
                    payload = writes.pop_front();
                    txn.write = 1;
                    txn.data = payload.data;
                    txn.strb = payload.strb;
                    txn.resp = bus.bresp;
                    observe_write(txn);
                    write_age = 0;
                end
            end
            if (bus.rvalid) begin
                check(reads.size() != 0, "RVALID without prior AR handshake");
                if (bus.rready && reads.size() != 0) begin
                    txn = '0;
                    txn.addr = reads.pop_front();
                    txn.data = bus.rdata;
                    txn.resp = bus.rresp;
                    observe_read(txn);
                    read_age = 0;
                end
            end
            if (bus.awvalid && bus.awready) addresses.push_back(bus.awaddr);
            if (bus.wvalid && bus.wready) writes.push_back({bus.wdata, bus.wstrb});
            if (bus.arvalid && bus.arready) reads.push_back(bus.araddr);
            if (addresses.size() != 0 || writes.size() != 0 || bus.awvalid || bus.wvalid)
                write_age++;
            else write_age = 0;
            if (reads.size() != 0 || bus.arvalid) read_age++;
            else read_age = 0;
            if (write_age == AXI_TIMEOUT) check(0, "AXI write watchdog");
            if (read_age == AXI_TIMEOUT) check(0, "AXI read watchdog");
            if (pending.size() != 0 && cycles - pending[0].cycle == 64'(CMD_TIMEOUT))
                check(0, "command retirement watchdog");
            b_wait = bus.bvalid && !bus.bready;
            r_wait = bus.rvalid && !bus.rready;
            aw_wait = bus.awvalid && !bus.awready;
            w_wait = bus.wvalid && !bus.wready;
            ar_wait = bus.arvalid && !bus.arready;
            old_bresp = bus.bresp;
            old_r = {bus.rresp, bus.rdata};
            old_aw = {bus.awprot, bus.awaddr};
            old_w = {bus.wstrb, bus.wdata};
            old_ar = {bus.arprot, bus.araddr};
        end
    end
endmodule
