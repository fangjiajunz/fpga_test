`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : lcd_colorbar
// 模块功能 : LCD 彩条显示测试封装（默认适配 4.3 寸 800x480 / ATK-4384）
//   1. 例化单时钟域 lcd_driver 与 lcd_display，通过统一像素请求接口互联
//   2. 对外直接提供纯输出 LCD 物理引脚，可直接挂载到 top.v 或独立编译测试
// ==============================================================================

module lcd_colorbar #(
    parameter integer CLK_DIV = 2,
    parameter [10:0]  H_SYNC  = 11'd128,
    parameter [10:0]  H_BACK  = 11'd88,
    parameter [10:0]  H_DISP  = 11'd800,
    parameter [10:0]  H_FRONT = 11'd40,
    parameter [10:0]  V_SYNC  = 11'd2,
    parameter [10:0]  V_BACK  = 11'd33,
    parameter [10:0]  V_DISP  = 11'd480,
    parameter [10:0]  V_FRONT = 11'd10,
    parameter         DE_MODE = 1'b1
) (
    input  wire        clk,      // 50MHz 系统时钟
    input  wire        rst_n,    // 全局复位，低有效

    output wire        lcd_bl,   // 背光控制
    output wire        lcd_clk,  // 像素时钟
    output wire        lcd_rst,  // LCD 复位，低有效
    output wire        lcd_de,   // 数据使能
    output wire        lcd_hs,   // 行同步
    output wire        lcd_vs,   // 场同步
    output wire [15:0] lcd_rgb   // RGB565 数据
);

    wire        pixel_req;
    wire [10:0] pixel_x;
    wire [10:0] pixel_y;
    wire [15:0] pixel_data;

    lcd_driver #(
        .CLK_DIV(CLK_DIV),
        .H_SYNC (H_SYNC),
        .H_BACK (H_BACK),
        .H_DISP (H_DISP),
        .H_FRONT(H_FRONT),
        .V_SYNC (V_SYNC),
        .V_BACK (V_BACK),
        .V_DISP (V_DISP),
        .V_FRONT(V_FRONT),
        .DE_MODE(DE_MODE)
    ) u_lcd_driver (
        .clk        (clk),
        .rst_n      (rst_n),
        .bl_en      (1'b1),

        .frame_start(),
        .pixel_req  (pixel_req),
        .pixel_x    (pixel_x),
        .pixel_y    (pixel_y),
        .pixel_data (pixel_data),

        .lcd_bl     (lcd_bl),
        .lcd_clk    (lcd_clk),
        .lcd_rst    (lcd_rst),
        .lcd_de     (lcd_de),
        .lcd_hs     (lcd_hs),
        .lcd_vs     (lcd_vs),
        .lcd_rgb    (lcd_rgb)
    );

    lcd_display #(
        .H_DISP(H_DISP),
        .V_DISP(V_DISP)
    ) u_lcd_display (
        .clk       (clk),
        .rst_n     (rst_n),
        .pixel_req (pixel_req),
        .pixel_x   (pixel_x),
        .pixel_y   (pixel_y),
        .pixel_data(pixel_data)
    );

endmodule
