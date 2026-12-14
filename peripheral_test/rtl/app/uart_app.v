`timescale 1ns / 1ps
`include "uart_protocol_def.vh"

// 按 {TYPE, CMD} 分发。载荷索引 0 是命令，后续字节是参数。
// 在收到 packet_done 前仅暂存参数。未知命令和参数长度错误不改变输出。
module uart_app (
    input wire        clk,
    input wire        rst_n,
    input wire        packet_start,
    input wire [ 7:0] packet_type,
    input wire [16:0] packet_len,
    input wire        data_out_valid,
    input wire [ 7:0] data_out,
    input wire [16:0] data_out_addr,
    input wire        packet_done,
    input wire        packet_error,

    output reg [3:0] led,
    output reg       led_update,
    output reg       cmd_error
);
    reg [7:0] cmd;
    reg [3:0] led_pending;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cmd         <= 8'd0;
            led_pending <= 4'd0;
            led         <= 4'd0;
            led_update  <= 1'b0;
            cmd_error   <= 1'b0;
        end else begin
            led_update <= 1'b0;
            cmd_error  <= 1'b0;

            if (packet_start || packet_error) begin
                cmd         <= 8'd0;
                led_pending <= 4'd0;
            end else if (data_out_valid) begin
                if (data_out_addr == 17'd0) cmd <= data_out;
                else if (data_out_addr == 17'd1) led_pending <= data_out[3:0];
            end else if (packet_done) begin
                case ({
                    packet_type, cmd
                })

                    // LED控制
                    {
                        `UART_TYPE_CMD, `UART_CMD_LED_CTRL
                    } : begin
                        if (packet_len == 17'd2) begin
                            led        <= led_pending;
                            led_update <= 1'b1;
                        end else begin
                            cmd_error <= 1'b1;
                        end
                    end

                    //这里是测试的，之后要进行改动
                    {
                        `UART_TYPE_CMD, `UART_CMD_LED_kill
                    } : begin
                        led        <= 4'b1111;  // 与默认 4'b0001 区分开
                        led_update <= 1'b1;  // 切换到 app_led 显示
                    end

                    // 未识别命令
                    default: begin
                        cmd_error <= 1'b1;
                    end

                endcase
            end
        end
    end
endmodule
