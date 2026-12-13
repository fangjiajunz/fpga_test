`timescale 1ns / 1ps

module tb_top_protocol;

    localparam CLK_PERIOD  = 20;            // 50MHz 时钟
    localparam UART_BPS    = 1000000;       // 仿真加速为 1Mbps
    localparam BAUD_PERIOD = 1000;          // 1Mbps -> 1000ns/bit
    localparam BAUD_CYCLES = BAUD_PERIOD / CLK_PERIOD; // 50 cycles

    reg        sys_clk;
    reg        sys_rst_n;
    reg        uart_rxd;
    wire       uart_txd;
    wire [3:0] led;
    wire [3:0] key;

    assign key = 4'b1111;

    top #(
        .UART_BPS(1000000),
        .CLK_FREQ(50_000_000)
    ) dut (
        .sys_clk   (sys_clk),
        .sys_rst_n (sys_rst_n),
        .uart_rxd  (uart_rxd),
        .uart_txd  (uart_txd),
        .led       (led),
        .key       (key),
        .spi_cs_n  (),
        .spi_sclk  (),
        .spi_mosi  (),
        .spi_miso  (1'b1)
    );

    initial begin
        sys_clk = 1'b0;
        forever #(CLK_PERIOD / 2) sys_clk = ~sys_clk;
    end

    task wait_cycles;
        input integer n;
        repeat (n) @(posedge sys_clk);
    endtask

    task send_uart_byte;
        input [7:0] data;
        integer j;
        begin
            @(negedge sys_clk);
            uart_rxd = 1'b0; // start bit
            wait_cycles(BAUD_CYCLES);
            for (j = 0; j < 8; j = j + 1) begin
                uart_rxd = data[j];
                wait_cycles(BAUD_CYCLES);
            end
            uart_rxd = 1'b1; // stop bit
            wait_cycles(BAUD_CYCLES);
        end
    endtask

    task send_led(input [7:0] value, input [7:0] checksum);
        begin
            send_uart_byte(8'h55);
            send_uart_byte(8'h55);
            send_uart_byte(8'h00);
            send_uart_byte(8'h00);
            send_uart_byte(8'h02);
            send_uart_byte(8'h01);
            send_uart_byte(value);
            send_uart_byte(checksum);
            wait_cycles(BAUD_CYCLES * 2);
        end
    endtask

    initial begin
        uart_rxd = 1;
        sys_rst_n = 0;
        wait_cycles(10);
        sys_rst_n = 1;
        wait (dut.rst_n_sys);
        wait_cycles(20);
        send_led(8'h05, 8'h08);
        if (led !== 4'h5) $fatal(1, "LED command failed: %h", led);
        send_led(8'h0a, 8'h0d);
        if (led !== 4'ha) $fatal(1, "LED update failed");
        send_led(8'h0f, 8'hee);
        if (led !== 4'ha) $fatal(1, "Bad checksum changed LED");
        if (uart_txd !== 1 || dut.spi_cs_n !== 1) $fatal(1, "Unexpected TX or SPI");
        $display("PASS UART -> TYPE/CMD -> LED");
        $finish;
    end
    initial #5000000 $fatal(1, "Timeout");
endmodule
