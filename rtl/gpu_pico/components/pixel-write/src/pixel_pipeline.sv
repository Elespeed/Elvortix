`default_nettype none

// Spec-ref: unit_006_pixel_pipeline.md
// Spec-ref: unit_005.06_hiz_block_metadata.md `4c168133e627c4f6` 2026-04-13
//
// Pixel Pipeline — Top-Level Module (UNIT-006)
//
// Processes rasterized fragments through:
//   Stage 0a: Stipple test (combinational)
//   Stage 0b: Depth range test + early Z-test (Z-buffer read)
//   Stage 1-3: Texture cache lookup + NEAREST sampling + promote
//   Output:   Fragment data to UNIT-010 (Color Combiner)
//
// Post-combiner stages (dither, FB/Z write) are also managed here.
// Alpha blending is handled by CC pass 1 (the final/blend pass; no
// dedicated alpha blend unit).
// The color combiner (UNIT-010) is instantiated externally in gpu_top.sv;
// this module receives the CC result via cc_in_* ports.
//
// Color framebuffer reads (DST_COLOR) and writes flow through UNIT-013
// (Color Tile Cache) using a tile_idx + pixel_off address; UNIT-013 owns
// arbiter port 1 and absorbs SDRAM round-trips on hits.
//
// Pipeline structure (Phase-2 decoupled front end):
//   S0 ACCEPT/EARLY-Z  -> accept fragment + stipple/range (comb), issue Z
//                         read (skip if bypass), Z compare + kill decision.
//   S1 TEXTURE         -> wrap texture_sampler (skip if no sampler enabled).
//   S2 DST-READ        -> color-cache read for CC pass-1 dst_color (skip if
//                         no blend); non-blend fragments skid straight through.
//   Writeback (WB_*)   -> feed fragment + dst_color to the color combiner
//                         (2-pass), await the result, then write color cache
//                         + Z-buffer + Hi-Z metadata.
//
// Each front-end stage holds one fragment record in a depth-1 skid and hands
// it downstream via a valid/ready handshake that wraps the existing variable-
// latency sampler/cache handshakes.  Phase 2 keeps a single fragment in flight
// (S0 will not accept until the prior fragment drains through writeback);
// fragment overlap + the same-pixel hazard scoreboard arrive in Phase 3.
//
// See: UNIT-006 (Pixel Pipeline), UNIT-011 (Texture Sampler),
//      UNIT-013 (Color Tile Cache),
//      INT-010 (GPU Register Map), INT-014 (Texture Memory Layout)

module pixel_pipeline (
    input  wire         clk,              // 100 MHz core clock
    input  wire         rst_n,            // Active-low synchronous reset

    // ====================================================================
    // Fragment Input (from UNIT-005 Rasterizer)
    // ====================================================================
    input  wire         frag_valid,       // Fragment data valid
    output wire         frag_ready,       // Pipeline ready to accept fragment

    input  wire [9:0]   frag_x,           // Fragment X position
    input  wire [9:0]   frag_y,           // Fragment Y position
    input  wire [15:0]  frag_z,           // Fragment depth (16-bit unsigned)

    // Interpolated UV coordinates (TEX0 only, Q4.12)
    input  wire [15:0]  frag_u0,          // TEX0 U coordinate
    input  wire [15:0]  frag_v0,          // TEX0 V coordinate

    // Per-pixel level-of-detail from rasterizer (UNIT-005)
    input  wire [7:0]   frag_lod,         // UQ4.4: mip level [7:4], blend weight [3:0]

    // Interpolated vertex colors (already Q4.12 from rasterizer)
    input  wire [63:0]  frag_shade0,      // SHADE0 RGBA Q4.7 (low 11 bits)
    input  wire [63:0]  frag_shade1,      // SHADE1 RGBA Q4.7 (low 11 bits)

    // ====================================================================
    // Register Configuration (from UNIT-003 Register File)
    // ====================================================================
    input  wire [31:0]  reg_render_mode,  // RENDER_MODE register
    input  wire [31:0]  reg_z_range,      // Z_RANGE register
    input  wire [63:0]  reg_stipple,      // STIPPLE_PATTERN register
    input  wire [63:0]  reg_tex0_cfg,     // TEX0_CFG register (full 64-bit)
    input  wire [31:0]  reg_fb_config,    // FB_CONFIG register
    input  wire [31:0]  reg_fb_control,   // FB_CONTROL register
    input  wire [63:0]  reg_cc_mode,      // CC_MODE register (for dst-color decode)

    // Palette load triggers (from UNIT-003) routed through to UNIT-011.
    input  wire         palette0_load_trigger,
    input  wire [15:0]  palette0_base_addr,
    input  wire         palette1_load_trigger,
    input  wire [15:0]  palette1_base_addr,

    // ====================================================================
    // Output to UNIT-010 (Color Combiner)
    // ====================================================================
    output reg          cc_valid,         // Color combiner input valid
    output reg  [63:0]  cc_tex_color0,    // TEX_COLOR0 Q4.7 RGBA (low 11 bits)
    output reg  [63:0]  cc_shade0,        // SHADE0 Q4.7 RGBA passthrough
    output reg  [63:0]  cc_shade1,        // SHADE1 Q4.7 RGBA passthrough
    output reg  [9:0]   cc_frag_x,        // Fragment X passthrough
    output reg  [9:0]   cc_frag_y,        // Fragment Y passthrough
    output reg  [15:0]  cc_frag_z,        // Fragment Z passthrough

    // Promoted destination color for CC pass 1 (final/blend pass).
    // Q4.7 RGBA packed as {R[63:48], G[47:32], B[31:16], A[15:0]} (low 11 bits).
    // Read from framebuffer via fb_promote during the S2 DST-read stage,
    // then held stable for CC consumption.
    output wire [63:0]  cc_dst_color,     // Promoted dst for CC pass 1

    // ====================================================================
    // Input from UNIT-010 (Color Combiner result)
    // ====================================================================
    input  wire         cc_in_valid,      // CC output valid
    output wire         cc_in_ready,      // Ready to accept CC result
    input  wire [63:0]  cc_in_color,      // CC combined RGBA Q4.7 (low 11 bits)
    input  wire [15:0]  cc_in_frag_x,     // Fragment X from CC passthrough
    input  wire [15:0]  cc_in_frag_y,     // Fragment Y from CC passthrough
    input  wire [15:0]  cc_in_frag_z,     // Fragment Z from CC passthrough

    // ====================================================================
    // Z-Buffer Cache Interface (via zbuf_tile_cache)
    // ====================================================================
    output wire         zbuf_read_req,    // Z-buffer read request
    output wire [13:0]  zbuf_read_tile_idx, // Tile index for cache lookup
    output wire [3:0]   zbuf_read_pixel_off, // Pixel offset within tile
    input  wire [15:0]  zbuf_read_data,   // Z-buffer read value
    input  wire         zbuf_read_valid,  // Z-buffer read data valid
    input  wire         zbuf_ready,       // Z-buffer cache ready

    output wire         zbuf_write_req,   // Z-buffer write request
    output wire [13:0]  zbuf_write_tile_idx, // Tile index for cache write
    output wire [3:0]   zbuf_write_pixel_off, // Pixel offset within tile
    output wire [15:0]  zbuf_write_data,  // Z-buffer write data

    // ====================================================================
    // Color Tile Cache Interface (UNIT-013, owns arbiter port 1)
    // ====================================================================
    // Color writes and DST_COLOR reads use tile_idx + pixel_off addressing;
    // UNIT-013 internally computes the SDRAM byte address from FB_CONFIG.

    // Color write port (post-CC framebuffer write)
    output wire         color_wr_req,        // Assert to issue a color write
    output wire [13:0]  color_wr_tile_idx,   // 14-bit tile index
    output wire [3:0]   color_wr_pixel_off,  // Sub-tile pixel index (0..15)
    output wire [15:0]  color_wr_data,       // RGB565 pixel data

    // Color read port (DST_COLOR for CC pass 1 alpha blend)
    output wire         color_rd_req,        // Assert to issue a color read
    output wire [13:0]  color_rd_tile_idx,   // 14-bit tile index
    output wire [3:0]   color_rd_pixel_off,  // Sub-tile pixel index (0..15)
    input  wire [15:0]  color_rd_data,       // RGB565 readback from cache
    input  wire         color_rd_valid,      // Read data valid (1 cy pulse)

    // Cache status
    input  wire         color_wr_ready,      // 1 cy pulse when write commits
    input  wire         color_cache_ready,   // High when cache can accept a request

    // ====================================================================
    // Texture SDRAM Interface (Port 3 master via UNIT-007 Memory Arbiter)
    //
    // The texture_sampler assembly module owns this port; pixel_pipeline.sv
    // simply forwards the master signals to gpu_top's port-3 sharing FSM.
    // ====================================================================
    input  wire         tex0_cache_inv,   // Invalidate TEX0 index cache

    output wire         tex_sram_req,     // SRAM burst request (R/W)
    output wire         tex_sram_we,      // 1=write (palette read-only today, always 0)
    output wire [23:0]  tex_sram_addr,    // SRAM burst start address (word addr)
    output wire [31:0]  tex_sram_wdata,   // Single-word write data (unused)
    output wire [7:0]   tex_sram_burst_len, // Burst length (16-bit words)
    output wire [15:0]  tex_sram_burst_wdata, // Burst write word (unused)
    input  wire [15:0]  tex_sram_burst_rdata,     // 16-bit burst read data
    input  wire         tex_sram_burst_data_valid, // Burst data valid
    input  wire         tex_sram_ack,     // Burst complete
    input  wire         tex_sram_ready,   // Arbiter ready for new request

    // ====================================================================
    // Hi-Z Metadata Update (to UNIT-005.06 raster_hiz_meta via gpu_top)
    // ====================================================================
    output wire         hiz_wr_en,        // Hi-Z write enable (on Z-write)
    output wire [13:0]  hiz_wr_tile_index,// 14-bit tile index for metadata
    output wire  [8:0]  hiz_wr_new_z,     // written_z[15:7] (9-bit min_z bucket)

    // ====================================================================
    // Pipeline Status
    // ====================================================================
    output wire         pipeline_empty    // No fragments in flight
);

    // ====================================================================
    // RENDER_MODE Field Extraction
    // ====================================================================

    wire        stipple_en       = reg_render_mode[0];
    wire        z_test_en        = reg_render_mode[1];
    // reg_render_mode[4:2] is reserved (was alpha_blend_mode; blending is
    // now controlled by the CC_MODE pass-1 fields and decoded via
    // dst_color_needed).
    wire        dither_en        = reg_render_mode[5];
    wire        z_write_en       = reg_render_mode[6];
    wire        color_write_en   = reg_render_mode[7];
    wire [2:0]  z_compare        = reg_render_mode[15:13];

    // ====================================================================
    // CC_MODE Pass-1 Field Decode: does the final pass consume DST_COLOR?
    // ====================================================================
    // Alpha blending now lives in CC_MODE cycle 1 (pass 1, the final pass).
    // Each 4-bit cycle-1 selector position (except the RGB C slot, which
    // uses CcRgbCSourceE and cannot encode DST_COLOR) is compared against
    // CcSourceE::CcDstColor = 4'd9.  If any matches, the pipeline must fetch
    // the framebuffer pixel (S2 DST-read) so pass 1 can blend.
    localparam [3:0] CC_DST_COLOR_SEL = 4'd9;
    wire dst_color_needed =
        (reg_cc_mode[35:32] == CC_DST_COLOR_SEL) |  // c1_rgb_a
        (reg_cc_mode[39:36] == CC_DST_COLOR_SEL) |  // c1_rgb_b
        (reg_cc_mode[47:44] == CC_DST_COLOR_SEL) |  // c1_rgb_d
        (reg_cc_mode[51:48] == CC_DST_COLOR_SEL) |  // c1_alpha_a
        (reg_cc_mode[55:52] == CC_DST_COLOR_SEL) |  // c1_alpha_b
        (reg_cc_mode[59:56] == CC_DST_COLOR_SEL) |  // c1_alpha_c
        (reg_cc_mode[63:60] == CC_DST_COLOR_SEL);   // c1_alpha_d

    // ====================================================================
    // FB_CONFIG Field Extraction
    // ====================================================================
    //
    // The framebuffer base address is consumed by UNIT-012 (Z) and
    // UNIT-013 (color) directly; UNIT-006 only needs the width to
    // derive tile indices.

    wire [3:0]  fb_width_log2 = reg_fb_config[19:16];

    // ====================================================================
    // Suppress unused signal warnings for ports not yet connected
    // ====================================================================

    /* verilator lint_off UNUSEDSIGNAL */
    // The full TEX0_CFG value is forwarded to the texture_sampler; the
    // pipeline only consults the ENABLE bit directly, so the rest of the
    // 64-bit register comes in via the unused-marker below for lint hygiene.
    wire [62:0] _unused_tex0_cfg = reg_tex0_cfg[63:1];
    // LOD lane no longer consumed; latched for diagnostic visibility only.
    wire [7:0]  _unused_frag_lod = lat_frag_lod;
    wire [23:0] _unused_render_mode_bits = {reg_render_mode[31:16],
                                            reg_render_mode[12:8],
                                            reg_render_mode[4:2]};
    wire [27:0] _unused_fb_cfg_bits = {reg_fb_config[31:20], reg_fb_config[15:0]};
    wire [31:0] _unused_fb_ctrl = reg_fb_control;
    // CC_MODE pass-0 fields [31:0] are consumed by the color combiner (in
    // gpu_top), not here.  The pass-1 RGB C selector [43:40] uses
    // CcRgbCSourceE and cannot encode DST_COLOR, so the dst_color_needed
    // decode skips it.  Mark both ranges unused within this module.
    wire [35:0] _unused_cc_mode = {reg_cc_mode[43:40], reg_cc_mode[31:0]};
    wire [5:0]  _unused_cc_in_x_hi = cc_in_frag_x[15:10];
    wire [5:0]  _unused_cc_in_y_hi = cc_in_frag_y[15:10];
    // Alpha channel from CC output is not used post-blend (CC pass 1
    // handles blending; only RGB goes to dither and FB write).
    wire [15:0] _unused_post_cc_alpha = post_cc_color[15:0];
    // post_cc_x/y now feed only the Hi-Z tile index ([9:2]); their low 2 bits
    // are no longer read here (dither x/y come from the passthrough wb_dither_*
    // registers instead).  Sink them for lint hygiene.
    wire [3:0]  _unused_post_cc_xy_lo = {post_cc_x[1:0], post_cc_y[1:0]};
    // lat_z_bypass is latched for future use (Z-write-after-bypass path)
    // but not yet read in the current FSM.
    /* verilator lint_on UNUSEDSIGNAL */

    // ====================================================================
    // Decoupled Front-End Pipeline (Phase 2)
    // ====================================================================
    // The front end is split into three decoupled stages, each holding at
    // most one fragment record in a depth-1 skid register and advancing via
    // a valid/ready handshake that wraps the existing variable-latency
    // sampler/cache handshakes:
    //
    //   S0 ACCEPT / EARLY-Z  — combinational stipple + range, drive the
    //                          Z-cache read, own the Z compare + kill.
    //                          (replaces PP_IDLE / PP_Z_READ / PP_Z_WAIT)
    //   S1 TEXTURE           — wraps texture_sampler (II=5, internally
    //                          pipelined).  Non-textured fragments skid
    //                          straight through.
    //                          (replaces PP_TEX_LOOKUP / READ / WAIT)
    //   S2 DST-READ          — color-cache read for blend DST_COLOR; only
    //                          entered when need_dst, otherwise skids
    //                          straight through.
    //                          (replaces PP_FB_READ / PP_FB_WAIT)
    //
    // The S2 output hands the fragment to the existing CC-emit + writeback
    // path (unchanged from Phase 1).
    //
    // *** Phase 2 serialization (temporary) ***
    // Overlap is NOT yet enabled.  S0 refuses a new fragment until the
    // previous fragment has fully drained through the CC and writeback
    // (pipeline_empty).  This keeps a single fragment in flight, so the
    // per-stage skids exercise the new handshake plumbing while the cycle
    // timing and pixel output stay bit-identical to Phase 1.  The hazard
    // scoreboard that lifts this restriction is Phase 3.

    // Per-stage sub-FSM states.  Each stage owns the wrapper FSM for its
    // variable-latency resource and a skid-occupancy bit (S{n}_full).

    // S0: accept fragment, issue Z read (or bypass), compare, decide kill.
    typedef enum logic [1:0] {
        S0_ACCEPT = 2'd0,   // Idle/accept: latch fragment, run comb tests
        S0_ZREAD  = 2'd1,   // Hold Z-cache read request until accepted
        S0_ZWAIT  = 2'd2    // Wait for Z read data, compare, decide kill
    } s0_state_t;

    // S1: texture-sampler handshake (skip when no sampler enabled).
    typedef enum logic [1:0] {
        S1_ISSUE = 2'd0,    // Drive ts_frag_valid until sampler accepts
        S1_WAIT  = 2'd1     // Wait for ts_texel_valid (miss/palette resolve)
    } s1_state_t;

    // S2: color-cache DST_COLOR read (skip when !need_dst).
    typedef enum logic [1:0] {
        S2_ISSUE = 2'd0,    // Hold color-cache read request until accepted
        S2_WAIT  = 2'd1     // Wait for color_rd_valid (DST_COLOR readback)
    } s2_state_t;

    // Back-end writeback FSM (unchanged Phase-1 tail): feed the fragment to
    // the color combiner, await its result, then write color + Z buffers.
    // Driven by the S2 hand-off (emit_fire); under Phase-2 serialization it
    // owns the single in-flight fragment from emit through Z-write.
    typedef enum logic [2:0] {
        WB_IDLE    = 3'd0,   // Waiting for an S2 hand-off
        WB_CC_EMIT = 3'd1,   // Drive color combiner inputs
        WB_CC_WAIT = 3'd2,   // Wait for the 2-pass CC result
        WB_WRITE   = 3'd3,   // Write color tile cache
        WB_Z_WRITE = 3'd4    // Write Z-buffer + Hi-Z metadata
    } wb_state_t;

    s0_state_t s0_state;
    s0_state_t s0_state_next;
    s1_state_t s1_state;
    s1_state_t s1_state_next;
    s2_state_t s2_state;
    s2_state_t s2_state_next;
    wb_state_t wb_state;
    wb_state_t wb_state_next;

    // Skid-register occupancy bits — one fragment record per stage boundary.
    reg s0_full;   // S0 holds a fragment being early-Z processed
    reg s1_full;   // S1 holds a fragment in the texture stage
    reg s2_full;   // S2 holds a fragment in the DST-read stage

    // Per-stage "done" (record resolved, ready to hand downstream) and the
    // downstream-accept handshake.  A stage advances its fragment into the
    // next skid when it is done AND the next skid is free (or advancing).
    wire s0_done;  // S0 resolved (Z compare / bypass complete)
    wire s1_done;  // S1 resolved (texel captured or no sampler)
    wire s2_done;  // S2 resolved (dst read captured or no blend)

    // emit_fire: S2 hands its fragment to the CC-emit + writeback path this
    // cycle.  With Phase-2 serialization the emit/writeback path is always
    // free for the single in-flight fragment, so this is simply s2_done.
    wire emit_fire;

    // Whether the S1-resident fragment needs the sampler.  any_tex_enabled is
    // register-derived and constant across a render, so it is the same for
    // every fragment; named here as the S1 record's view of it.
    wire s1_any_tex;

    // ====================================================================
    // Tiled Framebuffer Address Calculation (UNIT-006 §Tiled Framebuffer)
    // ====================================================================
    // 4×4 block-tiled layout (shared by Z-buffer and color buffer):
    //   block_x   = x >> 2
    //   block_y   = y >> 2
    //   local_x   = x & 3
    //   local_y   = y & 3
    //   tile_idx  = (block_y << (WIDTH_LOG2 - 2)) | block_x
    //   pixel_off = local_y * 4 + local_x
    //
    // Byte-address composition (base + tile_idx*32 + pixel_off*2) lives
    // inside the tile caches (UNIT-012 for Z, UNIT-013 for color).
    // UNIT-006 only emits tile_idx + pixel_off.

    wire [7:0]  tile_block_x    = frag_x[9:2];
    wire [7:0]  tile_block_y    = frag_y[9:2];
    wire [1:0]  tile_local_x    = frag_x[1:0];
    wire [1:0]  tile_local_y    = frag_y[1:0];
    wire [3:0]  tile_blocks_log2 = (fb_width_log2 >= 4'd2)
                                 ? (fb_width_log2 - 4'd2) : 4'd0;
    /* verilator lint_off UNUSEDSIGNAL */
    // Upper bits of the 24-bit shift result are not consumed: only the
    // 14-bit tile_idx field flows downstream to the tile caches.
    wire [23:0] tile_block_idx  = ({16'b0, tile_block_y} << tile_blocks_log2)
                                | {16'b0, tile_block_x};
    /* verilator lint_on UNUSEDSIGNAL */

    // ====================================================================
    // Fragment Record (rides the per-stage skids S0 -> S1 -> S2 -> emit)
    // ====================================================================
    // With Phase-2 serialization exactly one fragment is in flight, so the
    // record lives in a single set of registers that the stages advance
    // through (rather than N independent skid copies).  The fields are the
    // ~410-bit record named in the plan:
    //   x, y, z, tile_idx, pixel_off, shade0/1, u0/v0/u1/v1,
    //   z_bypass, kill, need_dst  (+ the captured write-enable strobes and
    //   the S1 texel / S2 dst-color results).
    //
    // Tile cache addressing — shared between the Z-buffer cache and the
    // color buffer cache.
    reg  [13:0] tile_idx_reg;     // tile_block_idx[13:0]
    reg  [3:0]  pixel_off_reg;    // {local_y[1:0], local_x[1:0]}

    reg  [9:0]   lat_x;
    reg  [9:0]   lat_y;
    reg  [15:0]  lat_z;
    reg  [63:0]  lat_shade0;
    reg  [63:0]  lat_shade1;
    /* verilator lint_off UNUSEDSIGNAL */
    reg          lat_z_bypass;  // Latched for future Z-write-after-bypass path
    /* verilator lint_on UNUSEDSIGNAL */

    // Record control bits captured at S0 accept and carried forward so the
    // writeback path (after the CC) sees the values that belong to this
    // fragment.  z_write_en / color_write_en feed the passthrough register;
    // need_dst selects whether S2 performs the DST_COLOR read; kill records a
    // stipple / range / early-Z discard and masks all downstream writes.
    reg          lat_z_write_en;
    reg          lat_color_write_en;
    reg          lat_need_dst;
    reg          lat_kill;

    // ====================================================================
    // CC Passthrough Shift Register (Phase 1: de-throttle)
    // ====================================================================
    // With cc_in_ready tied high the color_combiner streams with a constant
    // 4-cycle latency (two-pass: 4 internal register stages).  The CC
    // already passes frag_x/y/z through, but the remaining non-CC record
    // fields (tile/pixel address, write enables, dither coordinates, and the
    // forward-looking kill/need_dst flags) must be delayed by the same 4
    // cycles so they line up with the combiner's out_frag_valid at writeback.
    //
    // Field packing (LSB..MSB) for each shift-register stage:
    //   [13:0]  tile_idx        (color/Z write tile index)
    //   [17:14] pixel_off       (sub-tile pixel index)
    //   [21:18] dither x[3:0]
    //   [25:22] dither y[3:0]
    //   [26]    z_write_en      (captured at emit)
    //   [27]    color_write_en  (captured at emit)
    //   [28]    kill            (early-Z / stipple / range fail; 0 in Phase 1)
    //   [29]    need_dst        (dst_color_needed at emit; forward-looking)
    localparam int PT_W = 30;

    // Number of CC propagation stages.  Matches the color_combiner's
    // internal register-stage count (two passes x two stages = 4).
    localparam int PT_STAGES = 4;

    // pt[0] mirrors cc_valid (the CC input strobe); pt[1..PT_STAGES] are the
    // propagation stages that match the CC's internal register stages, so
    // pt_valid[PT_STAGES] / pt_data[PT_STAGES] are aligned with the CC's
    // out_frag_valid.
    reg  [PT_W-1:0]      pt_data  [0:PT_STAGES];
    reg  [PT_STAGES:0]   pt_valid;

    // Combinational view of the aligned passthrough output (= pt last stage).
    wire [13:0] pt_tile_idx       = pt_data[PT_STAGES][13:0];
    wire [3:0]  pt_pixel_off      = pt_data[PT_STAGES][17:14];
    wire [3:0]  pt_dither_x       = pt_data[PT_STAGES][21:18];
    wire [3:0]  pt_dither_y       = pt_data[PT_STAGES][25:22];
    wire        pt_z_write_en     = pt_data[PT_STAGES][26];
    wire        pt_color_write_en = pt_data[PT_STAGES][27];
    wire        pt_kill           = pt_data[PT_STAGES][28];
    wire        pt_need_dst       = pt_data[PT_STAGES][29];

    // need_dst is carried for record completeness / forward-looking phases;
    // Phase 1 writeback does not consult it (the dst read happened in the
    // sequential front end).  Sink it to keep lint quiet.
    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_pt_need_dst = pt_need_dst;
    /* verilator lint_on UNUSEDSIGNAL */

    // ====================================================================
    // Writeback Latch Registers (captured when the CC result arrives)
    // ====================================================================
    // Latched together with post_cc_* on cc_in_valid in WB_CC_WAIT, then
    // consumed by the WB_WRITE / WB_Z_WRITE states (which run afterwards),
    // mirroring how post_cc_* is latched-then-used.

    reg  [13:0]  wb_tile_idx;
    reg  [3:0]   wb_pixel_off;
    reg  [3:0]   wb_dither_x;
    reg  [3:0]   wb_dither_y;
    reg          wb_z_write_en;
    reg          wb_color_write_en;
    reg          wb_kill;

    // ====================================================================
    // Post-CC Registers (captured from color combiner output)
    // ====================================================================

    reg  [63:0]  post_cc_color;
    reg  [9:0]   post_cc_x;          // Used: [9:2] for Hi-Z tile index; [1:0] unused
    reg  [9:0]   post_cc_y;          // Used: [9:2] for Hi-Z tile index; [1:0] unused
    reg  [15:0]  post_cc_z;

    // Bits [9:2] used by Hi-Z tile index; dither x/y now come from the
    // passthrough (wb_dither_*), so post_cc_x/y[1:0] are unused (sunk above).

    // ====================================================================
    // Stage 0a: Stipple Test (combinational)
    // ====================================================================

    wire stipple_discard;

    stipple u_stipple (
        .frag_x          (frag_x[2:0]),
        .frag_y          (frag_y[2:0]),
        .stipple_en      (stipple_en),
        .stipple_pattern (reg_stipple),
        .discard         (stipple_discard)
    );

    // ====================================================================
    // Stage 0b: Early Z-Test (combinational, fed with Z-buffer read data)
    // ====================================================================

    wire range_pass;
    wire z_test_pass;
    wire z_bypass;

    // Z-buffer data register (latched when zbuf_read_valid)
    reg [15:0] zbuf_data_lat;

    // Use incoming zbuf_read_data directly for the Z comparison in
    // S0_ZWAIT (zbuf_data_lat is still the stale accept-cycle init value
    // at that point; the registered update arrives one cycle too late).
    wire [15:0] zbuf_compare_z = (zbuf_read_valid) ? zbuf_read_data
                                                   : zbuf_data_lat;

    early_z u_early_z (
        .fragment_z   (lat_z),
        .zbuffer_z    (zbuf_compare_z),
        .z_range_min  (reg_z_range[15:0]),
        .z_range_max  (reg_z_range[31:16]),
        .z_test_en    (z_test_en),
        .z_compare    (z_compare),
        .range_pass   (range_pass),
        .z_test_pass  (z_test_pass),
        .z_bypass     (z_bypass)
    );

    // ====================================================================
    // Texture Configuration — INDEXED8_2X2 only (UNIT-011)
    // ====================================================================
    // The full TEXn_CFG values flow into the texture_sampler assembly,
    // which decodes its own fields.  The pipeline only needs to know if
    // each sampler is enabled to decide whether to drive the request.

    wire        tex0_enable      = reg_tex0_cfg[0];
    wire        any_tex_enabled  = tex0_enable;

    // S1 record view of the (constant) sampler-enable decision.
    assign s1_any_tex = any_tex_enabled;

    // The fragment LOD lane is no longer consumed (mipmapping was removed
    // alongside the multi-format decoders).  Latch it for diagnostic
    // visibility but treat it as unused below.
    reg  [7:0]  lat_frag_lod;

    // ====================================================================
    // Texture Sampler (UNIT-011) — INDEXED8_2X2 single-sampler assembly
    // ====================================================================
    // Owns UV coord processing, the index cache, the shared 2-slot palette
    // LUT, the 2-way SDRAM port-3 arbiter, and UQ1.7 -> Q4.7 promotion.
    // Receives the latched fragment UVs and configuration; returns Q4.7
    // RGBA tex_color0.

    // Latched UV coordinates (registered in datapath FSM)
    reg [15:0] lat_u0;
    reg [15:0] lat_v0;

    wire        ts_frag_ready;
    wire        ts_texel_valid;
    wire [63:0] ts_tex_color0;

    // S1 texture wrapper: assert frag_valid while the S1 skid holds a
    // textured fragment in S1_ISSUE.  The sampler latches the request when
    // ts_frag_ready is high; S1 then advances to S1_WAIT for ts_texel_valid.
    wire ts_frag_valid = s1_full && (s1_state == S1_ISSUE) && s1_any_tex;

    texture_sampler u_texture_sampler (
        .clk                  (clk),
        .rst_n                (rst_n),
        .frag_valid           (ts_frag_valid),
        .frag_ready           (ts_frag_ready),
        .frag_u0              (lat_u0),
        .frag_v0              (lat_v0),
        .tex0_cfg             (reg_tex0_cfg),
        .tex0_cache_inv       (tex0_cache_inv),
        .palette0_load_trigger(palette0_load_trigger),
        .palette0_base_addr   (palette0_base_addr),
        .palette1_load_trigger(palette1_load_trigger),
        .palette1_base_addr   (palette1_base_addr),
        .texel_valid          (ts_texel_valid),
        .tex_color0           (ts_tex_color0),
        .sram_req             (tex_sram_req),
        .sram_we              (tex_sram_we),
        .sram_addr            (tex_sram_addr),
        .sram_wdata           (tex_sram_wdata),
        .sram_burst_len       (tex_sram_burst_len),
        .sram_burst_wdata     (tex_sram_burst_wdata),
        .sram_burst_rdata     (tex_sram_burst_rdata),
        .sram_burst_data_valid(tex_sram_burst_data_valid),
        .sram_ack             (tex_sram_ack),
        .sram_ready           (tex_sram_ready)
    );

    // Latched Q4.7 RGBA texel result from the sampler.  Captured when
    // ts_texel_valid rises (which happens at most one cycle per request).
    reg [63:0]  tex_color0_lat;

    // Default outputs when a sampler is disabled: opaque white in Q4.7
    // (1.0 = 0x080 in the low 11 bits of each lane), so MODULATE in the
    // color combiner degenerates to a passthrough.
    localparam [63:0] Q47_WHITE_OPAQUE = 64'h0080_0080_0080_0080;

    // ====================================================================
    // Framebuffer Readback Promote (for alpha blending)
    // ====================================================================

    wire [15:0] fb_r_q47, fb_g_q47, fb_b_q47;

    // Use latched FB data for promotion
    reg [15:0] fb_data_lat;

    fb_promote u_fb_promote (
        .pixel_rgb565 (fb_data_lat),
        .r_q47        (fb_r_q47),
        .g_q47        (fb_g_q47),
        .b_q47        (fb_b_q47)
    );

    // ====================================================================
    // CC Pass 1 Destination Color (promoted FB readback)
    // ====================================================================
    // The CC pass 1 (final/blend pass) uses the promoted destination color
    // from the framebuffer readback.  Alpha channel is opaque (Q4.7 0x080).
    assign cc_dst_color = {fb_r_q47, fb_g_q47, fb_b_q47, 16'h0080};

    // ====================================================================
    // Ordered Dithering (combinational)
    // ====================================================================
    // Post-CC color goes directly to dithering (blending now done in CC pass 1).

    wire [47:0] dither_input  = {post_cc_color[63:48], post_cc_color[47:32], post_cc_color[31:16]};
    wire [47:0] dither_output;

    // Dither x/y come from the CC passthrough shift register (latched into
    // wb_dither_* at writeback).  These low 4 bits equal frag_x/y[3:0] of the
    // same fragment that the CC passes through as out_frag_x/y, so this is
    // bit-identical to sourcing them from post_cc_x/y[3:0].
    dither u_dither (
        .clk       (clk),
        .rst_n     (rst_n),
        .frag_x    (wb_dither_x),
        .frag_y    (wb_dither_y),
        .color_in  (dither_input),
        .dither_en (dither_en),
        .color_out (dither_output)
    );

    // ====================================================================
    // Q4.7 to RGB565 Conversion (for framebuffer write)
    // ====================================================================
    // Matches the digital twin dither() scale-then-truncate (gs-dither /
    // gs-twin-srs dither.rs):
    //   clamped = clamp(q47_bits, 0, 128)           (Q4.7, 1.0 = 0x080)
    //   u8      = (clamped * 255 + 64) / 128          (rounded UNORM8)
    //   r5 = u8 >> 3, g6 = u8 >> 2, b5 = u8 >> 3      (RGB565 truncation)
    //
    // Each dither_output lane carries Q4.7 in the low 11 bits (sign in
    // bit 10).  Negative clamps to 0; values above 0x080 clamp to 1.0.

    wire signed [10:0] wr_r_q47 = $signed(dither_output[42:32]);
    wire signed [10:0] wr_g_q47 = $signed(dither_output[26:16]);
    wire signed [10:0] wr_b_q47 = $signed(dither_output[10:0]);

    // Clamp each channel to the UNORM Q4.7 range [0x000, 0x080].
    wire [7:0] wr_r_clamp = (wr_r_q47[10]) ? 8'd0 :
                            (wr_r_q47 > 11'sh080) ? 8'd128 :
                            wr_r_q47[7:0];
    wire [7:0] wr_g_clamp = (wr_g_q47[10]) ? 8'd0 :
                            (wr_g_q47 > 11'sh080) ? 8'd128 :
                            wr_g_q47[7:0];
    wire [7:0] wr_b_clamp = (wr_b_q47[10]) ? 8'd0 :
                            (wr_b_q47 > 11'sh080) ? 8'd128 :
                            wr_b_q47[7:0];

    // Scale Q4.7 [0,128] to UNORM8 [0,255]: (clamp * 255 + 64) >> 7.
    // x*255 == (x<<8) - x, so this stays in LUT fabric (no MULT18X18D).
    // (clamp * 255 + 64) max = 128*255+64 = 32704, fits in 16 bits.
    wire [7:0] wr_r_u8 = 8'(((16'(wr_r_clamp) << 8) - 16'(wr_r_clamp) + 16'd64) >> 7);
    wire [7:0] wr_g_u8 = 8'(((16'(wr_g_clamp) << 8) - 16'(wr_g_clamp) + 16'd64) >> 7);
    wire [7:0] wr_b_u8 = 8'(((16'(wr_b_clamp) << 8) - 16'(wr_b_clamp) + 16'd64) >> 7);

    // RGB565 truncation: r5 = u8 >> 3, g6 = u8 >> 2, b5 = u8 >> 3.
    wire [4:0] wr_r5 = wr_r_u8[7:3];
    wire [5:0] wr_g6 = wr_g_u8[7:2];
    wire [4:0] wr_b5 = wr_b_u8[7:3];

    // The Q4.7 value occupies the low 11 bits of each 16-bit dither lane;
    // the upper 5 lane bits and the truncated UNORM8 LSBs are intentionally
    // dropped by the RGB565 quantization.  Sink them to keep lint quiet.
    /* verilator lint_off UNUSEDSIGNAL */
    wire [14:0] _unused_rgb565_bits = {dither_output[47:43], dither_output[31:27],
                                       dither_output[15:11]};
    wire [7:0]  _unused_u8_lsbs     = {wr_r_u8[2:0], wr_g_u8[1:0], wr_b_u8[2:0]};
    /* verilator lint_on UNUSEDSIGNAL */

    wire [15:0] rgb565_pixel = {wr_r5, wr_g6, wr_b5};

    // ====================================================================
    // SDRAM Interface Registers
    // ====================================================================

    // Request signals are combinational, asserted while the owning stage
    // FSM is in the corresponding state.  This ensures the arbiter sees the
    // request on the same cycle the stage enters the state, avoiding one-shot
    // timing issues.
    //
    // Write data is driven combinationally (not registered) so the arbiter
    // captures the correct value on the first cycle of WB_WRITE / WB_Z_WRITE.
    // A registered copy (fb_write_data_r) would be one cycle late because
    // the non-blocking update happens at the same clock edge the arbiter
    // latches port_wdata — the arbiter would see the previous fragment's data.
    // Z-buffer READS use the front-end latched address (the read is issued in
    // the sequential front end, before the CC).  Z-buffer WRITES use the
    // passthrough-delivered address (wb_tile_idx / wb_pixel_off), latched with
    // the CC result.  In Phase 1 (sequential front end) these are equal.
    // Z-buffer READ is issued by S0 (S0_ZREAD) using the S0 record address.
    assign zbuf_read_req       = s0_full && (s0_state == S0_ZREAD);
    assign zbuf_read_tile_idx  = tile_idx_reg;
    assign zbuf_read_pixel_off = pixel_off_reg;
    // Z-buffer WRITE is issued by the writeback FSM using the passthrough-
    // delivered address (wb_*), latched with the CC result.
    assign zbuf_write_req       = (wb_state == WB_Z_WRITE) && !wb_kill;
    assign zbuf_write_tile_idx  = wb_tile_idx;
    assign zbuf_write_pixel_off = wb_pixel_off;
    assign zbuf_write_data      = post_cc_z;

    // Hi-Z metadata update — driven on the Z-write cycle so the metadata
    // store sees the same timing as the Z-buffer write.
    // Tile index = (frag_y[9:2] << (fb_width_log2 - 2)) | frag_x[9:2]
    // Each 4×4 tile covers pixels [x&~3 .. x|3], [y&~3 .. y|3].
    // frag_x/y come from the CC passthrough (out_frag_x/y -> post_cc_x/y).
    wire [3:0] hiz_tile_cols_log2 = fb_width_log2 - 4'd2;
    assign hiz_wr_en         = (wb_state == WB_Z_WRITE) && zbuf_ready && !wb_kill;
    assign hiz_wr_tile_index = ({6'b0, post_cc_y[9:2]} << hiz_tile_cols_log2)
                             | {6'b0, post_cc_x[9:2]};
    assign hiz_wr_new_z      = post_cc_z[15:7];

    // Color cache write request: asserted in WB_WRITE with color write enabled
    // and the fragment not killed.  Address is the passthrough-delivered
    // tile_idx / pixel_off (wb_*), matching the CC result timing.
    assign color_wr_req       = (wb_state == WB_WRITE) && wb_color_write_en && !wb_kill;
    assign color_wr_tile_idx  = wb_tile_idx;
    assign color_wr_pixel_off = wb_pixel_off;
    assign color_wr_data      = rgb565_pixel;
    // Color cache read request (DST_COLOR for CC pass 1): issued by S2
    // (S2_ISSUE) using the S2 record address.
    assign color_rd_req       = s2_full && (s2_state == S2_ISSUE);
    assign color_rd_tile_idx  = tile_idx_reg;
    assign color_rd_pixel_off = pixel_off_reg;

    // ====================================================================
    // Fragment Accept Logic (Phase-2 serialization)
    // ====================================================================
    // Accept a new fragment only when the whole pipeline is empty: S0 not
    // already holding a fragment AND no fragment is downstream in S1/S2 or
    // the writeback FSM.  This preserves single-fragment-in-flight behavior
    // (overlap is deferred to Phase 3), so the per-stage skids exercise the
    // new handshake plumbing without changing cycle timing or pixels.

    wire pipeline_busy = s0_full || s1_full || s2_full || (wb_state != WB_IDLE);

    assign frag_ready = (s0_state == S0_ACCEPT) && !s0_full && !pipeline_busy;

    // ====================================================================
    // CC Input Ready (Phase 1: de-throttle)
    // ====================================================================
    // cc_in_ready drives the color_combiner's out_ready (and therefore its
    // pipeline_enable).  Tie it HIGH so the CC runs as the fully-pipelined,
    // fixed-4-cycle-latency II=1 unit it already is, instead of stalling it
    // to one fragment per FSM walk.  Forward-looking (Phases 2-3) this becomes
    // "downstream skid not full".  The CC result is now recovered from the
    // combiner's own out_frag_valid (cc_in_valid) rather than the FSM state.

    assign cc_in_ready = 1'b1;

    // ====================================================================
    // Pipeline Empty Signal
    // ====================================================================
    // No fragment is in flight when every stage skid is empty and the
    // writeback FSM is idle.  Under Phase-2 serialization this is exactly the
    // condition that re-enables S0 accept (frag_ready), so it carries the same
    // meaning as the old PP_IDLE check.

    assign pipeline_empty = !pipeline_busy;

    // ====================================================================
    // Diagnostic State Probe (Verilator harness visibility)
    // ====================================================================
    // The integration harness reads `state` purely for a drain-time DIAG
    // print (it has no functional effect).  After the Phase-2 stage split
    // there is no single FSM register, so expose a coarse one-hot-ish phase
    // code that summarizes which part of the pipeline holds the in-flight
    // fragment.  Encoding (highest active stage wins):
    //   0 = empty, 1 = S0 Z path, 2 = S1 texture, 3 = S2 dst-read,
    //   4 = writeback (CC emit / wait / writes).
    reg [3:0] state /* verilator public */;

    always_comb begin
        if (wb_state != WB_IDLE) begin
            state = 4'd4;
        end else if (s2_full) begin
            state = 4'd3;
        end else if (s1_full) begin
            state = 4'd2;
        end else if (s0_full) begin
            state = 4'd1;
        end else begin
            state = 4'd0;
        end
    end

    // ====================================================================
    // Stage Resolution + Routing Handshakes (combinational)
    // ====================================================================
    // Each stage holds at most one fragment record (depth-1 skid).  A stage is
    // "done" once its variable-latency resource has resolved that record, and
    // it then hands the record to the first DOWNSTREAM stage that actually has
    // work for this fragment: a fragment with no sampler skips S1, and a
    // non-blend fragment skips S2.  Routing to the first working stage (rather
    // than walking every stage) reproduces Phase-1's branch-to-next-state
    // exactly, so the cycle count and pixels are unchanged.  Under Phase-2
    // serialization there is only ever one fragment in flight, so the chosen
    // destination skid is always free; the !full guards make the handshake
    // explicit and ready for the Phase-3 overlap.

    // Accept handshake — a new fragment enters at S0_ACCEPT.
    wire accept_fire   = frag_ready && frag_valid;
    // Killed at accept (stipple / range): consumed in place, exactly as the
    // Phase-1 PP_IDLE -> PP_IDLE discard (no slot occupied, 1 cycle).
    wire accept_kill   = stipple_discard || !range_pass;
    // A live accepted fragment that bypasses the Z read leaves S0 the cycle
    // after accept (like PP_IDLE -> PP_TEX_LOOKUP/FB_READ/CC_EMIT); one needing
    // the Z test walks into the S0_ZREAD / S0_ZWAIT sub-FSM.
    wire accept_route  = accept_fire && !accept_kill;   // route this fragment now
    wire accept_to_s0z = accept_route && !z_bypass;     // walk the Z read path
    wire accept_emit   = accept_route &&  z_bypass;     // hand off from accept

    // S0 Z-read path resolution (in S0_ZWAIT, when the Z data arrives).
    wire s0_zwait_done = s0_full && (s0_state == S0_ZWAIT) && zbuf_read_valid;
    wire s0_zpass      = s0_zwait_done &&  z_test_pass;  // Z passed -> hand off
    wire s0_zfail      = s0_zwait_done && !z_test_pass;  // Z failed -> discard
    assign s0_done     = accept_emit || s0_zpass;

    // S1 TEXTURE resolution: textured fragment resolves on ts_texel_valid; a
    // non-textured fragment never enters S1 (routed past it), so s1_done only
    // covers the resident textured case.
    assign s1_done = s1_full && (s1_state == S1_WAIT) && ts_texel_valid;

    // S2 DST-READ resolution: a blend fragment resolves on color_rd_valid; a
    // non-blend fragment never enters S2 (routed past it).
    assign s2_done = s2_full && (s2_state == S2_WAIT) && color_rd_valid;

    // Destination routing for a fragment leaving S0 (s0_done) or S1 (s1_done).
    // After S0: texture if any sampler enabled, else dst-read if blend, else
    // emit.  After S1: dst-read if blend, else emit.  These mirror the Phase-1
    // PP_IDLE / PP_Z_WAIT / PP_TEX_WAIT next-state branches.
    wire route_s0_to_s1 = s0_done &&  any_tex_enabled;
    wire route_s0_to_s2 = s0_done && !any_tex_enabled &&  dst_color_needed;
    wire route_s0_emit  = s0_done && !any_tex_enabled && !dst_color_needed;
    wire route_s1_to_s2 = s1_done &&  lat_need_dst;
    wire route_s1_emit  = s1_done && !lat_need_dst;

    // A fragment is handed to the writeback FSM (CC emit) when it leaves the
    // last front-end stage that had work for it.
    assign emit_fire = (route_s0_emit || route_s1_emit || s2_done) &&
                       (wb_state == WB_IDLE);

    // Skid load pulses — set the destination stage's full bit next cycle.
    wire load_s1 = route_s0_to_s1;
    wire load_s2 = route_s0_to_s2 || route_s1_to_s2;

    // ====================================================================
    // Stage Next-State Logic (combinational)
    // ====================================================================

    always_comb begin
        s0_state_next = s0_state;
        s1_state_next = s1_state;
        s2_state_next = s2_state;
        wb_state_next = wb_state;

        // ---- S0: ACCEPT / EARLY-Z ----
        case (s0_state)
            S0_ACCEPT: begin
                if (accept_to_s0z) begin
                    s0_state_next = S0_ZREAD;
                end
            end

            S0_ZREAD: begin
                // Hold Z read request until the arbiter accepts it.
                if (zbuf_ready) begin
                    s0_state_next = S0_ZWAIT;
                end
            end

            S0_ZWAIT: begin
                // On Z data: hand off (pass) or discard (fail); either way the
                // Z-read slot frees and S0 returns to ACCEPT.
                if (s0_zpass || s0_zfail) begin
                    s0_state_next = S0_ACCEPT;
                end
            end

            default: begin
                s0_state_next = S0_ACCEPT;
            end
        endcase

        // ---- S1: TEXTURE ----
        case (s1_state)
            S1_ISSUE: begin
                // Advance to S1_WAIT once the sampler accepts the request.
                if (s1_full && ts_frag_ready) begin
                    s1_state_next = S1_WAIT;
                end
            end

            S1_WAIT: begin
                if (s1_done) begin
                    s1_state_next = S1_ISSUE;
                end
            end

            default: begin
                s1_state_next = S1_ISSUE;
            end
        endcase

        // ---- S2: DST-READ ----
        case (s2_state)
            S2_ISSUE: begin
                // Advance to S2_WAIT once the color cache accepts the read.
                if (s2_full && color_cache_ready) begin
                    s2_state_next = S2_WAIT;
                end
            end

            S2_WAIT: begin
                if (s2_done) begin
                    s2_state_next = S2_ISSUE;
                end
            end

            default: begin
                s2_state_next = S2_ISSUE;
            end
        endcase

        // ---- Writeback: CC emit -> CC wait -> color write -> Z write ----
        case (wb_state)
            WB_IDLE: begin
                if (emit_fire) begin
                    wb_state_next = WB_CC_EMIT;
                end
            end

            WB_CC_EMIT: begin
                wb_state_next = WB_CC_WAIT;
            end

            WB_CC_WAIT: begin
                // Gate on the CC's own out_frag_valid (cc_in_valid).  With
                // cc_in_ready tied high the CC streams at a fixed 4-cycle
                // latency; out_frag_valid is 0 during warm-up and pulses once
                // for the in-flight fragment.
                if (cc_in_valid) begin
                    wb_state_next = WB_WRITE;
                end
            end

            WB_WRITE: begin
                // Issue color cache write (if enabled and not killed).  Wait
                // for color_wr_ready unless the write is skipped.
                if (!wb_color_write_en || wb_kill || color_wr_ready) begin
                    if (wb_z_write_en) begin
                        wb_state_next = WB_Z_WRITE;
                    end else begin
                        wb_state_next = WB_IDLE;
                    end
                end
            end

            WB_Z_WRITE: begin
                // Hold Z write request until the arbiter accepts it.
                if (zbuf_ready) begin
                    wb_state_next = WB_IDLE;
                end
            end

            default: begin
                wb_state_next = WB_IDLE;
            end
        endcase
    end

    // ====================================================================
    // Stage State + Skid Occupancy Registers
    // ====================================================================
    // The sub-FSM states advance combinationally above.  The per-stage skid
    // occupancy bits (s{0,1,2}_full) are set when a record is loaded into the
    // stage and cleared when it is handed downstream / discarded.  Under
    // Phase-2 serialization at most one is set at a time.

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s0_state <= S0_ACCEPT;
            s1_state <= S1_ISSUE;
            s2_state <= S2_ISSUE;
            wb_state <= WB_IDLE;
            s0_full  <= 1'b0;
            s1_full  <= 1'b0;
            s2_full  <= 1'b0;
        end else begin
            s0_state <= s0_state_next;
            s1_state <= s1_state_next;
            s2_state <= s2_state_next;
            wb_state <= wb_state_next;

            // S0 occupancy: set when an accepted live fragment needs the Z
            // read; cleared when its Z read resolves (pass or fail).
            if (accept_to_s0z) begin
                s0_full <= 1'b1;
            end else if (s0_zpass || s0_zfail) begin
                s0_full <= 1'b0;
            end

            // S1 occupancy: set on a texture-route load; cleared when the
            // textured fragment resolves and hands downstream.
            if (load_s1) begin
                s1_full <= 1'b1;
            end else if (s1_done) begin
                s1_full <= 1'b0;
            end

            // S2 occupancy: set on a dst-read-route load; cleared when the
            // blend fragment's read resolves and hands to the CC emit.
            if (load_s2) begin
                s2_full <= 1'b1;
            end else if (s2_done) begin
                s2_full <= 1'b0;
            end
        end
    end

    // ====================================================================
    // Datapath (always_ff)
    // ====================================================================

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            lat_x          <= 10'b0;
            lat_y          <= 10'b0;
            lat_z          <= 16'b0;
            lat_shade0     <= 64'b0;
            lat_shade1     <= 64'b0;
            lat_z_bypass   <= 1'b0;
            lat_u0         <= 16'b0;
            lat_v0         <= 16'b0;
            lat_frag_lod   <= 8'b0;
            tex_color0_lat <= Q47_WHITE_OPAQUE;
            zbuf_data_lat  <= 16'b0;
            fb_data_lat    <= 16'b0;
            tile_idx_reg   <= 14'b0;
            pixel_off_reg  <= 4'b0;

            lat_z_write_en     <= 1'b0;
            lat_color_write_en <= 1'b0;
            lat_need_dst       <= 1'b0;
            lat_kill           <= 1'b0;

            cc_valid       <= 1'b0;
            cc_tex_color0  <= 64'b0;
            cc_shade0      <= 64'b0;
            cc_shade1      <= 64'b0;
            cc_frag_x      <= 10'b0;
            cc_frag_y      <= 10'b0;
            cc_frag_z      <= 16'b0;

            // CC passthrough shift register
            pt_valid       <= {(PT_STAGES+1){1'b0}};
            for (int i = 0; i <= PT_STAGES; i = i + 1) begin
                pt_data[i] <= {PT_W{1'b0}};
            end

            // Writeback latch registers
            wb_tile_idx       <= 14'b0;
            wb_pixel_off      <= 4'b0;
            wb_dither_x       <= 4'b0;
            wb_dither_y       <= 4'b0;
            wb_z_write_en     <= 1'b0;
            wb_color_write_en <= 1'b0;
            wb_kill           <= 1'b0;

            post_cc_color  <= 64'b0;
            post_cc_x      <= 10'b0;
            post_cc_y      <= 10'b0;
            post_cc_z      <= 16'b0;
        end else begin
            // Default: deassert one-shot CC valid and passthrough input strobe.
            cc_valid       <= 1'b0;
            pt_valid[0]    <= 1'b0;

            // CC passthrough shift register: advances every cycle so the
            // payload loaded at emit (pt stage 0, aligned with cc_valid)
            // propagates through PT_STAGES stages to line up with the
            // combiner's out_frag_valid at writeback.  pt_data[0] is
            // overridden in the WB_CC_EMIT branch below; the shift uses the
            // OLD stage values.
            for (int i = 1; i <= PT_STAGES; i = i + 1) begin
                pt_valid[i] <= pt_valid[i-1];
                pt_data[i]  <= pt_data[i-1];
            end

            // Latch sampler result whenever it arrives (single-shot strobe).
            if (ts_texel_valid) begin
                tex_color0_lat <= ts_tex_color0;
            end

            // ---- S0 ACCEPT: latch the incoming fragment record ----
            // Mirrors Phase-1 PP_IDLE: the latch is unconditional on accept
            // (so lat_z tracks the most-recently-accepted fragment, including
            // a discarded one, keeping the stale-lat_z range timing identical).
            if (accept_fire) begin
                lat_x        <= frag_x;
                lat_y        <= frag_y;
                lat_z        <= frag_z;
                lat_shade0   <= frag_shade0;
                lat_shade1   <= frag_shade1;
                lat_z_bypass <= z_bypass;
                lat_u0       <= frag_u0;
                lat_v0       <= frag_v0;
                lat_frag_lod <= frag_lod;

                // Tiled tile_idx + pixel_off (shared Z + color cache address).
                tile_idx_reg  <= tile_block_idx[13:0];
                pixel_off_reg <= {tile_local_y, tile_local_x};

                // Record control bits captured at accept.
                lat_z_write_en     <= z_write_en;
                lat_color_write_en <= color_write_en;
                lat_need_dst       <= dst_color_needed;
                // kill = stipple / range discard (always masks writes); a
                // Z-test failure is handled by discarding the fragment in S0,
                // so it never rides the record in Phase 2.
                lat_kill           <= accept_kill;

                // Initialize Z data latch to max (for bypass case)
                zbuf_data_lat <= 16'hFFFF;
                // Initialize FB data latch to zero
                fb_data_lat   <= 16'h0000;

                // Default texture color to opaque white so a fragment that
                // skips the texture stage (no sampler) still drives well-
                // defined CC inputs.
                tex_color0_lat <= Q47_WHITE_OPAQUE;
            end

            // ---- S0 ZWAIT: latch the Z-buffer read data ----
            if (s0_full && (s0_state == S0_ZWAIT) && zbuf_read_valid) begin
                zbuf_data_lat <= zbuf_read_data;
            end

            // ---- S2 WAIT: latch the DST_COLOR read data ----
            if (s2_full && (s2_state == S2_WAIT) && color_rd_valid) begin
                fb_data_lat <= color_rd_data;
            end

            // ---- Writeback CC emit: drive the color combiner inputs ----
            if (wb_state == WB_CC_EMIT) begin
                cc_valid      <= 1'b1;
                cc_tex_color0 <= tex_color0_lat;
                cc_shade0     <= lat_shade0;
                cc_shade1     <= lat_shade1;
                cc_frag_x     <= lat_x;
                cc_frag_y     <= lat_y;
                cc_frag_z     <= lat_z;

                // Load passthrough stage 0 in lockstep with cc_valid.  These
                // non-CC record fields ride the 6-stage delay to align with
                // the CC's out_frag_valid at writeback.  The record's own
                // fields (lat_kill / lat_need_dst / write enables) are used so
                // the writeback masks reflect this exact fragment.
                pt_valid[0] <= 1'b1;
                pt_data[0]  <= {lat_need_dst,            // [29] need_dst
                                lat_kill,                // [28] kill
                                lat_color_write_en,      // [27]
                                lat_z_write_en,          // [26]
                                lat_y[3:0],              // [25:22] dither y
                                lat_x[3:0],              // [21:18] dither x
                                pixel_off_reg,           // [17:14]
                                tile_idx_reg};           // [13:0]
            end

            // ---- Writeback CC wait: latch the CC result + aligned record ----
            // Gate on the CC's own out_frag_valid (cc_in_valid), qualified by
            // the aligned passthrough valid (pt_valid[PT_STAGES]).
            // out_frag_valid is 0 throughout the CC warm-up, so early
            // fragments never latch garbage.  pt_valid[PT_STAGES] ==
            // cc_in_valid by construction (the PT_STAGES-deep passthrough
            // matches the CC's PT_STAGES-cycle latency).
            if ((wb_state == WB_CC_WAIT) && cc_in_valid && pt_valid[PT_STAGES]) begin
                post_cc_color <= cc_in_color;
                post_cc_x     <= cc_in_frag_x[9:0];
                post_cc_y     <= cc_in_frag_y[9:0];
                post_cc_z     <= cc_in_frag_z;

                wb_tile_idx       <= pt_tile_idx;
                wb_pixel_off      <= pt_pixel_off;
                wb_dither_x       <= pt_dither_x;
                wb_dither_y       <= pt_dither_y;
                wb_z_write_en     <= pt_z_write_en;
                wb_color_write_en <= pt_color_write_en;
                wb_kill           <= pt_kill;
            end
        end
    end

endmodule

`default_nettype wire
