`timescale 1ns / 1ps
`include "uart_protocol_def.vh"

// 仅处理帧边界、类型、长度和校验。载荷按原始顺序输出，包含索引 0 的 CMD。
// 数据在 packet_done 前均为暂存数据，packet_error 时下游应丢弃本帧。
module decode #(
    parameter integer SYNC_BYTES = 2,
    parameter integer CLK_FREQ = 50_000_000,
    parameter integer RX_TIMEOUT_MS = 100
) (
    input  wire        sys_clk,
    input  wire        sys_rst_n,
    input  wire [7:0]  in_data,
    input  wire        data_ready,
    input  wire        in_error,

    output reg         packet_start,
    output reg  [7:0]  packet_type,
    output reg  [16:0] packet_len,
    output reg         data_out_valid,
    output reg  [7:0]  data_out,
    output reg  [16:0] data_out_addr,
    output reg         packet_done,
    output reg         packet_error,
    output wire        check_ok
);
    localparam [2:0] S_IDLE = 0, S_TYPE = 1, S_LEN_H = 2, S_LEN_L = 3,
                     S_DATA = 4, S_CHECK = 5;
    localparam integer SYNC_WIDTH = SYNC_BYTES > 1 ? $clog2(SYNC_BYTES) : 1;
    localparam integer TIMEOUT = (CLK_FREQ / 1000) * RX_TIMEOUT_MS;
    localparam integer TIMER_WIDTH = TIMEOUT > 1 ? $clog2(TIMEOUT) : 1;
    reg [2:0] state, next_state;
    reg [SYNC_WIDTH-1:0] sync_cnt;
    reg [TIMER_WIDTH-1:0] idle_cnt;
    reg [7:0] len_h, check_sum;
    reg [16:0] data_cnt;
    wire [15:0] raw_len = {len_h, in_data};
    // 数据帧保留原协议的 0000 = 65536 字节规则，控制帧至少包含 CMD。
    wire [16:0] length = (packet_type == `UART_TYPE_DATA && raw_len == 0)
                         ? 17'd65536 : {1'b0, raw_len};
    wire bad_type = in_data != `UART_TYPE_CMD && in_data != `UART_TYPE_DATA;
    wire bad_len = packet_type == `UART_TYPE_CMD && (raw_len == 0 || raw_len > 8);
    wire active = state != S_IDLE || sync_cnt != 0;
    wire timeout = active && !data_ready && TIMEOUT > 0 && idle_cnt == TIMEOUT - 1;
    wire reject = in_error || timeout || (data_ready && (
                  (state == S_TYPE && bad_type) ||
                  (state == S_LEN_L && bad_len) ||
                  (state == S_CHECK && in_data != check_sum)));

    // 保留旧接口别名。packet_done 本身即表示整帧校验通过。
    assign check_ok = packet_done;

    always @(posedge sys_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            state    <= S_IDLE;
            idle_cnt <= 0;
        end else begin
            state <= next_state;
            if (!active || data_ready || reject)
                idle_cnt <= 0;
            else
                idle_cnt <= idle_cnt + 1'b1;
        end
    end

    // 校验或出错当拍直接回到帧头搜索，下一拍可连续接收。
    always @(*) begin
        next_state = state;
        if (reject)
            next_state = S_IDLE;
        else if (data_ready) begin
            case (state)
                S_IDLE:  if (in_data == 8'h55 && sync_cnt == SYNC_BYTES - 1)
                             next_state = S_TYPE;
                S_TYPE:  next_state = S_LEN_H;
                S_LEN_H: next_state = S_LEN_L;
                S_LEN_L: next_state = S_DATA;
                S_DATA:  if (data_cnt == packet_len - 1'b1) next_state = S_CHECK;
                default: next_state = S_IDLE;
            endcase
        end
    end

    always @(posedge sys_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            sync_cnt       <= 0;
            len_h          <= 0;
            check_sum      <= 0;
            data_cnt       <= 0;
            packet_type    <= 0;
            packet_len     <= 0;
            packet_start   <= 0;
            packet_done    <= 0;
            packet_error   <= 0;
            data_out       <= 0;
            data_out_addr  <= 0;
            data_out_valid <= 0;
        end else begin
            packet_start   <= 0;
            packet_done    <= 0;
            packet_error   <= reject;
            data_out_valid <= 0;
            if (reject) begin
                sync_cnt <= 0;
                data_cnt <= 0;
            end else if (data_ready) begin
                case (state)
                    S_IDLE: begin
                        if (in_data == 8'h55 && next_state == S_IDLE)
                            sync_cnt <= sync_cnt + 1'b1;
                        else
                            sync_cnt <= 0;
                    end
                    S_TYPE: begin
                        packet_type <= in_data;
                        check_sum   <= in_data;
                    end
                    S_LEN_H: begin
                        len_h     <= in_data;
                        check_sum <= check_sum + in_data;
                    end
                    S_LEN_L: begin
                        packet_len   <= length;
                        packet_start <= 1;
                        data_cnt     <= 0;
                        check_sum    <= check_sum + in_data;
                    end
                    S_DATA: begin
                        data_out_valid <= 1;
                        data_out       <= in_data;
                        data_out_addr  <= data_cnt;
                        data_cnt       <= data_cnt + 1'b1;
                        check_sum      <= check_sum + in_data;
                    end
                    S_CHECK: packet_done <= 1;
                    default: sync_cnt <= 0;
                endcase
            end
        end
    end
endmodule
