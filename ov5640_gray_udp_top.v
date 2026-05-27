//=============================================================================
// ov5640_gray_udp_top.v - OV5640 Camera Grayscale UDP Transmission Top Module
//
// Captures OV5640 RGB565 image, converts to grayscale, sends via UDP over Ethernet.
//
// Data flow:
//   OV5640 DVP → img_gray_pkt (RGB565 assemble + gray convert + pack)
//              → async FIFO → UDP TX → Ethernet → PC
//   I2C config → OV5640 register initialization
//=============================================================================

module ov5640_gray_udp_top(
    input               sys_clk,        // 50MHz system clock
    input               sys_rst_n,      // System reset, active low

    // Ethernet RGMII interface
    input               eth_rxc,
    input               eth_rx_ctl,
    input      [3:0]    eth_rxd,
    output              eth_txc,
    output              eth_tx_ctl,
    output     [3:0]    eth_txd,
    output              eth_rst_n,

    // OV5640 camera interface
    input               cam_pclk,
    input               cam_vsync,
    input               cam_href,
    input      [7:0]    cam_data,
    output              cam_rst_n,
    output              cam_pwdn,
    output              cam_scl,
    inout               cam_sda
);

// Parameters
parameter SLAVE_ADDR   = 7'h3c;
parameter BIT_CTRL     = 1'b1;
parameter CLK_FREQ     = 27'd50_000_000;
parameter I2C_FREQ     = 20'd250_000;
parameter H_CMOS_DISP  = 13'd640;
parameter V_CMOS_DISP  = 13'd480;
parameter TOTAL_H_PIXEL = 13'd1856;
parameter TOTAL_V_PIXEL = 13'd984;

// MAC/IP addresses
parameter BOARD_MAC = 48'h00_11_22_33_44_55;
parameter BOARD_IP  = {8'd192,8'd168,8'd1,8'd10};
parameter DES_MAC   = 48'hff_ff_ff_ff_ff_ff;
parameter DES_IP    = {8'd192,8'd168,8'd1,8'd102};

// Internal signals
wire            clk_50m, clk_200m, locked, rst_n;
wire            i2c_dri_clk, i2c_done, i2c_exec, i2c_rh_wl;
wire [7:0]      i2c_data_r;
wire [23:0]     i2c_data;
wire            cam_init_done;

wire            eth_tx_clk, eth_rx_clk;
wire            udp_tx_start_en;
wire [7:0]      udp_tx_data;
wire [15:0]     udp_tx_byte_num;
wire            udp_tx_done;
wire            udp_tx_req;
wire            udp_rec_pkt_done, udp_rec_en;
wire [7:0]      udp_rec_data;
wire [15:0]     udp_rec_byte_num;
wire            transfer_flag;

assign rst_n       = sys_rst_n & locked;
assign cam_rst_n   = 1'b1;
assign cam_pwdn    = 1'b0;

// MMCM: clk_50m + clk_200m from 50MHz sys_clk
clk_wiz_0 u_clk_wiz (
    .clk_out1   (clk_50m),
    .clk_out2   (clk_200m),
    .resetn     (sys_rst_n),
    .locked     (locked),
    .clk_in1    (sys_clk)
);

// I2C config
i2c_ov5640_rgb565_cfg u_i2c_cfg (
    .clk            (i2c_dri_clk),
    .rst_n          (rst_n),
    .i2c_done       (i2c_done),
    .i2c_data_r     (i2c_data_r),
    .cmos_h_pixel   (H_CMOS_DISP),
    .cmos_v_pixel   (V_CMOS_DISP),
    .total_h_pixel  (TOTAL_H_PIXEL),
    .total_v_pixel  (TOTAL_V_PIXEL),
    .i2c_exec       (i2c_exec),
    .i2c_data       (i2c_data),
    .i2c_rh_wl      (i2c_rh_wl),
    .init_done      (cam_init_done)
);

i2c_dri #(
    .SLAVE_ADDR (SLAVE_ADDR),
    .CLK_FREQ   (CLK_FREQ),
    .I2C_FREQ   (I2C_FREQ)
) u_i2c_dri (
    .clk         (clk_50m),
    .rst_n       (rst_n),
    .i2c_exec    (i2c_exec),
    .bit_ctrl    (BIT_CTRL),
    .i2c_rh_wl   (i2c_rh_wl),
    .i2c_addr    (i2c_data[23:8]),
    .i2c_data_w  (i2c_data[7:0]),
    .i2c_data_r  (i2c_data_r),
    .i2c_done    (i2c_done),
    .i2c_ack     (),
    .scl         (cam_scl),
    .sda         (cam_sda),
    .dri_clk     (i2c_dri_clk)
);

// Start transfer control (receives UDP command from PC to start/stop)
start_transfer_ctrl u_start_ctrl (
    .clk                (eth_rx_clk),
    .rst_n              (rst_n),
    .udp_rec_pkt_done   (udp_rec_pkt_done),
    .udp_rec_en         (udp_rec_en),
    .udp_rec_data       (udp_rec_data),
    .udp_rec_byte_num   (udp_rec_byte_num),
    .transfer_flag      (transfer_flag)
);

// Grayscale image capture + UDP packing
img_gray_pkt u_img_gray_pkt (
    .rst_n              (rst_n),
    .cam_pclk           (cam_pclk),
    .img_vsync          (cam_vsync),
    .img_data_en        (cam_href),
    .img_data           (cam_data),
    .transfer_flag      (transfer_flag),
    .eth_tx_clk         (eth_tx_clk),
    .udp_tx_req         (udp_tx_req),
    .udp_tx_done        (udp_tx_done),
    .udp_tx_start_en    (udp_tx_start_en),
    .udp_tx_data        (udp_tx_data),
    .udp_tx_byte_num    (udp_tx_byte_num)
);

// Ethernet top (UDP/IP/MAC + RGMII)
eth_top #(
    .BOARD_MAC  (BOARD_MAC),
    .BOARD_IP   (BOARD_IP),
    .DES_MAC    (DES_MAC),
    .DES_IP     (DES_IP)
) u_eth_top (
    .sys_rst_n       (rst_n),
    .clk_200m        (clk_200m),

    .eth_rxc         (eth_rxc),
    .eth_rx_ctl      (eth_rx_ctl),
    .eth_rxd         (eth_rxd),
    .eth_txc         (eth_txc),
    .eth_tx_ctl      (eth_tx_ctl),
    .eth_txd         (eth_txd),
    .eth_rst_n       (eth_rst_n),

    .gmii_rx_clk     (eth_rx_clk),
    .gmii_tx_clk     (eth_tx_clk),
    .udp_tx_start_en (udp_tx_start_en),
    .tx_data         (udp_tx_data),
    .tx_byte_num     (udp_tx_byte_num),
    .udp_tx_done     (udp_tx_done),
    .tx_req          (udp_tx_req),
    .rec_pkt_done    (udp_rec_pkt_done),
    .rec_en          (udp_rec_en),
    .rec_data        (udp_rec_data),
    .rec_byte_num    (udp_rec_byte_num)
);

endmodule
