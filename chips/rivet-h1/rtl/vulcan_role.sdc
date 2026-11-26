proc rivet_h1_cdc_keepers {pattern} {
    set endpoints [get_keepers -nowarn $pattern]
    if {[get_collection_size $endpoints] == 0} {
        error "Rivet-H1 CDC keeper collection is empty: $pattern"
    }
    return $endpoints
}

set rivet_ddr_req [rivet_h1_cdc_keepers {*|rivet_h1_ddr:u_ddr|request}]
set rivet_ddr_ack [rivet_h1_cdc_keepers {*|rivet_h1_ddr:u_ddr|acknowledge}]
set rivet_native_meta [rivet_h1_cdc_keepers {*|rivet_h1_ddr:u_ddr|rivet_h1_bit_sync:u_request_sync|meta}]
set rivet_source_meta [rivet_h1_cdc_keepers {*|rivet_h1_ddr:u_ddr|rivet_h1_bit_sync:u_ack_sync|meta}]
set_false_path -from $rivet_ddr_req -to $rivet_native_meta
set_false_path -from $rivet_ddr_ack -to $rivet_source_meta

set rivet_source_req [rivet_h1_cdc_keepers {*|rivet_h1_ddr:u_ddr|request_payload[*]}]
set rivet_native_req [rivet_h1_cdc_keepers {*|rivet_h1_ddr:u_ddr|native_payload[*]}]
set rivet_native_rsp [rivet_h1_cdc_keepers {*|rivet_h1_ddr:u_ddr|response_payload[*]}]
set rivet_source_rsp [rivet_h1_cdc_keepers {*|rivet_h1_ddr:u_ddr|rsp_data[*]}]
# Each held bundle is captured on the third edge of its control crossing.
# Bound the direct data nets without including unrelated clock-tree latency.
set_net_delay -max -from $rivet_source_req -to $rivet_native_req 4.000
set_net_delay -max -from $rivet_native_rsp -to $rivet_source_rsp 4.000
set_false_path -from $rivet_source_req -to $rivet_native_req
set_false_path -from $rivet_native_rsp -to $rivet_source_rsp

# Exempt only the async clear pins that assert the reset synchronizers.
foreach rivet_reset_pattern {
    {*|vulcan_role:role|rivet_h1_reset_sync:u_control_reset|release_pipe[*]|clrn}
    {*|rivet_h1_ddr:u_ddr|rivet_h1_reset_sync:u_source_reset|release_pipe[*]|clrn}
    {*|rivet_h1_ddr:u_ddr|rivet_h1_reset_sync:u_native_reset|release_pipe[*]|clrn}
} {
    set rivet_reset_pins [get_pins -compatibility_mode -nocase -nowarn $rivet_reset_pattern]
    if {[get_collection_size $rivet_reset_pins] == 0} {
        error "Rivet-H1 reset synchronizer clear pins not found: $rivet_reset_pattern"
    }
    set_false_path -to $rivet_reset_pins
}
