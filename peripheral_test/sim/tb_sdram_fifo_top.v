`timescale 1ns / 1ps

// 使用真实控制器和 Intel dcfifo 仿真库。简化的引脚模型仅覆盖顺序全页、CL3。
module tb_sdram_fifo_top #(parameter RING_TEST = 0);
    reg clk = 0, wclk = 0, rclk = 0, rst_n = 0;
    always #5 clk = !clk;
    always #7 wclk = !wclk;
    always #11 rclk = !rclk;
    wire shifted;
    assign #2.917 shifted = ~clk;
    reg wr = 0, last = 0, rd = 0;
    reg [15:0] data;
    reg [1:0] keep;
    wire full, empty, rd_last, sclk;
    wire [15:0] q, dq;
    wire [1:0] rd_keep;
    wire [3:0] cmd;
    wire [12:0] addr;

    sdram_fifo_top #(.WAIT_200US_MAX(10), .MAX_ADDR(24'h00007f)) dut (
        .ref_clk(clk), .out_clk(shifted), .rst_n(rst_n),
        .user_wr_clk(wclk), .user_wr_en(wr), .user_wr_data(data),
        .user_wr_last(last), .user_wr_keep(keep), .user_wr_full(full),
        .user_rd_clk(rclk), .user_rd_en(rd), .user_rd_data(q),
        .user_rd_last(rd_last), .user_rd_keep(rd_keep), .user_rd_empty(empty),
        .sdram_clk(sclk), .sdram_cs_n(cmd[3]), .sdram_ras_n(cmd[2]),
        .sdram_cas_n(cmd[1]), .sdram_we_n(cmd[0]), .sdram_addr(addr), .sdram_data(dq)
    );

    reg [15:0] mem [0:127];
    reg [15:0] expected_mem [0:8191];
    reg [18:0] expected [0:8191];
    integer words = 0, padded = 0, sent = 0, received = 0;
    integer pos, beat, i;
    reg writing = 0, reading = 0;
    reg [15:0] pipe0, pipe1, pipe2, bus_data;
    reg v0 = 0, v1 = 0, v2 = 0, drive = 0;
    assign dq = drive ? bus_data : 16'hzzzz;

    always @(posedge sclk) begin
        if (cmd == 4'b0110) begin
            if (beat != 4) $fatal(1, "Burst length %d", beat);
            reading = 0;
            writing = 0;
        end
        if (cmd == 4'b0100 || cmd == 4'b0101) begin
            writing = cmd == 4'b0100;
            reading = !writing;
            pos = addr[8:0];
            if (pos > 124 || pos % 4 != 0) $fatal(1, "Bad address %d", pos);
            beat = 0;
        end
        if (writing) begin
            if (dq !== expected_mem[sent]) $fatal(1, "Write %d: %h expected %h", sent, dq, expected_mem[sent]);
            mem[pos] = dq;
            sent = sent + 1;
        end
        drive <= #4 v2;
        bus_data <= #4 pipe2;
        v2 <= v1;
        v1 <= v0;
        v0 <= reading;
        pipe2 <= pipe1;
        pipe1 <= pipe0;
        if (reading) pipe0 <= mem[pos];
        if (reading || writing) begin
            pos = pos + 1;
            beat = beat + 1;
        end
    end

    always @(posedge rclk) begin
        if (rd && !empty) begin
            if (received >= words || {rd_last, rd_keep, q} !== expected[received])
                $fatal(1, "Read %d: %h expected %h", received, {rd_last, rd_keep, q}, expected[received]);
            received = received + 1;
        end
    end

    task packet;
        input integer bytes;
        integer n;
        reg [15:0] valid_data;
        begin
            for (n = 0; n < bytes; n = n + 2) begin
                @(negedge wclk);
                if (n == 4) begin
                    wr = 0;
                    repeat (23) @(negedge wclk);
                end
                wr = 1;
                data = (words * 37) ^ 16'habcd;
                last = n + 2 >= bytes;
                keep = n + 1 == bytes ? 2'b10 : 2'b11;
                valid_data = keep[0] ? data : {data[15:8], 8'd0};
                expected[words] = {last, keep, valid_data};
                expected_mem[padded] = valid_data;
                words = words + 1;
                padded = padded + 1;
                if (last) begin
                    while (padded % 4 != 0) begin
                        expected_mem[padded] = 0;
                        padded = padded + 1;
                    end
                end
                @(posedge wclk);
                while (full) @(posedge wclk);
            end
        end
    endtask

    reg stalled = 0;
    always @(posedge wclk)
        if (wr && full && dut.init_done) stalled <= 1;

    initial begin
        #100 rst_n = 1;
        for (i = 1; i <= 17; i = i + 1) packet(i);
        packet(255);
        packet(256);
        packet(425);
        if (RING_TEST) packet(1024);
        repeat (40) packet(1);
        packet(4097);
        @(negedge wclk) wr = 0;
        wait (received == words);
        repeat (100) @(posedge rclk);
        if (!empty || sent != padded || !stalled) $fatal(1, "Bad final status");
        $display("PASS %0d valid words, %0d physical words", words, sent);
        $finish;
    end

    initial begin
        #180000;
        if (RING_TEST) begin
            if (dut.u_ctrl.used_bursts !== 32) $fatal(1, "Ring did not fill");
        end else begin
            if (!dut.u_ctrl.meta_full) $fatal(1, "Packet queue did not fill");
        end
        forever begin
            @(negedge rclk) rd = 1;
            repeat (13) @(negedge rclk);
            rd = 0;
            repeat (5) @(negedge rclk);
        end
    end
    initial #2000000 $fatal(1, "Timeout %d/%d", received, words);
endmodule
