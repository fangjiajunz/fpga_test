`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : tick_gen
// 模块功能 : 通用定时节拍发生器 (基于 counter_mod_n 实现)
//   1. 每隔 MAX_COUNT + 1 个时钟周期输出一拍高电平脉冲 tick
//   2. 根据 MAX_COUNT 自动推导最小计数位宽，避免固定位宽导致的资源浪费或溢出
// ==============================================================================

module tick_gen #(
    parameter integer MAX_COUNT = 50_000_000 - 1
) (
    input  wire clk,
    input  wire rst_n,
    output reg  tick
);

    localparam integer LIMIT_VAL = (MAX_COUNT < 0) ? 1 : (MAX_COUNT + 1);
    localparam integer CNT_WIDTH = (LIMIT_VAL <= 1) ? 1 : $clog2(LIMIT_VAL + 1);
    localparam [CNT_WIDTH-1:0] LIMIT_CFG = LIMIT_VAL[CNT_WIDTH-1:0];

    wire [CNT_WIDTH-1:0] count_unused;
    wire                 period_tick;

    counter_mod_n #(
        .WIDTH(CNT_WIDTH)
    ) u_counter (
        .clk   (clk),
        .rst_n (rst_n),
        .clear (1'b0),
        .enable(1'b1),
        .limit (LIMIT_CFG),
        .count (count_unused),
        .tick  (period_tick)
    );

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tick <= 1'b0;
        end else begin
            tick <= period_tick;
        end
    end

endmodule
