`timescale 1ns / 1ps

// 从实际发出 AUTO REFRESH 的时钟边沿重新计时。提前申请，给在途数据、
// tRAS、tWR 和 PRE ALL 留出时间。即使用户端永久反压也不能推迟计时。
module sdram_refresh #(
    parameter integer CLK_FREQ_MHZ     = 100,
    parameter integer REF_INTERVAL_CNT = CLK_FREQ_MHZ * 64000 / 8192,
    parameter integer REF_MARGIN_CLK   = 20
) (
    input  wire clk,
    input  wire rst_n,
    input  wire init_done,
    input  wire ref_ack,
    output wire ref_req
);
    localparam integer REQ_CYCLE = REF_INTERVAL_CNT - REF_MARGIN_CLK;
    reg [15:0] elapsed;

    assign ref_req = init_done && (elapsed >= REQ_CYCLE[15:0]);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            elapsed <= 16'd0;
        else if (!init_done || ref_ack)
            elapsed <= 16'd0;
        else
            elapsed <= elapsed + 1'b1;
    end

    // synthesis translate_off
    initial begin
        if (REQ_CYCLE <= 0 || REF_INTERVAL_CNT > 65535)
            $fatal(1, "Invalid refresh interval");
    end
    always @(posedge clk) begin
        if (init_done && elapsed >= REF_INTERVAL_CNT[15:0])
            $fatal(1, "SDRAM refresh deadline missed");
    end
    // synthesis translate_on
endmodule
