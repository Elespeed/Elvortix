`timescale 1ns/1ps
module gpu_axi_monitor(
    gpu_axi_if.observe bus,
    input bit async_clocks,
    input logic depth_compare, z_test_en, z_write_en, depth_pass, z_write_req, pipeline_empty,
    input logic [2:0] z_compare,
    input gpu_verify_pkg::pixel_t frag_z, buf_z
);
    import gpu_verify_pkg::*;
    typedef struct packed {
        logic [31:0] addr;
        longint unsigned cycle;
    } write_addr_t;
    typedef struct packed {
        logic [31:0] data;
        logic [3:0] strb;
        longint unsigned cycle;
    } write_data_t;
    typedef struct packed {
        longint unsigned aw_wait, w_wait, aw_lag, w_lag, b_stall;
    } write_counts_t;
    typedef enum bit [1:0] {lt, eq, gt} depth_relation_t;
    typedef struct packed {
        int unsigned cmd_seq;
        bit test_en, write_en;
        bit [2:0] comparison;
        depth_relation_t relation;
        bit passed, written;
    } depth_key_t;
    typedef struct packed {
        longint unsigned cycle, count;
        pixel_t frag_z, buf_z;
    } depth_sample_t;
    write_addr_t addresses[$];
    logic [31:0] reads[$];
    write_data_t writes[$];
    gpu_cmd_txn_t pending[$];
    write_counts_t write_counts, pending_counts[$];
    longint unsigned read_stalls;
    gpu_cmd_txn_t completed_op;
    write_counts_t completed_counts;
    logic [47:0] vertices[2];
    int vertex_slot;
    logic [31:0] render_mode;
    int unsigned draw_seq, pending_present_seq;
    bit front_page_known, front_page;
    bit depth_active;
    depth_key_t depth_key;
    depth_sample_t depth_sample, depth_groups[depth_key_t];
    string frame_events[$];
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

    function automatic bit is_draw(input gpu_cmd_txn_t cmd);
        return cmd.op == RAW && !cmd.raw_read && cmd.index inside {KICK, KICK_REVERSED};
    endfunction

    function automatic string vertex_json(input logic [47:0] vertex);
        return $sformatf("[%0d,%0d,%0d]", vertex[15:0], vertex[31:16], vertex[47:32]);
    endfunction

    task automatic record_commit(input gpu_cmd_txn_t cmd);
        if (cmd.op == CLEAR)
            frame_events.push_back($sformatf(
                "{\"event\":\"clear\",\"cycle\":%0d,\"cmd_seq\":%0d,\"color_en\":%0d,\"z_en\":%0d,\"color\":\"0x%04h\"",
                cmd.cycle, cmd.seq, cmd.data[0], cmd.data[1], cmd.data[31:16]));
        if (cmd.op != RAW || cmd.raw_read) return;

        if (cmd.index == RENDER_MODE) render_mode = cmd.data[31:0];
        if (cmd.index == VERTEX || is_draw(cmd)) begin
            if (is_draw(cmd) && vertex_slot == 2) begin
                frame_events.push_back($sformatf(
                    {"{\"event\":\"triangle\",\"cycle\":%0d,\"cmd_seq\":%0d,\"render_mode\":\"0x%08h\",",
                     "\"v0\":%s,\"v1\":%s,\"v2\":%s"},
                    cmd.cycle, cmd.seq, render_mode, vertex_json(vertices[0]),
                    vertex_json(cmd.index == KICK ? vertices[1] : cmd.data[47:0]),
                    vertex_json(cmd.index == KICK ? cmd.data[47:0] : vertices[1])));
            end
            if (vertex_slot < 2) vertices[vertex_slot] = cmd.data[47:0];
            vertex_slot = (vertex_slot == 2) ? 0 : vertex_slot + 1;
        end
    endtask

    task automatic record_axi_op(input gpu_cmd_txn_t cmd, input write_counts_t counts);
        string op;
        case (cmd.op)
            RAW: op = is_draw(cmd) ? "draw" : "raw_reg";
            CLEAR: op = "clear";
            FLUSH: op = "flush";
            PRESENT: op = "present";
            default: return;
        endcase
        // ?? COMMIT ????????????????????
        frame_events.push_back($sformatf(
            {"{\"event\":\"axi_op\",\"cycle\":%0d,\"cmd_seq\":%0d,\"op\":\"%s\",",
             "\"aw_wait\":%0d,\"w_wait\":%0d,\"aw_lag\":%0d,\"w_lag\":%0d,\"b_stall\":%0d,\"r_stall\":%0d"},
            cmd.cycle, cmd.seq, op, counts.aw_wait, counts.w_wait, counts.aw_lag, counts.w_lag,
            counts.b_stall, read_stalls));
        read_stalls = 0;
    endtask

    task automatic emit_completed_op;
        if (completed_op.seq == 0) return;
        record_axi_op(completed_op, completed_counts);
        completed_op = '0;
    endtask

    task automatic emit_acked_ops;
        emit_completed_op();
        while (pending.size() != 0) begin
            completed_op = pending.pop_front();
            completed_counts = pending_counts.pop_front();
            emit_completed_op();
        end
    endtask

    task automatic sample_depth;
        // RTL ???????????????????????????
        if (depth_active && (z_write_req || pipeline_empty)) begin
            depth_key.written = z_write_req;
            if (depth_groups.exists(depth_key) != 0)
                depth_groups[depth_key].count++;
            else
                depth_groups[depth_key] = depth_sample;
            depth_active = 0;
        end
        if (depth_compare) begin
            depth_active = 1;
            depth_key = '{draw_seq, z_test_en, z_write_en, z_compare,
                          frag_z < buf_z ? lt : frag_z == buf_z ? eq : gt, depth_pass, 0};
            depth_sample = '{cycles, 1, frag_z, buf_z};
        end
    endtask

    task automatic write_frame_events(input int fd, frame_id);
        string line;
        depth_sample_t sample;
        if (fd == 0) return;
        emit_acked_ops();
        // ? ID ???????????????????
        while (frame_events.size() != 0) begin
            line = frame_events.pop_front();
            $fwrite(fd, "%s,\"frame_id\":%0d}\n", line, frame_id);
        end
        foreach (depth_groups[key]) begin
            sample = depth_groups[key];
            line = $sformatf({"{\"event\":\"depth_eval\",\"cycle\":%0d,\"cmd_seq\":%0d,\"frame_id\":%0d,",
                         "\"z_test_en\":%0d,\"z_write_en\":%0d,\"z_compare\":%0d,\"relation\":\"%s\",",
                         "\"passed\":%0d,\"z_written\":%0d,\"count\":%0d,\"sample_frag_z\":%0d,\"sample_buf_z\":%0d}\n"},
                    sample.cycle, key.cmd_seq, frame_id, key.test_en, key.write_en,
                    key.comparison, key.relation.name(), key.passed, key.written,
                    sample.count, sample.frag_z, sample.buf_z);
            $fwrite(fd, "%s", line);
        end
        depth_groups.delete();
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
                emit_completed_op();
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
                pending_counts.push_back(write_counts);
                write_counts = '0;
                record_commit(decoded);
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
        string clock_mode;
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
                    emit_completed_op();
                    completed_op = decoded;
                    completed_counts = pending_counts.pop_front();
                    if (decoded.op == PRESENT) begin
                        pending_present_seq = decoded.seq;
                        presents++;
                        last_present_seq = decoded.seq;
                        rendering = 0;
                    end else if (rendering) render_cycles = cycles - render_start;
                end
                retired = txn.data;
            end
            FRAME_SEQ: check(txn.data == presents, "FRAME_SEQ disagrees with retired PRESENT");
            PRESENT_SEQ: check(txn.data == last_present_seq, "PRESENT_SEQ disagrees with retirement");
            STATUS: if (txn.data[0] && !txn.data[4] && pending.size() == 0) begin
                check(txn.data[5] == presents[0], "STATUS.FRONT_PAGE did not flip on PRESENT");
                if (front_page_known && pending_present_seq != 0 && front_page != txn.data[5]) begin
                    if (async_clocks) clock_mode = "async";
                    else clock_mode = "sync";
                    frame_events.push_back($sformatf(
                        {"{\"event\":\"present\",\"cycle\":%0d,\"cmd_seq\":%0d,\"from_page\":%0d,",
                         "\"to_page\":%0d,\"clock_mode\":\"%s\",\"present_count\":%0d"},
                        cycles, pending_present_seq, front_page, txn.data[5],
                        clock_mode, presents));
                end
                front_page = txn.data[5];
                front_page_known = 1;
                pending_present_seq = 0;
            end
            ERROR_STATUS: begin
                emit_completed_op();
                check(txn.data === 0, $sformatf("ERROR_STATUS=0x%08h", txn.data));
            end
            default: ;
        endcase
    endtask

    // 仅从接口取样。先消费旧响应，再独立登记当拍请求。
    always @(posedge bus.clk) begin
        gpu_axi_txn_t txn;
        write_addr_t address;
        write_data_t payload;
        gpu_cmd_txn_t in_flight;
        cycles++;
        if (!bus.rst_n) begin
            check(bus.bvalid === 0 && bus.rvalid === 0, "response valid during reset");
            addresses.delete();
            writes.delete();
            reads.delete();
            emit_acked_ops();
            write_counts = '0;
            read_stalls = 0;
            vertex_slot = 0;
            render_mode = 0;
            draw_seq = 0;
            pending_present_seq = 0;
            front_page_known = 0;
            depth_active = 0;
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
            if (bus.awvalid && !bus.awready) write_counts.aw_wait++;
            if (bus.wvalid && !bus.wready) write_counts.w_wait++;
            if (bus.bvalid && !bus.bready) write_counts.b_stall++;
            if (bus.rvalid && !bus.rready && reads.size() != 0 &&
                reads[0] inside {ACCEPT_SEQ, CMD_SEQ, ERROR_STATUS}) read_stalls++;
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
                    address = addresses.pop_front();
                    payload = writes.pop_front();
                    txn.addr = address.addr;
                    if (address.cycle > payload.cycle)
                        write_counts.aw_lag += address.cycle - payload.cycle;
                    else
                        write_counts.w_lag += payload.cycle - address.cycle;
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
            if (bus.awvalid && bus.awready) addresses.push_back({bus.awaddr, cycles});
            if (bus.wvalid && bus.wready) writes.push_back({bus.wdata, bus.wstrb, cycles});
            // B ???????????????????????? COMMIT
            // ?????????????? OKAY ????
            if (addresses.size() != 0 && writes.size() != 0 && addresses[0].addr == COMMIT) begin
                payload = writes[0];
                {in_flight.op, in_flight.raw_read, in_flight.index} = payload.data[11:0];
                if (is_draw(in_flight)) draw_seq = committed + 1;
            end
            sample_depth();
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
