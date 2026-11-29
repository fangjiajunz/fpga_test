`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : tb_common_counter_debounce
// 模块功能 : 自检验证 counter_mod_n / tick_gen / ax_debounce (高有效与低有效极性)
// ==============================================================================

module tb_common_counter_debounce;

    reg clk;
    reg rst_n;

    initial begin
        clk = 1'b0;
        forever #10 clk = ~clk;
    end

    // -------------------------------------------------------------------------
    // 1. 测试 counter_mod_n (含动态缩小 limit 保护)
    // -------------------------------------------------------------------------
    reg        cnt_clear;
    reg        cnt_enable;
    reg  [7:0] cnt_limit;
    wire [7:0] cnt_val;
    wire       cnt_tick;

    counter_mod_n #(
        .WIDTH(8)
    ) u_cnt_dut (
        .clk   (clk),
        .rst_n (rst_n),
        .clear (cnt_clear),
        .enable(cnt_enable),
        .limit (cnt_limit),
        .count (cnt_val),
        .tick  (cnt_tick)
    );

    // -------------------------------------------------------------------------
    // 2. 测试 tick_gen (MAX_COUNT = 3 -> 每 4 拍输出 1 拍 tick)
    // -------------------------------------------------------------------------
    wire tg_tick;

    tick_gen #(
        .MAX_COUNT(3)
    ) u_tg_dut (
        .clk  (clk),
        .rst_n(rst_n),
        .tick (tg_tick)
    );

    // -------------------------------------------------------------------------
    // 3. 测试 ax_debounce (分别覆盖低有效与高有效按键 + 抖动滤除)
    //    CLK_FREQ = 1_000_000, DEBOUNCE_MS = 1 -> STABLE_CYCLES = 1000
    //    改为 CLK_FREQ = 10_000, DEBOUNCE_MS = 1 -> STABLE_CYCLES = 10 拍
    // -------------------------------------------------------------------------
    reg  btn_low;
    wire btn_low_out;
    wire btn_low_edge;

    ax_debounce #(
        .CLK_FREQ    (10_000),
        .DEBOUNCE_MS (1),
        .ACTIVE_LEVEL(1'b0)
    ) u_deb_low (
        .sys_clk  (clk),
        .sys_rst_n(rst_n),
        .btn_in   (btn_low),
        .btn_out  (btn_low_out),
        .btn_edge (btn_low_edge)
    );

    reg  btn_high;
    wire btn_high_out;
    wire btn_high_edge;

    ax_debounce #(
        .CLK_FREQ    (10_000),
        .DEBOUNCE_MS (1),
        .ACTIVE_LEVEL(1'b1)
    ) u_deb_high (
        .sys_clk  (clk),
        .sys_rst_n(rst_n),
        .btn_in   (btn_high),
        .btn_out  (btn_high_out),
        .btn_edge (btn_high_edge)
    );

    integer err_cnt;
    integer i;
    integer tg_hits;
    integer low_edges;
    integer high_edges;

    initial begin
        err_cnt    = 0;
        rst_n      = 1'b0;
        cnt_clear  = 1'b0;
        cnt_enable = 1'b0;
        cnt_limit  = 8'd5;
        btn_low    = 1'b1;
        btn_high   = 1'b0;
        tg_hits    = 0;
        low_edges  = 0;
        high_edges = 0;

        repeat (4) @(posedge clk);
        rst_n <= 1'b1;
        @(posedge clk);

        // 检查复位态
        if (btn_low_out !== 1'b1 || btn_high_out !== 1'b0) begin
            $display("FAIL: debounce reset polarity mismatch low=%b high=%b", btn_low_out, btn_high_out);
            err_cnt = err_cnt + 1;
        end

        // 验证 counter_mod_n 模 5 周期及 tick_gen 模 4 脉冲
        cnt_enable <= 1'b1;
        for (i = 0; i < 12; i = i + 1) begin
            @(posedge clk);
            #1;
            if (tg_tick) tg_hits = tg_hits + 1;
            if (i == 3 && (cnt_val !== 8'd4 || cnt_tick !== 1'b1)) begin
                $display("FAIL: counter_mod_n expected tick at count=4, count=%0d tick=%b", cnt_val, cnt_tick);
                err_cnt = err_cnt + 1;
            end
        end
        if (tg_hits !== 3) begin
            $display("FAIL: tick_gen expected 3 ticks in 12 cycles, got %0d", tg_hits);
            err_cnt = err_cnt + 1;
        end

        // 验证动态缩小 limit 不会越界跑飞
        cnt_limit <= 8'd20;
        repeat (8) @(posedge clk); // count 达到 8 左右
        cnt_limit <= 8'd3;          // 动态调小到 3
        @(posedge clk);
        #1;
        if (cnt_val !== 8'd0) begin
            $display("FAIL: counter_mod_n dynamic shrink expected count reset to 0, got %0d", cnt_val);
            err_cnt = err_cnt + 1;
        end

        // 验证按键抖动被滤除 (持续仅 5 拍 < 10 拍)
        btn_low  <= 1'b0;
        btn_high <= 1'b1;
        repeat (5) begin
            @(posedge clk);
            #1;
            if (btn_low_edge)  low_edges  = low_edges + 1;
            if (btn_high_edge) high_edges = high_edges + 1;
        end
        btn_low  <= 1'b1;
        btn_high <= 1'b0;
        repeat (6) begin
            @(posedge clk);
            #1;
            if (btn_low_edge)  low_edges  = low_edges + 1;
            if (btn_high_edge) high_edges = high_edges + 1;
        end
        if (low_edges !== 0 || high_edges !== 0 || btn_low_out !== 1'b1 || btn_high_out !== 1'b0) begin
            $display("FAIL: bounce not rejected low_e=%0d high_e=%0d", low_edges, high_edges);
            err_cnt = err_cnt + 1;
        end

        // 验证稳定按下超过 10 拍 (2 拍同步 + 10 拍稳定) 产生恰好 1 个脉冲
        btn_low  <= 1'b0;
        btn_high <= 1'b1;
        repeat (20) begin
            @(posedge clk);
            #1;
            if (btn_low_edge)  low_edges  = low_edges + 1;
            if (btn_high_edge) high_edges = high_edges + 1;
        end
        if (low_edges !== 1 || high_edges !== 1 || btn_low_out !== 1'b0 || btn_high_out !== 1'b1) begin
            $display("FAIL: stable press mismatch low_e=%0d high_e=%0d out_l=%b out_h=%b",
                     low_edges, high_edges, btn_low_out, btn_high_out);
            err_cnt = err_cnt + 1;
        end

        // 验证稳定释放回到空闲，不产生按下脉冲
        btn_low  <= 1'b1;
        btn_high <= 1'b0;
        repeat (20) begin
            @(posedge clk);
            #1;
            if (btn_low_edge)  low_edges  = low_edges + 1;
            if (btn_high_edge) high_edges = high_edges + 1;
        end
        if (low_edges !== 1 || high_edges !== 1 || btn_low_out !== 1'b1 || btn_high_out !== 1'b0) begin
            $display("FAIL: release mismatch low_e=%0d high_e=%0d out_l=%b out_h=%b",
                     low_edges, high_edges, btn_low_out, btn_high_out);
            err_cnt = err_cnt + 1;
        end

        if (err_cnt == 0) begin
            $display("PASS: all common counter_mod_n / tick_gen / ax_debounce tests passed");
        end else begin
            $display("FAIL: %0d error(s) detected", err_cnt);
        end
        $finish;
    end

endmodule
