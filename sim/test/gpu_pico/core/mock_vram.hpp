#pragma once

#include "Vpico_gs_core_top.h"

#include <cstdint>
#include <stdexcept>
#include <vector>

struct VramTiming {
    unsigned admission = 0;
    unsigned read_gap = 0;
    bool stress = false;
};

class MockVram {
public:
    explicit MockVram(VramTiming timing = {}) : timing_(timing), words_(1u << 24) {}

    uint16_t read(uint32_t addr) const { return words_.at(addr); }
    void write(uint32_t addr, uint16_t value) { words_.at(addr) = value; }

    uint64_t admissions = 0;
    uint64_t blocked_cycles = 0;
    uint64_t write_bursts = 0;
    uint64_t read_bursts = 0;
    uint64_t read_gap_cycles = 0;

    // 在上升沿前设置输入。在相同上升沿采样当前写数据并推进内部状态。
    void drive(Vpico_gs_core_top& dut, uint64_t cycle) {
        dut.mem_ready = !active_ && admission_wait_ >= timing_.admission &&
                        (!timing_.stress || cycle % 13 >= 8);
        dut.mem_ack = false;
        dut.mem_burst_done = false;
        dut.mem_burst_wdata_req = false;
        dut.mem_burst_data_valid = false;
        dut.mem_rdata_16 = 0;
        dut.mem_rdata = 0;
        if (!active_) return;
        if (length_ == 0) {
            dut.mem_ack = true;
            dut.mem_rdata = read(addr_) | (uint32_t(read(addr_ + 1)) << 16);
        } else if (beat_ == length_) {
            dut.mem_burst_done = true;
        } else if (gap_ == 0) {
            if (we_) {
                dut.mem_burst_wdata_req = beat_ + 1 < length_;
            } else {
                dut.mem_burst_data_valid = true;
                dut.mem_rdata_16 = read(addr_ + beat_ * step_);
            }
        }
    }

    void sample(const Vpico_gs_core_top& dut, uint64_t cycle) {
        if (dut.mem_burst_cancel) throw std::runtime_error("unexpected burst cancellation");
        if (!active_) {
            if (!dut.mem_req) return;
            if (!dut.mem_ready) {
                ++blocked_cycles;
                ++admission_wait_;
                return;
            }
            active_ = true;
            addr_ = dut.mem_addr;
            length_ = dut.mem_burst_len;
            step_ = dut.mem_burst_col_step2 ? 2 : 1;
            we_ = dut.mem_we;
            gap_ = 0;
            beat_ = 0;
            admission_wait_ = 0;
            ++admissions;
            if (length_ != 0) (we_ ? write_bursts : read_bursts)++;
            return;
        }
        if (dut.mem_req) throw std::runtime_error("overlapping VRAM descriptors");
        if (dut.mem_ack) {
            if (we_) {
                write(addr_, dut.mem_wdata & 0xffff);
                write(addr_ + 1, dut.mem_wdata >> 16);
            }
            active_ = false;
        } else if (dut.mem_burst_done) {
            active_ = false;
        } else if (gap_ != 0) {
            if (!we_) ++read_gap_cycles;
            --gap_;
        } else {
            if (we_) write(addr_ + beat_ * step_, dut.mem_burst_wdata);
            ++beat_;
            if (beat_ < length_) {
                const unsigned jitter = timing_.stress ? (cycle % 7 == 0 ? 5 : cycle % 3) : 0;
                gap_ = we_ ? jitter : timing_.read_gap + jitter;
            }
        }
    }

private:
    VramTiming timing_;
    std::vector<uint16_t> words_;
    unsigned admission_wait_ = 0;
    bool active_ = false;
    bool we_ = false;
    uint32_t addr_ = 0;
    unsigned length_ = 0;
    unsigned beat_ = 0;
    unsigned step_ = 0;
    unsigned gap_ = 0;
};
