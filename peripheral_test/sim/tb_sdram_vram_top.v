`timescale 1ns / 1ps

// 一帧为 256 + 4 字，再写 4 字覆盖帧首，检查回绕、读尾和像素顺序。
module tb_sdram_vram_top #(
    parameter integer DQ_DELAY_NS = 4  // 数据输出及板级回程的等效延迟，单位 ns
);
    reg clk = 0, user_clk = 0, rst_n = 0;
    always #5 clk = !clk;
    always #10 user_clk = !user_clk;
    wire shifted;
    assign #2.917 shifted = ~clk;

    reg wr = 0, frame_start = 0, pixel_req = 0;
    reg [15:0] data;
    wire full, underflow, sclk;
    wire [15:0] pixel, dq;
    wire [3:0] cmd;
    wire [12:0] addr;
    wire [1:0] ba, dqm;
    wire [23:0] word_addr;

    sdram_vram_top #(.WAIT_200US_MAX(10), .TOTAL_PIXELS(260)) dut (
        .ref_clk(clk), .out_clk(shifted), .rst_n(rst_n),
        .user_wr_clk(user_clk), .user_wr_en(wr), .user_wr_data(data),
        .user_wr_sof(1'b0), .user_wr_full(full), .user_rd_clk(user_clk),
        .frame_start(frame_start), .pixel_req(pixel_req), .pixel_data(pixel),
        .rd_underflow(underflow), .sdram_clk(sclk), .sdram_cs_n(cmd[3]),
        .sdram_ras_n(cmd[2]), .sdram_cas_n(cmd[1]), .sdram_we_n(cmd[0]),
        .sdram_addr(addr), .sdram_data(dq),
        .init_done(), .sdram_cke(), .sdram_ba(ba), .sdram_dqm(dqm)
    );

    sdram_bl1_model #(.DQ_DELAY_NS(DQ_DELAY_NS)) mem (
        .clk(sclk), .rst_n(rst_n), .cmd(cmd), .ba(ba), .addr(addr),
        .dqm(dqm), .dq(dq), .word_addr(word_addr)
    );

    integer i, written = 0, returned = 0, reads = 0;
    always @(posedge sclk) begin
        if (cmd == 4'b0100) begin
            if (word_addr !== written % 260 || dq !== 16'h5000 + written)
                $fatal(1, "Write mismatch at %d: addr=%h data=%h", written, word_addr, dq);
            written = written + 1;
        end
    end

    always @(posedge clk) begin
        if (dut.cmd_valid && !dut.cmd_ready) $fatal(1, "Command while busy");
        if (dut.cmd_valid && !dut.cmd_wr) begin
            if (dut.cmd_addr !== reads * 256 || dut.cmd_len !== (reads == 0 ? 256 : 4))
                $fatal(1, "Unexpected read command %d", reads);
            reads = reads + 1;
        end
        if (dut.rd_valid) returned = returned + 1;
    end

    initial begin
        #100 rst_n = 1;
        wait (!full);
        for (i = 0; i < 264; i = i + 1) begin
            @(negedge user_clk);
            if (full) $fatal(1, "Unexpected backpressure");
            wr = 1;
            data = 16'h5000 + i;
        end
        @(negedge user_clk) wr = 0;
        wait (written == 264 && dut.cmd_ready);
        @(negedge user_clk) frame_start = 1;
        @(negedge user_clk) frame_start = 0;
        // 首次预读后开始消费，释放下一次突发所需的 FIFO 空间。
        wait (returned == 256);
        repeat (10) @(negedge user_clk);
        pixel_req = 1;
        for (i = 0; i < 260; i = i + 1) begin
            @(negedge user_clk);
            if (underflow || pixel !== 16'h5000 + (i < 4 ? i + 260 : i))
                $fatal(1, "Pixel mismatch at %d: %h", i, pixel);
        end
        pixel_req = 0;
        if (written != 264 || returned != 260 || reads != 2) $fatal(1, "Bad totals");
        $display("PASS DQ_DELAY_NS=%0d VRAM 264 writes, 260 pixels, bursts 256 + 4", DQ_DELAY_NS);
        $finish;
    end
    initial #100000 $fatal(1, "VRAM timeout");
endmodule
