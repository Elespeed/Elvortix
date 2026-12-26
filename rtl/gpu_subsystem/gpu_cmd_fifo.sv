`default_nettype none
module gpu_cmd_fifo #(
    parameter int DEPTH = 16,
    parameter int WIDTH = 108
) (
    input wire clk, rst_n, push,
    input wire [WIDTH-1:0] push_data,
    input wire pop,
    output wire [WIDTH-1:0] pop_data,
    output wire full, empty,
    output logic [4:0] level
);
    localparam int PTR_WIDTH = DEPTH > 1 ? $clog2(DEPTH) : 1;
    (* ram_style = "distributed" *) logic [WIDTH-1:0] storage [0:DEPTH-1];
    logic [PTR_WIDTH-1:0] wr_ptr, rd_ptr;
    logic push_ok, pop_ok;

    assign full = level == 5'(DEPTH);
    assign empty = level == 0;
    assign push_ok = push && !full;
    assign pop_ok = pop && !empty;
    assign pop_data = storage[rd_ptr];

    // 满队列即使同拍出队也不接收入队。
    always_ff @(posedge clk) begin
        if (push_ok)
            storage[wr_ptr] <= push_data;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wr_ptr <= '0;
            rd_ptr <= '0;
            level <= '0;
        end else begin
            if (push_ok)
                wr_ptr <= wr_ptr == PTR_WIDTH'(DEPTH-1) ? '0 : wr_ptr + 1'b1;
            if (pop_ok)
                rd_ptr <= rd_ptr == PTR_WIDTH'(DEPTH-1) ? '0 : rd_ptr + 1'b1;
            case ({push_ok, pop_ok})
                2'b10: level <= level + 1'b1;
                2'b01: level <= level - 1'b1;
                default: ;
            endcase
        end
    end
endmodule
`default_nettype wire
