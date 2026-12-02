`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : sdram_flash_bridge
// 模块功能 : 串口 - SDRAM - Flash 业务调度与转存中枢
//   1. 本地预提交缓冲 (Local Pre-commit Buffer): 
//      串口接收流先在本地拼字暂存，若校验错误或中止则直接丢弃，彻底杜绝脏数据污染 SDRAM
//   2. 校验成功 (flash_check_ok) 后，以 50MHz 时钟极速将真实数据与突发对齐补齐字打入 SDRAM
//   3. 自动触发 Flash 扇区擦除并从 SDRAM 读通道读出数据，拼成 32-bit 写入 Flash
//   4. 写入完成后清空 SDRAM 读 FIFO 剩余补齐字，并从 Flash 回读数据通过串口 TX 自动发送回上位机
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
    // 2. SDRAM 用户读写通道 (直连 sdram_fifo_ctrl)
    // =========================================================================
    // 写通道 (用户时钟域 50MHz)
    output reg         sdram_wr_en,
    output reg  [15:0] sdram_wr_data,
    input  wire        sdram_wr_full,
    input  wire [ 8:0] sdram_wr_usedw,

    // 读通道 (用户时钟域 50MHz)
    output reg         sdram_rd_en,
    input  wire [15:0] sdram_rd_data,
    input  wire        sdram_rd_empty,
    input  wire [ 8:0] sdram_rd_usedw,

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
    reg [7:0] actual_words;
    reg [7:0] target_burst_words;
    reg [7:0] feed_idx;

    // 组合逻辑计算实际有效字数与对齐 BURST_LEN(4) 后的突发总字数
    wire [7:0] comb_actual_words = wr_byte_sel ? (local_wr_words + 8'd1) : local_wr_words;
    wire [7:0] comb_target_burst = (comb_actual_words == 8'd0) ? 8'd0 :
                                   ((comb_actual_words[1:0] == 2'b00) ? comb_actual_words :
                                    {comb_actual_words[7:2] + 1'b1, 2'b00});

    // =========================================================================
    // 2. 状态机编码定义
    // =========================================================================
    localparam [4:0] S_IDLE            = 5'd0;
    localparam [4:0] S_SDRAM_FEED      = 5'd1;
    localparam [4:0] S_FLASH_ERASE     = 5'd2;
    localparam [4:0] S_FLASH_ERASE_W   = 5'd3;
    localparam [4:0] S_SDRAM_RD_0      = 5'd4;
    localparam [4:0] S_SDRAM_RD_W0     = 5'd5;
    localparam [4:0] S_SDRAM_RD_1      = 5'd6;
    localparam [4:0] S_SDRAM_RD_W1     = 5'd7;
    localparam [4:0] S_FLASH_WRITE     = 5'd8;
    localparam [4:0] S_FLASH_WRITE_W   = 5'd9;
    localparam [4:0] S_DRAIN_FIFO      = 5'd10;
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
    reg [16:0] remain_bytes;
    reg [31:0] flash_wdata_buf;
    reg [31:0] flash_rdata_buf;
    reg [ 3:0] drain_cnt;
    reg [23:0] watchdog_cnt;
    localparam [23:0] WATCHDOG_MAX = 24'd5_000_000; // 100ms @ 50MHz

    // =========================================================================
    // 3. 串口流接收与本地缓冲区写入管理
    // =========================================================================
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            local_wr_words     <= 8'd0;
            wr_byte_sel        <= 1'b0;
            wr_byte_buf        <= 8'd0;
            actual_words       <= 8'd0;
            target_burst_words <= 8'd0;
        end else begin
            if (flash_start || packet_error) begin
                local_wr_words <= 8'd0;
                wr_byte_sel    <= 1'b0;
                actual_words   <= 8'd0;
            end else if (flash_wr_en) begin
                if (!wr_byte_sel) begin
                    wr_byte_buf <= flash_data;
                    wr_byte_sel <= 1'b1;
                end else begin
                    local_buf[local_wr_words] <= {wr_byte_buf, flash_data};
                    local_wr_words            <= local_wr_words + 1'b1;
                    wr_byte_sel               <= 1'b0;
                end
            end else if (flash_check_ok && (state == S_IDLE)) begin
                if (wr_byte_sel) begin
                    // 奇数个字节时，补齐 0x00 存入最后一个字
                    local_buf[local_wr_words] <= {wr_byte_buf, 8'h00};
                    wr_byte_sel               <= 1'b0;
                end
                actual_words       <= comb_actual_words;
                target_burst_words <= comb_target_burst;
            end
        end
    end

    // =========================================================================
    // 4. 业务调度主状态机
    // =========================================================================
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state           <= S_IDLE;
            timeout_state   <= S_IDLE;
            feed_idx        <= 8'd0;
            sdram_wr_en     <= 1'b0;
            sdram_wr_data   <= 16'd0;
            flash_wr_trig   <= 1'b0;
            flash_op_type   <= 2'b00;
            flash_wr_addr   <= 24'd0;
            flash_wr_data   <= 32'd0;
            flash_rd_trig   <= 1'b0;
            flash_rd_addr   <= 24'd0;
            sdram_rd_en     <= 1'b0;
            tx_data         <= 8'd0;
            tx_wrreq        <= 1'b0;
            cur_flash_addr  <= 24'd0;
            last_flash_addr <= 24'd0;
            remain_bytes    <= 17'd0;
            flash_wdata_buf <= 32'd0;
            flash_rdata_buf <= 32'd0;
            drain_cnt       <= 4'd0;
            watchdog_cnt    <= 24'd0;
            status_success  <= 1'b0;
            status_error    <= 1'b0;
            status_busy     <= 1'b0;
        end else begin
            // 默认单周期脉冲撤销
            flash_wr_trig <= 1'b0;
            flash_rd_trig <= 1'b0;
            sdram_wr_en   <= 1'b0;
            sdram_rd_en   <= 1'b0;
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
                timeout_state <= state;
                state         <= S_TIMEOUT_0;
                watchdog_cnt  <= 24'd0;
                status_error  <= 1'b1;
                status_busy   <= 1'b0;
                drain_cnt     <= 4'd0;
                feed_idx      <= 8'd0;
            end else begin
                case (state)
                    S_IDLE: begin
                        status_busy <= 1'b0;
                        feed_idx    <= 8'd0;
                        // 校验成功触发：进入 SDRAM 极速原子灌入状态
                        if (flash_check_ok && (flash_data_len > 17'd0)) begin
                            status_busy     <= 1'b1;
                            status_error    <= 1'b0;
                            cur_flash_addr  <= flash_addr;
                            last_flash_addr <= flash_addr;
                            remain_bytes    <= flash_data_len;
                            feed_idx        <= 8'd0;
                            state           <= S_SDRAM_FEED;
                        end
                        // 按键触发：从 Flash 读取并回发上位机
                        else if (btn_read_trig) begin
                            status_busy <= 1'b1;
                            state       <= S_FLASH_READ_TRIG;
                        end
                    end

                    // ── 阶段 1：将本地缓冲区中合规数据及突发填充零字推入 SDRAM 写 FIFO ──
                    S_SDRAM_FEED: begin
                        sdram_wr_en   <= 1'b1;
                        sdram_wr_data <= (feed_idx < actual_words) ? local_buf[feed_idx] : 16'h0000;
                        feed_idx      <= feed_idx + 1'b1;
                        if (feed_idx == target_burst_words - 1'b1) begin
                            feed_idx <= 8'd0;
                            state    <= S_FLASH_ERASE;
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
                        if (!sdram_rd_empty) begin
                            flash_wdata_buf[31:16] <= sdram_rd_data;
                            sdram_rd_en            <= 1'b1;
                            state                  <= S_SDRAM_RD_W0;
                        end
                    end

                    S_SDRAM_RD_W0: begin
                        state <= S_SDRAM_RD_1;
                    end

                    S_SDRAM_RD_1: begin
                        if (!sdram_rd_empty) begin
                            flash_wdata_buf[15:0] <= sdram_rd_data;
                            sdram_rd_en           <= 1'b1;
                            state                 <= S_SDRAM_RD_W1;
                        end else if (remain_bytes <= 17'd2) begin
                            // 若剩余不足 2 字节，低 16 位补 0
                            flash_wdata_buf[15:0] <= 16'h0000;
                            state                 <= S_FLASH_WRITE;
                        end
                    end

                    S_SDRAM_RD_W1: begin
                        state <= S_FLASH_WRITE;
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
                            if (remain_bytes > 17'd4) begin
                                remain_bytes <= remain_bytes - 17'd4;
                                state        <= S_SDRAM_RD_0;
                            end else begin
                                status_success <= 1'b1;
                                state          <= S_DRAIN_FIFO;
                            end
                        end
                    end

                    // ── 阶段 5：清空 SDRAM 读 FIFO 中多余的突发填充字 (限流防卡死) ──
                    S_DRAIN_FIFO: begin
                        if (!sdram_rd_empty && (drain_cnt < 4'd8)) begin
                            sdram_rd_en <= 1'b1;
                            drain_cnt   <= drain_cnt + 1'b1;
                        end else begin
                            drain_cnt <= 4'd0;
                            state     <= S_FLASH_READ_TRIG;
                        end
                    end

                    // ── 阶段 6：从 Flash 回读数据 ──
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

                    // ── 阶段 7：通过串口发送回上位机 (高字节到低字节) ──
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

                    // ── 阶段 8：超时自愈诊断包发送 (EE <timeout_state> <flags> FF) ──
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
