`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : uart_lcd_app
// 模块功能 : 串口图像接收 -> SDRAM 单缓冲显存 -> RGB TFT-LCD 显示子系统
//   1. 通过 uart_rx 接收高字节在前的 RGB565 原始像素流，每 2 字节拼装为 1 像素
//   2. 写入 sdram_vram_top 单缓冲显存，并对接 lcd_driver 持续刷新 800x480 屏幕
//   3. wr_sof_rst 脉冲用于复位写地址、半像素对齐及错误状态锁存
// ==============================================================================

module uart_lcd_app #(
    parameter integer CLK_FREQ = 50_000_000,
    parameter integer UART_BPS = 1_000_000,
    parameter integer H_DISP   = 800,
    parameter integer V_DISP   = 480
) (
    // 时钟与复位
    input wire sys_clk,
    input wire rst_n_sys,
    input wire clk_100m,
    input wire clk_100m_shift,
    input wire rst_n_100m,

    // 控制与串口输入
    input wire uart_rxd,
    input wire wr_sof_rst,

    // 状态输出
    output wire init_done,
    output reg  uart_err_seen,
    output reg  rd_underflow_seen,

    // SDRAM 物理芯片接口
    output wire        sdram_clk,
    output wire        sdram_cke,
    output wire        sdram_cs_n,
    output wire        sdram_ras_n,
    output wire        sdram_cas_n,
    output wire        sdram_we_n,
    output wire [ 1:0] sdram_ba,
    output wire [12:0] sdram_addr,
    output wire [ 1:0] sdram_dqm,
    inout  wire [15:0] sdram_data,

    // RGB TFT-LCD 物理接口
    output wire        lcd_bl,
    output wire        lcd_clk,
    output wire        lcd_rst,
    output wire        lcd_de,
    output wire        lcd_hs,
    output wire        lcd_vs,
    output wire [15:0] lcd_rgb
);

    // ================================================================
    // 1. 高速串口接收与 16-bit RGB565 像素拼装 (高字节在前)
    // ================================================================
    wire [7:0] rx_data;
    wire       rx_valid;
    wire       rx_frame_err;

    uart_rx #(
        .CLK_FREQ(CLK_FREQ),
        .UART_BPS(UART_BPS),
        .FIFO_EA (8)
    ) u_uart_rx (
        .clk           (sys_clk),
        .rst_n         (rst_n_sys),
        .i_uart_rx     (uart_rxd),
        .o_tready      (1'b1),
        .o_tvalid      (rx_valid),
        .o_tdata       (rx_data),
        .o_frame_error (rx_frame_err),
        .o_parity_error(),
        .o_overflow    ()
    );

    reg        vram_wr_en;
    reg [15:0] vram_wr_data;
    reg [ 7:0] hi_byte_buf;
    reg        byte_half;

    always @(posedge sys_clk or negedge rst_n_sys) begin
        if (!rst_n_sys) begin
            vram_wr_en    <= 1'b0;
            vram_wr_data  <= 16'd0;
            hi_byte_buf   <= 8'd0;
            byte_half     <= 1'b0;
            uart_err_seen <= 1'b0;
        end else begin
            vram_wr_en <= 1'b0;
            if (wr_sof_rst) begin
                byte_half     <= 1'b0;
                uart_err_seen <= 1'b0;
            end else if (rx_valid) begin
                if (rx_frame_err) begin
                    byte_half     <= 1'b0;
                    uart_err_seen <= 1'b1;
                end else if (!byte_half) begin
                    hi_byte_buf <= rx_data;
                    byte_half   <= 1'b1;
                end else begin
                    vram_wr_data <= {hi_byte_buf, rx_data};
                    vram_wr_en   <= 1'b1;
                    byte_half    <= 1'b0;
                end
            end
        end
    end

    // ================================================================
    // 2. SDRAM 单缓冲显存
    // ================================================================
    wire        lcd_frame_start;
    wire        lcd_pixel_req;
    wire [15:0] lcd_pixel_data;
    wire        rd_underflow;

    sdram_vram_top #(
        .H_DISP(H_DISP),
        .V_DISP(V_DISP)
    ) u_sdram_vram_top (
        .ref_clk     (clk_100m),
        .out_clk     (clk_100m_shift),
        .rst_n       (rst_n_100m),
        .init_done   (init_done),
        .user_wr_clk (sys_clk),
        .user_wr_en  (vram_wr_en),
        .user_wr_data(vram_wr_data),
        .user_wr_sof (wr_sof_rst),
        .user_wr_full(),
        .user_rd_clk (sys_clk),
        .frame_start (lcd_frame_start),
        .pixel_req   (lcd_pixel_req),
        .pixel_data  (lcd_pixel_data),
        .rd_underflow(rd_underflow),
        .sdram_clk   (sdram_clk),
        .sdram_cke   (sdram_cke),
        .sdram_cs_n  (sdram_cs_n),
        .sdram_ras_n (sdram_ras_n),
        .sdram_cas_n (sdram_cas_n),
        .sdram_we_n  (sdram_we_n),
        .sdram_ba    (sdram_ba),
        .sdram_addr  (sdram_addr),
        .sdram_dqm   (sdram_dqm),
        .sdram_data  (sdram_data)
    );

    always @(posedge sys_clk or negedge rst_n_sys) begin
        if (!rst_n_sys) rd_underflow_seen <= 1'b0;
        else if (wr_sof_rst) rd_underflow_seen <= 1'b0;
        else if (rd_underflow) rd_underflow_seen <= 1'b1;
    end

    // ================================================================
    // 3. RGB TFT-LCD 时序驱动
    // ================================================================
    lcd_driver #(
        .H_DISP(H_DISP[10:0]),
        .V_DISP(V_DISP[10:0])
    ) u_lcd_driver (
        .clk        (sys_clk),
        .rst_n      (rst_n_sys),
        .bl_en      (init_done),
        .frame_start(lcd_frame_start),
        .pixel_req  (lcd_pixel_req),
        .pixel_x    (),
        .pixel_y    (),
        .pixel_data (lcd_pixel_data),
        .lcd_bl     (lcd_bl),
        .lcd_clk    (lcd_clk),
        .lcd_rst    (lcd_rst),
        .lcd_de     (lcd_de),
        .lcd_hs     (lcd_hs),
        .lcd_vs     (lcd_vs),
        .lcd_rgb    (lcd_rgb)
    );

endmodule
