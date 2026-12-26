#ifndef GPU_REGS_H
#define GPU_REGS_H

#include <stdint.h>

#define GPU_REG_VERSION 0x00u
#define GPU_REG_CAPS 0x04u
#define GPU_REG_STATUS 0x08u
#define GPU_REG_ERROR_STATUS 0x0cu
#define GPU_REG_CMD_DATA_LO 0x10u
#define GPU_REG_CMD_DATA_HI 0x14u
#define GPU_REG_CMD_COMMIT 0x18u
#define GPU_REG_ACCEPT_SEQ 0x1cu
#define GPU_REG_CMD_SEQ 0x20u
#define GPU_REG_DRAW_SEQ 0x24u
#define GPU_REG_FLUSH_SEQ 0x28u
#define GPU_REG_CLEAR_SEQ 0x2cu
#define GPU_REG_FRAME_SEQ 0x30u
#define GPU_REG_PRESENT_SEQ 0x34u
#define GPU_REG_CMD_READ_LO 0x38u
#define GPU_REG_CMD_READ_HI 0x3cu
#define GPU_REG_CMD_READ_SEQ 0x40u
#define GPU_REG_IRQ_STATUS 0x44u
#define GPU_REG_IRQ_ENABLE 0x48u
#define GPU_REG_UNDERFLOW_CNT 0x4cu
#define GPU_REG_MAX_SCAN_LATENCY 0x50u
#define GPU_REG_FIFO_MIN_LEVEL 0x54u
#define GPU_REG_DIAG_SNAPSHOT 0x58u
#define GPU_REG_EXEC_ERR_SEQ 0x5cu
#define GPU_REG_EXEC_ERR_CODE 0x60u

#define GPU_CAP_RGB565 (UINT32_C(1) << 8)
#define GPU_CAP_RGB332 (UINT32_C(1) << 9)
#define GPU_CAP_DOUBLE_BUFFER (UINT32_C(1) << 10)
#define GPU_CAP_Z16 (UINT32_C(1) << 11)
#define GPU_CAP_CLEAR (UINT32_C(1) << 12)
#define GPU_CAP_DUAL_CLOCK_SCAN (UINT32_C(1) << 13)

#define GPU_STATUS_INIT_DONE (UINT32_C(1) << 0)
#define GPU_STATUS_BUSY (UINT32_C(1) << 1)
#define GPU_STATUS_IDLE (UINT32_C(1) << 2)
#define GPU_STATUS_FIFO_FULL (UINT32_C(1) << 3)
#define GPU_STATUS_PRESENT_PENDING (UINT32_C(1) << 4)
#define GPU_STATUS_FRONT_PAGE (UINT32_C(1) << 5)
#define GPU_STATUS_DIAG_BUSY (UINT32_C(1) << 6)

#define GPU_ERROR_BAD_MMIO (UINT32_C(1) << 0)
#define GPU_ERROR_FIFO_FULL (UINT32_C(1) << 1)
#define GPU_ERROR_BAD_CMD (UINT32_C(1) << 2)
#define GPU_ERROR_BAD_Z_MODE (UINT32_C(1) << 3)
#define GPU_ERROR_CORE_ERROR (UINT32_C(1) << 4)
#define GPU_ERROR_VRAM_FAULT (UINT32_C(1) << 5)
#define GPU_ERROR_NOT_READY (UINT32_C(1) << 6)

#define GPU_IRQ_DRAW_DONE (UINT32_C(1) << 0)
#define GPU_IRQ_FLUSH_DONE (UINT32_C(1) << 1)
#define GPU_IRQ_PRESENT_DONE (UINT32_C(1) << 2)
#define GPU_IRQ_CLEAR_DONE (UINT32_C(1) << 3)
#define GPU_IRQ_ERROR (UINT32_C(1) << 4)
#define GPU_IRQ_UNDERFLOW (UINT32_C(1) << 5)
#define GPU_IRQ_CMD_RETIRED (UINT32_C(1) << 6)

#define GPU_CLEAR_COLOR (UINT32_C(1) << 0)
#define GPU_CLEAR_Z (UINT32_C(1) << 1)

#define GPU_RENDER_GOURAUD (UINT32_C(1) << 0)
#define GPU_RENDER_Z_TEST (UINT32_C(1) << 2)
#define GPU_RENDER_Z_WRITE (UINT32_C(1) << 3)
#define GPU_RENDER_COLOR_WRITE (UINT32_C(1) << 4)
#define GPU_RENDER_DITHER (UINT32_C(1) << 10)

#define GPU_TEX_ENABLE (UINT32_C(1) << 0)
#define GPU_TEX_PALETTE_SLOT (UINT32_C(1) << 24)

#define GPU_PALETTE_LOAD (UINT32_C(1) << 16)

