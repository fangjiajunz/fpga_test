`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : tb_uart_axi
// 模块功能 : 验证 uart_tx / uart_rx 的迁移扩展特性
//   1. 小数波特率周期补偿 (50MHz @ 921600bps -> BAUD_CYCLES_FRAC = 3)
//   2. EVEN 奇偶校验 + STOP_BITS = 2
//   3. BYTE_WIDTH = 2 多字节 AXI-Stream (含稀疏 i_tkeep) + EXTRA_BYTE_AFTER_TRANSFER
//   4. 内置纯 Verilog FIFO (FIFO_EA = 3)
// ==============================================================================

module tb_uart_axi;

    reg clk;
    reg rst_n;

    initial begin
        clk = 1'b0;
        forever #10 clk = ~clk;
    end

    wire        tx_tready;
    reg         tx_tvalid;
    reg  [15:0] tx_tdata;
    reg  [ 1:0] tx_tkeep;
    reg         tx_tlast;
    wire        uart_line;

    wire        rx_tvalid;
    wire [ 7:0] rx_tdata;
    wire        rx_frame_err;
    wire        rx_parity_err;
    wire        rx_overflow;

    uart_tx #(
        .CLK_FREQ                 (50_000_000),
        .UART_BPS                 (921600),
        .PARITY                   ("EVEN"),
        .STOP_BITS                (2),
        .BYTE_WIDTH               (2),
        .FIFO_EA                  (3),
        .EXTRA_BYTE_AFTER_TRANSFER("\015"),
        .EXTRA_BYTE_AFTER_PACKET  ("")
    ) u_uart_tx (
        .clk      (clk),
        .rst_n    (rst_n),
        .i_tready (tx_tready),
        .i_tvalid (tx_tvalid),
        .i_tdata  (tx_tdata),
        .i_tkeep  (tx_tkeep),
        .i_tlast  (tx_tlast),
        .o_uart_tx(uart_line)
    );

    uart_rx #(
        .CLK_FREQ(50_000_000),
        .UART_BPS(921600),
        .PARITY  ("EVEN"),
        .FIFO_EA (3)
    ) u_uart_rx (
        .clk           (clk),
        .rst_n         (rst_n),
        .i_uart_rx     (uart_line),
        .o_tready      (1'b1),
        .o_tvalid      (rx_tvalid),
        .o_tdata       (rx_tdata),
        .o_frame_error (rx_frame_err),
        .o_parity_error(rx_parity_err),
        .o_overflow    (rx_overflow)
    );

    reg [7:0] rx_buf [0:15];
    integer   rx_cnt;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_cnt <= 0;
        end else if (rx_tvalid) begin
            rx_buf[rx_cnt] <= rx_tdata;
            rx_cnt         <= rx_cnt + 1;
        end
    end

    integer wait_cycs;
    integer err_cnt;

    initial begin
        err_cnt   = 0;
        rst_n     = 1'b0;
        tx_tvalid = 1'b0;
        tx_tdata  = 16'h0000;
        tx_tkeep  = 2'b00;
        tx_tlast  = 1'b0;

        repeat (5) @(posedge clk);
        rst_n <= 1'b1;
        @(posedge clk);

        // 发送两笔 AXI-Stream 传输:
        // 1) 16'h5A3C, tkeep=2'b11 -> 发送 0x3C, 0x5A, 0x0D (CR)
        // 2) 16'hBEEF, tkeep=2'b10 (跳过低字节) -> 发送 0xBE, 0x0D (CR)
        tx_tvalid <= 1'b1;
        tx_tdata  <= 16'h5A3C;
        tx_tkeep  <= 2'b11;
        tx_tlast  <= 1'b0;
        @(posedge clk);

        tx_tvalid <= 1'b1;
        tx_tdata  <= 16'hBEEF;
        tx_tkeep  <= 2'b10;
        tx_tlast  <= 1'b1;
        @(posedge clk);

        tx_tvalid <= 1'b0;

        // 等待全部 5 字节接收完成
        wait_cycs = 0;
        while (rx_cnt < 5 && wait_cycs < 10000) begin
            @(posedge clk);
            wait_cycs = wait_cycs + 1;
        end
        repeat (20) @(posedge clk);

        if (rx_cnt !== 5) begin
            $display("FAIL: expected 5 bytes, got %0d", rx_cnt);
            err_cnt = err_cnt + 1;
        end else begin
            if (rx_buf[0] !== 8'h3C) begin $display("FAIL[0]: %02h", rx_buf[0]); err_cnt = err_cnt + 1; end
            if (rx_buf[1] !== 8'h5A) begin $display("FAIL[1]: %02h", rx_buf[1]); err_cnt = err_cnt + 1; end
            if (rx_buf[2] !== 8'h0D) begin $display("FAIL[2]: %02h", rx_buf[2]); err_cnt = err_cnt + 1; end
            if (rx_buf[3] !== 8'hBE) begin $display("FAIL[3]: %02h", rx_buf[3]); err_cnt = err_cnt + 1; end
            if (rx_buf[4] !== 8'h0D) begin $display("FAIL[4]: %02h", rx_buf[4]); err_cnt = err_cnt + 1; end
        end

        if (rx_overflow !== 1'b0 || rx_parity_err !== 1'b0) begin
            $display("FAIL: unexpected overflow=%b parity_err=%b", rx_overflow, rx_parity_err);
            err_cnt = err_cnt + 1;
        end

        if (err_cnt == 0) begin
            $display("PASS: uart_tx/uart_rx AXI-Stream fractional-baud EVEN-parity FIFO tests passed");
        end else begin
            $display("FAIL: %0d error(s)", err_cnt);
        end
        $finish;
    end

endmodule
