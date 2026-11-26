module rivet_h1_pad (
    input  wire         clk,
    input  wire         rst_n,
    input  wire         clear,
    input  wire         append,
    input  wire [31:0]  beat_data,
    input  wire [2:0]   beat_bytes,
    input  wire         prepare,
    input  wire         final_block,
    input  wire         prepare_second,
    input  wire         release_block,
    input  wire [63:0]  bit_length,
    output wire [511:0] block_data,
    output reg  [6:0]   used_bytes,
    output reg          needs_second
);
    reg second_marker;
    wire [511:0] length_block = {448'd0, bit_length};
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            used_bytes <= 0;
            needs_second <= 0;
            second_marker <= 0;
        end else if (clear || release_block || prepare_second) begin
            used_bytes <= 0;
            needs_second <= 0;
            second_marker <= 0;
        end else if (prepare && final_block) begin
            needs_second <= used_bytes >= 7'd56;
            second_marker <= used_bytes == 7'd64;
        end else if (append) begin
            used_bytes <= used_bytes + {4'd0, beat_bytes};
        end
    end

    genvar i;
    // Every accepted beat starts at a word boundary; only the final beat may be short.
    generate
        for (i = 0; i < 64; i = i + 1) begin : g_byte
            localparam [6:0] INDEX = 7'(i);
            localparam [4:0] WORD_INDEX = 5'(i / 4);
            localparam [2:0] LANE = 3'(i % 4);
            reg [7:0] data;
            assign block_data[511-8*i -: 8] = data;
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n)
                    data <= 0;
                else if (clear || release_block)
                    data <= 0;
                else if (prepare_second)
                    data <= (i == 0 && second_marker) ? 8'h80 : length_block[511-8*i -: 8];
                else if (prepare && final_block) begin
                    if (INDEX == used_bytes)
                        data <= 8'h80;
                    else if (i >= 56 && used_bytes <= 7'd55)
                        data <= length_block[511-8*i -: 8];
                end else if (append && used_bytes[6:2] == WORD_INDEX && LANE < beat_bytes)
                    data <= beat_data[31-8*LANE -: 8];
            end
        end
    endgenerate
endmodule
