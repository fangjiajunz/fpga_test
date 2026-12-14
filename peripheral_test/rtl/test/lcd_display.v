`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : lcd_display
// 模块功能 : LCD 竖向 5 等分彩条显示测试模块（默认适配 4.3 寸 800x480 / ATK-4384）
//   1. 内部例化单时钟域 lcd_driver，并通过 pixel_req/pixel_x/pixel_y 接口生成 RGB565 彩条
//   2. 对外直接提供纯输出 LCD 物理引脚，可直接挂载到 app.v 或独立编译测试
// ==============================================================================

module lcd_display #(
    parameter integer        CLK_DIV = 2,
    parameter         [10:0] H_SYNC  = 11'd128,
    parameter         [10:0] H_BACK  = 11'd88,
    parameter         [10:0] H_DISP  = 11'd800,
    parameter         [10:0] H_FRONT = 11'd40,
    parameter         [10:0] V_SYNC  = 11'd2,
    parameter         [10:0] V_BACK  = 11'd33,
    parameter         [10:0] V_DISP  = 11'd480,
    parameter         [10:0] V_FRONT = 11'd10,
    parameter                DE_MODE = 1'b1
) (
    input wire clk,   // 50MHz 系统时钟
    input wire rst_n, // 全局复位，低有效

    output wire        lcd_bl,   // 背光控制
    output wire        lcd_clk,  // 像素时钟
    output wire        lcd_rst,  // LCD 复位，低有效
    output wire        lcd_de,   // 数据使能
    output wire        lcd_hs,   // 行同步
    output wire        lcd_vs,   // 场同步
    output wire [15:0] lcd_rgb,  // RGB565 数据

    input wire rxd

);
    wire [7:0] rx_raw_data;
    wire       rx_raw_valid;
    wire       rx_raw_frame_err;

    uart_rx #(
        .FIFO_EA (8),
        .UART_BPS(1000000)
    ) u_uart_rx (
        .clk           (clk),
        .rst_n         (rst_n),
        .i_uart_rx     (rxd),
        .o_tready      (1'b1),
        .o_tvalid      (rx_raw_valid),
        .o_tdata       (rx_raw_data),
        .o_frame_error (rx_raw_frame_err),
        .o_parity_error(),
        .o_overflow    ()
    );
    // RGB565 测试色
    localparam [15:0] COLOR_WHITE = 16'b11111_111111_11111;
    localparam [15:0] COLOR_BLACK = 16'b00000_000000_00000;
    localparam [15:0] COLOR_RED = 16'b11111_000000_00000;
    localparam [15:0] COLOR_GREEN = 16'b00000_111111_00000;
    localparam [15:0] COLOR_BLUE = 16'b00000_000000_11111;

    // 编译期常量分割，避免综合出除法器
    localparam [10:0] BAR_W1 = H_DISP / 11'd5;
    localparam [10:0] BAR_W2 = BAR_W1 * 11'd2;
    localparam [10:0] BAR_W3 = BAR_W1 * 11'd3;
    localparam [10:0] BAR_W4 = BAR_W1 * 11'd4;


    reg  [ 7:0] rx_color_byte1;
    reg  [ 7:0] rx_color_byte2;

    wire        pixel_req;
    wire [10:0] pixel_x;
    wire [10:0] pixel_y;
    reg  [15:0] rx_color;
    wire [15:0] pixel_data = rx_color;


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
        .clk  (clk),
        .rst_n(rst_n),
        .bl_en(1'b1),

        .frame_start(),
        .pixel_req  (pixel_req),
        .pixel_x    (pixel_x),
        .pixel_y    (pixel_y),
        .pixel_data (pixel_data),

        .lcd_bl (lcd_bl),
        .lcd_clk(lcd_clk),
        .lcd_rst(lcd_rst),
        .lcd_de (lcd_de),
        .lcd_hs (lcd_hs),
        .lcd_vs (lcd_vs),
        .lcd_rgb(lcd_rgb)
    );


    reg [7:0] rx_hi_buf;

    reg       data_count;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_hi_buf  <= 8'hFF;
            rx_color   <= COLOR_WHITE;
            data_count <= 1'b0;
        end else if (rx_raw_valid && !rx_raw_frame_err) begin
            if (!data_count) begin
                rx_hi_buf  <= rx_raw_data;
                data_count <= 1'b1;
            end else begin
                rx_color   <= {rx_hi_buf, rx_raw_data};
                data_count <= 1'b0;
            end
        end
    end



endmodule
