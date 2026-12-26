// Spec-ref: unit_010_color_combiner.md `68b67d4a23a811b8` 2026-06-29
//
// Color Combiner — Two-Pass Pipelined Programmable Color Combiner
//
// Evaluates (A - B) * C + D independently for RGB and Alpha in two
// combiner passes, each split into two pipeline stages (4 stages total):
//   Stage 0A: Pass 0 source mux + A-B subtraction
//   Stage 0B: Pass 0 multiply by C, add D, saturate -> COMBINED
//   Stage 1A: Pass 1 source mux + A-B subtraction (COMBINED available)
//   Stage 1B: Pass 1 multiply by C, add D, saturate -> final output
//
// Pass 1 is the final pass and also re-homes alpha blending: the DST_COLOR
// source (cc_source_e value 9) selects the promoted destination pixel from
// the color tile buffer, enabling all blend modes via the same (A-B)*C+D
// equation.
//
// All datapath arithmetic is Q4.7 signed fixed-point (11-bit per channel).
// Color channels arrive and leave on the 64-bit fragment bus in 16-bit
// lanes, but only the low 11 bits (Q4.7, sign in bit 10) are consumed
// internally; synthesis prunes the unused upper 5 lane bits.
//
// Per-channel datapath (matches gen_cc_dt_vectors.rs abcd_rtl):
//   1. 12-bit sign-extended subtract  : diff = {a[10],a} - {b[10],b}
//   2. 12x11 -> 23-bit signed multiply : prod = diff * c
//   3. extract Q4.7 result window [17:7] (11-bit, wraps on overflow)
//   4. 12-bit add with signed saturation to 11-bit Q4.7
//   5. UNORM clamp [0x000, 0x080]
//
// See: UNIT-010, REQ-004.01, REQ-004.02, INT-010 (CC_MODE, CONST_COLOR)

