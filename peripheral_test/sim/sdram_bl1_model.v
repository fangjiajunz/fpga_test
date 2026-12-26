`timescale 1ns / 1ps

// W9825G6KH-6 的 BL=1、CL3 引脚检查器，适用于本工程 100 MHz 回归。
// 每个 Bank 只存测试用到的四行，检查完整行号，防止高地址错误静默回绕。
module sdram_bl1_model #(
    parameter integer DQ_DELAY_NS = 4
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire [ 3:0] cmd,
    input  wire [ 1:0] ba,
    input  wire [12:0] addr,
    input  wire [ 1:0] dqm,
    inout  wire [15:0] dq,
    output wire [23:0] word_addr
);
    reg [3:0] opened;
    reg [12:0] row [0:3];
    integer last_act [0:3];
    integer last_pre [0:3];
    integer last_wr [0:3];
    integer tick, last_ref, last_any_act, i;
    reg configured;
    assign word_addr = {ba, row[ba], addr[8:0]};
    wire [12:0] index = {ba, word_addr[10:0]};
    reg [15:0] mem [0:8191];
    reg [12:0] tags [0:8191];
    reg [15:0] pipe0, pipe1, drive;
    assign dq = drive;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tick = 0;
            last_ref = -100;
            last_any_act = -100;
            configured = 0;
            opened = 0;
            for (i = 0; i < 4; i = i + 1) begin
                last_act[i] = -100;
                last_pre[i] = -100;
                last_wr[i] = -100;
            end
            pipe0 <= 16'hzzzz;
            pipe1 <= 16'hzzzz;
            drive <= 16'hzzzz;
        end else begin
            tick = tick + 1;
            pipe0 <= 16'hzzzz;
            pipe1 <= pipe0;
            drive <= #(DQ_DELAY_NS) pipe1;
            if (cmd != 4'b0111 && cmd != 4'b1111 && tick - last_ref < 6)
                $fatal(1, "tRFC violation");
            if (configured && tick - last_ref > 781)
                $fatal(1, "Refresh overdue");
            case (cmd)
                4'b1111, 4'b0111: ;  // 未选中或空操作
                4'b0000: begin
                    if (ba !== 0 || addr !== 13'h030) $fatal(1, "Expected BL1 CL3");
                    configured = 1;
                    last_ref = tick;
                end
                4'b0011: begin
                    if (!configured || opened[ba] || tick - last_pre[ba] < 2 ||
                        tick - last_act[ba] < 6 || tick - last_any_act < 2)
                        $fatal(1, "Illegal ACT bank=%d", ba);
                    opened[ba] = 1;
                    row[ba] = addr;
                    last_act[ba] = tick;
                    last_any_act = tick;
                end
                4'b0010: begin
                    for (i = 0; i < 4; i = i + 1) begin
                        if (addr[10] || ba == i[1:0]) begin
                            if (tick - last_act[i] < 5 || tick - last_wr[i] < 2)
                                $fatal(1, "tRAS/tWR violation");
                            opened[i] = 0;
                            last_pre[i] = tick;
                        end
                    end
                end
                4'b0001: begin
                    if (opened != 0) $fatal(1, "REF with open bank");
                    for (i = 0; i < 4; i = i + 1)
                        if (tick - last_pre[i] < 2) $fatal(1, "REF before tRP");
                    last_ref = tick;
                end
                4'b0100, 4'b0101: begin
                    if (!configured || !opened[ba] || tick - last_act[ba] < 2 || addr[10])
                        $fatal(1, "Column access without open row");
                    if (cmd == 4'b0100) begin
                        if (drive !== 16'hzzzz || ^dq === 1'bx) $fatal(1, "Bad write DQ");
                        last_wr[ba] = tick;
                        if (!dqm[0]) mem[index][7:0] = dq[7:0];
                        if (!dqm[1]) mem[index][15:8] = dq[15:8];
                        tags[index] = row[ba];
                    end else begin
                        if (dqm !== 0 || tags[index] !== row[ba])
                            $fatal(1, "Masked read or unexpected row %h", word_addr);
                        pipe0 <= mem[index];
                    end
                end
                default: $fatal(1, "Invalid command in BL1 mode %b", cmd);
            endcase
        end
    end
endmodule