#define GPU_ABI_VERSION UINT32_C(0x00010000)
#define GPU_CAP_FIFO_DEPTH_MASK UINT32_C(0xff)
#define GPU_STATUS_FIFO_LEVEL_SHIFT 8u
#define GPU_STATUS_FIFO_LEVEL_MASK (UINT32_C(0x1f) << GPU_STATUS_FIFO_LEVEL_SHIFT)
#define GPU_ERROR_MASK UINT32_C(0x7f)
#define GPU_IRQ_MASK UINT32_C(0x7f)
#define GPU_CMD_INDEX_MASK UINT32_C(0x7f)
#define GPU_CMD_RAW_READ (UINT32_C(1) << 7)
#define GPU_CMD_OP_SHIFT 8u
#define GPU_CMD_OP_MASK (UINT32_C(0xf) << GPU_CMD_OP_SHIFT)
#define GPU_DIAG_SNAPSHOT_REQUEST UINT32_C(1)
#define GPU_CLEAR_RGB565_SHIFT 16u
#define GPU_CLEAR_RGB565_MASK UINT32_C(0xffff0000)
#define GPU_RENDER_Z_COMPARE_SHIFT 13u
#define GPU_RENDER_Z_COMPARE_MASK (UINT32_C(7) << GPU_RENDER_Z_COMPARE_SHIFT)
#define GPU_TEX_W_LOG2_SHIFT 8u
#define GPU_TEX_H_LOG2_SHIFT 12u
#define GPU_TEX_U_WRAP_SHIFT 16u
#define GPU_TEX_V_WRAP_SHIFT 18u
#define GPU_TEX_BASE_SHIFT 32u
#define GPU_TEX_LOG2_MASK UINT32_C(0xf)
#define GPU_TEX_WRAP_MASK UINT32_C(3)
#define GPU_PALETTE_BASE_MASK UINT32_C(0xffff)
#define GPU_PALETTE0_BASE UINT16_C(0x0c80)
#define GPU_PALETTE1_BASE UINT16_C(0x0c88)

typedef enum {
    GPU_OP_RAW = 0,
    GPU_OP_FLUSH = 1,
    GPU_OP_PRESENT = 2,
    GPU_OP_CLEAR = 3
} gpu_op_t;

typedef enum {
    GPU_OK = 0,
    GPU_TIMEOUT = -1,
    GPU_REJECTED = -2,
    GPU_EXEC_FAILED = -3
} gpu_result_t;

typedef struct {
    void *context;
    uint32_t (*read32)(void *context, uint32_t offset);
    void (*write32)(void *context, uint32_t offset, uint32_t value);
    void (*io_barrier)(void *context);
} gpu_mmio_ops_t;

static inline uint32_t gpu_pack_commit(gpu_op_t op, uint8_t raw_read, uint8_t index)
{
    return (((uint32_t)op << GPU_CMD_OP_SHIFT) & GPU_CMD_OP_MASK) |
           (raw_read ? GPU_CMD_RAW_READ : 0u) | (index & GPU_CMD_INDEX_MASK);
}

static inline uint64_t gpu_pack_vertex(uint16_t x, uint16_t y, uint16_t z, uint16_t q)
{
    return (uint64_t)x | ((uint64_t)y << 16) | ((uint64_t)z << 32) | ((uint64_t)q << 48);
}

static inline uint64_t gpu_pack_tex0(uint16_t base, uint8_t w_log2, uint8_t h_log2,
                                    uint8_t wrap_u, uint8_t wrap_v,
                                    uint8_t palette_slot, uint8_t enable)
{
    return ((uint64_t)base << GPU_TEX_BASE_SHIFT) |
           ((w_log2 & GPU_TEX_LOG2_MASK) << GPU_TEX_W_LOG2_SHIFT) |
           ((h_log2 & GPU_TEX_LOG2_MASK) << GPU_TEX_H_LOG2_SHIFT) |
           ((wrap_u & GPU_TEX_WRAP_MASK) << GPU_TEX_U_WRAP_SHIFT) |
           ((wrap_v & GPU_TEX_WRAP_MASK) << GPU_TEX_V_WRAP_SHIFT) |
           (palette_slot ? GPU_TEX_PALETTE_SLOT : 0u) | (enable ? GPU_TEX_ENABLE : 0u);
}

static inline uint32_t gpu_pack_palette(uint16_t base)
{
    return (uint32_t)base | GPU_PALETTE_LOAD;
}

static inline uint32_t gpu_pack_clear(uint32_t planes, uint16_t rgb565)
{
    return ((uint32_t)rgb565 << GPU_CLEAR_RGB565_SHIFT) | planes;
}

static inline int gpu_seq_reached(uint32_t observed, uint32_t wanted)
{
    return (uint32_t)(observed - wanted) < UINT32_C(0x80000000);
}

