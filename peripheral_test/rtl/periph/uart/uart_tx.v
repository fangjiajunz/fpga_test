`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : uart_tx
// 模块功能 : 可配置串口发送控制器 (迁移自 zynq_test 并针对 Quartus/Verilog-2001 优化)
//   1. 原生 AXI-Stream Slave 输入接口 (支持 BYTE_WIDTH 多字节及 i_tkeep / i_tlast)
//   2. 可选内置纯 Verilog FIFO (FIFO_EA > 0 时复用 common/sync_fifo)
//   3. 支持 1/10 位精度的小数波特率周期补偿，消除累计波特率漂移
//   4. 支持 PARITY ("NONE" / "ODD" / "EVEN")、STOP_BITS 与帧尾自动追加字节
//   5. 消除 32 位冗余计数器与阻塞式 initial 约束，统一低电平异步复位
// ==============================================================================

module uart_tx #(
    parameter integer CLK_FREQ                  = 50_000_000, // 系统时钟频率 (Hz)
    parameter integer UART_BPS                  = 115200,     // 串口波特率 (bps)
    parameter         PARITY                    = "NONE",     // "NONE", "ODD", "EVEN"
    parameter integer STOP_BITS                 = 1,          // 停止位位数 (>= 1)
    parameter integer BYTE_WIDTH                = 1,          // AXI-Stream 数据字节宽度 (>= 1)
    parameter integer FIFO_EA                   = 0,          // 0: 直通无 FIFO; >=1: 深度 2^max(2,FIFO_EA)
    parameter         EXTRA_BYTE_AFTER_TRANSFER = "",         // 每笔传输后追加字节 ("" 表示禁用)
    parameter         EXTRA_BYTE_AFTER_PACKET   = ""          // 每包末尾追加字节 ("" 表示禁用)
) (
    input  wire                    clk,
    input  wire                    rst_n,

    // AXI-Stream Slave 输入接口
    output wire                    i_tready,
    input  wire                    i_tvalid,
    input  wire [8*BYTE_WIDTH-1:0] i_tdata,
    input  wire [  BYTE_WIDTH-1:0] i_tkeep,
    input  wire                    i_tlast,

    // UART 物理发送引脚
    output reg                     o_uart_tx
);

    // -------------------------------------------------------------------------
    // 1. 可选内置发送 FIFO (FIFO_EA > 0 时复用 common/sync_fifo)
    // -------------------------------------------------------------------------
    wire                    f_tready;
    wire                    f_tvalid;
    wire [8*BYTE_WIDTH-1:0] f_tdata;
    wire [  BYTE_WIDTH-1:0] f_tkeep;
    wire                    f_tlast;

    generate
        if (FIFO_EA <= 0) begin : gen_no_fifo
            assign i_tready = f_tready;
            assign f_tvalid = i_tvalid;
            assign f_tdata  = i_tdata;
            assign f_tkeep  = i_tkeep;
            assign f_tlast  = i_tlast;
        end else begin : gen_tx_fifo
            localparam integer EA = (FIFO_EA <= 2) ? 2 : FIFO_EA;
            localparam integer DW = 1 + BYTE_WIDTH + 8 * BYTE_WIDTH;

            wire          fifo_full;
            wire          fifo_empty;
            wire [DW-1:0] fifo_dout;

            assign i_tready = !fifo_full;
            assign f_tvalid = !fifo_empty;
            assign {f_tlast, f_tkeep, f_tdata} = fifo_dout;

            sync_fifo #(
                .DATA_WIDTH(DW),
                .ADDR_WIDTH(EA)
            ) u_tx_sync_fifo (
                .clk  (clk),
                .rst_n(rst_n),
                .wr_en(i_tvalid && i_tready),
                .din  ({i_tlast, i_tkeep, i_tdata}),
                .full (fifo_full),
                .rd_en(f_tvalid && f_tready),
                .dout (fifo_dout),
                .empty(fifo_empty)
            );
        end
    endgenerate

    // -------------------------------------------------------------------------
    // 2. 防溢出的 1/10 位小数波特率周期计算与自适应位宽推导
    // -------------------------------------------------------------------------
    localparam integer BAUD_Q          = CLK_FREQ / UART_BPS;
    localparam integer BAUD_R          = CLK_FREQ % UART_BPS;
    localparam integer BAUD_X10        = BAUD_Q * 10 + ((BAUD_R * 20 + UART_BPS) / (UART_BPS * 2));
    localparam integer BAUD_CYCLES     = (BAUD_X10 / 10 < 1) ? 1 : (BAUD_X10 / 10);
    localparam integer BAUD_CYCLES_FRAC = BAUD_X10 % 10;
    localparam integer STOP_BIT_CYCLES = (BAUD_CYCLES_FRAC == 0) ? BAUD_CYCLES : (BAUD_CYCLES + 1);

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

    // -------------------------------------------------------------------------
    // 3. 帧格式参数与奇偶校验函数
    // -------------------------------------------------------------------------
    localparam [BYTE_WIDTH-1:0] ZERO_KEEP  = {BYTE_WIDTH{1'b0}};
    localparam integer          PARITY_BITS = (PARITY == "ODD" || PARITY == "EVEN") ? 1 : 0;
    localparam integer          SAFE_STOP   = (STOP_BITS < 1) ? 1 : STOP_BITS;
    localparam integer          TOTAL_BITS  = PARITY_BITS + SAFE_STOP + 9;

    localparam integer CYCLE_W      = (STOP_BIT_CYCLES < 2) ? 2 : $clog2(STOP_BIT_CYCLES + 2);
    localparam integer TXCNT_W      = $clog2(TOTAL_BITS + 1);
    localparam integer LAST_BIT_IDX = TOTAL_BITS - 1;

    localparam [CYCLE_W-1:0] CYCLE_ONE     = 1;
    localparam [CYCLE_W-1:0] BAUD_CYCLES_U = BAUD_CYCLES[CYCLE_W-1:0];
    localparam [CYCLE_W-1:0] STOP_CYCLES_U = STOP_BIT_CYCLES[CYCLE_W-1:0];
    localparam [TXCNT_W-1:0] TXCNT_ONE     = 1;
    localparam [TXCNT_W-1:0] LAST_TXCNT    = LAST_BIT_IDX[TXCNT_W-1:0];

    localparam       BYTE_T_EN = (EXTRA_BYTE_AFTER_TRANSFER == "") ? 1'b0 : 1'b1;
    localparam       BYTE_P_EN = (EXTRA_BYTE_AFTER_PACKET   == "") ? 1'b0 : 1'b1;
    localparam [7:0] BYTE_T    = (EXTRA_BYTE_AFTER_TRANSFER == "") ? 8'h00 : EXTRA_BYTE_AFTER_TRANSFER;
    localparam [7:0] BYTE_P    = (EXTRA_BYTE_AFTER_PACKET   == "") ? 8'h00 : EXTRA_BYTE_AFTER_PACKET;

    function [0:0] get_parity;
        input [7:0] byte_val;
        begin
            get_parity = (PARITY == "ODD")  ? (~(^byte_val)) :
                         (PARITY == "EVEN") ?   (^byte_val)  :
                                                1'b1;
        end
    endfunction

    // -------------------------------------------------------------------------
    // 4. 发送状态机 (仅 S_IDLE 时 state[0] == 1，实现纯寄存 i_tready 输出)
    // -------------------------------------------------------------------------
    localparam [1:0] S_IDLE    = 2'b01,
                     S_PREPARE = 2'b00,
                     S_TX      = 2'b10;

    reg [             1:0] state;
    reg [8*BYTE_WIDTH-1:0] data;
    reg [  BYTE_WIDTH-1:0] keep;
    reg                    byte_t_en;
    reg                    byte_p_en;
    reg [             9:0] txbits;
    reg [   TXCNT_W-1:0]   txcnt;
    reg [   CYCLE_W-1:0]   cycle;

    wire [        3:0] bit_idx        = (txcnt <= 9) ? txcnt[3:0] : 4'd0;
    wire [CYCLE_W-1:0] cur_bit_cycles = (txcnt <= 9)
                                      ? (BAUD_CYCLES_U + {{(CYCLE_W-1){1'b0}}, ADDITION_CYCLES[bit_idx]})
                                      : STOP_CYCLES_U;

    assign f_tready = state[0];

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state     <= S_IDLE;
            data      <= {(8*BYTE_WIDTH){1'b0}};
            keep      <= ZERO_KEEP;
            byte_t_en <= 1'b0;
            byte_p_en <= 1'b0;
            txbits    <= 10'b0;
            txcnt     <= {TXCNT_W{1'b0}};
            cycle     <= CYCLE_ONE;
        end else begin
            case (state)
                S_IDLE: begin
                    state     <= f_tvalid ? S_PREPARE : S_IDLE;
                    data      <= f_tdata;
                    keep      <= f_tkeep;
                    byte_t_en <= BYTE_T_EN;
                    byte_p_en <= BYTE_P_EN & f_tlast;
                    txbits    <= 10'b0;
                    txcnt     <= {TXCNT_W{1'b0}};
                    cycle     <= CYCLE_ONE;
                end

                S_PREPARE: begin
                    data <= (data >> 8);
                    keep <= (keep >> 1);
                    if (keep[0] == 1'b1) begin
                        txbits <= {get_parity(data[7:0]), data[7:0], 1'b0};
                        state  <= S_TX;
                    end else if (keep != ZERO_KEEP) begin
                        state  <= S_PREPARE;
                    end else if (byte_t_en) begin
                        byte_t_en <= 1'b0;
                        txbits    <= {get_parity(BYTE_T), BYTE_T, 1'b0};
                        state     <= S_TX;
                    end else if (byte_p_en) begin
                        byte_p_en <= 1'b0;
                        txbits    <= {get_parity(BYTE_P), BYTE_P, 1'b0};
                        state     <= S_TX;
                    end else begin
                        state  <= S_IDLE;
                    end
                    txcnt <= {TXCNT_W{1'b0}};
                    cycle <= CYCLE_ONE;
                end

                default: begin  // S_TX
                    if (keep[0] == 1'b0) begin
                        data <= (data >> 8);
                        keep <= (keep >> 1);
                    end
                    if (cycle < cur_bit_cycles) begin
                        cycle <= cycle + CYCLE_ONE;
                    end else begin
                        cycle  <= CYCLE_ONE;
                        txbits <= {1'b1, txbits[9:1]};
                        if (txcnt < LAST_TXCNT) begin
                            txcnt <= txcnt + TXCNT_ONE;
                        end else begin
                            txcnt <= {TXCNT_W{1'b0}};
                            state <= S_PREPARE;
                        end
                    end
                end
            endcase
        end
    end

    // -------------------------------------------------------------------------
    // 5. UART 发送引脚寄存输出 (空闲态保持高电平)
    // -------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            o_uart_tx <= 1'b1;
        end else begin
            o_uart_tx <= (state == S_TX) ? txbits[0] : 1'b1;
        end
    end

endmodule
