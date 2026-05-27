set project_name "ov5640_gray_udp"
set project_dir [file dirname [info script]]
set part "xc7a75tfgg484-2"

create_project $project_name $project_dir/$project_name -part $part -force
set_property top ov5640_gray_udp_top [current_fileset]

# Add all RTL source files
add_files -norecurse [list \
    "$project_dir/ov5640_gray_udp_top.v" \
    "$project_dir/img_gray_pkt.v" \
    "$project_dir/i2c_dri.v" \
    "$project_dir/i2c_ov5640_rgb565_cfg.v" \
    "$project_dir/eth_top.v" \
    "$project_dir/eth_ctrl.v" \
    "$project_dir/start_transfer_ctrl.v" \
    "$project_dir/gmii_to_rgmii.v" \
    "$project_dir/rgmii_rx.v" \
    "$project_dir/rgmii_tx.v" \
    "$project_dir/arp.v" \
    "$project_dir/arp_rx.v" \
    "$project_dir/arp_tx.v" \
    "$project_dir/crc32_d8.v" \
    "$project_dir/udp.v" \
    "$project_dir/udp_rx.v" \
    "$project_dir/udp_tx.v" \
]

# Add XDC (same as original camera project)
set xdc_file "$project_dir/ov5640_udp_pc.xdc"
if {![file exists $xdc_file]} {
    # Use our own XDC if original not present
    set xdc_file "$project_dir/ov5640_hdmi_gray.xdc"
}
if {[file exists $xdc_file]} {
    add_files -fileset constrs_1 -norecurse $xdc_file
    puts "Added constraints: $xdc_file"
}

# Clock Wizard: 50MHz and 200MHz
create_ip -name clk_wiz -vendor xilinx.com -library ip -module_name clk_wiz_0
set_property -dict [list \
    CONFIG.PRIM_IN_FREQ {50.000} \
    CONFIG.CLKOUT1_USED {true} \
    CONFIG.CLKOUT2_USED {true} \
    CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {50.000} \
    CONFIG.CLKOUT2_REQUESTED_OUT_FREQ {200.000} \
    CONFIG.RESET_TYPE {ACTIVE_LOW} \
    CONFIG.USE_LOCKED {true} \
    CONFIG.USE_RESET {true} \
] [get_ips clk_wiz_0]
generate_target {instantiation_template} [get_ips clk_wiz_0]
puts "Created Clock Wizard"

# Async FIFO: 8-bit wide, 2048 deep
create_ip -name fifo_generator -vendor xilinx.com -library ip -module_name async_fifo_2048x8b
set_property -dict [list \
    CONFIG.Fifo_Implementation {Independent_Clocks_Block_RAM} \
    CONFIG.Performance_Options {First_Word_Fall_Through} \
    CONFIG.Input_Data_Width {8} \
    CONFIG.Input_Depth {2048} \
    CONFIG.Output_Data_Width {8} \
    CONFIG.Output_Depth {2048} \
    CONFIG.Reset_Type {Asynchronous_Reset} \
    CONFIG.Full_Flags_Reset_Value {1} \
] [get_ips async_fifo_2048x8b]
generate_target {instantiation_template} [get_ips async_fifo_2048x8b]
puts "Created Async FIFO"

# Run synthesis + implementation + bitstream
launch_runs synth_1 -jobs 4
wait_on_run synth_1

launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1

set bit_file [glob -nocomplain $project_dir/$project_name/$project_name.runs/impl_1/*.bit]
puts ""
puts "============================================"
puts "Bitstream: $bit_file"
puts "============================================"
