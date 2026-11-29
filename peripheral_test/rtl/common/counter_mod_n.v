`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : counter_mod_n
// 模块功能 : 通用参数化模 N 计数器 (迁移自 zynq_test 并优化)
//   1. limit = N 时，计数范围为 0 ~ N-1
//   2. tick 为组合逻辑周期末脉冲 (count >= limit - 1)，用于同步重载或无缝触发
//   3. 统一采用低电平异步复位，并对 limit == 0 与动态调小 limit 做边界保护
// ==============================================================================

module counter_mod_n #(
    parameter integer WIDTH = 16
) (
    input  wire             clk,
    input  wire             rst_n,

    // 控制接口
    input  wire             clear,
    input  wire             enable,

    // 计数配置
    input  wire [WIDTH-1:0] limit,

    // 计数输出
    output reg  [WIDTH-1:0] count,
    output wire             tick
);

    wire [WIDTH-1:0] last_count = (limit > {{(WIDTH-1){1'b0}}, 1'b1})
                                ? (limit - {{(WIDTH-1){1'b0}}, 1'b1})
                                : {WIDTH{1'b0}};

    assign tick = enable && !clear && (limit != {WIDTH{1'b0}}) && (count >= last_count);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            count <= {WIDTH{1'b0}};
        end else if (clear || (limit == {WIDTH{1'b0}})) begin
            count <= {WIDTH{1'b0}};
        end else if (enable) begin
            if (tick) begin
                count <= {WIDTH{1'b0}};
            end else begin
                count <= count + {{(WIDTH-1){1'b0}}, 1'b1};
            end
        end
    end

endmodule
