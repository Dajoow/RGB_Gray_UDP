set script_dir [file dirname [file normalize [info script]]]
open_project [file join $script_dir ov5640_gray_udp ov5640_gray_udp.xpr]
reset_run synth_1
reset_run impl_1
launch_runs impl_1 -to_step write_bitstream -jobs 2
wait_on_run impl_1
set run_status [get_property STATUS [get_runs impl_1]]
puts "impl_1 status: $run_status"
if {[string first "Complete" $run_status] < 0} {
    error "Bitstream generation did not complete: $run_status"
}
puts "bitstream: [file normalize [file join $script_dir ov5640_gray_udp ov5640_gray_udp.runs impl_1 ov5640_gray_udp_top.bit]]"
exit 0
