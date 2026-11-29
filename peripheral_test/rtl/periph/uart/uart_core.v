`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : uart_core
// 模块功能 : UART 收发核心封装 (整合 AXI-Stream uart_tx/uart_rx 与双 64B FIFO)
//   1. 接收通路：uart_rx -> fifo_8x64 (Show-Ahead) -> 单拍 rx_valid 字节流
//   2. 发送通路：tx_wrreq -> fifo_8x64 (Show-Ahead) -> 直连 AXI-Stream uart_tx
//      (取消旧版 TX_IDLE/WAIT_BUSY/WAIT_DONE 包装状态机，实现零冗余握手)
//   3. 保持外部端口完全兼容，同时透出 PARITY / STOP_BITS 配置参数
// ==============================================================================

module uart_core #(
    parameter integer UART_BPS        = 115200,
    parameter integer CLK_FREQ        = 50_000_000,
    // 必须和 fifo_8x64 的 LPM_SHOWAHEAD 配置保持一致 (当前 IP 为 LPM_SHOWAHEAD="ON")
    parameter integer FIFO_SHOW_AHEAD = 1,
    parameter         PARITY          = "NONE",
    parameter integer STOP_BITS       = 1
) (
    input wire clk,
    input wire rst_n,

    input  wire rxd,
    output wire txd,

    // RX 接收流接口 (内部自动从 RX FIFO 读出为稳定字节流)
    output reg  [7:0] rx_data,          // 接收到的数据字节
    output reg        rx_valid,         // 数据有效指示（单拍高电平脉冲）
    output wire       rx_empty,         // RX FIFO 空标志
    output wire       rx_full,          // RX FIFO 满标志
    output reg        rx_overflow,      // sticky：因 RX FIFO 满而丢弃了字节
    output reg        rx_frame_error,   // sticky：收到过停止位不是高的帧
    input  wire       rx_overflow_clr,  // 高电平清 rx_overflow
    input  wire       rx_frame_err_clr, // 高电平清 rx_frame_error

    // TX FIFO 接口
    input  wire [7:0] tx_data,   // 写入的数据
    input  wire       tx_wrreq,  // 写请求
    output wire       tx_full    // TX FIFO 满标志
);

    // -------------------------------------------------------------------------
    // 1. 串口接收物理层 (AXI-Stream Master)
    // -------------------------------------------------------------------------
    wire [7:0] rx_raw_data;
    wire       rx_raw_valid;
    wire       rx_raw_frame_err;

    uart_rx #(
        .CLK_FREQ(CLK_FREQ),
        .UART_BPS(UART_BPS),
        .PARITY  (PARITY),
        .FIFO_EA (0)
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

    // -------------------------------------------------------------------------
    // 2. RX FIFO (Show-Ahead) 与自动读流输出
    // -------------------------------------------------------------------------
    wire       rx_fifo_wrreq = rx_raw_valid & ~rx_full;
    wire [7:0] rx_fifo_q;
    wire       rx_fifo_rdreq = !rx_empty;

    fifo_8x64 u_rx_fifo (
        .clock(clk),
        .sclr (~rst_n),
        .data (rx_raw_data),
        .wrreq(rx_fifo_wrreq),
        .rdreq(rx_fifo_rdreq),
        .empty(rx_empty),
        .full (rx_full),
        .q    (rx_fifo_q),
        .usedw()
    );

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_data  <= 8'h00;
            rx_valid <= 1'b0;
        end else begin
            rx_valid <= rx_fifo_rdreq;
            if (rx_fifo_rdreq) begin
                rx_data <= rx_fifo_q;
            end
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_overflow <= 1'b0;
        end else if (rx_overflow_clr) begin
            rx_overflow <= 1'b0;
        end else if (rx_raw_valid && rx_full) begin
            rx_overflow <= 1'b1;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_frame_error <= 1'b0;
        end else if (rx_frame_err_clr) begin
            rx_frame_error <= 1'b0;
        end else if (rx_raw_frame_err) begin
            rx_frame_error <= 1'b1;
        end
    end

    // -------------------------------------------------------------------------
    // 3. TX FIFO (Show-Ahead) 直连 AXI-Stream uart_tx
    // -------------------------------------------------------------------------
    wire [7:0] tx_fifo_q;
    wire       tx_fifo_empty;
    wire       tx_i_tready;
    wire       tx_fifo_rdreq = (!tx_fifo_empty) && tx_i_tready;

    fifo_8x64 u_tx_fifo (
        .clock(clk),
        .sclr (~rst_n),
        .data (tx_data),
        .wrreq(tx_wrreq),
        .rdreq(tx_fifo_rdreq),
        .empty(tx_fifo_empty),
        .full (tx_full),
        .q    (tx_fifo_q),
        .usedw()
    );

    uart_tx #(
        .CLK_FREQ  (CLK_FREQ),
        .UART_BPS  (UART_BPS),
        .PARITY    (PARITY),
        .STOP_BITS (STOP_BITS),
        .BYTE_WIDTH(1),
        .FIFO_EA   (0)
    ) u_uart_tx (
        .clk      (clk),
        .rst_n    (rst_n),
        .i_tready (tx_i_tready),
        .i_tvalid (!tx_fifo_empty),
        .i_tdata  (tx_fifo_q),
        .i_tkeep  (1'b1),
        .i_tlast  (1'b1),
        .o_uart_tx(txd)
    );

endmodule
