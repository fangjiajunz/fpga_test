`timescale 1ns / 1ps

// BL=1 原生接口回归。独立检查引脚地址、命令连续性和用户数据交付。
module tb_sdram_top #(
    parameter integer DQ_DELAY_NS = 4
);
    reg clk = 0, rst_n = 0;
    always #5 clk = !clk;
    wire shifted;
    assign #2.917 shifted = ~clk;

    reg cmd_valid = 0, cmd_wr = 0, wr_valid = 0, rd_ready = 1;
    reg [23:0] cmd_addr = 0;
    reg [9:0] cmd_len = 0;
    reg [15:0] wr_data = 0;
    reg [1:0] wr_strb = 3;
    wire init_done, cmd_ready, wr_ready, rd_valid, rd_last, wr_done, busy, done;
    wire [15:0] rd_data, dq;
    wire sclk, cke;
    wire [3:0] cmd;
    wire [12:0] addr;
    wire [1:0] ba, dqm;
    wire [23:0] word_addr;

    sdram_top #(.WAIT_200US_MAX(10)) dut (
        .ref_clk(clk), .out_clk(shifted), .rst_n(rst_n), .init_done(init_done),
        .cmd_valid(cmd_valid), .cmd_ready(cmd_ready), .cmd_wr(cmd_wr),
        .cmd_addr(cmd_addr), .cmd_len(cmd_len),
        .wr_valid(wr_valid), .wr_ready(wr_ready), .wr_data(wr_data), .wr_strb(wr_strb),
        .rd_valid(rd_valid), .rd_ready(rd_ready), .rd_data(rd_data), .rd_last(rd_last),
        .rw_busy(busy), .rw_done(done), .wr_done(wr_done),
        .sdram_clk(sclk), .sdram_cke(cke), .sdram_cs_n(cmd[3]), .sdram_ras_n(cmd[2]),
        .sdram_cas_n(cmd[1]), .sdram_we_n(cmd[0]), .sdram_ba(ba),
        .sdram_addr(addr), .sdram_dqm(dqm), .sdram_data(dq)
    );
    sdram_bl1_model #(.DQ_DELAY_NS(DQ_DELAY_NS)) mem (
        .clk(sclk), .rst_n(rst_n), .cmd(cmd), .ba(ba), .addr(addr),
        .dqm(dqm), .dq(dq), .word_addr(word_addr)
    );

    integer acts = 0, pres = 0, refs = 0, writes = 0, read_ends = 0;
    integer pin_left = 0;
    reg [23:0] pin_addr;
    reg pin_write, no_gap, started;
    reg stalled = 0;
    reg [16:0] held;
    always @(posedge sclk) begin
        if (rst_n && init_done) begin
            if (!cke) $fatal(1, "CKE low");
            if (cmd == 4'b0011) acts = acts + 1;
            if (cmd == 4'b0010) pres = pres + 1;
            if (cmd == 4'b0001) refs = refs + 1;
            if (cmd == 4'b0100 || cmd == 4'b0101) begin
                if (pin_left <= 0 || word_addr !== pin_addr || (cmd == 4'b0100) != pin_write)
                    $fatal(1, "Bad pin command %b addr=%h expected=%h left=%d", cmd, word_addr, pin_addr, pin_left);
                pin_left = pin_left - 1;
                pin_addr = pin_addr + 1'b1;
                started = 1;
            end else if (no_gap && started && pin_left != 0)
                $fatal(1, "In-row bubble at %h", pin_addr);
        end
    end

    always @(posedge clk) begin
        if (stalled && (!rd_valid || {rd_last, rd_data} !== held))
            $fatal(1, "Unstable read while stalled");
        stalled = rd_valid && !rd_ready;
        held = {rd_last, rd_data};
        if (wr_done) writes = writes + 1;
        if (rd_valid && rd_ready && rd_last) read_ends = read_ends + 1;
        if (done !== (wr_done || (rd_valid && rd_ready && rd_last)))
            $fatal(1, "Incorrect completion");
    end

    // 所有驱动在下降沿修改，握手只在上升沿判定。
    task send_cmd;
        input op;
        input [23:0] base;
        input [9:0] len;
        begin
            cmd_valid = 1;
            cmd_wr = op;
            cmd_addr = base;
            cmd_len = len;
            @(posedge clk);
            while (!cmd_ready) @(posedge clk);
            @(negedge clk);
            cmd_valid = 0;
        end
    endtask

    // singles 将连续流拆成背靠背单字命令，检查队首交接及逐字完成。
    task transfer;
        input op;
        input [23:0] base;
        input integer count;
        input [15:0] seed;
        input [1:0] mask;
        input singles;
        input continuous;
        input pause_user;
        integer sent, received, prior, prior_ref;
        begin
            pin_addr = base;
            pin_left = count;
            pin_write = op;
            no_gap = continuous;
            started = 0;
            prior = op ? writes : read_ends;
            prior_ref = refs;
            if (!op && pause_user) rd_ready = 0;
            fork
                begin
                    if (singles) begin
                        for (sent = 0; sent < count; sent = sent + 1)
                            send_cmd(op, base + sent[23:0], 10'd1);
                    end else send_cmd(op, base, count[9:0]);
                end
                begin
                    if (pause_user) begin
                        repeat (820) @(negedge clk);
                        if (refs == prior_ref || !busy) $fatal(1, "Refresh or stall lost");
                        rd_ready = 1;
                    end
                    for (received = 0; received < count; received = received + 1) begin
                        if (op) begin
                            wr_strb = mask;
                            wr_data = seed + received[15:0];
                            wr_valid = 1;
                            @(posedge clk);
                            while (!wr_ready) @(posedge clk);
                            @(negedge clk);
                            wr_valid = 0;
                        end else begin
                            @(posedge clk);
                            if (continuous && received != 0 && !rd_valid)
                                $fatal(1, "In-row response bubble");
                            while (!rd_valid) @(posedge clk);
                            if (rd_data !== seed + received[15:0] ||
                                rd_last !== (singles || received == count-1))
                                $fatal(1, "Read mismatch addr=%h data=%h last=%b", base + received, rd_data, rd_last);
                            @(negedge clk);
                        end
                    end
                end
            join
            while (busy) @(negedge clk);
            if (pin_left != 0 || (op ? writes : read_ends) != prior + (singles ? count : 1))
                $fatal(1, "Missing column or completion");
        end
    endtask

    initial begin
        #100 rst_n = 1;
        wait (init_done);
        @(negedge clk);
        // 部分写及同一行空闲后的复用。切往其它 Bank 后，原行也继续打开。
        transfer(1, 3, 1, 16'habcd, 3, 0, 1, 0);
        transfer(1, 3, 1, 16'h1256, 1, 0, 1, 0);
        transfer(0, 3, 1, 16'hab56, 3, 0, 1, 0);
        transfer(1, 3, 1, 16'h3400, 2, 0, 1, 0);
        transfer(1, 24'h400003, 2, 16'h1200, 3, 0, 1, 0);
        repeat (20) @(negedge clk);
        transfer(0, 3, 1, 16'h3456, 3, 0, 1, 0);
        if (acts != 2 || pres != 0) $fatal(1, "Open page not retained");
        transfer(1, 64, 64, 16'h7100, 3, 1, 1, 0);
        transfer(0, 64, 64, 16'h7100, 3, 1, 1, 0);
        // 从刷新后开始整行传输，排除强制刷新带来的必要中断。
        wait (refs == 1);
        @(negedge clk);
        transfer(1, 0, 512, 16'h2000, 3, 0, 1, 0);
        wait (refs == 2);
        @(negedge clk);
        transfer(0, 0, 512, 16'h2000, 3, 0, 1, 0);
        transfer(1, 510, 6, 16'h4300, 3, 0, 0, 0);
        transfer(0, 510, 6, 16'h4300, 3, 0, 0, 0);
        transfer(1, 24'h3ffffe, 5, 16'h8400, 3, 0, 0, 0);
        transfer(0, 24'h3ffffe, 5, 16'h8400, 3, 0, 0, 0);
        // 最长请求跨三行。写断流和读反压均超过一个刷新周期。
        transfer(1, 500, 1023, 16'h6000, 3, 0, 0, 1);
        transfer(0, 500, 1023, 16'h6000, 3, 0, 0, 1);
        $display("PASS BL1 DQ_DELAY_NS=%d writes=%d reads=%d refresh=%d", DQ_DELAY_NS, writes, read_ends, refs);
        $finish;
    end

    initial #200000 $fatal(1, "BL1 timeout");
endmodule
