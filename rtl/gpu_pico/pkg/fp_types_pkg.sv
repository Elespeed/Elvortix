`default_nettype none

// Spec-ref: unit_006_pixel_pipeline.md `3d3eb12fc88ca050` 2026-06-29
//
// fp_types_pkg — Q4.7 Fixed-Point Type Definitions and Promotion Functions
//
// Single authoritative source for the Q4.7 signed fixed-point type used
// throughout the pixel pipeline, along with named promotion functions for
// converting UQ1.7 texture cache channels and UNORM8 values to Q4.7.
//
// Q4.7 format: 1 sign bit, 3 integer bits, 7 fractional bits (11 bits total).
// UNORM color range [0.0, 1.0] maps to [0x000, 0x080].
//
// The 7 fractional bits are matched to the RGB565 framebuffer (5-6 bits per
// channel); the 3 integer + sign bits give the headroom the color combiner's
// unsaturated (A-B)*C+D feedback path needs before saturation.  Q4.7 channels
// are carried on the 64-bit fragment bus in 16-bit lanes (value in the low 11
// bits, sign-extended); the combiner consumes only the low 11 bits.
//
// Promotion formulas match UNIT-011 (Onward Conversion to Q4.7) and the
// digital twin (gs-twin-core texel.rs, tex_decode.rs, palette-lut).
//
// See: UNIT-006 (Pixel Pipeline), UNIT-010 (Color Combiner), UNIT-011,
//      REQ-004.02 (Extended Precision Fragment Processing)

package fp_types_pkg;

    // ========================================================================
    // Q4.7 Signed Fixed-Point Type
    // ========================================================================
    // 11-bit signed: [10] sign, [9:7] integer, [6:0] fraction
    // Range: approximately -8.0 to +7.9921875
    typedef logic signed [10:0] q4_7_t;

    // ========================================================================
    // Arithmetic Constants
    // ========================================================================
    // Package-level constants consumed by importing modules; suppress standalone
    // unused-parameter warnings.
    // verilator lint_off UNUSEDPARAM
    // 1.0 in Q4.7 = 0x080 = 128
    localparam q4_7_t Q47_ONE  = 11'sh080;
    // 0.0 in Q4.7 = 0x000
    localparam q4_7_t Q47_ZERO = 11'sh000;
    // verilator lint_on UNUSEDPARAM

    // ========================================================================
    // Channel Expansion to UQ1.7 (8-bit) Functions
    // ========================================================================
    // Expand N-bit UNORM channels to 8-bit UQ1.7 via bit-replication with
    // correction, then drop the low bit (>> 1) to fit 7 fractional bits.
    // Full-scale input maps to exactly 0x80 (1.0 in UQ1.7).
    //
    // These match the gs-twin ch*_to_uq17() helpers (tex_decode.rs,
    // palette-lut) and are used by all block decoders and uncompressed
    // texture decoders.  Each is `(<UQ1.8 expansion>) >> 1`.
    //
    // See: DD-038 (UQ1.7 Channel Format), UNIT-011.04 (Block Decompressor)

    // The 9-bit `uq18` intermediate keeps the full UQ1.8 expansion; only the
    // top 8 bits [8:1] are returned (the >>1 to UQ1.7), so bit [0] is dropped.
    // Suppress both the dropped-LSB (UNUSEDSIGNAL) and Verilator's
    // function-local driven-analysis (UNDRIVEN) reports for these helpers.
    // verilator lint_off UNUSEDSIGNAL
    // verilator lint_off UNDRIVEN

    // 5-bit -> UQ1.7: R5/B5 channels from RGB565
    // ({1'b0, ch5, ch5[4:2]} + {8'b0, ch5[4]}) >> 1  =>  31 -> 0x80
    function automatic [7:0] ch5_to_uq17(input logic [4:0] ch5);
        logic [8:0] uq18;
        uq18 = {1'b0, ch5, ch5[4:2]} + {8'b0, ch5[4]};
        ch5_to_uq17 = uq18[8:1];
    endfunction

    // 6-bit -> UQ1.7: G6 channel from RGB565
    // ({1'b0, ch6, ch6[5:4]} + {8'b0, ch6[5]}) >> 1  =>  63 -> 0x80
    function automatic [7:0] ch6_to_uq17(input logic [5:0] ch6);
        logic [8:0] uq18;
        uq18 = {1'b0, ch6, ch6[5:4]} + {8'b0, ch6[5]};
        ch6_to_uq17 = uq18[8:1];
    endfunction

    // 8-bit -> UQ1.7: RGBA8888, R8, BC3 alpha, BC4 red
    // ({1'b0, ch8} + {8'b0, ch8[7]}) >> 1  =>  255 -> 0x80
    function automatic [7:0] ch8_to_uq17(input logic [7:0] ch8);
        logic [8:0] uq18;
        uq18 = {1'b0, ch8} + {8'b0, ch8[7]};
        ch8_to_uq17 = uq18[8:1];
    endfunction

    // 4-bit -> UQ1.7: BC2 explicit alpha
    // ({1'b0, ch4, ch4} + {8'b0, ch4[3]}) >> 1  =>  15 -> 0x80
    function automatic [7:0] ch4_to_uq17(input logic [3:0] ch4);
        logic [8:0] uq18;
        uq18 = {1'b0, ch4, ch4} + {8'b0, ch4[3]};
        ch4_to_uq17 = uq18[8:1];
    endfunction

    // verilator lint_on UNDRIVEN
    // verilator lint_on UNUSEDSIGNAL

    // ========================================================================
    // UQ1.7 -> Q4.7 Promotion Function
    // ========================================================================
    // Promotes an 8-bit UQ1.7 channel value to Q4.7 by zero-extension.
    // {3'b000, channel[7:0]} = 3+8 = 11 bits
    // UQ1.7 and Q4.7 share the same 7 fractional bits, so UQ1.7 value 0x80
    // (1.0) maps to Q4.7 value 0x080 (1.0) with no shift and no precision loss.
    //
    // Used for texel promotion (UNIT-011, UNIT-006 Stage 3).
    function automatic q4_7_t promote_uq17_to_q47(input logic [7:0] channel);
        promote_uq17_to_q47 = {3'b000, channel[7:0]};
    endfunction

    // ========================================================================
    // UNORM8 -> Q4.7 Promotion Function
    // ========================================================================
    // Promotes an 8-bit unsigned normalized value to Q4.7 by taking the top
    // 7 bits into the 7 fractional bits.
    // {4'b0000, unorm8[7:1]} = 4+7 = 11 bits
    // unorm8=255 -> 0x07F (close to 1.0), unorm8=0 -> 0x000
    //
    // Used for vertex color promotion (FR-134-3) and CONST_COLOR register
    // promotion (RGBA8888 UNORM8 to Q4.7).
    // Only the top 7 bits unorm8[7:1] are kept; the LSB is dropped by the
    // 8->7 fractional-bit narrowing, so suppress its UNUSEDSIGNAL report.
    // verilator lint_off UNUSEDSIGNAL
    function automatic q4_7_t promote_unorm8_to_q47(input logic [7:0] unorm8);
        promote_unorm8_to_q47 = {4'b0000, unorm8[7:1]};
    endfunction
    // verilator lint_on UNUSEDSIGNAL

    // ========================================================================
    // SRAM Arbiter Port Types (sram_port_if contract)
    // ========================================================================
    // Client-to-server request on an sram_arbiter port. Matches the raw port
    // shape of sram_arbiter ports 0-3 (the server side remains 4-port-per-port
    // today; the interface groups fields for type-safe client/monitor views).

    // verilator lint_off UNUSEDSIGNAL

    typedef struct packed {
        logic        we;          // 1 = write, 0 = read
        logic [23:0] addr;        // 24-bit word address into memory space
        logic [31:0] wdata;       // Single-word write data (bits [15:0] used today)
        logic [7:0]  burst_len;   // 0 = single word, N = N words in burst
        logic [15:0] burst_wdata; // Burst write 16-bit word (supplied on wdata_req)
    } sram_req_t;

    // Server-to-client response on an sram_arbiter port. burst_data_valid pulses
    // for each 16-bit word of a read burst; burst_wdata_req pulses for each
    // 16-bit word the server expects on burst_wdata. ack pulses once per
    // completed transaction (single or burst).
    typedef struct packed {
        logic [31:0] rdata;            // Single-word read result
        logic [15:0] burst_rdata;      // Current 16-bit word of a read burst
        logic        burst_data_valid; // burst_rdata valid this cycle
        logic        burst_wdata_req;  // Server requests next 16-bit burst write word
        logic        ack;              // Transaction complete pulse
    } sram_resp_t;

    // verilator lint_on UNUSEDSIGNAL

endpackage

`default_nettype wire
