`timescale 1ns / 1ps

// 每次读写 4 个 16 位字。地址按字计，BASE_ADDR 和 MAX_ADDR+1 必须 4 字对齐。
// 在 ref_clk 域逐字收集，包尾即使不足 4 字也会提交。读写按突发轮转。
module sdram_fifo_ctrl #(
    parameter [23:0] BASE_ADDR = 24'h000000,
    parameter [23:0] MAX_ADDR  = 24'h3fffff
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        in_empty,
    input  wire        in_last,
    input  wire        in_odd,
    output wire        in_pop,
    output reg  [1:0]  fill_idx,
    output reg  [1:0]  wr_idx,
    output wire        wr_pad,
    input  wire        out_room,
    output wire        out_push,
    output wire        out_last,
    output wire        out_odd,

    input  wire        cmd_ready,
    input  wire        rw_done,
    output reg         wr_valid,
    input  wire        wr_ready,
    input  wire        rd_valid,
    output wire        cmd_valid,
    output wire        cmd_wr,
    output wire [23:0] cmd_addr
);
    localparam [1:0] IDLE = 0, WRITE = 1, READ = 2;
    localparam [22:0] CAPACITY = {1'b0, MAX_ADDR[23:2]} - {1'b0, BASE_ADDR[23:2]} + 23'd1;
    // synthesis translate_off
    initial begin
        if (BASE_ADDR > MAX_ADDR || BASE_ADDR[1:0] != 0 || MAX_ADDR[1:0] != 3)
            $fatal(1, "Invalid SDRAM FIFO range: %h..%h", BASE_ADDR, MAX_ADDR);
    end
    // synthesis translate_on

    reg [1:0] state;
    reg [23:0] wr_addr, rd_addr;
    reg [22:0] used_bursts;
    reg prefer_read;
    reg staged, tail, odd;
    reg [1:0] rd_idx;

    wire write_done = state == WRITE && rw_done;
    wire read_done  = state == READ && rw_done;
    assign in_pop = !staged && !in_empty;
    assign wr_pad = wr_idx > fill_idx;

    // fill_idx 在整块就绪后保持为末个有效字的下标。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fill_idx <= 0;
            staged   <= 0;
            tail     <= 0;
            odd      <= 0;
        end else if (write_done) begin
            staged   <= 0;
            fill_idx <= 0;
        end else if (in_pop) begin
            if (in_last || fill_idx == 3) begin
                staged <= 1;
                tail   <= in_last;
                odd    <= in_odd;
            end else begin
                fill_idx <= fill_idx + 1'b1;
            end
        end
    end

    // 只为包尾记录地址、末字位置和奇数字节标志。长包的中间块可直接预读。
    // 队列满时暂停提交新包尾，读走旧包尾后继续，避免覆盖元数据。
    wire meta_empty, meta_full;
    wire [21:0] end_block;
    wire [1:0] end_idx;
    wire end_odd;
    wire is_tail = !meta_empty && rd_addr[23:2] == end_block;
    sync_fifo #(.DATA_WIDTH(25), .ADDR_WIDTH(4)) u_packet_ends (
        .clk(clk), .rst_n(rst_n),
        .wr_en(write_done && tail), .full(meta_full),
        .din({wr_addr[23:2], fill_idx, odd}),
        .rd_en(read_done && is_tail), .empty(meta_empty),
        .dout({end_block, end_idx, end_odd})
    );

    assign out_push = rd_valid && (!is_tail || rd_idx <= end_idx);
    assign out_last = is_tail && rd_idx == end_idx;
    assign out_odd  = out_last && end_odd;

    wire available = (state == IDLE) && cmd_ready;
    wire can_write = staged && used_bursts < CAPACITY && (!tail || !meta_full);
    wire can_read  = used_bursts != 0 && out_room;
    wire wr_issue  = available && can_write && !(prefer_read && can_read);
    wire rd_issue  = available && can_read && !wr_issue;
    assign cmd_valid = wr_issue || rd_issue;
    assign cmd_wr    = wr_issue;
    assign cmd_addr  = wr_issue ? wr_addr : rd_addr;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state       <= IDLE;
            wr_addr     <= BASE_ADDR;
            rd_addr     <= BASE_ADDR;
            used_bursts <= 0;
            prefer_read <= 0;
            wr_valid    <= 0;
            wr_idx      <= 0;
            rd_idx      <= 0;
        end else begin
            // 一个命令对应四次数据握手，末字入队后仍需等待物理写完成。
            if (cmd_valid && cmd_ready && cmd_wr)
                wr_valid <= 1'b1;
            if (wr_valid && wr_ready) begin
                wr_idx <= wr_idx + 1'b1;
                if (wr_idx == 3) wr_valid <= 1'b0;
            end
            if (rd_valid) rd_idx <= rd_idx + 1'b1;
            if (cmd_valid && cmd_ready) state <= cmd_wr ? WRITE : READ;
            if (write_done) begin
                state       <= IDLE;
                prefer_read <= 1;
                used_bursts <= used_bursts + 1'b1;
                wr_addr     <= wr_addr[23:2] == MAX_ADDR[23:2] ? BASE_ADDR : wr_addr + 24'd4;
            end else if (read_done) begin
                state       <= IDLE;
                prefer_read <= 0;
                used_bursts <= used_bursts - 1'b1;
                rd_addr     <= rd_addr[23:2] == MAX_ADDR[23:2] ? BASE_ADDR : rd_addr + 24'd4;
            end
        end
    end
endmodule
