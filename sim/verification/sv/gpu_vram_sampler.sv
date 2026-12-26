`timescale 1ns/1ps
module gpu_vram_sampler;
    import gpu_verify_pkg::*;
    bit sample;
    logic [31:0] captured [3][38400];
    pixel_t rgb [W*H], z [W*H];

    // 只读取物理 BRAM，不经回写通道修改 DUT。
    for (genvar bank = 0; bank < 3; bank++) begin : g_bank
        for (genvar slice = 0; slice < 38; slice++) begin : g_slice
            localparam int WORDS = slice == 37 ? 512 : 1024;
            always @(posedge sample) begin
                for (int i = 0; i < WORDS; i++)
                    captured[bank][slice*1024+i] =
                        gpu_verify_tb.dut.u_vram.g_bank[bank].g_slice[slice].words[i];
            end
        end
    end

    task automatic capture(input bit page);
        sample = 1;
        #1ps;
        sample = 0;
        for (int y = 0; y < H; y++) begin
            for (int x = 0; x < W; x++) begin
                int q;
                q = 16*((y/4)*80+x/4)+4*(y%4)+x%4;
                rgb[y*W+x] = captured[page][q/2][16*(q%2) +: 16];
                z[y*W+x] = captured[2][q/2][16*(q%2) +: 16];
            end
        end
    endtask
endmodule
