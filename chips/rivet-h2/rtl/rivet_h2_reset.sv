module rivet_h2_reset (
    input wire clk, async_reset,
    output wire reset
);
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"" *)
    reg [1:0] release_sync = 2'b11;
    always @(posedge clk or posedge async_reset)
        if (async_reset)
            release_sync <= 2'b11;
        else
            release_sync <= {release_sync[0], 1'b0};

    assign reset = release_sync[1];
endmodule
