`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : tb_i2c_pcf8591
// 模块功能 : 自检验证芯片级 PCF8591 驱动模块
//   1. 验证 ADC 通道采样 (sample_en + adc_ch): 自动连续读取两次，丢弃上次旧值并返回新值
//   2. 验证 DAC 写入 (dac_en + dac_out_en + dac_data) 与控制字 bit6 持久保持
//   3. 验证 NACK 容错: 收到 NACK 时拉高 done 与 err_nack，不触发 adc_valid 且不破坏旧数据
// ==============================================================================

module tb_i2c_pcf8591;

    reg clk;
    reg rst_n;

    initial begin
        clk = 1'b0;
        forever #100 clk = ~clk; // 5MHz 仿真时钟
    end

    wire scl;
    wire sda;
    pullup(scl);
    pullup(sda);

    reg        sample_en;
    reg  [1:0] adc_ch;
    wire [7:0] adc_data;
    wire       adc_valid;
    reg        dac_en;
    reg        dac_out_en;
    reg  [7:0] dac_data;
    wire       busy;
    wire       done;
    wire       err_nack;

    PCF8591 #(
        .CLK_FREQ  (5_000_000),
        .I2C_FREQ  (100_000),
        .SLAVE_ADDR(7'h48)
    ) u_dut (
        .clk       (clk),
        .rst_n     (rst_n),
        .scl       (scl),
        .sda       (sda),
        .sample_en (sample_en),
        .adc_ch    (adc_ch),
        .adc_data  (adc_data),
        .adc_valid (adc_valid),
        .dac_en    (dac_en),
        .dac_out_en(dac_out_en),
        .dac_data  (dac_data),
        .busy      (busy),
        .done      (done),
        .err_nack  (err_nack)
    );

    // PCF8591 从机行为模型：模拟上一次转换缓存与按控制字切换通道的新转换
    reg [7:0] ch_val [0:3];
    reg [7:0] ctrl_reg;
    reg [7:0] dac_reg;
    reg [7:0] prev_conv;
    reg       sda_s_low;
    assign sda = sda_s_low ? 1'b0 : 1'bz;

    reg       s_active;
    reg [3:0] s_bit;
    reg [7:0] s_rx;
    reg [7:0] s_tx;
    reg [1:0] s_phase; // 0:dev_addr, 1:ctrl_byte, 2:dac_data / read_data
    reg       s_rw;
    reg       s_addr_ok;
    reg       s_nack_force;

    always @(negedge sda) begin
        if (scl === 1'b1) begin
            s_active  <= 1'b1;
            s_bit     <= 4'd0;
            s_phase   <= 2'd0;
            s_addr_ok <= 1'b0;
        end
    end

    always @(posedge sda) begin
        if (scl === 1'b1) begin
            s_active  <= 1'b0;
            sda_s_low <= 1'b0;
        end
    end

    always @(posedge scl) begin
        if (s_active && s_bit < 4'd8) begin
            s_rx  <= {s_rx[6:0], sda};
            s_bit <= s_bit + 4'd1;
        end else if (s_active && s_bit == 4'd8) begin
            s_bit <= 4'd9;
        end
    end

    always @(negedge scl) begin
        if (s_active) begin
            if (s_bit == 4'd8) begin
                if (s_phase == 2'd0) begin
                    if ((s_rx[7:1] == 7'h48) && !s_nack_force) begin
                        s_addr_ok <= 1'b1;
                        s_rw      <= s_rx[0];
                        sda_s_low <= 1'b1;
                        if (s_rx[0]) begin
                            // 读操作先返回上一轮旧转换值，同时把本次通道新值装入下一轮缓存
                            s_tx      <= prev_conv;
                            prev_conv <= ch_val[ctrl_reg[1:0]];
                        end
                    end else begin
                        s_addr_ok <= 1'b0;
                        sda_s_low <= 1'b0;
                    end
                end else if (s_phase == 2'd1) begin
                    ctrl_reg  <= s_rx;
                    sda_s_low <= s_addr_ok ? 1'b1 : 1'b0;
                end else begin
                    if (!s_rw) begin
                        dac_reg   <= s_rx;
                        sda_s_low <= s_addr_ok ? 1'b1 : 1'b0;
                    end else begin
                        sda_s_low <= 1'b0;
                    end
                end
            end else if (s_bit == 4'd9) begin
                s_bit <= 4'd0;
                if (s_phase == 2'd0) begin
                    s_phase <= s_rw ? 2'd2 : 2'd1;
                    if (s_rw && s_addr_ok) begin
                        sda_s_low <= ~s_tx[7];
                    end else begin
                        sda_s_low <= 1'b0;
                    end
                end else if (s_phase == 2'd1) begin
                    s_phase   <= 2'd2;
                    sda_s_low <= 1'b0;
                end else begin
                    sda_s_low <= 1'b0;
                end
            end else begin
                if ((s_phase == 2'd2) && s_rw && s_addr_ok) begin
                    sda_s_low <= ~s_tx[3'd7 - s_bit[2:0]];
                end else begin
                    sda_s_low <= 1'b0;
                end
            end
        end
    end

    integer err_cnt;

    initial begin
        err_cnt      = 0;
        rst_n        = 1'b0;
        sample_en    = 1'b0;
        adc_ch       = 2'd0;
        dac_en       = 1'b0;
        dac_out_en   = 1'b0;
        dac_data     = 8'h00;
        s_active     = 1'b0;
        s_bit        = 4'd0;
        s_rx         = 8'h00;
        s_tx         = 8'h00;
        s_phase      = 2'd0;
        s_rw         = 1'b0;
        s_addr_ok    = 1'b0;
        s_nack_force = 1'b0;
        sda_s_low    = 1'b0;
        ctrl_reg     = 8'h00;
        dac_reg      = 8'h00;
        prev_conv    = 8'h80; // 上电初始旧值
        ch_val[0]    = 8'h11;
        ch_val[1]    = 8'h5A;
        ch_val[2]    = 8'hA5;
        ch_val[3]    = 8'hF0;

        #1000;
        rst_n = 1'b1;
        #1000;

        // 1) 采集通道 2：验证双读后返回 0xA5 而非初始旧值 0x80
        @(posedge clk);
        adc_ch    <= 2'd2;
        sample_en <= 1'b1;
        @(posedge clk);
        sample_en <= 1'b0;

        @(posedge done);
        #1;
        if (!adc_valid || err_nack || (adc_data !== 8'hA5) || (ctrl_reg !== 8'h02)) begin
            $display("[FAIL] CH2 sample mismatch: valid=%b nack=%b data=%02h ctrl=%02h",
                     adc_valid, err_nack, adc_data, ctrl_reg);
            err_cnt = err_cnt + 1;
        end else begin
            $display("[PASS] CH2 double-read verified (data=A5, ctrl=02)");
        end

        // 2) 使能 DAC 并写入 0x7E
        @(posedge clk);
        dac_out_en <= 1'b1;
        dac_data   <= 8'h7E;
        dac_en     <= 1'b1;
        @(posedge clk);
        dac_en     <= 1'b0;

        @(posedge done);
        #1;
        if (adc_valid || err_nack || (ctrl_reg !== 8'h42) || (dac_reg !== 8'h7E)) begin
            $display("[FAIL] DAC write mismatch: valid=%b nack=%b ctrl=%02h dac=%02h",
                     adc_valid, err_nack, ctrl_reg, dac_reg);
            err_cnt = err_cnt + 1;
        end else begin
            $display("[PASS] DAC write verified (ctrl=42, dac=7E)");
        end

        // 3) 再次采集通道 1：验证返回 0x5A 且控制字 bit6 依然保持为 1 (0x41)
        @(posedge clk);
        adc_ch    <= 2'd1;
        sample_en <= 1'b1;
        @(posedge clk);
        sample_en <= 1'b0;

        @(posedge done);
        #1;
        if (!adc_valid || err_nack || (adc_data !== 8'h5A) || (ctrl_reg !== 8'h41)) begin
            $display("[FAIL] CH1 sample after DAC mismatch: valid=%b nack=%b data=%02h ctrl=%02h",
                     adc_valid, err_nack, adc_data, ctrl_reg);
            err_cnt = err_cnt + 1;
        end else begin
            $display("[PASS] CH1 sample with DAC persistence verified (data=5A, ctrl=41)");
        end

        // 4) 测试 NACK 保护
        s_nack_force = 1'b1;
        @(posedge clk);
        adc_ch    <= 2'd3;
        sample_en <= 1'b1;
        @(posedge clk);
        sample_en <= 1'b0;

        @(posedge done);
        #1;
        if (!err_nack || adc_valid || (adc_data !== 8'h5A)) begin
            $display("[FAIL] NACK handling mismatch: nack=%b valid=%b data=%02h",
                     err_nack, adc_valid, adc_data);
            err_cnt = err_cnt + 1;
        end else begin
            $display("[PASS] NACK protection verified (err_nack=1, adc_valid=0, data=5A)");
        end

        if (err_cnt == 0) begin
            $display("ALL PCF8591 TESTS PASSED!");
        end else begin
            $display("PCF8591 TESTS FAILED with %0d errors!", err_cnt);
        end
        $finish;
    end

endmodule
