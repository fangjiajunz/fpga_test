`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : PCF8563
// 模块功能 : PCF8563 实时时钟 (RTC) I2C 芯片级专用驱动 (四段式状态机)
//   1. 屏蔽底层 I2C 与寄存器地址细节 (0x00, 0x02~0x08)，直接输出 BCD 时分秒与年月日星期
//   2. 上电等待 PWR_WAIT_MS 后自动按 POLL_MS 周期依次读取秒/分/时/日/星期/月/年并原子更新
//   3. 自动屏蔽 VL/世纪位/未用高位，同时保留 vl_flag 指示掉电/时钟完整性标志
//   4. 支持可选上电自动初始化 (INIT_EN) 与运行时校时/日期写入 (set_en)，自动清零 STOP 位
// ==============================================================================

module PCF8563 #(
    parameter integer       CLK_FREQ    = 50_000_000, // 系统时钟频率 (Hz)
    parameter integer       I2C_FREQ    = 100_000,    // I2C SCL 频率 (Hz)
    parameter         [6:0] SLAVE_ADDR  = 7'h51,      // PCF8563 7 位从机地址 (固定 0x51)
    parameter integer       PWR_WAIT_MS = 200,        // 上电稳定等待时间 (ms)
    parameter integer       POLL_MS     = 200,        // 周期读取时间/日期间隔 (ms)
    parameter               INIT_EN     = 1'b0,       // 1: 上电等待后写入初始时间日期并启动走时
    parameter         [6:0] INIT_SEC    = 7'h00,      // 初始秒 (BCD: 00~59)
    parameter         [6:0] INIT_MIN    = 7'h00,      // 初始分 (BCD: 00~59)
    parameter         [5:0] INIT_HOUR   = 6'h12,      // 初始时 (BCD: 00~23)
    parameter         [5:0] INIT_DAY    = 6'h01,      // 初始日 (BCD: 01~31)
    parameter         [2:0] INIT_WEEK   = 3'd0,       // 初始星期 (0~6)
    parameter         [4:0] INIT_MONTH  = 5'h01,      // 初始月 (BCD: 01~12)
    parameter         [7:0] INIT_YEAR   = 8'h26       // 初始年 (BCD: 00~99)
) (
    input  wire       clk,
    input  wire       rst_n,
    inout  wire       scl,
    inout  wire       sda,

    // 可选外部时间/日期写入通道 (上升沿或单拍脉冲触发，不用时可接 0)
    input  wire       set_en,
    input  wire [6:0] set_sec,    // BCD 秒 (00~59)
    input  wire [6:0] set_min,    // BCD 分 (00~59)
    input  wire [5:0] set_hour,   // BCD 时 (00~23)
    input  wire [5:0] set_day,    // BCD 日 (01~31)
    input  wire [2:0] set_week,   // 星期 (0~6)
    input  wire [4:0] set_month,  // BCD 月 (01~12)
    input  wire [7:0] set_year,   // BCD 年 (00~99)

    // 屏蔽高位保留位后的 BCD 时间与日期输出 (兼容 {hour, min, sec} 与 {year, month, day})
    output reg  [7:0] sec,        // 秒 BCD (bit7=0，有效位 [6:0])
    output reg  [7:0] min,        // 分 BCD (bit7=0，有效位 [6:0])
    output reg  [7:0] hour,       // 时 BCD (bit[7:6]=0，有效位 [5:0])
    output reg  [7:0] day,        // 日 BCD (bit[7:6]=0，有效位 [5:0])
    output reg  [2:0] weekday,    // 星期 (0~6，有效位 [2:0])
    output reg  [7:0] month,      // 月 BCD (bit[7:5]=0，有效位 [4:0])
    output reg  [7:0] year,       // 年 BCD (00~99，有效位 [7:0])
    output reg        vl_flag,    // 时钟完整性/低电压标志 (0x02 bit7)
    output reg        time_valid, // 完成一组时间与日期读取后拉高 1 拍

    // 状态反馈
    output wire       busy,
    output reg        set_done,   // 一次校时/日期写入完成后拉高 1 拍
    output reg        err_nack    // 最近一次 I2C 传输是否收到 NACK
);

    // ================= 1. 参数与信号统一前置声明 =================
    localparam [2:0] S_PWR_WAIT = 3'd0; // 上电稳定等待
    localparam [2:0] S_IDLE     = 3'd1; // 空闲，等待写入或定时读取请求
    localparam [2:0] S_REQ      = 3'd2; // 向 i2c_master 输出 1 拍 start 脉冲
    localparam [2:0] S_WAIT     = 3'd3; // 等待单字节 I2C 事务完成
    localparam [2:0] S_DONE     = 3'd4; // 原子提交读出时间日期或输出 set_done 脉冲

    localparam [2:0] WR_LAST_STEP = 3'd7; // 写流程 8 步: 0x00, 0x02~0x08
    localparam [2:0] RD_LAST_STEP = 3'd6; // 读流程 7 步: 0x02~0x08

    // 定时器参数自适应计算 (复用单颗 counter_mod_n 实现上电延时与周期轮询)
    localparam integer RAW_PWR_CYCLES   = (PWR_WAIT_MS <= 0) ? 1 : ((CLK_FREQ / 1000) * PWR_WAIT_MS);
    localparam integer PWR_CYCLES       = (RAW_PWR_CYCLES < 1) ? 1 : RAW_PWR_CYCLES;
    localparam integer RAW_POLL_CYCLES  = (POLL_MS <= 0) ? 1 : ((CLK_FREQ / 1000) * POLL_MS);
    localparam integer POLL_CYCLES      = (RAW_POLL_CYCLES < 1) ? 1 : RAW_POLL_CYCLES;
    localparam integer MAX_TIMER_CYCLES = (PWR_CYCLES > POLL_CYCLES) ? PWR_CYCLES : POLL_CYCLES;
    localparam integer TIMER_W          = (MAX_TIMER_CYCLES <= 1) ? 1 : $clog2(MAX_TIMER_CYCLES + 1);

    localparam [TIMER_W-1:0] PWR_LIMIT_CFG  = PWR_CYCLES[TIMER_W-1:0];
    localparam [TIMER_W-1:0] POLL_LIMIT_CFG = POLL_CYCLES[TIMER_W-1:0];

    // 四段式状态机信号
    reg  [2:0] state_c;
    reg  [2:0] state_n;

    wire       pwr_to_idle;
    wire       idle_to_req;
    wire       req_to_wait;
    wire       wait_to_req;
    wire       wait_to_done;
    wire       wait_to_idle_err;
    wire       done_to_idle;

    // 定时器信号
    wire [TIMER_W-1:0] timer_limit;
    wire [TIMER_W-1:0] timer_cnt_unused;
    wire               timer_clear;
    wire               timer_tick;

    // 外部校时上升沿检测与请求锁存
    reg        set_en_d;
    wire       set_en_pos;
    reg        set_pending;
    reg        poll_pending;
    reg  [6:0] set_sec_q;
    reg  [6:0] set_min_q;
    reg  [5:0] set_hour_q;
    reg  [5:0] set_day_q;
    reg  [2:0] set_week_q;
    reg  [4:0] set_month_q;
    reg  [7:0] set_year_q;

    // 多寄存器顺序访问控制与缓冲
    reg        op_write;
    reg  [2:0] step_idx;
    wire [2:0] last_step;
    reg  [7:0] cur_reg_addr;
    reg  [7:0] cur_wr_data;
    reg  [7:0] sec_buf;
    reg  [7:0] min_buf;
    reg  [7:0] hour_buf;
    reg  [7:0] day_buf;
    reg  [2:0] week_buf;
    reg  [7:0] month_buf;
    reg  [7:0] year_buf;
    reg        vl_buf;

    // i2c_master 交互信号
    reg        start;
    wire       i2c_busy;
    wire       i2c_done;
    wire       i2c_nack;
    wire [7:0] i2c_rd_data;

    assign busy        = (state_c != S_IDLE) || i2c_busy;
    assign set_en_pos  = set_en && !set_en_d;
    assign last_step   = op_write ? WR_LAST_STEP : RD_LAST_STEP;
    assign timer_limit = (state_c == S_PWR_WAIT) ? PWR_LIMIT_CFG : POLL_LIMIT_CFG;
    assign timer_clear = (state_c == S_PWR_WAIT) && (PWR_WAIT_MS <= 0);

    // 根据当前操作类型与步骤索引选择寄存器地址及写数据
    always @(*) begin
        if (op_write) begin
            case (step_idx)
                3'd0: begin
                    cur_reg_addr = 8'h00; // Control_status_1: 清零 STOP 位确保走时
                    cur_wr_data  = 8'h00;
                end
                3'd1: begin
                    cur_reg_addr = 8'h02; // VL_seconds: 清零 VL 位并写入秒
                    cur_wr_data  = {1'b0, set_sec_q};
                end
                3'd2: begin
                    cur_reg_addr = 8'h03; // Minutes
                    cur_wr_data  = {1'b0, set_min_q};
                end
                3'd3: begin
                    cur_reg_addr = 8'h04; // Hours
                    cur_wr_data  = {2'b00, set_hour_q};
                end
                3'd4: begin
                    cur_reg_addr = 8'h05; // Days
                    cur_wr_data  = {2'b00, set_day_q};
                end
                3'd5: begin
                    cur_reg_addr = 8'h06; // Weekdays
                    cur_wr_data  = {5'b00000, set_week_q};
                end
                3'd6: begin
                    cur_reg_addr = 8'h07; // Century_months
                    cur_wr_data  = {3'b000, set_month_q};
                end
                default: begin
                    cur_reg_addr = 8'h08; // Years
                    cur_wr_data  = set_year_q;
                end
            endcase
        end else begin
            cur_wr_data = 8'h00;
            case (step_idx)
                3'd0:    cur_reg_addr = 8'h02; // VL_seconds
                3'd1:    cur_reg_addr = 8'h03; // Minutes
                3'd2:    cur_reg_addr = 8'h04; // Hours
                3'd3:    cur_reg_addr = 8'h05; // Days
                3'd4:    cur_reg_addr = 8'h06; // Weekdays
                3'd5:    cur_reg_addr = 8'h07; // Century_months
                default: cur_reg_addr = 8'h08; // Years
            endcase
        end
    end

    // ================= 2. 第一段：现态寄存 (时序逻辑) =================
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state_c <= S_PWR_WAIT;
        end else begin
            state_c <= state_n;
        end
    end

    // ================= 3. 第二段：状态转移条件 (组合逻辑) =================
    assign pwr_to_idle      = (state_c == S_PWR_WAIT) && ((PWR_WAIT_MS <= 0) || timer_tick);
    assign idle_to_req      = (state_c == S_IDLE) && (!i2c_busy) && (set_pending || poll_pending);
    assign req_to_wait      = (state_c == S_REQ);
    assign wait_to_req      = (state_c == S_WAIT) && i2c_done && (!i2c_nack) && (step_idx != last_step);
    assign wait_to_done     = (state_c == S_WAIT) && i2c_done && (!i2c_nack) && (step_idx == last_step);
    assign wait_to_idle_err = (state_c == S_WAIT) && i2c_done && i2c_nack;
    assign done_to_idle     = (state_c == S_DONE);

    // ================= 4. 第三段：次态译码 (组合逻辑) =================
    always @(*) begin
        state_n = state_c;

        case (state_c)
            S_PWR_WAIT: begin
                if (pwr_to_idle) begin
                    state_n = S_IDLE;
                end
            end

            S_IDLE: begin
                if (idle_to_req) begin
                    state_n = S_REQ;
                end
            end

            S_REQ: begin
                if (req_to_wait) begin
                    state_n = S_WAIT;
                end
            end

            S_WAIT: begin
                if (wait_to_req) begin
                    state_n = S_REQ;
                end else if (wait_to_done) begin
                    state_n = S_DONE;
                end else if (wait_to_idle_err) begin
                    state_n = S_IDLE;
                end
            end

            S_DONE: begin
                if (done_to_idle) begin
                    state_n = S_IDLE;
                end
            end

            default: begin
                state_n = S_IDLE;
            end
        endcase
    end

    // ================= 5. 第四段：输出与数据通路 (时序逻辑) =================
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            set_en_d     <= 1'b0;
            set_pending  <= INIT_EN;
            poll_pending <= 1'b0;
            set_sec_q    <= INIT_SEC;
            set_min_q    <= INIT_MIN;
            set_hour_q   <= INIT_HOUR;
            set_day_q    <= INIT_DAY;
            set_week_q   <= INIT_WEEK;
            set_month_q  <= INIT_MONTH;
            set_year_q   <= INIT_YEAR;
            op_write     <= 1'b0;
            step_idx     <= 3'd0;
            sec_buf      <= 8'h00;
            min_buf      <= 8'h00;
            hour_buf     <= 8'h00;
            day_buf      <= 8'h00;
            week_buf     <= 3'd0;
            month_buf    <= 8'h00;
            year_buf     <= 8'h00;
            vl_buf       <= 1'b0;
            start        <= 1'b0;
            sec          <= 8'h00;
            min          <= 8'h00;
            hour         <= 8'h00;
            day          <= 8'h00;
            weekday      <= 3'd0;
            month        <= 8'h00;
            year         <= 8'h00;
            vl_flag      <= 1'b0;
            time_valid   <= 1'b0;
            set_done     <= 1'b0;
            err_nack     <= 1'b0;
        end else begin
            set_en_d   <= set_en;
            start      <= 1'b0;
            time_valid <= 1'b0;
            set_done   <= 1'b0;

            // 捕获外部校时/日期写入请求 (任何时刻触发都不丢失)
            if (set_en_pos) begin
                set_pending <= 1'b1;
                set_sec_q   <= set_sec;
                set_min_q   <= set_min;
                set_hour_q  <= set_hour;
                set_day_q   <= set_day;
                set_week_q  <= set_week;
                set_month_q <= set_month;
                set_year_q  <= set_year;
            end else if (idle_to_req && set_pending) begin
                set_pending <= 1'b0;
            end

            // 捕获周期轮询请求 (上电等待结束或写入完成后立即触发一次读取)
            if (pwr_to_idle || ((state_c != S_PWR_WAIT) && timer_tick) || (done_to_idle && op_write)) begin
                poll_pending <= 1'b1;
            end else if (idle_to_req && (!set_pending) && poll_pending) begin
                poll_pending <= 1'b0;
            end

            if (idle_to_req) begin
                op_write <= set_pending;
                step_idx <= 3'd0;
                start    <= 1'b1;
                err_nack <= 1'b0;
            end else if (wait_to_req) begin
                step_idx <= step_idx + 3'd1;
                start    <= 1'b1;
            end else if (wait_to_idle_err) begin
                err_nack <= 1'b1;
            end else if (done_to_idle) begin
                if (op_write) begin
                    set_done <= 1'b1;
                end else begin
                    sec        <= sec_buf;
                    min        <= min_buf;
                    hour       <= hour_buf;
                    day        <= day_buf;
                    weekday    <= week_buf;
                    month      <= month_buf;
                    year       <= year_buf;
                    vl_flag    <= vl_buf;
                    time_valid <= 1'b1;
                end
            end

            // 读取阶段逐字节暂存，待 7 字节全部无误完成后统一更新输出
            if ((state_c == S_WAIT) && i2c_done && (!i2c_nack) && (!op_write)) begin
                case (step_idx)
                    3'd0: begin
                        vl_buf  <= i2c_rd_data[7];
                        sec_buf <= {1'b0, i2c_rd_data[6:0]};
                    end
                    3'd1: begin
                        min_buf <= {1'b0, i2c_rd_data[6:0]};
                    end
                    3'd2: begin
                        hour_buf <= {2'b00, i2c_rd_data[5:0]};
                    end
                    3'd3: begin
                        day_buf <= {2'b00, i2c_rd_data[5:0]};
                    end
                    3'd4: begin
                        week_buf <= i2c_rd_data[2:0];
                    end
                    3'd5: begin
                        month_buf <= {3'b000, i2c_rd_data[4:0]};
                    end
                    default: begin
                        year_buf <= i2c_rd_data;
                    end
                endcase
            end
        end
    end

    // ================= 6. 子模块例化 =================
    counter_mod_n #(
        .WIDTH(TIMER_W)
    ) u_timer_cnt (
        .clk   (clk),
        .rst_n (rst_n),
        .clear (timer_clear),
        .enable(1'b1),
        .limit (timer_limit),
        .count (timer_cnt_unused),
        .tick  (timer_tick)
    );

    i2c_master #(
        .CLK_FREQ(CLK_FREQ),
        .I2C_FREQ(I2C_FREQ)
    ) u_i2c_master (
        .clk         (clk),
        .rst_n       (rst_n),
        .scl         (scl),
        .sda         (sda),
        .start       (start),
        .slave_addr  (SLAVE_ADDR),
        .rw          (!op_write),
        .reg_addr_en (1'b1),
        .reg_addr_len(1'b0),
        .reg_addr    ({8'h00, cur_reg_addr}),
        .wr_data     (cur_wr_data),
        .busy        (i2c_busy),
        .done        (i2c_done),
        .nack        (i2c_nack),
        .rd_data     (i2c_rd_data)
    );

endmodule
