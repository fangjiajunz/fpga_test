`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : tb_decode
// 模块功能 : 验证 decode 模块 2 字节同步头 (0x55 0x55) 协议解析与异常恢复
// ==============================================================================

module tb_decode;

    reg        clk;
    reg        rst_n;
    reg  [7:0] in_data;
    reg        data_ready;

    wire        data_out_valid;
    wire [ 7:0] data_out;
    wire [16:0] data_out_addr;
    wire [ 7:0] packet_type;
    wire [16:0] packet_len;
    wire        packet_done;
    wire        packet_error;
    wire        check_ok;

    initial begin
        clk = 1'b0;
        forever #10 clk = ~clk;
    end

    decode u_dut (
        .sys_clk       (clk),
        .sys_rst_n     (rst_n),
        .in_error      (1'b0),
        .in_data       (in_data),
        .data_ready    (data_ready),
        .data_out_valid(data_out_valid),
        .data_out      (data_out),
        .data_out_addr (data_out_addr),
        .packet_type   (packet_type),
        .packet_len    (packet_len),
        .packet_done   (packet_done),
        .packet_error  (packet_error),
        .check_ok      (check_ok)
    );

    integer err_cnt;
    integer done_cnt;
    integer ok_cnt;
    integer p_err_cnt;
    reg [7:0] rx_payload [0:15];
    integer   rx_len;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            done_cnt  <= 0;
            ok_cnt    <= 0;
            p_err_cnt <= 0;
            rx_len    <= 0;
        end else begin
            if (data_out_valid) begin
                rx_payload[data_out_addr[3:0]] <= data_out;
                rx_len                         <= rx_len + 1;
            end
            if (packet_done) begin
                done_cnt <= done_cnt + 1;
                if (check_ok) ok_cnt <= ok_cnt + 1;
            end
            if (packet_error) begin
                p_err_cnt <= p_err_cnt + 1;
            end
        end
    end

    task push_byte(input [7:0] b);
        begin
            @(posedge clk);
            in_data    <= b;
            data_ready <= 1'b1;
            @(posedge clk);
            data_ready <= 1'b0;
            repeat (2) @(posedge clk);
        end
    endtask

    initial begin
        err_cnt    = 0;
        rst_n      = 1'b0;
        in_data    = 8'h00;
        data_ready = 1'b0;

        repeat (4) @(posedge clk);
        rst_n <= 1'b1;
        repeat (2) @(posedge clk);

        // 1) 噪声拦截：单字节 0x55 后跟 0xAA 不得触发解析
        push_byte(8'h55);
        push_byte(8'hAA);
        push_byte(8'h01);
        if (done_cnt !== 0 || p_err_cnt !== 0 || rx_len !== 0) begin
            $display("FAIL: single 0x55 noise triggered decode");
            err_cnt = err_cnt + 1;
        end

        // 2) 合法 2 字节同步头大数据包 (TYPE=0x01, LEN=0x0008, SUBCMD=0x01, ADDR=000000, DATA=11 22 33 44, SUM=0xB4)
        rx_len = 0;
        push_byte(8'h55);
        push_byte(8'h55);
        push_byte(8'h01);
        push_byte(8'h00);
        push_byte(8'h08);
        push_byte(8'h01);
        push_byte(8'h00);
        push_byte(8'h00);
        push_byte(8'h00);
        push_byte(8'h11);
        push_byte(8'h22);
        push_byte(8'h33);
        push_byte(8'h44);
        push_byte(8'hB4);
        repeat (3) @(posedge clk);

        if (ok_cnt !== 1 || p_err_cnt !== 0 || packet_type !== 8'h01 || packet_len !== 17'd8 || rx_len !== 8 ||
            rx_payload[4] !== 8'h11 || rx_payload[7] !== 8'h44) begin
            $display("FAIL: valid 2B-sync TYPE=0x01 packet failed ok=%0d err=%0d len=%0d", ok_cnt, p_err_cnt, rx_len);
            err_cnt = err_cnt + 1;
        end else begin
            $display("PASS: 2-byte sync (0x55 0x55) TYPE=0x01 packet decoded");
        end

        // 3) 旧 3 字节 0x55 0x55 0x55 会把第 3 个 0x55 视为非法 TYPE 而报错复位，不影响下一包
        push_byte(8'h55);
        push_byte(8'h55);
        push_byte(8'h55);
        repeat (2) @(posedge clk);
        if (p_err_cnt !== 1) begin
            $display("FAIL: expected 3rd 0x55 to be rejected as invalid TYPE");
            err_cnt = err_cnt + 1;
        end

        // 4) 错误后恢复：紧接着发 TYPE=0x00 2 字节同步包 (PAYLOAD=0x05, CHECKSUM=0x06)
        rx_len = 0;
        push_byte(8'h55);
        push_byte(8'h55);
        push_byte(8'h00);
        push_byte(8'h00);
        push_byte(8'h01);
        push_byte(8'h05);
        push_byte(8'h06);
        repeat (3) @(posedge clk);

        if (ok_cnt !== 2 || packet_type !== 8'h00 || rx_payload[0] !== 8'h05) begin
            $display("FAIL: recovery 2B-sync TYPE=0x00 packet failed ok=%0d", ok_cnt);
            err_cnt = err_cnt + 1;
        end else begin
            $display("PASS: recovery 2-byte sync TYPE=0x00 packet decoded");
        end

        if (err_cnt == 0) begin
            $display("PASS: all decode 2-byte header tests passed");
        end else begin
            $display("FAIL: %0d error(s) detected", err_cnt);
        end
        $finish;
    end

endmodule
