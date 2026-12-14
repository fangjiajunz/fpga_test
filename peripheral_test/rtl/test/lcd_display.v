`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : lcd_display
// 模块功能 : LCD 竖向 5 等分彩条像素生成测试模块
//   1. 运行在系统时钟 clk 单时钟域，响应 lcd_driver 的 pixel_req 信号
//   2. 在 pixel_req 有效拍按 0-based 列坐标 pixel_x 生成 RGB565 彩条，下一拍有效
// ==============================================================================

module lcd_display #(
    parameter [10:0] H_DISP = 11'd800,
    parameter [10:0] V_DISP = 11'd480
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        pixel_req,
    input  wire [10:0] pixel_x,
    input  wire [10:0] pixel_y,
    output reg  [15:0] pixel_data
);

    // RGB565 测试色
    localparam [15:0] COLOR_WHITE = 16'b11111_111111_11111;
    localparam [15:0] COLOR_BLACK = 16'b00000_000000_00000;
    localparam [15:0] COLOR_RED   = 16'b11111_000000_00000;
    localparam [15:0] COLOR_GREEN = 16'b00000_111111_00000;
    localparam [15:0] COLOR_BLUE  = 16'b00000_000000_11111;

    // 编译期常量分割，避免综合出除法器
    localparam [10:0] BAR_W1 = H_DISP / 11'd5;
    localparam [10:0] BAR_W2 = BAR_W1 * 11'd2;
    localparam [10:0] BAR_W3 = BAR_W1 * 11'd3;
    localparam [10:0] BAR_W4 = BAR_W1 * 11'd4;

    // 在 pixel_req 有效时根据 pixel_x 生成竖向 5 等分彩条（下一拍输出给 lcd_driver）
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pixel_data <= COLOR_BLACK;
        end else if (pixel_req) begin
            if (pixel_y >= V_DISP) begin
                pixel_data <= COLOR_BLACK;
            end else if (pixel_x < BAR_W1) begin
                pixel_data <= COLOR_WHITE;
            end else if (pixel_x < BAR_W2) begin
                pixel_data <= COLOR_BLACK;
            end else if (pixel_x < BAR_W3) begin
                pixel_data <= COLOR_RED;
            end else if (pixel_x < BAR_W4) begin
                pixel_data <= COLOR_GREEN;
            end else begin
                pixel_data <= COLOR_BLUE;
            end
        end
    end

endmodule
