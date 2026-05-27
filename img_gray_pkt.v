//=============================================================================
// img_gray_pkt.v - OV5640 RGB565 to grayscale RGB565 UDP packet source
//
// The PC software from the OV5640 UDP example expects RGB565 video bytes.
// This module keeps that packet format and replaces each RGB565 pixel with a
// grayscale RGB565 pixel.
//
// Packet format matches the reference design:
//   first packet of each frame : 8-byte frame header + one image line
//   remaining packets         : one image line
//=============================================================================

module img_gray_pkt(
    input               rst_n,

    // Camera interface (cam_pclk domain)
    input               cam_pclk,
    input               img_vsync,
    input               img_data_en,
    input      [7:0]    img_data,
    input               transfer_flag,

    // UDP TX interface (eth_tx_clk domain)
    input               eth_tx_clk,
    input               udp_tx_req,
    input               udp_tx_done,
    output reg          udp_tx_start_en,
    output     [7:0]    udp_tx_data,
    output reg [15:0]   udp_tx_byte_num
);

parameter CMOS_H_PIXEL   = 16'd640;
parameter CMOS_V_PIXEL   = 16'd480;
parameter IMG_FRAME_HEAD = 32'hf0_5a_a5_0f;

localparam LINE_BYTES      = CMOS_H_PIXEL << 1;   // RGB565: 2 bytes per pixel
localparam FIRST_PKT_BYTES = LINE_BYTES + 16'd8;

//=========================================================================
// Synchronize transfer_flag into local clock domains
//=========================================================================
(* ASYNC_REG = "TRUE" *) reg transfer_cam_d0, transfer_cam_d1;
(* ASYNC_REG = "TRUE" *) reg transfer_tx_d0, transfer_tx_d1;

always @(posedge cam_pclk or negedge rst_n) begin
    if (!rst_n) begin
        transfer_cam_d0 <= 1'b0;
        transfer_cam_d1 <= 1'b0;
    end else begin
        transfer_cam_d0 <= transfer_flag;
        transfer_cam_d1 <= transfer_cam_d0;
    end
end

always @(posedge eth_tx_clk or negedge rst_n) begin
    if (!rst_n) begin
        transfer_tx_d0 <= 1'b0;
        transfer_tx_d1 <= 1'b0;
    end else begin
        transfer_tx_d0 <= transfer_flag;
        transfer_tx_d1 <= transfer_tx_d0;
    end
end

wire transfer_cam = transfer_cam_d1;
wire transfer_tx  = transfer_tx_d1;

//=========================================================================
// cam_pclk domain: DVP byte assembly and grayscale conversion
//=========================================================================
(* ASYNC_REG = "TRUE" *) reg         img_vsync_d0, img_vsync_d1, img_vsync_d2;
reg         byte_sel;
reg [7:0]   byte0_data;
reg [15:0]  mult_r, mult_g, mult_b;
reg [15:0]  gray_tmp;
reg         pixel_captured;
reg         gray_valid;
reg [15:0]  gray565_hold;
reg         gray_low_pending;

reg         head_flag;
reg [3:0]   head_cnt;
reg         first_packet;
reg [15:0]  packet_byte_cnt;
reg         packet_ready_toggle;
reg         first_packet_ready_toggle;

reg         wr_fifo_en;
reg [7:0]   wr_fifo_data;
wire [7:0]  fifo_udp_tx_data;
wire        fifo_full;
wire        fifo_empty;

reg       send_header_flag;
reg [15:0] tx_send_byte_cnt;

wire        pos_vsync = ~img_vsync_d2 & img_vsync_d1;
wire        neg_vsync =  img_vsync_d2 & ~img_vsync_d1;
wire        pixel_ready = img_data_en && byte_sel;
wire [7:0]  r888 = {byte0_data[7:3], byte0_data[7:5]};
wire [7:0]  g888 = {byte0_data[2:0], img_data[7:5], byte0_data[2:1]};
wire [7:0]  b888 = {img_data[4:0], img_data[4:2]};
wire        wr_fire = wr_fifo_en && !fifo_full;

always @(posedge cam_pclk or negedge rst_n) begin
    if (!rst_n) begin
        img_vsync_d0 <= 1'b0;
        img_vsync_d1 <= 1'b0;
        img_vsync_d2 <= 1'b0;
    end else begin
        img_vsync_d0 <= img_vsync;
        img_vsync_d1 <= img_vsync_d0;
        img_vsync_d2 <= img_vsync_d1;
    end
end

always @(posedge cam_pclk or negedge rst_n) begin
    if (!rst_n)
        byte_sel <= 1'b0;
    else if (pos_vsync || neg_vsync || !img_data_en)
        byte_sel <= 1'b0;
    else
        byte_sel <= ~byte_sel;
end

always @(posedge cam_pclk or negedge rst_n) begin
    if (!rst_n)
        byte0_data <= 8'd0;
    else if (img_data_en && !byte_sel)
        byte0_data <= img_data;
