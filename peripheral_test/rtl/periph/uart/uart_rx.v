`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : uart_rx
// 模块功能 : 抗干扰可配置串口接收控制器 (融合 zynq_test 与 fpga_test 优势优化)
//   1. 3 级输入同步寄存器 (ASYNC_REG) 消除亚稳态，修复原 zynq_test 单拍同步缺陷
//   2. 防溢出的 1/10 位小数波特率周期补偿，适应任意高主频与非整除波特率
//   3. 全位宽积分多数表决采样 (抗窄脉冲干扰能力强于 3 点采样) + 起始位毛刺丢弃
//   4. 停止位 3/4 位宽积分采样后立即回 IDLE，兼顾背靠背连发与帧错误显式上报
//   5. AXI-Stream Master 接口 + 可选内置纯 Verilog FIFO (FIFO_EA > 0)
// ==============================================================================

module uart_rx #(
    parameter integer CLK_FREQ = 50_000_000, // 系统时钟频率 (Hz)
    parameter integer UART_BPS = 115200,     // 串口波特率 (bps)
    parameter         PARITY   = "NONE",     // "NONE", "ODD", "EVEN"
    parameter integer FIFO_EA  = 0           // 0: 直通无 FIFO; >=1: 深度 2^max(2,FIFO_EA)
) (
    input  wire       clk,
    input  wire       rst_n,

    // UART 物理接收引脚
    input  wire       i_uart_rx,

    // AXI-Stream Master 输出接口
    input  wire       o_tready,
    output wire       o_tvalid,
    output wire [7:0] o_tdata,

    // 错误指示输出
    output wire       o_frame_error,  // 停止位未采到高电平 (数据仍随 o_tvalid 交付上层)
    output wire       o_parity_error, // 奇偶校验错误脉冲 (单拍脉冲，该错误字节被丢弃)
    output reg        o_overflow      // 下游未就绪导致 RX 数据丢失 (仅 FIFO 满/未握手时)
);

    // -------------------------------------------------------------------------
    // 1. 防溢出的 1/10 位小数波特率周期计算与自适应位宽推导
    // -------------------------------------------------------------------------
    localparam integer BAUD_Q           = CLK_FREQ / UART_BPS;
    localparam integer BAUD_R           = CLK_FREQ % UART_BPS;
    localparam integer BAUD_X10         = BAUD_Q * 10 + ((BAUD_R * 20 + UART_BPS) / (UART_BPS * 2));
    localparam integer BAUD_CYCLES      = (BAUD_X10 / 10 < 4) ? 4 : (BAUD_X10 / 10);
    localparam integer BAUD_CYCLES_FRAC = BAUD_X10 % 10;

    localparam integer STOP_SAMPLE_CYCLES = ((BAUD_CYCLES * 3) / 4 < 1) ? 1 : ((BAUD_CYCLES * 3) / 4);

    localparam [9:0] ADDITION_CYCLES = (BAUD_CYCLES_FRAC == 0) ? 10'b0000000000 :
                                       (BAUD_CYCLES_FRAC == 1) ? 10'b0000010000 :
                                       (BAUD_CYCLES_FRAC == 2) ? 10'b0010000100 :
                                       (BAUD_CYCLES_FRAC == 3) ? 10'b0010010010 :
                                       (BAUD_CYCLES_FRAC == 4) ? 10'b0101001010 :
                                       (BAUD_CYCLES_FRAC == 5) ? 10'b0101010101 :
                                       (BAUD_CYCLES_FRAC == 6) ? 10'b1010110101 :
                                       (BAUD_CYCLES_FRAC == 7) ? 10'b1101101101 :
                                       (BAUD_CYCLES_FRAC == 8) ? 10'b1101111011 :
                                                                 10'b1111101111;

    localparam integer CYCLE_W  = $clog2(BAUD_CYCLES + 3);
    localparam integer COUNTP_W = $clog2(BAUD_CYCLES + 3) + 1;

    localparam [ CYCLE_W-1:0] CYCLE_ONE     = 1;
    localparam [ CYCLE_W-1:0] CYCLE_TWO     = 2;
    localparam [ CYCLE_W-1:0] BAUD_CYCLES_U = BAUD_CYCLES[CYCLE_W-1:0];
    localparam [ CYCLE_W-1:0] STOP_CYCLES_U = STOP_SAMPLE_CYCLES[CYCLE_W-1:0];
    localparam [COUNTP_W-1:0] COUNTP_MID    = {1'b1, {(COUNTP_W-1){1'b0}}};
    localparam [COUNTP_W-1:0] COUNTP_ONE    = {{(COUNTP_W-1){1'b0}}, 1'b1};

    // -------------------------------------------------------------------------
    // 2. 3 级输入同步寄存器 & 下降沿检测 (Quartus 异步同步器识别属性)
    // -------------------------------------------------------------------------
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) reg rx_sync_d0;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) reg rx_sync_d1;
    reg                                                                                  rx_sync_d2;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_sync_d0 <= 1'b1;
            rx_sync_d1 <= 1'b1;
            rx_sync_d2 <= 1'b1;
        end else begin
            rx_sync_d0 <= i_uart_rx;
            rx_sync_d1 <= rx_sync_d0;
            rx_sync_d2 <= rx_sync_d1;
        end
    end

    wire rx_sync     = rx_sync_d1;
    wire start_nedge = rx_sync_d2 & ~rx_sync_d1;

    // -------------------------------------------------------------------------
    // 3. 接收状态机与全位宽积分多数表决
    // -------------------------------------------------------------------------
    localparam [3:0] TOTAL_BITS_MINUS1 = (PARITY == "ODD" || PARITY == "EVEN") ? 4'd9 : 4'd8;

    localparam [1:0] S_IDLE     = 2'd0,
                     S_RX       = 2'd1,
                     S_STOP_BIT = 2'd2;

    reg [         1:0] state;
    reg [         8:0] rxbits;
    reg [         3:0] rxcnt;
    reg [ CYCLE_W-1:0] cycle;
    reg [COUNTP_W-1:0] countp;

    wire [CYCLE_W-1:0] cur_bit_cycles = BAUD_CYCLES_U + {{(CYCLE_W-1){1'b0}}, ADDITION_CYCLES[rxcnt]};
    wire               rxbit          = countp[COUNTP_W-1];
    wire [COUNTP_W-1:0] countp_stop   = rx_sync ? (countp + COUNTP_ONE) : (countp - COUNTP_ONE);
    wire               stop_bit_ok    = countp_stop[COUNTP_W-1];

    wire [7:0] rbyte = (PARITY == "ODD" || PARITY == "EVEN") ? rxbits[7:0] : rxbits[8:1];

    wire parity_correct = (PARITY == "ODD")  ? (~(^rbyte) == rxbits[8]) :
                          (PARITY == "EVEN") ? ( (^rbyte) == rxbits[8]) :
                                               1'b1;

    reg       f_tvalid;
    reg [7:0] f_tdata;
    reg       f_frame_err;
    reg       f_parity_err;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state        <= S_IDLE;
            rxbits       <= 9'b0;
            rxcnt        <= 4'd0;
            cycle        <= CYCLE_ONE;
            countp       <= COUNTP_MID;
            f_tvalid     <= 1'b0;
            f_tdata      <= 8'h00;
            f_frame_err  <= 1'b0;
            f_parity_err <= 1'b0;
        end else begin
            f_tvalid     <= 1'b0;
            f_frame_err  <= 1'b0;
            f_parity_err <= 1'b0;

            case (state)
                S_IDLE: begin
                    rxcnt <= 4'd0;
                    if (start_nedge) begin
                        state  <= S_RX;
                        cycle  <= CYCLE_TWO;               // 起始位首拍已为 '0'
                        countp <= COUNTP_MID - COUNTP_ONE;
                    end else begin
                        cycle  <= CYCLE_ONE;
                        countp <= COUNTP_MID;
                    end
                end

                S_RX: begin
                    if (cycle < cur_bit_cycles) begin
                        cycle  <= cycle + CYCLE_ONE;
                        countp <= rx_sync ? (countp + COUNTP_ONE) : (countp - COUNTP_ONE);
                    end else begin
                        cycle  <= CYCLE_ONE;
                        countp <= COUNTP_MID;
                        rxbits <= {rxbit, rxbits[8:1]};

                        if ((rxcnt == 4'd0) && (rxbit == 1'b1)) begin
                            // 起始位多数表决为高电平，判定为毛刺并放弃本次接收
                            rxcnt <= 4'd0;
                            state <= S_IDLE;
                        end else if (rxcnt < TOTAL_BITS_MINUS1) begin
                            rxcnt <= rxcnt + 4'd1;
                        end else begin
                            rxcnt <= 4'd0;
                            state <= S_STOP_BIT;
                        end
                    end
                end

                default: begin  // S_STOP_BIT
                    if (cycle < STOP_CYCLES_U) begin
                        cycle  <= cycle + CYCLE_ONE;
                        countp <= countp_stop;
                    end else begin
                        cycle  <= CYCLE_ONE;
                        countp <= COUNTP_MID;
                        state  <= S_IDLE;

                        // 奇偶校验正确时输出字节；停止位为低时置位帧错误但仍保留数据供上层决策
                        f_tvalid     <= parity_correct;
                        f_tdata      <= rbyte;
                        f_frame_err  <= ~stop_bit_ok;
                        f_parity_err <= ~parity_correct;
                    end
                end
            endcase
        end
    end

    assign o_parity_error = f_parity_err;

    // -------------------------------------------------------------------------
    // 4. 可选内置接收 FIFO (FIFO_EA > 0 时复用 common/sync_fifo)
    // -------------------------------------------------------------------------
    wire f_tready;

    generate
        if (FIFO_EA <= 0) begin : gen_no_fifo
            assign f_tready      = o_tready;
            assign o_tvalid      = f_tvalid;
            assign o_tdata       = f_tdata;
            assign o_frame_error = f_frame_err;
        end else begin : gen_rx_fifo
            localparam integer EA = (FIFO_EA <= 2) ? 2 : FIFO_EA;
            localparam integer DW = 9; // {f_frame_err, f_tdata}

            wire          fifo_full;
            wire          fifo_empty;
            wire [DW-1:0] fifo_dout;

            assign f_tready = !fifo_full;
            assign o_tvalid = !fifo_empty;
            assign {o_frame_error, o_tdata} = fifo_dout;

            sync_fifo #(
                .DATA_WIDTH(DW),
                .ADDR_WIDTH(EA)
            ) u_rx_sync_fifo (
                .clk  (clk),
                .rst_n(rst_n),
                .wr_en(f_tvalid && f_tready),
                .din  ({f_frame_err, f_tdata}),
                .full (fifo_full),
                .rd_en(o_tvalid && o_tready),
                .dout (fifo_dout),
                .empty(fifo_empty)
            );
        end
    endgenerate

    // -------------------------------------------------------------------------
    // 5. 接收溢出指示
    // -------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            o_overflow <= 1'b0;
        end else begin
            o_overflow <= f_tvalid && !f_tready;
        end
    end

endmodule
