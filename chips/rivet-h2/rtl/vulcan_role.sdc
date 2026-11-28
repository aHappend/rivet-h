# Keep the platform-generated clocks. Payloads cross inside dual-clock M20K
# RAMs, so only the first synchronizer stages need CDC exceptions.
set h2_req [get_keepers -nowarn {*rivet_h2_ddr:*|req}]
set h2_reply [get_keepers -nowarn {*rivet_h2_ddr:*|reply}]
set h2_online [get_keepers -nowarn {*rivet_h2_ddr:*|ddr_live}]
set_false_path -from $h2_req -to [get_keepers -nowarn {*rivet_h2_ddr:*|req_sync[0]}]
set_false_path -from $h2_reply -to [get_keepers -nowarn {*rivet_h2_ddr:*|reply_sync[0]}]
set_false_path -from $h2_online -to [get_keepers -nowarn {*rivet_h2_ddr:*|ddr_up[0]}]

set h2_release_pins [get_pins -compatibility_mode -nocase -nowarn {*rivet_h2_reset:*|release_sync[*]|clrn}]
set_false_path -to $h2_release_pins
