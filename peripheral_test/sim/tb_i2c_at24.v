`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : tb_i2c_at24
// 模块功能 : 自检验证 i2c_master 与 at24
//   1. at24 端到端测试：写入 8 位字地址 EEPROM -> 等待写周期 -> 随机读回读并点亮 flag_led
//   2. 连续两次按键触发，验证地址与数据自增 (0x12/0xA6, 0x13/0xA7)
//   3. 16 位字地址模式 (reg_addr_len=1) + 从机时钟延展 (Clock Stretching) + NACK 检测
// ==============================================================================

module tb_i2c_at24;

    reg clk;
    reg rst_n;

    initial begin
        clk = 1'b0;
        forever #100 clk = ~clk; // 5MHz 仿真时钟 (加快仿真)
    end

    // -------------------------------------------------------------------------
    // 1. 测试一：at24 (8 位字地址 EEPROM 自检应用)
    // -------------------------------------------------------------------------
    wire scl_at24;
    wire sda_at24;
    pullup(scl_at24);
    pullup(sda_at24);

    reg  at24_flag;
    wire at24_led;

    at24 #(
        .CLK_FREQ   (5_000_000),
        .I2C_FREQ   (100_000),
        .WR_DELAY_MS(1),
        .SLAVE_ADDR (7'h50),
        .ADDR_16BIT (1'b1)
    ) u_at24_dut (
        .clk     (clk),
        .rst_n   (rst_n),
        .scl     (scl_at24),
        .sda     (sda_at24),
        .flag    (at24_flag),
        .flag_led(at24_led)
    );

    // AT24C64 16 位字地址 I2C EEPROM 从机行为模型 (地址 7'h50，先高字节后低字节)
    reg [ 7:0] mem8 [0:255];
    reg        sda_slave_at24_low;
    assign sda_at24 = sda_slave_at24_low ? 1'b0 : 1'bz;

    reg        s1_active;
    reg [ 3:0] s1_bit;
    reg [ 7:0] s1_rx;
    reg [ 7:0] s1_tx;
    reg [ 1:0] s1_phase; // 0:dev_addr, 1:addr_hi, 2:addr_lo, 3:data
    reg        s1_rw;
    reg [15:0] s1_ptr;
    reg        s1_addr_ok;
    reg        s1_nack_force;

    always @(negedge sda_at24) begin
        if (scl_at24 === 1'b1) begin
            s1_active  <= 1'b1;
            s1_bit     <= 4'd0;
            s1_phase   <= 2'd0;
            s1_addr_ok <= 1'b0;
        end
    end

    always @(posedge sda_at24) begin
        if (scl_at24 === 1'b1) begin
            s1_active          <= 1'b0;
            sda_slave_at24_low <= 1'b0;
        end
    end

    always @(posedge scl_at24) begin
        if (s1_active && s1_bit < 4'd8) begin
            s1_rx  <= {s1_rx[6:0], sda_at24};
            s1_bit <= s1_bit + 4'd1;
        end else if (s1_active && s1_bit == 4'd8) begin
            s1_bit <= 4'd9;
        end
    end

    always @(negedge scl_at24) begin
        if (s1_active) begin
            if (s1_bit == 4'd8) begin
                // 第 8 位刚采完，进入第 9 个 ACK 周期
                if (s1_phase == 2'd0) begin
                    if ((s1_rx[7:1] == 7'h50) && !s1_nack_force) begin
                        s1_addr_ok         <= 1'b1;
                        s1_rw              <= s1_rx[0];
                        sda_slave_at24_low <= 1'b1; // ACK
                        if (s1_rx[0]) s1_tx <= mem8[s1_ptr[7:0]];
                    end else begin
                        s1_addr_ok         <= 1'b0;
                        sda_slave_at24_low <= 1'b0; // NACK
                    end
                end else if (s1_phase == 2'd1) begin
                    s1_ptr[15:8]       <= s1_rx;
                    sda_slave_at24_low <= s1_addr_ok ? 1'b1 : 1'b0;
                end else if (s1_phase == 2'd2) begin
                    s1_ptr[7:0]        <= s1_rx;
                    sda_slave_at24_low <= s1_addr_ok ? 1'b1 : 1'b0;
                end else begin
                    if (!s1_rw) begin
                        if (s1_ptr[15:8] == 8'h00) begin
                            mem8[s1_ptr[7:0]] <= s1_rx;
                        end
                        sda_slave_at24_low <= s1_addr_ok ? 1'b1 : 1'b0;
                    end else begin
                        sda_slave_at24_low <= 1'b0; // 读数据时主机发 ACK/NACK，从机释放
                    end
                end
            end else if (s1_bit == 4'd9) begin
                s1_bit <= 4'd0;
                if (s1_phase == 2'd0) begin
                    s1_phase <= s1_rw ? 2'd3 : 2'd1;
                    if (s1_rw && s1_addr_ok) begin
                        sda_slave_at24_low <= ~s1_tx[7];
                    end else begin
                        sda_slave_at24_low <= 1'b0;
                    end
                end else if (s1_phase == 2'd1) begin
                    s1_phase           <= 2'd2;
                    sda_slave_at24_low <= 1'b0;
                end else if (s1_phase == 2'd2) begin
                    s1_phase           <= 2'd3;
                    sda_slave_at24_low <= 1'b0;
                end else begin
                    sda_slave_at24_low <= 1'b0;
                end
            end else begin
                // s1_bit = 1..7 读阶段继续输出其余位
                if (s1_phase == 2'd3 && s1_rw && s1_addr_ok) begin
                    sda_slave_at24_low <= ~s1_tx[3'd7 - s1_bit[2:0]];
                end else begin
                    sda_slave_at24_low <= 1'b0;
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // 2. 测试二：独立验证 i2c_master 16 位寄存器地址 + 时钟延展 + NACK
    // -------------------------------------------------------------------------
    wire scl_m2;
    wire sda_m2;
    pullup(scl_m2);
    pullup(sda_m2);

    reg         m2_start;
    reg  [ 6:0] m2_slave_addr;
    reg         m2_rw;
    reg         m2_reg_en;
    reg         m2_reg_len;
    reg  [15:0] m2_reg_addr;
    reg  [ 7:0] m2_wr_data;
    wire        m2_busy;
    wire        m2_done;
    wire        m2_nack;
    wire [ 7:0] m2_rd_data;

    i2c_master #(
        .CLK_FREQ(5_000_000),
        .I2C_FREQ(100_000)
    ) u_i2c_m2 (
        .clk         (clk),
        .rst_n       (rst_n),
        .scl         (scl_m2),
        .sda         (sda_m2),
        .start       (m2_start),
        .slave_addr  (m2_slave_addr),
        .rw          (m2_rw),
        .reg_addr_en (m2_reg_en),
        .reg_addr_len(m2_reg_len),
        .reg_addr    (m2_reg_addr),
        .wr_data     (m2_wr_data),
        .busy        (m2_busy),
        .done        (m2_done),
        .nack        (m2_nack),
        .rd_data     (m2_rd_data)
    );

    reg [7:0]  mem16_val;
    reg [15:0] mem16_addr;
    reg        sda_m2_low;
    reg        scl_m2_stretch;
    assign sda_m2 = sda_m2_low     ? 1'b0 : 1'bz;
    assign scl_m2 = scl_m2_stretch ? 1'b0 : 1'bz;

    reg       s2_active;
    reg [3:0] s2_bit;
    reg [7:0] s2_rx;
    reg [2:0] s2_phase; // 0:dev_addr, 1:addr_hi, 2:addr_lo, 3:data
    reg       s2_rw;
    reg       s2_addr_ok;
    reg       s2_stretch_done;

    always @(negedge sda_m2) begin
        if (scl_m2 === 1'b1) begin
            s2_active  <= 1'b1;
            s2_bit     <= 4'd0;
            s2_phase   <= 3'd0;
            s2_addr_ok <= 1'b0;
        end
    end

    always @(posedge sda_m2) begin
        if (scl_m2 === 1'b1) begin
            s2_active  <= 1'b0;
            sda_m2_low <= 1'b0;
        end
    end

    always @(posedge scl_m2) begin
        if (s2_active && s2_bit < 4'd8) begin
            s2_rx  <= {s2_rx[6:0], sda_m2};
            s2_bit <= s2_bit + 4'd1;
        end else if (s2_active && s2_bit == 4'd8) begin
            s2_bit <= 4'd9;
        end
    end

    always @(negedge scl_m2) begin
        if (s2_active) begin
            if (s2_bit == 4'd8) begin
                if (s2_phase == 3'd0) begin
                    if (s2_rx[7:1] == 7'h50) begin
                        s2_addr_ok <= 1'b1;
                        s2_rw      <= s2_rx[0];
                        sda_m2_low <= 1'b1;
                    end else begin
                        s2_addr_ok <= 1'b0;
                        sda_m2_low <= 1'b0;
                    end
                end else if (s2_phase == 3'd1) begin
                    mem16_addr[15:8] <= s2_rx;
                    sda_m2_low       <= s2_addr_ok ? 1'b1 : 1'b0;
                end else if (s2_phase == 3'd2) begin
                    mem16_addr[7:0] <= s2_rx;
                    sda_m2_low      <= s2_addr_ok ? 1'b1 : 1'b0;
                end else begin
                    if (!s2_rw) begin
                        mem16_val  <= s2_rx;
                        sda_m2_low <= s2_addr_ok ? 1'b1 : 1'b0;
                    end else begin
                        sda_m2_low <= 1'b0;
                    end
                end
            end else if (s2_bit == 4'd9) begin
                s2_bit <= 4'd0;
                if (s2_phase == 3'd0) begin
                    s2_phase <= s2_rw ? 3'd3 : 3'd1;
                    if (s2_rw && s2_addr_ok) begin
                        sda_m2_low <= ~mem16_val[7];
                    end else begin
                        sda_m2_low <= 1'b0;
                    end
                end else if (s2_phase == 3'd1) begin
                    s2_phase   <= 3'd2;
                    sda_m2_low <= 1'b0;
                end else if (s2_phase == 3'd2) begin
                    s2_phase   <= 3'd3;
                    sda_m2_low <= 1'b0;
                end else begin
                    sda_m2_low <= 1'b0;
                end
            end else begin
                if (s2_phase == 3'd3 && s2_rw && s2_addr_ok) begin
                    sda_m2_low <= ~mem16_val[3'd7 - s2_bit[2:0]];
                end else begin
                    sda_m2_low <= 1'b0;
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // 3. 测试流程
    // -------------------------------------------------------------------------
    integer idx;
    integer err_cnt;
    integer cyc;

    task wait_at24_idle;
        begin
            // 先等待 at24 进入非 IDLE 状态，避免与 flag 脉冲当拍提前退出
            cyc = 0;
            while ((u_at24_dut.state == 3'd0) && cyc < 100) begin
                @(posedge clk);
                cyc = cyc + 1;
            end
            cyc = 0;
            while ((u_at24_dut.state != 3'd0) && cyc < 50000) begin
                @(posedge clk);
                cyc = cyc + 1;
            end
            repeat (5) @(posedge clk);
        end
    endtask

    task run_m2_req(
        input [ 6:0] saddr,
        input        rw_i,
        input        en_i,
        input        len_i,
        input [15:0] raddr,
        input [ 7:0] wdata
    );
        begin
            @(posedge clk);
            m2_slave_addr <= saddr;
            m2_rw         <= rw_i;
            m2_reg_en     <= en_i;
            m2_reg_len    <= len_i;
            m2_reg_addr   <= raddr;
            m2_wr_data    <= wdata;
            m2_start      <= 1'b1;
            @(posedge clk);
            m2_start      <= 1'b0;

            cyc = 0;
            while (!m2_done && cyc < 20000) begin
                @(posedge clk);
                cyc = cyc + 1;
            end
            if (!m2_done) begin
                $display("FAIL: m2 timeout");
                err_cnt = err_cnt + 1;
            end
        end
    endtask

    initial begin
        err_cnt            = 0;
        rst_n              = 1'b0;
        at24_flag          = 1'b0;
        sda_slave_at24_low = 1'b0;
        s1_active          = 1'b0;
        s1_nack_force      = 1'b0;
        s1_ptr             = 16'd0;
        for (idx = 0; idx < 256; idx = idx + 1) mem8[idx] = 8'h00;

        m2_start       = 1'b0;
        m2_slave_addr  = 7'h50;
        m2_rw          = 1'b0;
        m2_reg_en      = 1'b0;
        m2_reg_len     = 1'b0;
        m2_reg_addr    = 16'd0;
        m2_wr_data     = 8'd0;
        sda_m2_low     = 1'b0;
        scl_m2_stretch = 1'b0;
        s2_active      = 1'b0;
        s2_stretch_done = 1'b0;
        mem16_val      = 8'h00;
        mem16_addr     = 16'h0000;

        repeat (5) @(posedge clk);
        rst_n <= 1'b1;
        repeat (5) @(posedge clk);

        // 1) 第一次触发 at24：应向 0x12 写入 0xA6 并回读校验成功点亮 flag_led
        at24_flag <= 1'b1;
        @(posedge clk);
        at24_flag <= 1'b0;
        wait_at24_idle;

        if (at24_led !== 1'b1 || mem8[8'h12] !== 8'hA6) begin
            $display("FAIL: at24 round 1 led=%b mem[0x12]=0x%02h", at24_led, mem8[8'h12]);
            err_cnt = err_cnt + 1;
        end else begin
            $display("PASS: at24 round 1 wrote & verified 0xA6 @ 0x12");
        end

        // 2) 注入 NACK：at24 第二次触发 (0x13/0xA7) 应熄灭 flag_led
        s1_nack_force <= 1'b1;
        at24_flag <= 1'b1;
        @(posedge clk);
        at24_flag <= 1'b0;
        wait_at24_idle;

        if (at24_led !== 1'b0) begin
            $display("FAIL: at24 NACK expected flag_led=0, got %b", at24_led);
            err_cnt = err_cnt + 1;
        end else begin
            $display("PASS: at24 NACK properly cleared flag_led");
        end

        // 3) 恢复 ACK，第三次触发 at24：向 0x14 写入 0xA8 并回读校验通过
        s1_nack_force <= 1'b0;
        at24_flag <= 1'b1;
        @(posedge clk);
        at24_flag <= 1'b0;
        wait_at24_idle;

        if (at24_led !== 1'b1 || mem8[8'h14] !== 8'hA8) begin
            $display("FAIL: at24 round 3 led=%b mem[0x14]=0x%02h", at24_led, mem8[8'h14]);
            err_cnt = err_cnt + 1;
        end else begin
            $display("PASS: at24 round 3 wrote & verified 0xA8 @ 0x14");
        end

        // 4) 16 位地址写 + 从机时钟延展 + 16 位随机读验证
        fork
            begin
                run_m2_req(7'h50, 1'b0, 1'b1, 1'b1, 16'h1234, 8'h5C);
            end
            begin
                // 在第 3 个 SCL 下降沿拉低并延长 SCL 低电平 40 个周期，模拟合法从机时钟延展
                repeat (3) @(negedge scl_m2);
                scl_m2_stretch <= 1'b1;
                repeat (40) @(posedge clk);
                scl_m2_stretch <= 1'b0;
            end
        join

        if (m2_nack !== 1'b0 || mem16_addr !== 16'h1234 || mem16_val !== 8'h5C) begin
            $display("FAIL: 16-bit write mismatch nack=%b addr=0x%04h val=0x%02h",
                     m2_nack, mem16_addr, mem16_val);
            err_cnt = err_cnt + 1;
        end

        // 修改地址寄存器后做 16 位随机读回
        mem16_addr = 16'h0000;
        run_m2_req(7'h50, 1'b1, 1'b1, 1'b1, 16'h1234, 8'h00);
        if (m2_nack !== 1'b0 || mem16_addr !== 16'h1234 || m2_rd_data !== 8'h5C) begin
            $display("FAIL: 16-bit read mismatch nack=%b addr=0x%04h rd=0x%02h",
                     m2_nack, mem16_addr, m2_rd_data);
            err_cnt = err_cnt + 1;
        end else begin
            $display("PASS: 16-bit addr + clock stretching write/read verified (0x5C @ 0x1234)");
        end

        // 5) 不存在从机地址 7'h51 应报 nack=1
        run_m2_req(7'h51, 1'b0, 1'b1, 1'b0, 16'h0000, 8'hFF);
        if (m2_nack !== 1'b1) begin
            $display("FAIL: expected nack=1 on missing slave 0x51");
            err_cnt = err_cnt + 1;
        end else begin
            $display("PASS: missing slave NACK detected");
        end

        if (err_cnt == 0) begin
            $display("PASS: all i2c_master & at24 tests passed");
        end else begin
            $display("FAIL: %0d error(s) detected", err_cnt);
        end
        $finish;
    end

endmodule
