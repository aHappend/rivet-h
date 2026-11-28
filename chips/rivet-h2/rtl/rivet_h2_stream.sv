module rivet_h2_stream (
    input  wire         clk,
    input  wire         rst_n,
    input  wire         clear,
    input  wire         load,
    input  wire         release_block,
    input  wire         capture,
    input  wire         drain,
    input  wire [511:0] load_buffer,
    input  wire [6:0]   load_used,
    input  wire [31:0]  beat_data,
    input  wire [2:0]   beat_bytes,
    input  wire         beat_last,
    output reg  [511:0] block_data,
    output reg  [6:0]   used_bytes,
    output reg          staged,
    output wire         beat_end,
    output wire         last_pending
);
    reg [31:0] stage_data;
    reg [2:0] remaining;
    reg stage_last;

    wire [31:0] data = staged ? stage_data : beat_data;
    wire [2:0] offer_bytes = staged ? remaining : beat_bytes;
    wire [6:0] space = 7'd64 - used_bytes;
    wire [2:0] append_bytes = space < {4'd0, offer_bytes} ? space[2:0] : offer_bytes;
    wire append = drain && (used_bytes < 7'd64) && (staged || capture);
    assign beat_end = append && (append_bytes == offer_bytes);
    assign last_pending = staged ? stage_last : beat_last;

    genvar lane;
    generate
        for (lane = 0; lane < 64; lane = lane + 1) begin : g_byte
            localparam [6:0] INDEX = 7'(lane);
            wire [6:0] offset = INDEX - used_bytes;
            wire [7:0] next_byte = (offset[1:0] == 2'd0) ? data[31:24] :
                                   (offset[1:0] == 2'd1) ? data[23:16] :
                                   (offset[1:0] == 2'd2) ? data[15:8] : data[7:0];
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n)
                    block_data[511-lane*8 -: 8] <= 8'd0;
                else if (clear || release_block)
                    block_data[511-lane*8 -: 8] <= 8'd0;
                else if (load)
                    block_data[511-lane*8 -: 8] <= load_buffer[511-lane*8 -: 8];
                else if (append && offset < {4'd0, append_bytes})
                    block_data[511-lane*8 -: 8] <= next_byte;
            end
        end
    endgenerate

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            used_bytes <= 7'd0;
            staged <= 1'b0;
            stage_data <= 32'd0;
            remaining <= 3'd0;
            stage_last <= 1'b0;
        end else if (clear) begin
            used_bytes <= 7'd0;
            staged <= 1'b0;
            stage_data <= 32'd0;
            remaining <= 3'd0;
            stage_last <= 1'b0;
        end else if (load) begin
            used_bytes <= load_used;
            staged <= 1'b0;
            stage_data <= 32'd0;
            remaining <= 3'd0;
            stage_last <= 1'b0;
        end else begin
            if (release_block)
                used_bytes <= 7'd0;
            else if (append)
                used_bytes <= used_bytes + {4'd0, append_bytes};
            if (append) begin
                // Only a beat crossing a block boundary needs storage.
                remaining <= offer_bytes - append_bytes;
                staged <= !beat_end;
                stage_last <= !beat_end && last_pending;
                stage_data <= beat_end ? 32'd0 : data << {append_bytes[1:0], 3'b000};
            end
        end
    end
endmodule
