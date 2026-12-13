`timescale 1ns / 1ps

// 单拍一个字节，不依赖串口位间隔。分别统计解帧失败和命令拒绝。
module tb_uart_dispatch;
    reg clk = 0, rst_n = 0, valid = 0, in_error = 0;
    reg [7:0] din;
    wire [7:0] kind, payload;
    wire [16:0] len, idx;
    wire start, done, err, payload_valid, update, rejected;
    wire [3:0] led;
    integer updates = 0, rejects = 0, errors = 0, count = 0, i;
    always #10 clk = !clk;

    decode #(.CLK_FREQ(10000), .RX_TIMEOUT_MS(1)) decoder (
        .sys_clk(clk), .sys_rst_n(rst_n), .in_data(din), .data_ready(valid), .in_error(in_error),
        .packet_start(start), .packet_type(kind), .packet_len(len),
        .data_out(payload), .data_out_addr(idx), .data_out_valid(payload_valid),
        .packet_done(done), .packet_error(err)
    );
    uart_app dispatch (
        .clk(clk), .rst_n(rst_n), .packet_start(start), .packet_type(kind), .packet_len(len),
        .data_out(payload), .data_out_addr(idx), .data_out_valid(payload_valid),
        .packet_done(done), .packet_error(err), .led(led), .led_update(update), .cmd_error(rejected)
    );
    always @(posedge clk) begin
        if (start) count = 0;
        if (payload_valid) begin
            if (idx !== count) $fatal(1, "Incorrect payload index");
            count = count + 1;
        end
        if (done && len !== count) $fatal(1, "Length mismatch");
        if (update) updates = updates + 1;
        if (rejected) rejects = rejects + 1;
        if (err) errors = errors + 1;
    end

    task put(input [7:0] value);
        begin
            @(negedge clk);
            valid = 1;
            din = value;
        end
    endtask
    task header(input [7:0] t, input [15:0] n);
        begin
            put(8'h55); put(8'h55); put(t); put(n[15:8]); put(n[7:0]);
        end
    endtask
    task gap;
        begin
            @(negedge clk) valid = 0;
            repeat (15) @(negedge clk);
        end
    endtask

    initial begin
        #100 rst_n = 1;
        header(0, 2); put(1); put(5); put(8);
        header(0, 2); put(1); put(10); put(13);
        header(0, 2); put(1); put(3); put(0); // 校验失败
        header(0, 2); put(1); put(7); put(10);
        gap;
        if (updates != 3 || led !== 7 || errors != 1) $fatal(1, "Continuous frames");

        header(0, 1); put(1); put(2); // 缺少 LED 参数
        header(0, 2); put(2); put(1); put(5); // 未知命令
        header(1, 2); put(1); put(1); put(5); // 命令号相同但类型不同
        header(1, 5); put(8'h20); put(0); put(0); put(0); put(1); put(8'h27);
        gap;
        if (updates != 3 || led !== 7 || rejects != 4 || errors != 1) $fatal(1, "Dispatch");

        header(0, 0);
        header(0, 9);
        header(1, 100); put(1); gap; // 半包超时
        header(0, 2); put(1);
        @(negedge clk) in_error = 1;
        @(negedge clk) in_error = 0;
        valid = 0;
        header(0, 2); put(1); put(15); put(18);
        gap;
        if (updates != 4 || led !== 15 || errors != 5) $fatal(1, "Error recovery");

        header(1, 0);
        for (i = 0; i < 65536; i = i + 1) put(i[7:0]);
        put(1);
        gap;
        if (count != 65536 || rejects != 5 || errors != 5 || updates != 4)
            $fatal(1, "64 KiB length encoding");
        $display("PASS TYPE/CMD dispatch, continuous frames, timeout, invalid input and 64 KiB");
        $finish;
    end
endmodule
