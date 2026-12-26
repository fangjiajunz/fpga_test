`timescale 1ns / 1ps

// 顺序命令流。物理 BL=1，cmd_len 是用户的实际字数，与模式寄存器无关。
// FIFO 均为首字直通。发令、PHY 采样和用户消费是三个独立的事件。
module sdram_rw_ctrl #(
    parameter integer TCL_CLK = 3,
    parameter integer TWR_CLK = 2
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        init_done,

    input  wire        cmd_valid,
    output wire        cmd_ready,
    input  wire        cmd_wr,
    input  wire [23:0] cmd_addr,
    input  wire [ 9:0] cmd_len,
    input  wire        wr_valid,
    output wire        wr_ready,
    input  wire [15:0] wr_data,
    input  wire [ 1:0] wr_strb,
    output wire        rd_valid,
    input  wire        rd_ready,
    output wire [15:0] rd_data,
    output wire        rd_last,
    output wire        wr_done,
    output wire        rw_busy,
    output wire        rw_done,

    output reg  [23:0] req_addr,
    output wire        want_read,
    output wire        want_write,
    output wire        rd_inflight,
    input  wire        issue_read,
    input  wire        issue_write,
    output wire [ 1:0] phy_wr_strb,
    output wire [15:0] phy_wr_data,
    input  wire [15:0] phy_rd_data
);
    // 四项队列加一个执行寄存器。末字发令的同一边沿预取下一项，
    // 同方向、同行且已有后续请求时，命令边界没有额外的 IDLE 拍。
    wire cmd_empty, cmd_full, next_wr;
    wire [23:0] next_addr;
    wire [9:0] next_len;
    reg cur_wr;
    reg [9:0] remain;
    wire active = remain != 0;
    wire issued = issue_read || issue_write;
    wire last_word = remain == 1;
    wire load_cmd = !cmd_empty && (!active || (issued && last_word));
    wire cmd_fire = cmd_valid && cmd_ready;
    assign cmd_ready = init_done && !cmd_full;

    sync_fifo #(.DATA_WIDTH(35), .ADDR_WIDTH(2)) u_cmd_fifo (
        .clk(clk), .rst_n(rst_n), .wr_en(cmd_fire), .full(cmd_full),
        .din({cmd_wr, cmd_addr, cmd_len}), .rd_en(load_cmd),
        .empty(cmd_empty), .dout({next_wr, next_addr, next_len})
    );

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            req_addr <= 0;
            remain   <= 0;
            cur_wr   <= 0;
        end else if (load_cmd) begin
            req_addr <= next_addr;
            remain   <= next_len;
            cur_wr   <= next_wr;
        end else if (issued) begin
            // 线性字地址自然进位，下一拍按新 Bank/Row 重新判断命中。
            req_addr <= req_addr + 1'b1;
            remain   <= remain - 1'b1;
        end
    end

    // 仅接受已入队写请求所需的数据。最大欠数为 (4+1)*1023。
    reg [12:0] wr_due;
    wire wr_empty, wr_full;
    wire wr_fire = wr_valid && wr_ready;
    wire [12:0] added = (cmd_fire && cmd_wr) ? {3'b000, cmd_len} : 13'd0;
    assign wr_ready = (wr_due != 0) && !wr_full;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) wr_due <= 0;
        else wr_due <= wr_due + added - wr_fire;
    end

    sync_fifo #(.DATA_WIDTH(18), .ADDR_WIDTH(4)) u_wr_fifo (
        .clk(clk), .rst_n(rst_n), .wr_en(wr_fire), .full(wr_full),
        .din({wr_strb, wr_data}), .rd_en(issue_write),
        .empty(wr_empty), .dout({phy_wr_strb, phy_wr_data})
    );

    // 标记每个实际发出的读命令，空拍也移位。保持现有 -75° 外送时钟：
    // T0 寄存 READ，CL3 时 T4 由 PHY 锁存 DQ，T5 把寄存数据送入 FIFO。
    localparam integer RD_CAPTURE = TCL_CLK + 1;
    reg [RD_CAPTURE:0] rd_pipe, last_pipe;
    reg [TWR_CLK:0] wr_tail;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_pipe   <= 0;
            last_pipe <= 0;
            wr_tail   <= 0;
        end else begin
            rd_pipe   <= {rd_pipe[RD_CAPTURE-1:0], issue_read};
            last_pipe <= {last_pipe[RD_CAPTURE-1:0], issue_read && last_word};
            wr_tail   <= {wr_tail[TWR_CLK-1:0], issue_write && last_word};
        end
    end
    assign rd_inflight = |rd_pipe;
    assign wr_done = wr_tail[TWR_CLK];

    // 每发一条 READ 就为返回字预留一格，直到用户握手才释放。
    // reserved = FIFO 内未取字数 + 物理流水线在途字数，避免反压时溢出。
    localparam integer RD_FIFO_AW = 4;
    reg [RD_FIFO_AW:0] reserved;
    wire rd_empty, rd_full;
    wire rd_fire = rd_valid && rd_ready;
    assign rd_valid = !rd_empty;
    assign want_read = active && !cur_wr && reserved < (1 << RD_FIFO_AW);
    // 跨方向按序完成，等待之前的读响应交付。刷新不受此条件限制。
    assign want_write = active && cur_wr && !wr_empty && reserved == 0;
    assign rw_busy = active || !cmd_empty || reserved != 0 || (|wr_tail);
    assign rw_done = wr_done || (rd_fire && rd_last);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) reserved <= 0;
        else if (issue_read && !rd_fire) reserved <= reserved + 1'b1;
        else if (!issue_read && rd_fire) reserved <= reserved - 1'b1;
    end

    sync_fifo #(.DATA_WIDTH(17), .ADDR_WIDTH(RD_FIFO_AW)) u_rd_fifo (
        .clk(clk), .rst_n(rst_n), .wr_en(rd_pipe[RD_CAPTURE]), .full(rd_full),
        .din({last_pipe[RD_CAPTURE], phy_rd_data}), .rd_en(rd_fire),
        .empty(rd_empty), .dout({rd_last, rd_data})
    );

    // synthesis translate_off
    always @(posedge clk) begin
        if (init_done && cmd_fire && (cmd_len == 0 ||
            {1'b0, cmd_addr} + {15'd0, cmd_len} > 25'h1000000))
            $fatal(1, "Invalid SDRAM range addr=%h len=%d", cmd_addr, cmd_len);
        if (init_done && rd_pipe[RD_CAPTURE] && rd_full)
            $fatal(1, "SDRAM response overflow");
        if (init_done && issued && (!active || (issue_write != cur_wr)))
            $fatal(1, "Invalid SDRAM issue");
    end
    // synthesis translate_on
endmodule
