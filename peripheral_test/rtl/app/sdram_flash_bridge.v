`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : sdram_flash_bridge
// 模块功能 : 串口 - SDRAM - Flash 业务调度与转存中枢
//   1. 本地预提交缓冲 (Local Pre-commit Buffer): 
//      串口接收流先在本地拼字暂存，若校验错误或中止则直接丢弃，彻底杜绝脏数据污染 SDRAM
//   2. 校验成功 (flash_check_ok) 后，以 50MHz 时钟极速将有效数据及包尾标志打入 SDRAM
//   3. 自动触发 Flash 扇区擦除并从 SDRAM 读通道读出数据，拼成 32-bit 写入 Flash
//   4. 写入完成后从 Flash 回读数据通过串口 TX 自动发送回上位机
//   5. 支持按键触发 (btn_read_trig) 手动读取 Flash 回传
//   6. 内置硬件看门狗自愈机制 (100ms 超时自动发送 4 字节诊断包并复位至 IDLE)
// ==============================================================================

module sdram_flash_bridge (
    input wire clk,    // 系统时钟 50MHz (与 uart_app, flash_top 相同)
    input wire rst_n,  // 全局异步复位 (低有效)

    // =========================================================================
    // 1. 串口应用层输入接口 (来自 uart_app / decode)
    // =========================================================================
    input wire        flash_start,     // 本包数据起始脉冲 (指示地址已就绪)
    input wire [23:0] flash_addr,      // 目标 Flash 24 位起始地址
    input wire [16:0] flash_data_len,  // 实际数据载荷字节总数 (packet_len - 4)
    input wire        flash_wr_en,     // 串口逐字节写入使能脉冲
    input wire [ 7:0] flash_data,      // 串口逐字节数据
    input wire        flash_check_ok,  // 发送完毕且校验成功脉冲 (触发转存 Flash)
    input wire        packet_error,    // 校验错误脉冲

    // =========================================================================
    // 2. SDRAM 用户读写通道 (直连 sdram_fifo_top)
    // =========================================================================
    // 写通道 (用户时钟域 50MHz)
    output reg         sdram_abort,  // 超时丢弃未完成包
    output wire        sdram_wr_en,
    output wire [15:0] sdram_wr_data,
    output wire        sdram_wr_last,
    output wire [ 1:0] sdram_wr_keep,
    input  wire        sdram_wr_full,

    // 读通道 (show-ahead)
    output wire        sdram_rd_en,
    input  wire [15:0] sdram_rd_data,
    input  wire        sdram_rd_last,
    input  wire [ 1:0] sdram_rd_keep,
    input  wire        sdram_rd_empty,

    // =========================================================================
    // 3. Flash 用户读写业务通道 (直连 flash_top)
    // =========================================================================
    // Flash 写通道
    output reg         flash_wr_trig,  // 写/擦触发脉冲
    output reg  [ 1:0] flash_op_type,  // 2'b01: 扇区擦除, 2'b10: 写入4字节
    output reg  [23:0] flash_wr_addr,  // 目标地址
    output reg  [31:0] flash_wr_data,  // 待写数据 (32 位)
    input  wire        flash_wr_rdy,   // 写就绪
    input  wire        flash_wr_done,  // 写入/擦除底层完成脉冲

    // Flash 读通道
    output reg         flash_rd_trig,  // 读触发脉冲
    output reg  [23:0] flash_rd_addr,  // 读目标地址
    input  wire        flash_rd_rdy,   // 读就绪
    input  wire [31:0] flash_rd_data,  // 读回数据
    input  wire        flash_rd_vld,   // 读回数据有效

    // =========================================================================
    // 4. 按键读触发 (key[1] 消抖脉冲)
    // =========================================================================
    input wire btn_read_trig,

    // =========================================================================
    // 5. 串口发送通道 (送往 uart_core TX FIFO)
    // =========================================================================
    output reg  [7:0] tx_data,
    output reg        tx_wrreq,
    input  wire       tx_full,

    // =========================================================================
    // 6. 状态指示 (输出到板载 LED)
    // =========================================================================
    output reg status_success,
    output reg status_error,
    output reg status_busy
);

    // =========================================================================
    // 1. 本地预提交缓冲 (Local Pre-commit Buffer)
    // =========================================================================
    localparam LOCAL_BUF_DEPTH = 128; // 最多暂存 128 个 16-bit 字 (256 字节)
    (* ramstyle = "logic" *) reg [15:0] local_buf [0:LOCAL_BUF_DEPTH-1];
    reg [7:0] local_wr_words;
    reg       wr_byte_sel;
    reg [7:0] wr_byte_buf;
    reg [7:0] feed_idx;
    reg [8:0] packet_bytes;
    reg       flash_word_last;
    reg       accepting;
    wire [8:0] received_bytes = {local_wr_words, wr_byte_sel};

    // =========================================================================
    // 2. 状态机编码定义
    // =========================================================================
    localparam [4:0] S_IDLE            = 5'd0;
    localparam [4:0] S_SDRAM_FEED      = 5'd1;
    localparam [4:0] S_FLASH_ERASE     = 5'd2;
    localparam [4:0] S_FLASH_ERASE_W   = 5'd3;
    localparam [4:0] S_SDRAM_RD_0      = 5'd4;
    localparam [4:0] S_SDRAM_RD_1      = 5'd6;
    localparam [4:0] S_FLASH_WRITE     = 5'd8;
    localparam [4:0] S_FLASH_WRITE_W   = 5'd9;
    localparam [4:0] S_FLASH_READ_TRIG = 5'd11;
    localparam [4:0] S_FLASH_READ_W    = 5'd12;
    localparam [4:0] S_TX_BYTE_0       = 5'd13;
    localparam [4:0] S_TX_BYTE_1       = 5'd14;
    localparam [4:0] S_TX_BYTE_2       = 5'd15;
    localparam [4:0] S_TX_BYTE_3       = 5'd16;
    localparam [4:0] S_TIMEOUT_0       = 5'd17;
    localparam [4:0] S_TIMEOUT_1       = 5'd18;
    localparam [4:0] S_TIMEOUT_2       = 5'd19;
    localparam [4:0] S_TIMEOUT_3       = 5'd20;

    reg [ 4:0] state;
    reg [ 4:0] timeout_state;
    reg [23:0] cur_flash_addr;
    reg [23:0] last_flash_addr;
    reg [31:0] flash_wdata_buf;
    reg [31:0] flash_rdata_buf;
    reg [23:0] watchdog_cnt;
    localparam [23:0] WATCHDOG_MAX = 24'd5_000_000; // 100ms @ 50MHz

    // =========================================================================
    // 3. 校验前暂存字节。奇数尾字的低字节无效，由 FIFO 封装统一处理。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            local_wr_words <= 0;
            wr_byte_sel    <= 0;
            wr_byte_buf    <= 0;
            accepting      <= 0;
        end else if (state == S_IDLE) begin
            if (flash_start || packet_error) begin
                accepting      <= flash_start && !packet_error;
                local_wr_words <= 0;
                wr_byte_sel    <= 0;
            end else if (flash_check_ok) begin
                accepting <= 0;
            end else if (accepting && flash_wr_en && local_wr_words < LOCAL_BUF_DEPTH) begin
                if (!wr_byte_sel) begin
                    wr_byte_buf <= flash_data;
                end else begin
                    local_buf[local_wr_words[6:0]] <= {wr_byte_buf, flash_data};
                    local_wr_words <= local_wr_words + 1'b1;
                end
                wr_byte_sel <= !wr_byte_sel;
            end
        end
    end

    assign sdram_wr_en   = state == S_SDRAM_FEED && !sdram_wr_full;
    assign sdram_wr_last = {feed_idx, 1'b0} + 9'd2 >= packet_bytes;
    assign sdram_wr_keep = sdram_wr_last && packet_bytes[0] ? 2'b10 : 2'b11;
    assign sdram_wr_data = sdram_wr_keep == 2'b10 ? {wr_byte_buf, 8'h00} :
                           local_buf[feed_idx[6:0]];
    assign sdram_rd_en   = (state == S_SDRAM_RD_0 || state == S_SDRAM_RD_1) && !sdram_rd_empty;

    // =========================================================================
    // Flash 只接受完整 32 位写，按有效字节掩码构造最后一个半字。
    wire [15:0] flash_half = {sdram_rd_data[15:8], sdram_rd_keep[0] ? sdram_rd_data[7:0] : 8'd0};

    // 4. 业务调度主状态机
    // =========================================================================
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state           <= S_IDLE;
            timeout_state   <= S_IDLE;
            sdram_abort     <= 0;
            feed_idx        <= 8'd0;
            flash_wr_trig   <= 1'b0;
            flash_op_type   <= 2'b00;
            flash_wr_addr   <= 24'd0;
            flash_wr_data   <= 32'd0;
            flash_rd_trig   <= 1'b0;
            flash_rd_addr   <= 24'd0;
            tx_data         <= 8'd0;
            tx_wrreq        <= 1'b0;
            cur_flash_addr  <= 24'd0;
            last_flash_addr <= 24'd0;
            packet_bytes    <= 9'd0;
            flash_word_last <= 1'b0;
            flash_wdata_buf <= 32'd0;
            flash_rdata_buf <= 32'd0;
            watchdog_cnt    <= 24'd0;
            status_success  <= 1'b0;
            status_error    <= 1'b0;
            status_busy     <= 1'b0;
        end else begin
            // 默认单周期脉冲撤销
            sdram_abort <= 0;
            flash_wr_trig <= 1'b0;
            flash_rd_trig <= 1'b0;
            tx_wrreq      <= 1'b0;

            if (packet_error) begin
                status_error <= 1'b1;
            end

            // 看门狗计时：非空闲且非上报超时状态下累加，超 100ms 强行自愈复位
            if ((state == S_IDLE) || (state >= S_TIMEOUT_0)) begin
                watchdog_cnt <= 24'd0;
            end else begin
                watchdog_cnt <= watchdog_cnt + 1'b1;
            end

            if (watchdog_cnt >= WATCHDOG_MAX) begin
                sdram_abort   <= 1;
                timeout_state <= state;
                state         <= S_TIMEOUT_0;
                watchdog_cnt  <= 24'd0;
                status_error  <= 1'b1;
                status_busy   <= 1'b0;
                feed_idx      <= 8'd0;
            end else begin
                case (state)
                    S_IDLE: begin
                        status_busy <= 1'b0;
                        feed_idx    <= 8'd0;
                        // 校验成功触发：进入 SDRAM 极速原子灌入状态
                        if (flash_check_ok && (!accepting || packet_error || flash_data_len == 0 ||
                            flash_data_len > 256 || flash_data_len != {8'd0, received_bytes})) begin
                            status_error <= 1'b1;
                        end else if (flash_check_ok) begin
                            status_busy     <= 1'b1;
                            status_error    <= 1'b0;
                            cur_flash_addr  <= flash_addr;
                            last_flash_addr <= flash_addr;
                            packet_bytes    <= received_bytes;
                            feed_idx        <= 8'd0;
                            state           <= S_SDRAM_FEED;
                        end
                        // 按键触发：从 Flash 读取并回发上位机
                        else if (btn_read_trig) begin
                            status_busy <= 1'b1;
                            state       <= S_FLASH_READ_TRIG;
                        end
                    end

                    // 仅在 FIFO 接收当前字时推进，反压期间保持数据及包尾。
                    S_SDRAM_FEED: begin
                        if (sdram_wr_en) begin
                            if (sdram_wr_last)
                                state <= S_FLASH_ERASE;
                            else
                                feed_idx <= feed_idx + 1'b1;
                        end
                    end

                    // ── 阶段 2：首地址或 4KB 扇区边界时执行 4KB 扇区擦除 ──
                    S_FLASH_ERASE: begin
                        if (cur_flash_addr[11:0] == 12'd0) begin
                            if (flash_wr_rdy) begin
                                flash_wr_trig <= 1'b1;
                                flash_op_type <= 2'b01;  // 扇区擦除
                                flash_wr_addr <= cur_flash_addr;
                                state         <= S_FLASH_ERASE_W;
                            end
                        end else begin
                            state <= S_SDRAM_RD_0;
                        end
                    end

                    S_FLASH_ERASE_W: begin
                        if (flash_wr_done) begin
                            state <= S_SDRAM_RD_0;
                        end
                    end

                    // ── 阶段 3：从 SDRAM 读取数据拼成 32 位 ──
                    S_SDRAM_RD_0: begin
                        if (sdram_rd_en) begin
                            // Flash 接口固定写 32 位，短尾包不能再取下一包的字。
                            flash_wdata_buf <= {flash_half, 16'd0};
                            flash_word_last <= sdram_rd_last;
                            state <= sdram_rd_last ? S_FLASH_WRITE : S_SDRAM_RD_1;
                        end
                    end

                    S_SDRAM_RD_1: begin
                        if (sdram_rd_en) begin
                            flash_wdata_buf[15:0] <= flash_half;
                            flash_word_last <= sdram_rd_last;
                            state <= S_FLASH_WRITE;
                        end
                    end

                    // ── 阶段 4：调用 flash_top 写入 4 字节 ──
                    S_FLASH_WRITE: begin
                        if (flash_wr_rdy) begin
                            flash_wr_trig <= 1'b1;
                            flash_op_type <= 2'b10;  // 写入 4 字节
                            flash_wr_addr <= cur_flash_addr;
                            flash_wr_data <= flash_wdata_buf;
                            state         <= S_FLASH_WRITE_W;
                        end
                    end

                    S_FLASH_WRITE_W: begin
                        if (flash_wr_done) begin
                            cur_flash_addr <= cur_flash_addr + 24'd4;
                            if (flash_word_last) begin
                                status_success <= 1'b1;
                                state <= S_FLASH_READ_TRIG;
                            end else begin
                                state <= S_SDRAM_RD_0;
                            end
                        end
                    end

                    // ── 阶段 5：从 Flash 回读数据 ──
                    S_FLASH_READ_TRIG: begin
                        if (flash_rd_rdy) begin
                            flash_rd_trig <= 1'b1;
                            flash_rd_addr <= last_flash_addr;
                            state         <= S_FLASH_READ_W;
                        end
                    end

                    S_FLASH_READ_W: begin
                        if (flash_rd_vld) begin
                            flash_rdata_buf <= flash_rd_data;
                            state           <= S_TX_BYTE_0;
                        end
                    end

                    // ── 阶段 6：通过串口发送回上位机 (高字节到低字节) ──
                    S_TX_BYTE_0: begin
                        if (!tx_full) begin
                            tx_data  <= flash_rdata_buf[31:24];
                            tx_wrreq <= 1'b1;
                            state    <= S_TX_BYTE_1;
                        end
                    end

                    S_TX_BYTE_1: begin
                        if (!tx_full) begin
                            tx_data  <= flash_rdata_buf[23:16];
                            tx_wrreq <= 1'b1;
                            state    <= S_TX_BYTE_2;
                        end
                    end

                    S_TX_BYTE_2: begin
                        if (!tx_full) begin
                            tx_data  <= flash_rdata_buf[15:8];
                            tx_wrreq <= 1'b1;
                            state    <= S_TX_BYTE_3;
                        end
                    end

                    S_TX_BYTE_3: begin
                        if (!tx_full) begin
                            tx_data  <= flash_rdata_buf[7:0];
                            tx_wrreq <= 1'b1;
                            state    <= S_IDLE;
                        end
                    end

                    // ── 阶段 7：超时自愈诊断包发送 (EE <timeout_state> <flags> FF) ──
                    S_TIMEOUT_0: begin
                        if (!tx_full) begin
                            tx_data  <= 8'hEE;
                            tx_wrreq <= 1'b1;
                            state    <= S_TIMEOUT_1;
                        end
                    end

                    S_TIMEOUT_1: begin
                        if (!tx_full) begin
                            tx_data  <= {3'b0, timeout_state};
                            tx_wrreq <= 1'b1;
                            state    <= S_TIMEOUT_2;
                        end
                    end

                    S_TIMEOUT_2: begin
                        if (!tx_full) begin
                            tx_data  <= {sdram_rd_empty, flash_wr_rdy, flash_rd_rdy, 1'b0, sdram_wr_full, 3'b0};
                            tx_wrreq <= 1'b1;
                            state    <= S_TIMEOUT_3;
                        end
                    end

                    S_TIMEOUT_3: begin
                        if (!tx_full) begin
                            tx_data  <= 8'hFF;
                            tx_wrreq <= 1'b1;
                            state    <= S_IDLE;
                        end
                    end

                    default: state <= S_IDLE;
                endcase
            end
        end
    end

endmodule