end

always @(posedge cam_pclk or negedge rst_n) begin
    if (!rst_n) begin
        mult_r <= 16'd0;
        mult_g <= 16'd0;
        mult_b <= 16'd0;
    end else if (pixel_ready) begin
        mult_r <= 8'd66  * r888;
        mult_g <= 8'd129 * g888;
        mult_b <= 8'd25  * b888;
    end
end

always @(posedge cam_pclk or negedge rst_n) begin
    if (!rst_n)
        gray_tmp <= 16'd0;
    else
        gray_tmp <= {8'd16, 8'b0} + mult_r + mult_g + mult_b;
end

always @(posedge cam_pclk or negedge rst_n) begin
    if (!rst_n) begin
        pixel_captured <= 1'b0;
        gray_valid     <= 1'b0;
    end else begin
        pixel_captured <= pixel_ready;
        gray_valid     <= pixel_captured;
    end
end

always @(posedge cam_pclk or negedge rst_n) begin
    if (!rst_n) begin
        head_flag <= 1'b0;
        head_cnt  <= 4'd0;
    end else if (!transfer_cam || pos_vsync) begin
        head_flag <= 1'b0;
        head_cnt  <= 4'd0;
    end else if (neg_vsync) begin
        head_flag <= 1'b1;
        head_cnt  <= 4'd0;
    end else if (head_flag) begin
        if (head_cnt == 4'd7)
            head_flag <= 1'b0;
        head_cnt <= head_cnt + 4'd1;
    end
end

always @(posedge cam_pclk or negedge rst_n) begin
    if (!rst_n) begin
        wr_fifo_en       <= 1'b0;
        wr_fifo_data     <= 8'd0;
        gray565_hold     <= 16'd0;
        gray_low_pending <= 1'b0;
    end else if (!transfer_cam) begin
        wr_fifo_en       <= 1'b0;
        wr_fifo_data     <= 8'd0;
        gray_low_pending <= 1'b0;
    end else if (gray_low_pending) begin
        wr_fifo_en       <= 1'b1;
        wr_fifo_data     <= gray565_hold[7:0];
        gray_low_pending <= 1'b0;
    end else if (gray_valid) begin
        gray565_hold     <= {gray_tmp[15:11], gray_tmp[15:10], gray_tmp[15:11]};
        wr_fifo_en       <= 1'b1;
        wr_fifo_data     <= {gray_tmp[15:11], gray_tmp[15:13]};
        gray_low_pending <= 1'b1;
    end else begin
        wr_fifo_en   <= 1'b0;
        wr_fifo_data <= 8'd0;
    end
end

always @(posedge cam_pclk or negedge rst_n) begin
    if (!rst_n) begin
        first_packet        <= 1'b1;
        packet_byte_cnt     <= 16'd0;
        packet_ready_toggle <= 1'b0;
        first_packet_ready_toggle <= 1'b0;
    end else if (!transfer_cam || pos_vsync) begin
        first_packet    <= 1'b1;
        packet_byte_cnt <= 16'd0;
    end else if (wr_fire) begin
        if (packet_byte_cnt == LINE_BYTES - 16'd1) begin
            packet_ready_toggle <= ~packet_ready_toggle;
            if (first_packet)
                first_packet_ready_toggle <= ~first_packet_ready_toggle;
            packet_byte_cnt     <= 16'd0;
            first_packet        <= 1'b0;
        end else begin
            packet_byte_cnt <= packet_byte_cnt + 16'd1;
        end
    end
end

async_fifo_2048x8b u_fifo (
    .rst            (pos_vsync | ~transfer_cam),
    .wr_clk         (cam_pclk),
    .rd_clk         (eth_tx_clk),
    .din            (wr_fifo_data),
    .wr_en          (wr_fire),
    .rd_en          (udp_tx_req && (!send_header_flag || tx_send_byte_cnt >= 16'd8)),
    .dout           (fifo_udp_tx_data),
    .full           (fifo_full),
    .empty          (fifo_empty),
    .wr_rst_busy    (),
    .rd_rst_busy    ()
);

//=========================================================================
// eth_tx_clk domain: send one UDP packet for each complete FIFO packet
//=========================================================================
(* ASYNC_REG = "TRUE" *) reg packet_ready_txc_d0, packet_ready_txc_d1, packet_ready_txc_d2;
(* ASYNC_REG = "TRUE" *) reg first_packet_ready_txc_d0, first_packet_ready_txc_d1, first_packet_ready_txc_d2;
reg [3:0] pending_pkt_cnt;
reg       tx_busy_flag;
reg       first_packet_tx;
reg [15:0] tx_line_cnt;

wire packet_ready_txc = packet_ready_txc_d2 ^ packet_ready_txc_d1;
wire first_packet_ready_txc = first_packet_ready_txc_d2 ^ first_packet_ready_txc_d1;
wire start_packet = !tx_busy_flag && pending_pkt_cnt != 4'd0 && !fifo_empty && !first_packet_ready_txc;
wire header_packet = (tx_line_cnt == 16'd0);
wire header_data_phase = send_header_flag && tx_send_byte_cnt <= 16'd8;
wire [3:0] header_byte_idx = (tx_send_byte_cnt == 16'd0) ? 4'd0 : tx_send_byte_cnt[3:0] - 4'd1;

wire [7:0] frame_header_byte =
    (header_byte_idx == 4'd0) ? IMG_FRAME_HEAD[31:24] :
    (header_byte_idx == 4'd1) ? IMG_FRAME_HEAD[23:16] :
    (header_byte_idx == 4'd2) ? IMG_FRAME_HEAD[15:8]  :
    (header_byte_idx == 4'd3) ? IMG_FRAME_HEAD[7:0]   :
    (header_byte_idx == 4'd4) ? CMOS_H_PIXEL[15:8]    :
    (header_byte_idx == 4'd5) ? CMOS_H_PIXEL[7:0]     :
    (header_byte_idx == 4'd6) ? CMOS_V_PIXEL[15:8]    :
                                  CMOS_V_PIXEL[7:0];

assign udp_tx_data = header_data_phase ?
                     frame_header_byte : fifo_udp_tx_data;

always @(posedge eth_tx_clk or negedge rst_n) begin
    if (!rst_n) begin
        packet_ready_txc_d0 <= 1'b0;
        packet_ready_txc_d1 <= 1'b0;
        packet_ready_txc_d2 <= 1'b0;
        first_packet_ready_txc_d0 <= 1'b0;
        first_packet_ready_txc_d1 <= 1'b0;
        first_packet_ready_txc_d2 <= 1'b0;
    end else begin
        packet_ready_txc_d0 <= packet_ready_toggle;
        packet_ready_txc_d1 <= packet_ready_txc_d0;
        packet_ready_txc_d2 <= packet_ready_txc_d1;
        first_packet_ready_txc_d0 <= first_packet_ready_toggle;
        first_packet_ready_txc_d1 <= first_packet_ready_txc_d0;
        first_packet_ready_txc_d2 <= first_packet_ready_txc_d1;
    end
end

always @(posedge eth_tx_clk or negedge rst_n) begin
    if (!rst_n)
        udp_tx_byte_num <= 16'd0;
    else if (!transfer_tx)
        udp_tx_byte_num <= 16'd0;
    else if (start_packet)
        udp_tx_byte_num <= header_packet ? FIRST_PKT_BYTES : LINE_BYTES;
end

always @(posedge eth_tx_clk or negedge rst_n) begin
    if (!rst_n) begin
        pending_pkt_cnt <= 4'd0;
        tx_busy_flag    <= 1'b0;
        first_packet_tx <= 1'b0;
        tx_line_cnt <= 16'd0;
        send_header_flag <= 1'b0;
        tx_send_byte_cnt <= 16'd0;
        udp_tx_start_en <= 1'b0;
    end else if (!transfer_tx) begin
        pending_pkt_cnt <= 4'd0;
        tx_busy_flag    <= 1'b0;
        first_packet_tx <= 1'b1;
        tx_line_cnt <= 16'd0;
        send_header_flag <= 1'b0;
        tx_send_byte_cnt <= 16'd0;
        udp_tx_start_en <= 1'b0;
    end else begin
        udp_tx_start_en <= 1'b0;

        if (first_packet_ready_txc) begin
            pending_pkt_cnt <= 4'd1;
            tx_line_cnt <= 16'd0;
            first_packet_tx <= 1'b1;
        end else begin
            case ({packet_ready_txc && pending_pkt_cnt != 4'hf, start_packet})
                2'b10: pending_pkt_cnt <= pending_pkt_cnt + 4'd1;
                2'b01: pending_pkt_cnt <= pending_pkt_cnt - 4'd1;
                default: pending_pkt_cnt <= pending_pkt_cnt;
            endcase
        end

        if (start_packet) begin
            udp_tx_start_en <= 1'b1;
            tx_busy_flag    <= 1'b1;
            send_header_flag <= header_packet;
            tx_send_byte_cnt <= 16'd0;
            first_packet_tx <= 1'b0;
            if (tx_line_cnt == CMOS_V_PIXEL - 16'd1)
                tx_line_cnt <= 16'd0;
            else
                tx_line_cnt <= tx_line_cnt + 16'd1;
        end else if (udp_tx_done) begin
            tx_busy_flag <= 1'b0;
            send_header_flag <= 1'b0;
            tx_send_byte_cnt <= 16'd0;
        end else if (udp_tx_req && tx_busy_flag) begin
            tx_send_byte_cnt <= tx_send_byte_cnt + 16'd1;
        end
    end
end

endmodule
