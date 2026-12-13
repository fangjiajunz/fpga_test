`timescale 1ns / 1ps

// 以带反压的 show-ahead 队列代替 SDRAM，逐字核对包尾和 Flash 32 位写入。
module tb_sdram_flash_bridge;
    reg clk = 0, rst_n = 0;
    always #10 clk = !clk;
    reg start = 0, push = 0, commit = 0;
    reg [16:0] length;
    reg [7:0] data;
    wire wr, rd, last, flash_wr, flash_rd, busy, error;
    wire [1:0] keep, op;
    wire [15:0] word_data;
    wire [31:0] flash_data;
    reg [18:0] fifo [0:127];
    integer w, r, bytes_written, cycle = 0, i;
    wire full = cycle % 5 == 0;
    wire empty = r == w || cycle % 7 == 0;

    sdram_flash_bridge dut (
        .clk(clk), .rst_n(rst_n), .flash_start(start), .flash_addr(24'h100),
        .flash_data_len(length), .flash_wr_en(push), .flash_data(data),
        .flash_check_ok(commit), .packet_error(1'b0),
        .sdram_wr_en(wr), .sdram_wr_data(word_data), .sdram_wr_keep(keep),
        .sdram_wr_last(last), .sdram_wr_full(full),
        .sdram_rd_en(rd), .sdram_rd_empty(empty), .sdram_rd_data(fifo[r][15:0]),
        .sdram_rd_keep(fifo[r][17:16]), .sdram_rd_last(fifo[r][18]),
        .flash_wr_trig(flash_wr), .flash_op_type(op), .flash_wr_data(flash_data),
        .flash_wr_rdy(1'b1), .flash_wr_done(flash_wr),
        .flash_rd_trig(flash_rd), .flash_rd_rdy(1'b1), .flash_rd_vld(flash_rd),
        .flash_rd_data(32'd0), .btn_read_trig(1'b0), .tx_full(1'b0),
        .status_busy(busy), .status_error(error)
    );

    function [7:0] payload;
        input integer idx;
        begin
            payload = idx < length ? (idx + 1) ^ 8'h55 : 0;
        end
    endfunction

    always @(posedge clk) begin
        cycle <= cycle + 1;
        if (wr) begin
            if (full || last !== (2*w+2 >= length) ||
                keep !== ((2*w+1 == length) ? 2'b10 : 2'b11))
                $fatal(1, "Bad SDRAM transfer at word %d", w);
            fifo[w] <= {last, keep, word_data};
            w <= w + 1;
        end
        if (rd) begin
            if (empty) $fatal(1, "Read when empty");
            r <= r + 1;
        end
        if (flash_wr) begin
            if (op !== 2'b10 || flash_data !== {payload(bytes_written), payload(bytes_written+1),
                                                payload(bytes_written+2), payload(bytes_written+3)})
                $fatal(1, "Bad Flash data %h at offset %d", flash_data, bytes_written);
            bytes_written <= bytes_written + 4;
        end
    end

    task transfer;
        input integer n;
        integer k;
        begin
            @(negedge clk);
            w = 0;
            r = 0;
            bytes_written = 0;
            length = n;
            start = 1;
            @(negedge clk) start = 0;
            for (k = 0; k < n; k = k + 1) begin
                push = 1;
                data = payload(k);
                @(negedge clk);
            end
            push = 0;
            commit = 1;
            @(negedge clk) commit = 0;
            if (n > 256 || n == 0) begin
                if (!error || busy || w != 0) $fatal(1, "Invalid length accepted");
            end else begin
                wait (!busy);
                if (error || w != (n+1)/2 || r != w || bytes_written != ((n+3)/4)*4)
                    $fatal(1, "Packet %d counts %d %d %d", n, w, r, bytes_written);
            end
        end
    endtask

    initial begin
        #100 rst_n = 1;
        for (i = 0; i <= 257; i = i + 1) transfer(i);
        transfer(3);
        $display("PASS bridge lengths 1..256, invalid lengths 0 and 257, recovery");
        $finish;
    end
    initial #10000000 $fatal(1, "Timeout");
endmodule