/* 超时按各阶段的最大轮询次数指定。调用方串行化提交和结果消费。 */
static inline gpu_result_t gpu_submit_command(const gpu_mmio_ops_t *io, uint32_t commit,
                                               uint64_t data, int stage_data,
                                               uint32_t polls, uint32_t *seq)
{
    void *ctx = io->context;
    while (polls != 0u) {
        uint32_t before;
        uint32_t accepted;
        --polls;
        if (!(io->read32(ctx, GPU_REG_STATUS) & GPU_STATUS_INIT_DONE))
            continue;

        before = io->read32(ctx, GPU_REG_ACCEPT_SEQ);
        io->write32(ctx, GPU_REG_ERROR_STATUS, GPU_ERROR_BAD_MMIO | GPU_ERROR_FIFO_FULL |
                    GPU_ERROR_BAD_CMD | GPU_ERROR_BAD_Z_MODE | GPU_ERROR_NOT_READY);
        if (stage_data) {
            io->write32(ctx, GPU_REG_CMD_DATA_LO, (uint32_t)data);
            io->write32(ctx, GPU_REG_CMD_DATA_HI, (uint32_t)(data >> 32));
        }
        io->io_barrier(ctx);
        io->write32(ctx, GPU_REG_CMD_COMMIT, commit);
        io->io_barrier(ctx);
        accepted = io->read32(ctx, GPU_REG_ACCEPT_SEQ);
        if (accepted == before + UINT32_C(1)) {
            *seq = accepted;
            return GPU_OK;
        }
        if (io->read32(ctx, GPU_REG_ERROR_STATUS) & GPU_ERROR_FIFO_FULL)
            continue;
        return GPU_REJECTED;
    }
    return GPU_TIMEOUT;
}

static inline gpu_result_t gpu_wait_seq(const gpu_mmio_ops_t *io, uint32_t seq, uint32_t polls)
{
    void *ctx = io->context;
    while (polls != 0u) {
        --polls;
        if (gpu_seq_reached(io->read32(ctx, GPU_REG_CMD_SEQ), seq)) {
            io->io_barrier(ctx);
            if (io->read32(ctx, GPU_REG_EXEC_ERR_SEQ) == seq &&
                io->read32(ctx, GPU_REG_EXEC_ERR_CODE) != 0u)
                return GPU_EXEC_FAILED;
            return GPU_OK;
        }
    }
    return GPU_TIMEOUT;
}

static inline gpu_result_t gpu_submit_raw(const gpu_mmio_ops_t *io, uint8_t index,
                                          uint64_t data, uint32_t polls, uint32_t *seq)
{
    if (index > GPU_CMD_INDEX_MASK)
        return GPU_REJECTED;
    return gpu_submit_command(io, gpu_pack_commit(GPU_OP_RAW, 0, index), data, 1, polls, seq);
}

static inline gpu_result_t gpu_read_core(const gpu_mmio_ops_t *io, uint8_t index,
                                         uint32_t polls, uint64_t *data)
{
    uint32_t seq;
    uint32_t lo, hi;
    gpu_result_t result;
    if (index > GPU_CMD_INDEX_MASK)
        return GPU_REJECTED;
    result = gpu_submit_command(io, gpu_pack_commit(GPU_OP_RAW, 1, index), 0, 0, polls, &seq);
    if (result != GPU_OK)
        return result;
    result = gpu_wait_seq(io, seq, polls);
    if (result != GPU_OK)
        return result;
    if (io->read32(io->context, GPU_REG_CMD_READ_SEQ) != seq)
        return GPU_EXEC_FAILED;
    lo = io->read32(io->context, GPU_REG_CMD_READ_LO);
    hi = io->read32(io->context, GPU_REG_CMD_READ_HI);
    *data = ((uint64_t)hi << 32) | lo;
    return GPU_OK;
}

static inline gpu_result_t gpu_run_action(const gpu_mmio_ops_t *io, gpu_op_t op,
                                          uint32_t data, uint32_t action_reg, uint32_t polls)
{
    uint32_t seq;
    gpu_result_t result = gpu_submit_command(io, gpu_pack_commit(op, 0, 0), data,
                                             op == GPU_OP_CLEAR, polls, &seq);
    if (result != GPU_OK)
        return result;
    result = gpu_wait_seq(io, seq, polls);
    if (result != GPU_OK)
        return result;
    return io->read32(io->context, action_reg) == seq ? GPU_OK : GPU_EXEC_FAILED;
}

static inline gpu_result_t gpu_clear(const gpu_mmio_ops_t *io, uint32_t planes,
                                     uint16_t rgb565, uint32_t polls)
{
    if ((planes & ~(GPU_CLEAR_COLOR | GPU_CLEAR_Z)) != 0u || planes == 0u)
        return GPU_REJECTED;
    return gpu_run_action(io, GPU_OP_CLEAR, gpu_pack_clear(planes, rgb565), GPU_REG_CLEAR_SEQ, polls);
}

static inline gpu_result_t gpu_flush(const gpu_mmio_ops_t *io, uint32_t polls)
{
    return gpu_run_action(io, GPU_OP_FLUSH, 0, GPU_REG_FLUSH_SEQ, polls);
}

static inline gpu_result_t gpu_present(const gpu_mmio_ops_t *io, uint32_t polls)
{
    return gpu_run_action(io, GPU_OP_PRESENT, 0, GPU_REG_PRESENT_SEQ, polls);
}
#endif
