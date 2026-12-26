`default_nettype none

// Spec-ref: unit_006_pixel_pipeline.md `3d3eb12fc88ca050` 2026-06-29
//
// Framebuffer Promote — RGB565 to Q4.7 Conversion
//
// Combinational module that promotes a 16-bit RGB565 framebuffer pixel to three
// 16-bit Q4.7 signed fixed-point channels for alpha blending readback.
//
// Maps UNORM [0, 1.0] exactly to Q4.7 [0x000, 0x080].  Matches the digital
// twin `fb_promote.rs` (gs-pixel-write).  The framebuffer has no alpha
// channel, so callers supply opaque alpha (0x080) at the combiner input.
//
// See: UNIT-006 (Pixel Pipeline, Alpha Blending), REQ-005.03,
//      REQ-004.02 (Extended Precision Fragment Processing)

module fb_promote (
    // Input: RGB565 framebuffer pixel (16 bits)
    //   [15:11] = R5
    //   [10:5]  = G6
    //   [4:0]   = B5
    input  wire [15:0] pixel_rgb565,

    // Output: Q4.7 per channel (16-bit lanes, value in low bits,
    // [0, 1.0] = [0x000, 0x080])
    output wire [15:0] r_q47,
    output wire [15:0] g_q47,
    output wire [15:0] b_q47
);

    // ========================================================================
    // Channel Extraction
    // ========================================================================

    wire [4:0] r5 = pixel_rgb565[15:11];
    wire [5:0] g6 = pixel_rgb565[10:5];
    wire [4:0] b5 = pixel_rgb565[4:0];

    // ========================================================================
    // R5 -> Q4.7 Promotion
    // ========================================================================
    // r_q47 = ((r5 << 2) | (r5 >> 3)) + (r5 >> 4)
    // Base MSB-replication ((r5<<2)|(r5>>3)) gives max 0x7F (127); adding
    // (r5>>4) lands all-ones exactly on 0x080 = 1.0 while keeping smaller
    // values within 1 LSB of the ideal `v * 0x080 / 31` ratio.  The 8-bit
    // intermediate value occupies the low bits of the 16-bit Q4.7 lane.

    wire [7:0] r_val = ({1'b0, r5, 2'b0} | {6'b0, r5[4:3]}) + {7'b0, r5[4]};

    // ========================================================================
    // G6 -> Q4.7 Promotion
    // ========================================================================
    // g_q47 = ((g6 << 1) | (g6 >> 5)) + (g6 >> 5)
    // Base max 0x7F; the two (g6>>5) terms supply the final LSB so 0x3F
    // lands on 0x080.

    wire [7:0] g_val = ({1'b0, g6, 1'b0} | {7'b0, g6[5]}) + {7'b0, g6[5]};

    // ========================================================================
    // B5 -> Q4.7 Promotion
    // ========================================================================
    // Same scheme as R5.

    wire [7:0] b_val = ({1'b0, b5, 2'b0} | {6'b0, b5[4:3]}) + {7'b0, b5[4]};

    // Zero-extend each 8-bit Q4.7 value into the low bits of the 16-bit lane.
    assign r_q47 = {8'b0, r_val};
    assign g_q47 = {8'b0, g_val};
    assign b_q47 = {8'b0, b_val};

endmodule

`default_nettype wire
