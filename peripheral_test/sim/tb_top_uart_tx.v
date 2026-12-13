`timescale 1ns/1ps

// 整机 UART 连续帧与坏停止位恢复。TX 无业务时应保持空闲。
module tb_top_uart_tx;
    localparam CLK_PERIOD = 20;
    localparam BAUD_PERIOD = 1000;
    reg sys_clk = 0, sys_rst_n = 0, uart_rxd = 1;
    wire uart_txd;
    wire [3:0] led;
    integer j, updates = 0, errors = 0;
    always #10 sys_clk = !sys_clk;

    top #(.UART_BPS(1000000)) dut (
        .sys_clk(sys_clk), .sys_rst_n(sys_rst_n), .key(4'hf),
        .uart_rxd(uart_rxd), .uart_txd(uart_txd), .led(led), .spi_miso(1'b1)
    );
    always @(posedge sys_clk) begin
        if (dut.u_app.led_update) updates = updates + 1;
        if (dut.u_app.uart_frame_error) errors = errors + 1;
        if (dut.rst_n_sys && !uart_txd) $fatal(1, "Unexpected TX");
    end

    task led_frame(input [7:0] value);
        begin
            send_uart_byte(8'h55);
            send_uart_byte(8'h55);
            send_uart_byte(0);
            send_uart_byte(0);
            send_uart_byte(2);
            send_uart_byte(1);
            send_uart_byte(value);
            send_uart_byte(value + 3);
        end
    endtask

    initial begin
        #200 sys_rst_n = 1;
        wait (dut.rst_n_sys);
        #1000;
        led_frame(1);
        led_frame(2);
        led_frame(4);
        led_frame(8);
        #2000;
        if (updates != 4 || led !== 8 || errors != 0) $fatal(1, "Burst failed");
        send_uart_byte(8'h55);
        send_uart_byte_badstop(8'haa);
        #3000;
        if (!errors) $fatal(1, "Missing framing error");
        led_frame(5);
        #2000;
        if (updates != 5 || led !== 5) $fatal(1, "Recovery failed");
        $display("PASS UART burst, frame error and recovery");
        $finish;
    end
    initial #5000000 $fatal(1, "Timeout");

    // 发一个字节。停止位必须保持完整的位周期：uart_rx 在停止位中点采样，
    // 提前拉低会被判成帧错误（这正是 send_uart_byte_badstop 故意做的事）。
    task send_uart_byte;
        input [7:0] data;
        begin
            uart_rxd = 1'b0;      // 起始位
            #BAUD_PERIOD;
            for (j = 0; j < 8; j = j + 1) begin
                uart_rxd = data[j];
                #BAUD_PERIOD;
            end
            uart_rxd = 1'b1;      // 停止位
            #BAUD_PERIOD;
        end
    endtask

    // 停止位为低的坏帧
    task send_uart_byte_badstop;
        input [7:0] data;
        begin
            uart_rxd = 1'b0;
            #BAUD_PERIOD;
            for (j = 0; j < 8; j = j + 1) begin
                uart_rxd = data[j];
                #BAUD_PERIOD;
            end
            uart_rxd = 1'b0;      // 停止位不是高 -> 帧错误
            #BAUD_PERIOD;
            uart_rxd = 1'b1;      // 回到空闲，避免影响后续
            #CLK_PERIOD;
        end
    endtask

endmodule
