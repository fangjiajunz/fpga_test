`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : tb_i2c_pcf8563
// 模块功能 : 自检验证芯片级 PCF8563 驱动模块
//   1. DUT1 (INIT_EN=0): 上电等待后自动轮询读取 0x02/0x03/0x04，校验高位掩码与 vl_flag
//   2. DUT1 运行时校时 (set_en): 验证自动清零 0x00 STOP 位并写入秒/分/时，随后自动回读
//   3. DUT1 NACK 容错与恢复: 验证 NACK 时保留上次有效时间并置位 err_nack，恢复后自动清除
//   4. DUT2 (INIT_EN=1, PWR_WAIT_MS=0): 验证上电自动初始化写入与零等待边界
// ==============================================================================

module tb_i2c_pcf8563;

    reg clk;
    reg rst_n;

    initial begin
        clk = 1'b0;
        forever #100 clk = ~clk; // 5MHz 仿真时钟
    end

    integer err_cnt;

    // -------------------------------------------------------------------------
    // 1. DUT1: 默认不初始化 (INIT_EN=0), PWR_WAIT_MS=1, POLL_MS=2
    // -------------------------------------------------------------------------
    wire scl_1;
    wire sda_1;
    pullup(scl_1);
    pullup(sda_1);

    reg        set_en_1;
    reg  [6:0] set_sec_1;
    reg  [6:0] set_min_1;
    reg  [5:0] set_hour_1;
    wire [7:0] sec_1;
    wire [7:0] min_1;
    wire [7:0] hour_1;
    wire       vl_flag_1;
    wire       time_valid_1;
    wire       busy_1;
    wire       set_done_1;
    wire       err_nack_1;

    PCF8563 #(
        .CLK_FREQ   (5_000_000),
        .I2C_FREQ   (100_000),
        .SLAVE_ADDR (7'h51),
        .PWR_WAIT_MS(1),
        .POLL_MS    (2),
        .INIT_EN    (1'b0)
    ) u_dut1 (
        .clk       (clk),
        .rst_n     (rst_n),
        .scl       (scl_1),
        .sda       (sda_1),
        .set_en    (set_en_1),
        .set_sec   (set_sec_1),
        .set_min   (set_min_1),
        .set_hour  (set_hour_1),
        .sec       (sec_1),
        .min       (min_1),
        .hour      (hour_1),
        .vl_flag   (vl_flag_1),
        .time_valid(time_valid_1),
        .busy      (busy_1),
        .set_done  (set_done_1),
        .err_nack  (err_nack_1)
    );

    // PCF8563 8 位寄存器地址 I2C 从机行为模型 1 (0x00~0x0F)
    reg [7:0] reg_s1 [0:15];
    reg       sda_s1_low;
    assign sda_1 = sda_s1_low ? 1'b0 : 1'bz;

    reg       s1_active;
    reg [3:0] s1_bit;
    reg [7:0] s1_rx;
    reg [7:0] s1_tx;
    reg [1:0] s1_phase; // 0:dev_addr, 1:reg_addr, 2:data
    reg       s1_rw;
    reg [3:0] s1_ptr;
    reg       s1_addr_ok;
    reg       s1_nack_force;

    always @(negedge sda_1) begin
        if (scl_1 === 1'b1) begin
            s1_active  <= 1'b1;
            s1_bit     <= 4'd0;
            s1_phase   <= 2'd0;
            s1_addr_ok <= 1'b0;
        end
    end

    always @(posedge sda_1) begin
        if (scl_1 === 1'b1) begin
            s1_active  <= 1'b0;
            sda_s1_low <= 1'b0;
        end
    end

    always @(posedge scl_1) begin
        if (s1_active && s1_bit < 4'd8) begin
            s1_rx  <= {s1_rx[6:0], sda_1};
            s1_bit <= s1_bit + 4'd1;
        end else if (s1_active && s1_bit == 4'd8) begin
            s1_bit <= 4'd9;
        end
    end

    always @(negedge scl_1) begin
        if (s1_active) begin
            if (s1_bit == 4'd8) begin
                if (s1_phase == 2'd0) begin
                    if ((s1_rx[7:1] == 7'h51) && !s1_nack_force) begin
                        s1_addr_ok <= 1'b1;
                        s1_rw      <= s1_rx[0];
                        sda_s1_low <= 1'b1; // ACK
                        if (s1_rx[0]) s1_tx <= reg_s1[s1_ptr];
                    end else begin
                        s1_addr_ok <= 1'b0;
                        sda_s1_low <= 1'b0; // NACK
                    end
                end else if (s1_phase == 2'd1) begin
                    s1_ptr     <= s1_rx[3:0];
                    sda_s1_low <= s1_addr_ok ? 1'b1 : 1'b0;
                end else begin
                    if (!s1_rw) begin
                        reg_s1[s1_ptr] <= s1_rx;
                        sda_s1_low     <= s1_addr_ok ? 1'b1 : 1'b0;
                    end else begin
                        sda_s1_low <= 1'b0; // 读完成后释放等待主机 NACK
                    end
                end
            end else if (s1_bit == 4'd9) begin
                s1_bit <= 4'd0;
                if (s1_phase == 2'd0) begin
                    s1_phase <= s1_rw ? 2'd2 : 2'd1;
                    if (s1_rw && s1_addr_ok) begin
                        sda_s1_low <= ~s1_tx[7];
                    end else begin
                        sda_s1_low <= 1'b0;
                    end
                end else if (s1_phase == 2'd1) begin
                    s1_phase   <= 2'd2;
                    sda_s1_low <= 1'b0;
                end else begin
                    sda_s1_low <= 1'b0;
                end
            end else begin
                if ((s1_phase == 2'd2) && s1_rw && s1_addr_ok) begin
                    sda_s1_low <= ~s1_tx[3'd7 - s1_bit[2:0]];
                end else begin
                    sda_s1_low <= 1'b0;
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // 2. DUT2: 上电自动初始化 (INIT_EN=1, PWR_WAIT_MS=0), 初始时间 08:15:30
    // -------------------------------------------------------------------------
    wire scl_2;
    wire sda_2;
    pullup(scl_2);
    pullup(sda_2);

    wire [7:0] sec_2;
    wire [7:0] min_2;
    wire [7:0] hour_2;
    wire       vl_flag_2;
    wire       time_valid_2;
    wire       busy_2;
    wire       set_done_2;
    wire       err_nack_2;

    PCF8563 #(
        .CLK_FREQ   (5_000_000),
        .I2C_FREQ   (100_000),
        .SLAVE_ADDR (7'h51),
        .PWR_WAIT_MS(0),
        .POLL_MS    (2),
        .INIT_EN    (1'b1),
        .INIT_SEC   (7'h30),
        .INIT_MIN   (7'h15),
        .INIT_HOUR  (6'h08)
    ) u_dut2 (
        .clk       (clk),
        .rst_n     (rst_n),
        .scl       (scl_2),
        .sda       (sda_2),
        .set_en    (1'b0),
        .set_sec   (7'h00),
        .set_min   (7'h00),
        .set_hour  (6'h00),
        .sec       (sec_2),
        .min       (min_2),
        .hour      (hour_2),
        .vl_flag   (vl_flag_2),
        .time_valid(time_valid_2),
        .busy      (busy_2),
        .set_done  (set_done_2),
        .err_nack  (err_nack_2)
    );

    reg [7:0] reg_s2 [0:15];
    reg       sda_s2_low;
    assign sda_2 = sda_s2_low ? 1'b0 : 1'bz;

    reg       s2_active;
    reg [3:0] s2_bit;
    reg [7:0] s2_rx;
    reg [7:0] s2_tx;
    reg [1:0] s2_phase;
    reg       s2_rw;
    reg [3:0] s2_ptr;
    reg       s2_addr_ok;

    always @(negedge sda_2) begin
        if (scl_2 === 1'b1) begin
            s2_active  <= 1'b1;
            s2_bit     <= 4'd0;
            s2_phase   <= 2'd0;
            s2_addr_ok <= 1'b0;
        end
    end

    always @(posedge sda_2) begin
        if (scl_2 === 1'b1) begin
            s2_active  <= 1'b0;
            sda_s2_low <= 1'b0;
        end
    end

    always @(posedge scl_2) begin
        if (s2_active && s2_bit < 4'd8) begin
            s2_rx  <= {s2_rx[6:0], sda_2};
            s2_bit <= s2_bit + 4'd1;
        end else if (s2_active && s2_bit == 4'd8) begin
            s2_bit <= 4'd9;
        end
    end

    always @(negedge scl_2) begin
        if (s2_active) begin
            if (s2_bit == 4'd8) begin
                if (s2_phase == 2'd0) begin
                    if (s2_rx[7:1] == 7'h51) begin
                        s2_addr_ok <= 1'b1;
                        s2_rw      <= s2_rx[0];
                        sda_s2_low <= 1'b1;
                        if (s2_rx[0]) s2_tx <= reg_s2[s2_ptr];
                    end else begin
                        s2_addr_ok <= 1'b0;
                        sda_s2_low <= 1'b0;
                    end
                end else if (s2_phase == 2'd1) begin
                    s2_ptr     <= s2_rx[3:0];
                    sda_s2_low <= s2_addr_ok ? 1'b1 : 1'b0;
                end else begin
                    if (!s2_rw) begin
                        reg_s2[s2_ptr] <= s2_rx;
                        sda_s2_low     <= s2_addr_ok ? 1'b1 : 1'b0;
                    end else begin
                        sda_s2_low <= 1'b0;
                    end
                end
            end else if (s2_bit == 4'd9) begin
                s2_bit <= 4'd0;
                if (s2_phase == 2'd0) begin
                    s2_phase <= s2_rw ? 2'd2 : 2'd1;
                    if (s2_rw && s2_addr_ok) begin
                        sda_s2_low <= ~s2_tx[7];
                    end else begin
                        sda_s2_low <= 1'b0;
                    end
                end else if (s2_phase == 2'd1) begin
                    s2_phase   <= 2'd2;
                    sda_s2_low <= 1'b0;
                end else begin
                    sda_s2_low <= 1'b0;
                end
            end else begin
                if ((s2_phase == 2'd2) && s2_rw && s2_addr_ok) begin
                    sda_s2_low <= ~s2_tx[3'd7 - s2_bit[2:0]];
                end else begin
                    sda_s2_low <= 1'b0;
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // 3. 测试主流程与自检断言
    // -------------------------------------------------------------------------
    integer idx;
    reg dut2_init_checked;

    always @(posedge clk) begin
        if (rst_n && set_done_2) begin
            dut2_init_checked <= 1'b1;
            if ((reg_s2[0] !== 8'h00) || (reg_s2[2] !== 8'h30) ||
                (reg_s2[3] !== 8'h15) || (reg_s2[4] !== 8'h08)) begin
                $display("[FAIL] DUT2 init registers mismatch: 0x00=%02h 0x02=%02h 0x03=%02h 0x04=%02h",
                         reg_s2[0], reg_s2[2], reg_s2[3], reg_s2[4]);
                err_cnt = err_cnt + 1;
            end else begin
                $display("[PASS] DUT2 INIT_EN write verified (08:15:30, STOP=0)");
            end
        end
    end

    initial begin
        err_cnt           = 0;
        rst_n             = 1'b0;
        set_en_1          = 1'b0;
        set_sec_1         = 7'h00;
        set_min_1         = 7'h00;
        set_hour_1        = 6'h00;
        s1_active         = 1'b0;
        s1_bit            = 4'd0;
        s1_rx             = 8'h00;
        s1_tx             = 8'h00;
        s1_phase          = 2'd0;
        s1_rw             = 1'b0;
        s1_ptr            = 4'd0;
        s1_addr_ok        = 1'b0;
        s1_nack_force     = 1'b0;
        sda_s1_low        = 1'b0;
        s2_active         = 1'b0;
        s2_bit            = 4'd0;
        s2_rx             = 8'h00;
        s2_tx             = 8'h00;
        s2_phase          = 2'd0;
        s2_rw             = 1'b0;
        s2_ptr            = 4'd0;
        s2_addr_ok        = 1'b0;
        sda_s2_low        = 1'b0;
        dut2_init_checked = 1'b0;

        for (idx = 0; idx < 16; idx = idx + 1) begin
            reg_s1[idx] = 8'h00;
            reg_s2[idx] = 8'h00;
        end

        // 预设 DUT1 寄存器含 VL=1 及未用高位=1，验证掩码能力
        reg_s1[0] = 8'h20; // STOP=1
        reg_s1[2] = 8'hD9; // VL=1 + 59 秒
        reg_s1[3] = 8'hC5; // bit7=1 + 45 分
        reg_s1[4] = 8'hE3; // bit[7:6]=11 + 23 时

        // 预设 DUT2 初始含 STOP=1, VL=1
        reg_s2[0] = 8'h20;
        reg_s2[2] = 8'h80;

        #1000;
        rst_n = 1'b1;

        // 1) 等待 DUT1 完成首次上电后轮询读取
        @(posedge time_valid_1);
        #1;
        if ((hour_1 !== 8'h23) || (min_1 !== 8'h45) || (sec_1 !== 8'h59) ||
            (vl_flag_1 !== 1'b1) || (err_nack_1 !== 1'b0)) begin
            $display("[FAIL] DUT1 initial poll mismatch: %02h:%02h:%02h vl=%b err=%b",
                     hour_1, min_1, sec_1, vl_flag_1, err_nack_1);
            err_cnt = err_cnt + 1;
        end else begin
            $display("[PASS] DUT1 initial poll & mask verified (23:45:59, vl_flag=1)");
        end

        // 2) 检查 DUT2 也完成了首次回读
        wait (dut2_init_checked == 1'b1);
        @(posedge time_valid_2);
        #1;
        if ((hour_2 !== 8'h08) || (min_2 !== 8'h15) || (sec_2 !== 8'h30) ||
            (vl_flag_2 !== 1'b0) || (err_nack_2 !== 1'b0)) begin
            $display("[FAIL] DUT2 readback mismatch: %02h:%02h:%02h vl=%b err=%b",
                     hour_2, min_2, sec_2, vl_flag_2, err_nack_2);
            err_cnt = err_cnt + 1;
        end else begin
            $display("[PASS] DUT2 readback verified (08:15:30, vl_flag=0)");
        end

        // 3) 测试运行时校时 set_en -> 写入 12:34:56 并自动清零 STOP/VL 后回读
        @(posedge clk);
        set_hour_1 <= 6'h12;
        set_min_1  <= 7'h34;
        set_sec_1  <= 7'h56;
        set_en_1   <= 1'b1;
        @(posedge clk);
        set_en_1   <= 1'b0;

        @(posedge set_done_1);
        #1;
        if ((reg_s1[0] !== 8'h00) || (reg_s1[2] !== 8'h56) ||
            (reg_s1[3] !== 8'h34) || (reg_s1[4] !== 8'h12)) begin
            $display("[FAIL] DUT1 set_en registers mismatch: 0x00=%02h 0x02=%02h 0x03=%02h 0x04=%02h",
                     reg_s1[0], reg_s1[2], reg_s1[3], reg_s1[4]);
            err_cnt = err_cnt + 1;
        end else begin
            $display("[PASS] DUT1 set_en write registers verified (12:34:56, STOP=0)");
        end

        @(posedge time_valid_1);
        #1;
        if ((hour_1 !== 8'h12) || (min_1 !== 8'h34) || (sec_1 !== 8'h56) ||
            (vl_flag_1 !== 1'b0) || (err_nack_1 !== 1'b0)) begin
            $display("[FAIL] DUT1 post-set readback mismatch: %02h:%02h:%02h vl=%b err=%b",
                     hour_1, min_1, sec_1, vl_flag_1, err_nack_1);
            err_cnt = err_cnt + 1;
        end else begin
            $display("[PASS] DUT1 post-set readback verified (12:34:56, vl_flag=0)");
        end

        // 4) 测试 NACK 容错与自动恢复
        s1_nack_force = 1'b1;
        reg_s1[2]     = 8'h57; // 即使从机变化，NACK 时也不应污染当前有效输出
        wait (err_nack_1 == 1'b1);
        if ((hour_1 !== 8'h12) || (min_1 !== 8'h34) || (sec_1 !== 8'h56)) begin
            $display("[FAIL] DUT1 output corrupted on NACK: %02h:%02h:%02h", hour_1, min_1, sec_1);
            err_cnt = err_cnt + 1;
        end else begin
            $display("[PASS] DUT1 NACK protection verified (retained 12:34:56)");
        end

        // 恢复 ACK，等待下一次轮询成功
        s1_nack_force = 1'b0;
        @(posedge time_valid_1);
        #1;
        if ((hour_1 !== 8'h12) || (min_1 !== 8'h34) || (sec_1 !== 8'h57) || (err_nack_1 !== 1'b0)) begin
            $display("[FAIL] DUT1 recovery poll mismatch: %02h:%02h:%02h err=%b",
                     hour_1, min_1, sec_1, err_nack_1);
            err_cnt = err_cnt + 1;
        end else begin
            $display("[PASS] DUT1 recovery poll verified (12:34:57, err_nack=0)");
        end

        if (err_cnt == 0) begin
            $display("ALL PCF8563 TESTS PASSED!");
        end else begin
            $display("PCF8563 TESTS FAILED with %0d errors!", err_cnt);
        end
        $finish;
    end

    // 超时保护
    initial begin
        #50_000_000;
        $display("[TIMEOUT] Simulation exceeded 50ms!");
        $finish;
    end

endmodule
