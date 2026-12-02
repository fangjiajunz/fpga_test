`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : tb_i2c_at24
// 模块功能 : 自检验证 i2c_master 与纯外部接口版 at24
//   1. at24 外部指定地址写/读通道：wr_en/wr_addr/wr_din、rd_en/rd_addr/rd_dout/rd_valid、busy/done/err_nack
//   2. 覆盖写入、并发冲突、写 NACK 与读 NACK 保护等边界场景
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
    // 1. 测试一：at24 (AT24C64 16 位字地址 EEPROM 纯外部接口控制)
    // -------------------------------------------------------------------------
    wire scl_at24;
    wire sda_at24;
    pullup(scl_at24);
    pullup(sda_at24);

    reg         at24_wr_en;
    reg  [15:0] at24_wr_addr;
    reg  [ 7:0] at24_wr_din;
    reg         at24_rd_en;
    reg  [15:0] at24_rd_addr;
    wire [ 7:0] at24_rd_dout;
    wire        at24_rd_valid;
    wire        at24_busy;
    wire        at24_done;
    wire        at24_err_nack;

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
        .wr_en   (at24_wr_en),
        .wr_addr (at24_wr_addr),
        .wr_din  (at24_wr_din),
        .rd_en   (at24_rd_en),
        .rd_addr (at24_rd_addr),
        .rd_dout (at24_rd_dout),
        .rd_valid(at24_rd_valid),
        .busy    (at24_busy),
        .done    (at24_done),
        .err_nack(at24_err_nack)
    );

    // AT24C64 16 位字地址 I2C EEPROM 从机行为模型 (8192 字节，先高字节后低字节)
    reg [ 7:0] mem_at24 [0:8191];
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
                        if (s1_rx[0]) s1_tx <= mem_at24[s1_ptr[12:0]];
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
                        mem_at24[s1_ptr[12:0]] <= s1_rx;
                        sda_slave_at24_low     <= s1_addr_ok ? 1'b1 : 1'b0;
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

    reg       obs_rd_valid;
    reg       obs_err_nack;
    reg [7:0] obs_rd_dout;

    task run_at24_ext_wr(
        input [15:0] waddr,
        input [ 7:0] wdata
    );
        begin
            @(posedge clk);
            at24_wr_addr <= waddr;
            at24_wr_din  <= wdata;
            at24_wr_en   <= 1'b1;
            @(posedge clk);
            at24_wr_en   <= 1'b0;
            at24_wr_addr <= 16'h0000;
            at24_wr_din  <= 8'h00;

            cyc = 0;
            while (!at24_done && cyc < 50000) begin
                @(posedge clk);
                cyc = cyc + 1;
            end
            if (!at24_done) begin
                $display("FAIL: at24 ext write timeout @ 0x%04h", waddr);
                err_cnt = err_cnt + 1;
            end else begin
                obs_rd_valid = at24_rd_valid;
                obs_err_nack = at24_err_nack;
            end

            while (at24_busy && cyc < 50000) begin
                @(posedge clk);
                cyc = cyc + 1;
            end
        end
    endtask

    task run_at24_ext_rd(
        input [15:0] raddr
    );
        begin
            @(posedge clk);
            at24_rd_addr <= raddr;
            at24_rd_en   <= 1'b1;
            @(posedge clk);
            at24_rd_en   <= 1'b0;
            at24_rd_addr <= 16'h0000;

            cyc = 0;
            while (!at24_done && cyc < 50000) begin
                @(posedge clk);
                cyc = cyc + 1;
            end
            if (!at24_done) begin
                $display("FAIL: at24 ext read timeout @ 0x%04h", raddr);
                err_cnt = err_cnt + 1;
            end else begin
                obs_rd_valid = at24_rd_valid;
                obs_err_nack = at24_err_nack;
                obs_rd_dout  = at24_rd_dout;
            end

            while (at24_busy && cyc < 50000) begin
                @(posedge clk);
                cyc = cyc + 1;
            end
        end
    endtask

    initial begin
        err_cnt            = 0;
        rst_n              = 1'b0;
        at24_wr_en         = 1'b0;
        at24_wr_addr       = 16'h0000;
        at24_wr_din        = 8'h00;
        at24_rd_en         = 1'b0;
        at24_rd_addr       = 16'h0000;
        obs_rd_valid       = 1'b0;
        obs_err_nack       = 1'b0;
        obs_rd_dout        = 8'h00;
        sda_slave_at24_low = 1'b0;
        s1_active          = 1'b0;
        s1_nack_force      = 1'b0;
        s1_ptr             = 16'd0;
        for (idx = 0; idx < 8192; idx = idx + 1) mem_at24[idx] = 8'h00;

        m2_start        = 1'b0;
        m2_slave_addr   = 7'h50;
        m2_rw           = 1'b0;
        m2_reg_en       = 1'b0;
        m2_reg_len      = 1'b0;
        m2_reg_addr     = 16'd0;
        m2_wr_data      = 8'd0;
        sda_m2_low      = 1'b0;
        scl_m2_stretch  = 1'b0;
        s2_active       = 1'b0;
        s2_stretch_done = 1'b0;
        mem16_val       = 8'h00;
        mem16_addr      = 16'h0000;

        repeat (5) @(posedge clk);
        rst_n <= 1'b1;
        repeat (5) @(posedge clk);

        // 1) 外部指定多地址写入与回读校验
        run_at24_ext_wr(16'h0012, 8'hA6);
        if (obs_err_nack !== 1'b0 || obs_rd_valid !== 1'b0 || mem_at24[13'h0012] !== 8'hA6) begin
            $display("FAIL: at24 wr @ 0x0012 nack=%b rd_valid=%b mem=0x%02h",
                     obs_err_nack, obs_rd_valid, mem_at24[13'h0012]);
            err_cnt = err_cnt + 1;
        end

        run_at24_ext_wr(16'h125A, 8'h3C);
        if (obs_err_nack !== 1'b0 || obs_rd_valid !== 1'b0 || mem_at24[13'h125A] !== 8'h3C) begin
            $display("FAIL: at24 wr @ 0x125A nack=%b rd_valid=%b mem=0x%02h",
                     obs_err_nack, obs_rd_valid, mem_at24[13'h125A]);
            err_cnt = err_cnt + 1;
        end

        run_at24_ext_wr(16'h00F3, 8'h9E);
        if (obs_err_nack !== 1'b0 || mem_at24[13'h00F3] !== 8'h9E) begin
            $display("FAIL: at24 wr @ 0x00F3 nack=%b mem=0x%02h",
                     obs_err_nack, mem_at24[13'h00F3]);
            err_cnt = err_cnt + 1;
        end

        run_at24_ext_rd(16'h0012);
        if (obs_err_nack !== 1'b0 || obs_rd_valid !== 1'b1 || obs_rd_dout !== 8'hA6 || at24_rd_dout !== 8'hA6) begin
            $display("FAIL: at24 rd @ 0x0012 nack=%b rd_valid=%b dout=0x%02h",
                     obs_err_nack, obs_rd_valid, obs_rd_dout);
            err_cnt = err_cnt + 1;
        end

        run_at24_ext_rd(16'h125A);
        if (obs_err_nack !== 1'b0 || obs_rd_valid !== 1'b1 || obs_rd_dout !== 8'h3C || at24_rd_dout !== 8'h3C) begin
            $display("FAIL: at24 rd @ 0x125A nack=%b rd_valid=%b dout=0x%02h",
                     obs_err_nack, obs_rd_valid, obs_rd_dout);
            err_cnt = err_cnt + 1;
        end

        run_at24_ext_rd(16'h00F3);
        if (obs_err_nack !== 1'b0 || obs_rd_valid !== 1'b1 || obs_rd_dout !== 8'h9E || at24_rd_dout !== 8'h9E) begin
            $display("FAIL: at24 rd @ 0x00F3 nack=%b rd_valid=%b dout=0x%02h",
                     obs_err_nack, obs_rd_valid, obs_rd_dout);
            err_cnt = err_cnt + 1;
        end else begin
            $display("PASS: at24 external multi-address write/read verified");
        end

        // 2) 同一地址覆写并回读验证
        run_at24_ext_wr(16'h125A, 8'h71);
        run_at24_ext_rd(16'h125A);
        if (obs_err_nack !== 1'b0 || obs_rd_valid !== 1'b1 || obs_rd_dout !== 8'h71) begin
            $display("FAIL: at24 overwrite @ 0x125A expected 0x71, got 0x%02h", obs_rd_dout);
            err_cnt = err_cnt + 1;
        end else begin
            $display("PASS: at24 overwrite @ 0x125A verified (0x71)");
        end

        // 3) 读写同时触发优先级 (wr_en 优先于 rd_en) 与 busy 期间忽略新请求
        @(posedge clk);
        at24_wr_addr <= 16'h0208;
        at24_wr_din  <= 8'h55;
        at24_rd_addr <= 16'h0012;
        at24_wr_en   <= 1'b1;
        at24_rd_en   <= 1'b1;
        @(posedge clk);
        at24_wr_en   <= 1'b0;
        at24_rd_en   <= 1'b0;
        @(posedge clk);
        // 忙期间再拉一次写请求，不应覆盖 16'h0208 正在进行的操作
        at24_wr_addr <= 16'h0300;
        at24_wr_din  <= 8'hEE;
        at24_wr_en   <= 1'b1;
        @(posedge clk);
        at24_wr_en   <= 1'b0;

        cyc = 0;
        while (!at24_done && cyc < 50000) begin
            @(posedge clk);
            cyc = cyc + 1;
        end
        while (at24_busy && cyc < 50000) begin
            @(posedge clk);
            cyc = cyc + 1;
        end
        run_at24_ext_rd(16'h0208);
        if (obs_err_nack !== 1'b0 || obs_rd_valid !== 1'b1 || obs_rd_dout !== 8'h55 || mem_at24[13'h0300] !== 8'h00) begin
            $display("FAIL: at24 priority/busy check dout=0x%02h mem[0x0300]=0x%02h",
                     obs_rd_dout, mem_at24[13'h0300]);
            err_cnt = err_cnt + 1;
        end else begin
            $display("PASS: at24 concurrent priority & busy ignore verified (0x55 @ 0x0208)");
        end

        // 4) 外部写/读注入 NACK：done 正常返回且 err_nack=1，不写坏从机、rd_valid=0 且保持 rd_dout
        s1_nack_force <= 1'b1;
        run_at24_ext_wr(16'h0300, 8'hCC);
        if (obs_err_nack !== 1'b1 || obs_rd_valid !== 1'b0 || mem_at24[13'h0300] !== 8'h00) begin
            $display("FAIL: at24 ext write NACK nack=%b rd_valid=%b mem=0x%02h",
                     obs_err_nack, obs_rd_valid, mem_at24[13'h0300]);
            err_cnt = err_cnt + 1;
        end

        run_at24_ext_rd(16'h125A);
        s1_nack_force <= 1'b0;
        if (obs_err_nack !== 1'b1 || obs_rd_valid !== 1'b0 || at24_rd_dout !== 8'h55) begin
            $display("FAIL: at24 ext read NACK nack=%b rd_valid=%b rd_dout=0x%02h",
                     obs_err_nack, obs_rd_valid, at24_rd_dout);
            err_cnt = err_cnt + 1;
        end else begin
            $display("PASS: at24 ext write/read NACK flagged without corrupting memory or rd_dout");
        end

        // 5) NACK 恢复后再次正常读出验证 err_nack 清零
        run_at24_ext_rd(16'h00F3);
        if (obs_err_nack !== 1'b0 || obs_rd_valid !== 1'b1 || obs_rd_dout !== 8'h9E) begin
            $display("FAIL: at24 recovery read after NACK nack=%b rd_valid=%b dout=0x%02h",
                     obs_err_nack, obs_rd_valid, obs_rd_dout);
            err_cnt = err_cnt + 1;
        end else begin
            $display("PASS: at24 recovery read after NACK passed (0x9E @ 0x00F3)");
        end

        // 6) 16 位地址写 + 从机时钟延展 + 16 位随机读验证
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
