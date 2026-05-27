set script_dir [file dirname [file normalize [info script]]]
open_project [file join $script_dir ov5640_gray_udp ov5640_gray_udp.xpr]
update_compile_order -fileset sources_1

set top_name [get_property top [current_fileset]]
set part_name [get_property part [current_project]]
puts "Running direct synthesis for $top_name on $part_name"

synth_design -top $top_name -part $part_name

set reports_dir [file join $script_dir reports]
file mkdir $reports_dir
report_methodology -file [file join $reports_dir methodology_synth.rpt]
report_timing_summary -file [file join $reports_dir timing_synth.rpt]

puts "Direct synthesis completed."
exit 0