`default_nettype none

module color_combiner (
    input  wire        clk,
    input  wire        rst_n,

    // ====================================================================
    // Fragment inputs (from UNIT-006 output FIFO)
    // ====================================================================
    // Q4.7 RGBA packed as {R[63:48], G[47:32], B[31:16], A[15:0]}; the
    // Q4.7 value lives in the low 11 bits of each 16-bit lane.
    input  wire [63:0] tex_color0,
    input  wire [63:0] shade0,
    input  wire [63:0] shade1,

    // Fragment position and depth passthrough
    input  wire [15:0] frag_x,
    input  wire [15:0] frag_y,
    input  wire [15:0] frag_z,
    input  wire        frag_valid,

    // ====================================================================
    // Configuration inputs (from UNIT-003 register file)
    // ====================================================================
    // CC_MODE: cycle 0 (pass 0) selectors in [31:0], cycle 1 (pass 1) in
    // [63:32].
    //   Per-cycle field layout (from RDL cc_mode_reg):
    //     [3:0]   RGB_A   (cc_source_e)
    //     [7:4]   RGB_B   (cc_source_e)
    //     [11:8]  RGB_C   (cc_rgb_c_source_e for RGB, extended 15-way mux)
    //     [15:12] RGB_D   (cc_source_e)
    //     [19:16] ALPHA_A (cc_source_e)
    //     [23:20] ALPHA_B (cc_source_e)
    //     [27:24] ALPHA_C (cc_source_e)
    //     [31:28] ALPHA_D (cc_source_e)
    input  wire [63:0] cc_mode,

    // Promoted destination pixel from color tile buffer (Q4.7 RGBA packed)
    // Used only in pass 1 when DST_COLOR source (sel==9) is selected.
    input  wire [63:0] dst_color,

    // CONST_COLOR: CONST0 RGBA8888 in [31:0], CONST1 RGBA8888 in [63:32]
    input  wire [63:0] const_color,

    // ====================================================================
    // Outputs (to pixel pipeline post-combiner stages)
    // ====================================================================
    // Q4.7 RGBA packed as {R[63:48], G[47:32], B[31:16], A[15:0]} with the
    // Q4.7 value in the low 11 bits of each 16-bit lane.
    output reg  [63:0] combined_color,
    output reg  [15:0] out_frag_x,
    output reg  [15:0] out_frag_y,
    output reg  [15:0] out_frag_z,
    output reg         out_frag_valid,

    // ====================================================================
    // Backpressure
    // ====================================================================
    output wire        in_ready,
    input  wire        out_ready
);

    // ====================================================================
    // CC_SOURCE Encoding (cc_source_e from RDL)
    // ====================================================================
    // Used for RGB A, B, D and all Alpha slots.
    // Value 2 (was CC_TEX1) is reserved in the single-texture-stage design
    // and resolves to 0.

    localparam [3:0] CC_COMBINED = 4'd0;
    localparam [3:0] CC_TEX0     = 4'd1;
    localparam [3:0] CC_SHADE0   = 4'd3;
    localparam [3:0] CC_CONST0   = 4'd4;
    localparam [3:0] CC_CONST1   = 4'd5;
    localparam [3:0] CC_ONE      = 4'd6;
    localparam [3:0] CC_ZERO     = 4'd7;
    localparam [3:0] CC_SHADE1   = 4'd8;
    localparam [3:0] CC_DST_COLOR = 4'd9;

    // ====================================================================
    // CC_RGB_C_SOURCE Encoding (cc_rgb_c_source_e from RDL)
    // ====================================================================
    // Extended sources for the RGB C slot (alpha-to-RGB broadcast).
    // Values 2 (was CC_C_TEX1) and 9 (was CC_C_TEX1_ALPHA) are reserved
    // in the single-texture-stage design and resolve to 0.

    localparam [3:0] CC_C_COMBINED       = 4'd0;
    localparam [3:0] CC_C_TEX0           = 4'd1;
    localparam [3:0] CC_C_SHADE0         = 4'd3;
    localparam [3:0] CC_C_CONST0         = 4'd4;
    localparam [3:0] CC_C_CONST1         = 4'd5;
    localparam [3:0] CC_C_ONE            = 4'd6;
    localparam [3:0] CC_C_ZERO           = 4'd7;
    localparam [3:0] CC_C_TEX0_ALPHA     = 4'd8;
    localparam [3:0] CC_C_SHADE0_ALPHA   = 4'd10;
    localparam [3:0] CC_C_CONST0_ALPHA   = 4'd11;
    localparam [3:0] CC_C_COMBINED_ALPHA = 4'd12;
    localparam [3:0] CC_C_SHADE1         = 4'd13;
    localparam [3:0] CC_C_SHADE1_ALPHA   = 4'd14;

    // ====================================================================
    // Q4.7 Constants (sourced from fp_types_pkg.sv)
    // ====================================================================
    // fp_types_pkg::Q47_ZERO and fp_types_pkg::Q47_ONE are from fp_types_pkg.sv.

    // Packed 64-bit constant for RGBA zero (4-channel convenience, local)
    localparam [63:0] ZERO_Q47 = 64'h0000_0000_0000_0000;

    // ====================================================================
    // CONST Color Promotion: RGBA8888 UNORM8 -> Q4.7
    // ====================================================================
    // Per channel: promote_unorm8_to_q47(u8) = {4'b0, u8[7:1]} maps [0,255]
    // to [0x000, 0x07F] approaching 1.0 (0x080).  The 11-bit Q4.7 value is
    // zero-extended into the low 11 bits of the 16-bit lane; the upper 5
    // bits are always zero (UNORM values are non-negative).
    //
    // CONST0 from const_color[31:0], CONST1 from const_color[63:32]

    // CONST0 Q4.7 promotion (16-bit lane, value in low 11 bits)
    wire [15:0] const0_r_q = {5'b0, fp_types_pkg::promote_unorm8_to_q47(const_color[7:0])};
    wire [15:0] const0_g_q = {5'b0, fp_types_pkg::promote_unorm8_to_q47(const_color[15:8])};
    wire [15:0] const0_b_q = {5'b0, fp_types_pkg::promote_unorm8_to_q47(const_color[23:16])};
    wire [15:0] const0_a_q = {5'b0, fp_types_pkg::promote_unorm8_to_q47(const_color[31:24])};

    // CONST1 Q4.7 promotion (16-bit lane, value in low 11 bits)
    wire [15:0] const1_r_q = {5'b0, fp_types_pkg::promote_unorm8_to_q47(const_color[39:32])};
    wire [15:0] const1_g_q = {5'b0, fp_types_pkg::promote_unorm8_to_q47(const_color[47:40])};
    wire [15:0] const1_b_q = {5'b0, fp_types_pkg::promote_unorm8_to_q47(const_color[55:48])};
    wire [15:0] const1_a_q = {5'b0, fp_types_pkg::promote_unorm8_to_q47(const_color[63:56])};

    // Packed Q4.7 RGBA constants (4 x 16-bit lanes)
    wire [63:0] const0_q = {const0_r_q, const0_g_q, const0_b_q, const0_a_q};
    wire [63:0] const1_q = {const1_r_q, const1_g_q, const1_b_q, const1_a_q};

    // ====================================================================
    // Backpressure logic
    // ====================================================================
    // When out_ready is deasserted, all pipeline stage registers hold their
    // values (stall).  We accept new input only when the pipeline can advance.

    wire pipeline_enable = out_ready;
    assign in_ready = pipeline_enable;

    // ====================================================================
    // CC_MODE Field Extraction
    // ====================================================================

    // Cycle 0 (pass 0) fields from cc_mode[31:0]
    wire [3:0] c0_rgb_a_sel   = cc_mode[3:0];
    wire [3:0] c0_rgb_b_sel   = cc_mode[7:4];
    wire [3:0] c0_rgb_c_sel   = cc_mode[11:8];   // cc_rgb_c_source_e
    wire [3:0] c0_rgb_d_sel   = cc_mode[15:12];
    wire [3:0] c0_alpha_a_sel = cc_mode[19:16];
    wire [3:0] c0_alpha_b_sel = cc_mode[23:20];
    wire [3:0] c0_alpha_c_sel = cc_mode[27:24];
    wire [3:0] c0_alpha_d_sel = cc_mode[31:28];

    // Cycle 1 (pass 1, final/blend) fields from cc_mode[63:32]
    wire [3:0] c1_rgb_a_sel   = cc_mode[35:32];
    wire [3:0] c1_rgb_b_sel   = cc_mode[39:36];
    wire [3:0] c1_rgb_c_sel   = cc_mode[43:40];  // cc_rgb_c_source_e
    wire [3:0] c1_rgb_d_sel   = cc_mode[47:44];
    wire [3:0] c1_alpha_a_sel = cc_mode[51:48];
    wire [3:0] c1_alpha_b_sel = cc_mode[55:52];
    wire [3:0] c1_alpha_c_sel = cc_mode[59:56];
    wire [3:0] c1_alpha_d_sel = cc_mode[63:60];

    // ====================================================================
    // Per-Channel Source Selection Mux (cc_source_e, 11-bit Q4.7 channel)
    // ====================================================================
    // Selects one channel from the appropriate source based on the 4-bit
    // selector.  ch_idx selects which 16-bit channel lane from a 64-bit
    // packed RGBA value: 3=R[63:48], 2=G[47:32], 1=B[31:16], 0=A[15:0].
    // Only the low 11 bits (Q4.7) of each lane are read.  Selector value 2
    // (reserved, was TEX1) returns 0.
    //
    // NOTE: Function inputs below are all consumed through case branches.
    // The lint tool reports them as unused because it analyzes function
    // bodies independently of call-site arguments.

    /* verilator lint_off UNUSEDSIGNAL */
    function automatic signed [10:0] mux_channel(
        input [3:0]  sel,
        input [1:0]  ch_idx,
        input [63:0] combined_in,
        input [63:0] tex0_in,
        input [63:0] sh0_in,
        input [63:0] sh1_in,
        input [63:0] c0_in,
        input [63:0] c1_in,
        input [63:0] dst_in
    );
        begin
            case (sel)
                CC_COMBINED:  mux_channel = $signed(combined_in[ch_idx*16 +: 11]);
                CC_TEX0:      mux_channel = $signed(tex0_in[ch_idx*16 +: 11]);
                CC_SHADE0:    mux_channel = $signed(sh0_in[ch_idx*16 +: 11]);
                CC_CONST0:    mux_channel = $signed(c0_in[ch_idx*16 +: 11]);
                CC_CONST1:    mux_channel = $signed(c1_in[ch_idx*16 +: 11]);
                CC_ONE:       mux_channel = fp_types_pkg::Q47_ONE;
                CC_ZERO:      mux_channel = fp_types_pkg::Q47_ZERO;
                CC_SHADE1:    mux_channel = $signed(sh1_in[ch_idx*16 +: 11]);
                CC_DST_COLOR: mux_channel = $signed(dst_in[ch_idx*16 +: 11]);
                default:      mux_channel = fp_types_pkg::Q47_ZERO;
            endcase
        end
    endfunction

    // ====================================================================
    // RGB C Channel Source Selection (cc_rgb_c_source_e, 11-bit Q4.7)
    // ====================================================================
    // Extended mux for the RGB C slot.  ch_idx selects R/G/B (3, 2, 1).
    // Alpha-broadcast sources replicate the A channel (low 11 bits of the
    // A lane, [10:0]) to all RGB.  Selector values 2 / 9 (reserved, were
    // TEX1 / TEX1_ALPHA) return 0.

    function automatic signed [10:0] mux_rgb_c_channel(
        input [3:0]  sel,
        input [1:0]  ch_idx,
        input [63:0] combined_in,
        input [63:0] tex0_in,
        input [63:0] sh0_in,
        input [63:0] sh1_in,
        input [63:0] c0_in,
        input [63:0] c1_in,
        input [63:0] dst_in
    );
        begin
            case (sel)
                CC_C_COMBINED:       mux_rgb_c_channel = $signed(combined_in[ch_idx*16 +: 11]);
                CC_C_TEX0:           mux_rgb_c_channel = $signed(tex0_in[ch_idx*16 +: 11]);
                CC_C_SHADE0:         mux_rgb_c_channel = $signed(sh0_in[ch_idx*16 +: 11]);
                CC_C_CONST0:         mux_rgb_c_channel = $signed(c0_in[ch_idx*16 +: 11]);
                CC_C_CONST1:         mux_rgb_c_channel = $signed(c1_in[ch_idx*16 +: 11]);
                CC_C_ONE:            mux_rgb_c_channel = fp_types_pkg::Q47_ONE;
                CC_C_ZERO:           mux_rgb_c_channel = fp_types_pkg::Q47_ZERO;
                CC_C_TEX0_ALPHA:     mux_rgb_c_channel = $signed(tex0_in[10:0]);
                CC_C_SHADE0_ALPHA:   mux_rgb_c_channel = $signed(sh0_in[10:0]);
                CC_C_CONST0_ALPHA:   mux_rgb_c_channel = $signed(c0_in[10:0]);
                CC_C_COMBINED_ALPHA: mux_rgb_c_channel = $signed(combined_in[10:0]);
                CC_C_SHADE1:         mux_rgb_c_channel = $signed(sh1_in[ch_idx*16 +: 11]);
                CC_C_SHADE1_ALPHA:   mux_rgb_c_channel = $signed(sh1_in[10:0]);
                default:             mux_rgb_c_channel = fp_types_pkg::Q47_ZERO;
            endcase
            // dst_in is accepted for call-site symmetry with mux_channel but
            // the RGB C slot has no DST_COLOR source; the enclosing
            // lint_off UNUSEDSIGNAL covers the unused parameter.
        end
    endfunction

    // ====================================================================
    // Q4.7 UNORM Saturation: clamp to [0x000, 0x080]
    // ====================================================================

    function automatic signed [10:0] saturate_unorm(input signed [10:0] val);
        begin
            if (val[10]) begin
                // Negative: clamp to 0
                saturate_unorm = 11'h000;
            end else if (val > fp_types_pkg::Q47_ONE) begin
                // Above 1.0: clamp to 1.0
                saturate_unorm = fp_types_pkg::Q47_ONE;
            end else begin
                saturate_unorm = val;
            end
        end
    endfunction
    /* verilator lint_on UNUSEDSIGNAL */

    // ====================================================================
    // Stage 0A: Pass 0 Source Mux + A-B Subtraction (combinational)
    // ====================================================================
    // For pass 0, the COMBINED source is zero (no previous pass output) and
    // DST_COLOR is zero (only pass 1 blends).  This stage selects A, B, C, D
    // and computes diff = A - B per channel.  C and D pass through to 0B.

    reg signed [11:0] s0a_diff_r, s0a_diff_g, s0a_diff_b, s0a_diff_a;
    reg signed [10:0] s0a_c_r,    s0a_c_g,    s0a_c_b,    s0a_c_a;
    reg signed [10:0] s0a_d_r,    s0a_d_g,    s0a_d_b,    s0a_d_a;

    always_comb begin : stage0a_compute
        reg signed [10:0] a_r, a_g, a_b, a_a;
        reg signed [10:0] b_r, b_g, b_b, b_a;

        // Select RGB A, B channels from cc_source_e mux
        // Pass 0 COMBINED = ZERO (no previous pass), DST_COLOR = ZERO
        a_r = mux_channel(c0_rgb_a_sel, 2'd3, ZERO_Q47, tex_color0, shade0, shade1, const0_q, const1_q, ZERO_Q47);
        a_g = mux_channel(c0_rgb_a_sel, 2'd2, ZERO_Q47, tex_color0, shade0, shade1, const0_q, const1_q, ZERO_Q47);
        a_b = mux_channel(c0_rgb_a_sel, 2'd1, ZERO_Q47, tex_color0, shade0, shade1, const0_q, const1_q, ZERO_Q47);

        b_r = mux_channel(c0_rgb_b_sel, 2'd3, ZERO_Q47, tex_color0, shade0, shade1, const0_q, const1_q, ZERO_Q47);
        b_g = mux_channel(c0_rgb_b_sel, 2'd2, ZERO_Q47, tex_color0, shade0, shade1, const0_q, const1_q, ZERO_Q47);
        b_b = mux_channel(c0_rgb_b_sel, 2'd1, ZERO_Q47, tex_color0, shade0, shade1, const0_q, const1_q, ZERO_Q47);

        // Select RGB C from cc_rgb_c_source_e (extended 15-way mux)
        s0a_c_r = mux_rgb_c_channel(c0_rgb_c_sel, 2'd3, ZERO_Q47, tex_color0, shade0, shade1, const0_q, const1_q, ZERO_Q47);
        s0a_c_g = mux_rgb_c_channel(c0_rgb_c_sel, 2'd2, ZERO_Q47, tex_color0, shade0, shade1, const0_q, const1_q, ZERO_Q47);
        s0a_c_b = mux_rgb_c_channel(c0_rgb_c_sel, 2'd1, ZERO_Q47, tex_color0, shade0, shade1, const0_q, const1_q, ZERO_Q47);

        // Select RGB D from cc_source_e mux
        s0a_d_r = mux_channel(c0_rgb_d_sel, 2'd3, ZERO_Q47, tex_color0, shade0, shade1, const0_q, const1_q, ZERO_Q47);
        s0a_d_g = mux_channel(c0_rgb_d_sel, 2'd2, ZERO_Q47, tex_color0, shade0, shade1, const0_q, const1_q, ZERO_Q47);
        s0a_d_b = mux_channel(c0_rgb_d_sel, 2'd1, ZERO_Q47, tex_color0, shade0, shade1, const0_q, const1_q, ZERO_Q47);

        // Select Alpha A, B, C, D from cc_source_e mux (channel index 0 = Alpha)
        a_a = mux_channel(c0_alpha_a_sel, 2'd0, ZERO_Q47, tex_color0, shade0, shade1, const0_q, const1_q, ZERO_Q47);
        b_a = mux_channel(c0_alpha_b_sel, 2'd0, ZERO_Q47, tex_color0, shade0, shade1, const0_q, const1_q, ZERO_Q47);
        s0a_c_a = mux_channel(c0_alpha_c_sel, 2'd0, ZERO_Q47, tex_color0, shade0, shade1, const0_q, const1_q, ZERO_Q47);
        s0a_d_a = mux_channel(c0_alpha_d_sel, 2'd0, ZERO_Q47, tex_color0, shade0, shade1, const0_q, const1_q, ZERO_Q47);

        // Compute A - B (sign-extend to 12 bits for full range)
        s0a_diff_r = {a_r[10], a_r} - {b_r[10], b_r};
        s0a_diff_g = {a_g[10], a_g} - {b_g[10], b_g};
        s0a_diff_b = {a_b[10], a_b} - {b_b[10], b_b};
        s0a_diff_a = {a_a[10], a_a} - {b_a[10], b_a};
    end

    // ====================================================================
    // Stage 0A -> 0B Pipeline Registers
    // ====================================================================

    reg signed [11:0] s0b_diff_r, s0b_diff_g, s0b_diff_b, s0b_diff_a;
    reg signed [10:0] s0b_c_r,    s0b_c_g,    s0b_c_b,    s0b_c_a;
    reg signed [10:0] s0b_d_r,    s0b_d_g,    s0b_d_b,    s0b_d_a;
    reg        [15:0] s0b_frag_x;
    reg        [15:0] s0b_frag_y;
    reg        [15:0] s0b_frag_z;
    reg               s0b_frag_valid;

    // ====================================================================
    // Stage 0B: Pass 0 Multiply + Add + Saturate (combinational)
    // ====================================================================
    // product window [17:7] = (diff * C) realigned by 7 frac bits;
    // result = saturate(product + D)

    reg [63:0] s0b_result;

    /* verilator lint_off UNUSEDSIGNAL */
    always_comb begin : stage0b_compute
        reg signed [22:0] prod_r, prod_g, prod_b, prod_a;
        reg signed [10:0] shifted_r, shifted_g, shifted_b, shifted_a;
        reg signed [11:0] sum_r, sum_g, sum_b, sum_a;
        reg signed [10:0] sat_r, sat_g, sat_b, sat_a;

        // 12x11 -> 23-bit signed multiply; take bits [17:7] for Q4.7 result.
        // Bits [22:18] and [6:0] are inherently unused in the Q4.7 window.
        prod_r = s0b_diff_r * s0b_c_r;
        prod_g = s0b_diff_g * s0b_c_g;
        prod_b = s0b_diff_b * s0b_c_b;
        prod_a = s0b_diff_a * s0b_c_a;

        shifted_r = $signed(prod_r[17:7]);
        shifted_g = $signed(prod_g[17:7]);
        shifted_b = $signed(prod_b[17:7]);
        shifted_a = $signed(prod_a[17:7]);

        // Add D with sign extension to 12 bits for overflow detection
        sum_r = {shifted_r[10], shifted_r} + {s0b_d_r[10], s0b_d_r};
        sum_g = {shifted_g[10], shifted_g} + {s0b_d_g[10], s0b_d_g};
        sum_b = {shifted_b[10], shifted_b} + {s0b_d_b[10], s0b_d_b};
        sum_a = {shifted_a[10], shifted_a} + {s0b_d_a[10], s0b_d_a};

        // Saturate 12-bit sum to 11-bit Q4.7
        if (sum_r[11] != sum_r[10]) begin
            sat_r = sum_r[11] ? 11'sh400 : 11'sh3FF;
        end else begin
            sat_r = sum_r[10:0];
        end

        if (sum_g[11] != sum_g[10]) begin
            sat_g = sum_g[11] ? 11'sh400 : 11'sh3FF;
        end else begin
            sat_g = sum_g[10:0];
        end

        if (sum_b[11] != sum_b[10]) begin
            sat_b = sum_b[11] ? 11'sh400 : 11'sh3FF;
        end else begin
            sat_b = sum_b[10:0];
        end

        if (sum_a[11] != sum_a[10]) begin
            sat_a = sum_a[11] ? 11'sh400 : 11'sh3FF;
        end else begin
            sat_a = sum_a[10:0];
        end

        // UNORM saturation: clamp to [0x000, 0x080]; zero-extend 11->16
        s0b_result[63:48] = {5'b0, saturate_unorm(sat_r)};
        s0b_result[47:32] = {5'b0, saturate_unorm(sat_g)};
        s0b_result[31:16] = {5'b0, saturate_unorm(sat_b)};
        s0b_result[15:0]  = {5'b0, saturate_unorm(sat_a)};
    end
    /* verilator lint_on UNUSEDSIGNAL */

    // ====================================================================
    // Stage 0B -> 1A Pipeline Registers (COMBINED register)
    // ====================================================================

    reg [63:0] combined_reg;     // Pass 0 result, fed to pass 1 as COMBINED source
    reg [15:0] s1a_frag_x;
    reg [15:0] s1a_frag_y;
    reg [15:0] s1a_frag_z;
    reg        s1a_frag_valid;

    // ====================================================================
    // Stage 1A: Pass 1 Source Mux + A-B Subtraction (combinational)
    // ====================================================================
    // COMBINED source = combined_reg (registered pass 0 output).
    // DST_COLOR source = dst_color input from color tile buffer (blend).
    // TEX0/SHADE/CONST sources remain live for the final pass.

    reg signed [11:0] s1a_diff_r, s1a_diff_g, s1a_diff_b, s1a_diff_a;
    reg signed [10:0] s1a_c_r,    s1a_c_g,    s1a_c_b,    s1a_c_a;
    reg signed [10:0] s1a_d_r,    s1a_d_g,    s1a_d_b,    s1a_d_a;

    always_comb begin : stage1a_compute
        reg signed [10:0] a_r, a_g, a_b, a_a;
        reg signed [10:0] b_r, b_g, b_b, b_a;

        // Select RGB A, B channels (COMBINED = combined_reg, DST_COLOR = dst_color)
        a_r = mux_channel(c1_rgb_a_sel, 2'd3, combined_reg, tex_color0, shade0, shade1, const0_q, const1_q, dst_color);
        a_g = mux_channel(c1_rgb_a_sel, 2'd2, combined_reg, tex_color0, shade0, shade1, const0_q, const1_q, dst_color);
        a_b = mux_channel(c1_rgb_a_sel, 2'd1, combined_reg, tex_color0, shade0, shade1, const0_q, const1_q, dst_color);

        b_r = mux_channel(c1_rgb_b_sel, 2'd3, combined_reg, tex_color0, shade0, shade1, const0_q, const1_q, dst_color);
        b_g = mux_channel(c1_rgb_b_sel, 2'd2, combined_reg, tex_color0, shade0, shade1, const0_q, const1_q, dst_color);
        b_b = mux_channel(c1_rgb_b_sel, 2'd1, combined_reg, tex_color0, shade0, shade1, const0_q, const1_q, dst_color);

        // Select RGB D from cc_source_e mux
        s1a_d_r = mux_channel(c1_rgb_d_sel, 2'd3, combined_reg, tex_color0, shade0, shade1, const0_q, const1_q, dst_color);
        s1a_d_g = mux_channel(c1_rgb_d_sel, 2'd2, combined_reg, tex_color0, shade0, shade1, const0_q, const1_q, dst_color);
        s1a_d_b = mux_channel(c1_rgb_d_sel, 2'd1, combined_reg, tex_color0, shade0, shade1, const0_q, const1_q, dst_color);

        // Select RGB C from cc_rgb_c_source_e (extended mux, COMBINED = combined_reg)
        s1a_c_r = mux_rgb_c_channel(c1_rgb_c_sel, 2'd3, combined_reg, tex_color0, shade0, shade1, const0_q, const1_q, dst_color);
        s1a_c_g = mux_rgb_c_channel(c1_rgb_c_sel, 2'd2, combined_reg, tex_color0, shade0, shade1, const0_q, const1_q, dst_color);
        s1a_c_b = mux_rgb_c_channel(c1_rgb_c_sel, 2'd1, combined_reg, tex_color0, shade0, shade1, const0_q, const1_q, dst_color);

        // Select Alpha A, B, C, D (channel index 0 = Alpha)
        a_a = mux_channel(c1_alpha_a_sel, 2'd0, combined_reg, tex_color0, shade0, shade1, const0_q, const1_q, dst_color);
        b_a = mux_channel(c1_alpha_b_sel, 2'd0, combined_reg, tex_color0, shade0, shade1, const0_q, const1_q, dst_color);
        s1a_c_a = mux_channel(c1_alpha_c_sel, 2'd0, combined_reg, tex_color0, shade0, shade1, const0_q, const1_q, dst_color);
        s1a_d_a = mux_channel(c1_alpha_d_sel, 2'd0, combined_reg, tex_color0, shade0, shade1, const0_q, const1_q, dst_color);

        // Compute A - B (sign-extend to 12 bits)
        s1a_diff_r = {a_r[10], a_r} - {b_r[10], b_r};
        s1a_diff_g = {a_g[10], a_g} - {b_g[10], b_g};
        s1a_diff_b = {a_b[10], a_b} - {b_b[10], b_b};
        s1a_diff_a = {a_a[10], a_a} - {b_a[10], b_a};
    end

    // ====================================================================
    // Stage 1A -> 1B Pipeline Registers
    // ====================================================================

    reg signed [11:0] s1b_diff_r, s1b_diff_g, s1b_diff_b, s1b_diff_a;
    reg signed [10:0] s1b_c_r,    s1b_c_g,    s1b_c_b,    s1b_c_a;
    reg signed [10:0] s1b_d_r,    s1b_d_g,    s1b_d_b,    s1b_d_a;
    reg        [15:0] s1b_frag_x;
    reg        [15:0] s1b_frag_y;
    reg        [15:0] s1b_frag_z;
    reg               s1b_frag_valid;

    // ====================================================================
    // Stage 1B: Pass 1 Multiply + Add + Saturate (combinational)
    // ====================================================================
    // Produces the final saturated combiner output.

    reg [63:0] s1b_result;

    /* verilator lint_off UNUSEDSIGNAL */
    always_comb begin : stage1b_compute
        reg signed [22:0] prod_r, prod_g, prod_b, prod_a;
        reg signed [10:0] shifted_r, shifted_g, shifted_b, shifted_a;
        reg signed [11:0] sum_r, sum_g, sum_b, sum_a;
        reg signed [10:0] sat_r, sat_g, sat_b, sat_a;

        // 12x11 -> 23-bit signed multiply; take bits [17:7] for Q4.7 result.
        prod_r = s1b_diff_r * s1b_c_r;
        prod_g = s1b_diff_g * s1b_c_g;
        prod_b = s1b_diff_b * s1b_c_b;
        prod_a = s1b_diff_a * s1b_c_a;

        shifted_r = $signed(prod_r[17:7]);
        shifted_g = $signed(prod_g[17:7]);
        shifted_b = $signed(prod_b[17:7]);
        shifted_a = $signed(prod_a[17:7]);

        // Add D with sign extension to 12 bits for overflow detection
        sum_r = {shifted_r[10], shifted_r} + {s1b_d_r[10], s1b_d_r};
        sum_g = {shifted_g[10], shifted_g} + {s1b_d_g[10], s1b_d_g};
        sum_b = {shifted_b[10], shifted_b} + {s1b_d_b[10], s1b_d_b};
        sum_a = {shifted_a[10], shifted_a} + {s1b_d_a[10], s1b_d_a};

        // Saturate 12-bit sum to 11-bit Q4.7
        if (sum_r[11] != sum_r[10]) begin
            sat_r = sum_r[11] ? 11'sh400 : 11'sh3FF;
        end else begin
            sat_r = sum_r[10:0];
        end

        if (sum_g[11] != sum_g[10]) begin
            sat_g = sum_g[11] ? 11'sh400 : 11'sh3FF;
        end else begin
            sat_g = sum_g[10:0];
        end

        if (sum_b[11] != sum_b[10]) begin
            sat_b = sum_b[11] ? 11'sh400 : 11'sh3FF;
        end else begin
            sat_b = sum_b[10:0];
        end

        if (sum_a[11] != sum_a[10]) begin
            sat_a = sum_a[11] ? 11'sh400 : 11'sh3FF;
        end else begin
            sat_a = sum_a[10:0];
        end

        // UNORM saturation: clamp to [0x000, 0x080]; zero-extend 11->16
        s1b_result[63:48] = {5'b0, saturate_unorm(sat_r)};
        s1b_result[47:32] = {5'b0, saturate_unorm(sat_g)};
        s1b_result[31:16] = {5'b0, saturate_unorm(sat_b)};
        s1b_result[15:0]  = {5'b0, saturate_unorm(sat_a)};
    end
    /* verilator lint_on UNUSEDSIGNAL */

    // ====================================================================
    // Pipeline Registers (all 4 stages)
    // ====================================================================
    // Stage 0A -> 0B: Register A-B diff, C, D (pass 0 subtract output)
    // Stage 0B -> 1A: Register pass 0 result as COMBINED; pipeline frag
    // Stage 1A -> 1B: Register A-B diff, C, D (pass 1 subtract output)
    // Stage 1B -> Out: Register final combined color
    //
    // All registers are gated by pipeline_enable (out_ready).
    // When pipeline_enable = 0, all stages hold (stall).

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            // Stage 0A -> 0B registers
            s0b_diff_r     <= 12'sd0;
            s0b_diff_g     <= 12'sd0;
            s0b_diff_b     <= 12'sd0;
            s0b_diff_a     <= 12'sd0;
            s0b_c_r        <= 11'sd0;
            s0b_c_g        <= 11'sd0;
            s0b_c_b        <= 11'sd0;
            s0b_c_a        <= 11'sd0;
            s0b_d_r        <= 11'sd0;
            s0b_d_g        <= 11'sd0;
            s0b_d_b        <= 11'sd0;
            s0b_d_a        <= 11'sd0;
            s0b_frag_x     <= 16'd0;
            s0b_frag_y     <= 16'd0;
            s0b_frag_z     <= 16'd0;
            s0b_frag_valid <= 1'b0;

            // Stage 0B -> 1A registers (COMBINED)
            combined_reg   <= 64'd0;
            s1a_frag_x     <= 16'd0;
            s1a_frag_y     <= 16'd0;
            s1a_frag_z     <= 16'd0;
            s1a_frag_valid <= 1'b0;

            // Stage 1A -> 1B registers
            s1b_diff_r     <= 12'sd0;
            s1b_diff_g     <= 12'sd0;
            s1b_diff_b     <= 12'sd0;
            s1b_diff_a     <= 12'sd0;
            s1b_c_r        <= 11'sd0;
            s1b_c_g        <= 11'sd0;
            s1b_c_b        <= 11'sd0;
            s1b_c_a        <= 11'sd0;
            s1b_d_r        <= 11'sd0;
            s1b_d_g        <= 11'sd0;
            s1b_d_b        <= 11'sd0;
            s1b_d_a        <= 11'sd0;
            s1b_frag_x     <= 16'd0;
            s1b_frag_y     <= 16'd0;
            s1b_frag_z     <= 16'd0;
            s1b_frag_valid <= 1'b0;

            // Stage 1B -> Output registers
            combined_color <= 64'd0;
            out_frag_x     <= 16'd0;
            out_frag_y     <= 16'd0;
            out_frag_z     <= 16'd0;
            out_frag_valid <= 1'b0;
        end else if (pipeline_enable) begin
            // Stage 0A -> 0B: Register subtraction results and C/D operands
            s0b_diff_r     <= s0a_diff_r;
            s0b_diff_g     <= s0a_diff_g;
            s0b_diff_b     <= s0a_diff_b;
            s0b_diff_a     <= s0a_diff_a;
            s0b_c_r        <= s0a_c_r;
            s0b_c_g        <= s0a_c_g;
            s0b_c_b        <= s0a_c_b;
            s0b_c_a        <= s0a_c_a;
            s0b_d_r        <= s0a_d_r;
            s0b_d_g        <= s0a_d_g;
            s0b_d_b        <= s0a_d_b;
            s0b_d_a        <= s0a_d_a;
            s0b_frag_x     <= frag_x;
            s0b_frag_y     <= frag_y;
            s0b_frag_z     <= frag_z;
            s0b_frag_valid <= frag_valid & pipeline_enable;

            // Stage 0B -> 1A: Register pass 0 result as COMBINED
            combined_reg   <= s0b_result;
            s1a_frag_x     <= s0b_frag_x;
            s1a_frag_y     <= s0b_frag_y;
            s1a_frag_z     <= s0b_frag_z;
            s1a_frag_valid <= s0b_frag_valid;

            // Stage 1A -> 1B: Register subtraction results and C/D operands
            s1b_diff_r     <= s1a_diff_r;
            s1b_diff_g     <= s1a_diff_g;
            s1b_diff_b     <= s1a_diff_b;
            s1b_diff_a     <= s1a_diff_a;
            s1b_c_r        <= s1a_c_r;
            s1b_c_g        <= s1a_c_g;
            s1b_c_b        <= s1a_c_b;
            s1b_c_a        <= s1a_c_a;
            s1b_d_r        <= s1a_d_r;
            s1b_d_g        <= s1a_d_g;
            s1b_d_b        <= s1a_d_b;
            s1b_d_a        <= s1a_d_a;
            s1b_frag_x     <= s1a_frag_x;
            s1b_frag_y     <= s1a_frag_y;
            s1b_frag_z     <= s1a_frag_z;
            s1b_frag_valid <= s1a_frag_valid;

            // Stage 1B -> Output: Register final combined color
            combined_color <= s1b_result;
            out_frag_x     <= s1b_frag_x;
            out_frag_y     <= s1b_frag_y;
            out_frag_z     <= s1b_frag_z;
            out_frag_valid <= s1b_frag_valid;
        end
    end

endmodule

`default_nettype wire
