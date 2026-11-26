module rivet_h1_reset_sync (
    input wire clk,
    input wire arst,
    output wire rst_n
);
    (* async_reg = "true", altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"" *)
    reg [2:0] release_pipe /* synthesis preserve dont_replicate */ = '0;
    always @(posedge clk or posedge arst)
        if (arst)
            release_pipe <= 0;
        else
            release_pipe <= {release_pipe[1:0], 1'b1};
    assign rst_n = release_pipe[2];
endmodule

module rivet_h1_bit_sync (
    input wire clk,
    input wire rst_n,
    input wire in_bit,
    output wire out_bit
);
    (* async_reg = "true", altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"" *)
    reg meta /* synthesis preserve dont_replicate */;
    (* async_reg = "true", altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"" *)
    reg settled /* synthesis preserve dont_replicate */;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            meta <= 0;
            settled <= 0;
        end else begin
            meta <= in_bit;
            settled <= meta;
        end
    end
    assign out_bit = settled;
endmodule
