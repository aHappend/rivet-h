module rivet_h2_dma (
    input wire clk, reset,
    input wire request_valid, request_write,
    input wire [63:0] request_address,
    input wire [7:0] request_bytes,
    input wire [255:0] request_data,
    output wire request_ready, idle, error,
    output wire read_valid,
    output wire [127:0] read_data,
    input wire read_ready,
    output wire write_done,

    output wire dma_cmd_valid, dma_cmd_write,
    input wire dma_cmd_ready,
    output wire [63:0] dma_cmd_addr,
    output wire [25:0] dma_cmd_bytes,
    input wire dma_cpl_valid, dma_cpl_error, dma_abort,
    output wire dma_cpl_ready,
    output wire dma_tx_valid, dma_tx_last,
    input wire dma_tx_ready,
    output wire [127:0] dma_tx_data,
    output wire [15:0] dma_tx_keep,
    input wire dma_rx_valid, dma_rx_last,
    output wire dma_rx_ready,
    input wire [127:0] dma_rx_data,
    input wire [15:0] dma_rx_keep
);
    localparam [1:0] IDLE = 2'd0, READ_FRAME = 2'd1, READ_OUTPUT = 2'd2, WRITE_FRAME = 2'd3;
    reg [1:0] state;
    reg [127:0] frame [0:7];
    reg [2:0] rx_index, out_index, last_index;
    reg rx_done, cpl_seen, frame_bad;
    reg [255:0] result_data;
    reg tx_upper, tx_done;

    assign idle = state == IDLE;
    assign request_ready = idle && !reset && !dma_abort && dma_cmd_ready;
    assign dma_cmd_valid = idle && !reset && !dma_abort && request_valid;
    assign dma_cmd_write = request_write;
    assign dma_cmd_addr = request_address;
    assign dma_cmd_bytes = {18'd0, request_bytes};
    assign dma_cpl_ready = 1'b1;
    assign dma_rx_ready = state != READ_FRAME || !rx_done;

    assign dma_tx_valid = (state == WRITE_FRAME) && !reset && !dma_abort && !tx_done;
    assign dma_tx_last = tx_upper;
    assign dma_tx_keep = 16'hffff;
    assign dma_tx_data = tx_upper ? result_data[255:128] : result_data[127:0];
    wire tx_last_fire = dma_tx_valid && dma_tx_ready && dma_tx_last;

    wire rx_fire = (state == READ_FRAME) && dma_rx_valid && dma_rx_ready && !dma_abort;
    wire bad_beat = rx_fire && ((dma_rx_keep != 16'hffff) ||
                                (dma_rx_last != (rx_index == last_index)));
    wire last_fire = rx_fire && dma_rx_last;
    wire read_retired = (state == READ_FRAME) && (rx_done || last_fire) &&
                        (cpl_seen || dma_cpl_valid);
    assign read_valid = (state == READ_OUTPUT) && !dma_abort;
    assign read_data = frame[out_index];
    assign write_done = (state == WRITE_FRAME) && dma_cpl_valid && !dma_cpl_error &&
                        !dma_abort && (tx_done || tx_last_fire);
    assign error = (dma_cpl_valid && dma_cpl_error) ||
                   (read_retired && (frame_bad || bad_beat)) ||
                   ((state == WRITE_FRAME) && dma_cpl_valid && !write_done && !dma_abort);

    always @(posedge clk)
        if (rx_fire)
            frame[rx_index] <= dma_rx_data;

    always @(posedge clk or posedge reset) begin
        if (reset) begin
            state <= IDLE;
            rx_index <= 3'd0;
            out_index <= 3'd0;
            last_index <= 3'd0;
            rx_done <= 1'b0;
            cpl_seen <= 1'b0;
            frame_bad <= 1'b0;
            result_data <= 256'd0;
            tx_upper <= 1'b0;
            tx_done <= 1'b0;
        end else if (dma_abort) begin
            // An abort blocks new commands until the scaffold is recovered.
            // Completion handshakes remain enabled, including during fault.
            state <= IDLE;
        end else case (state)
            IDLE: if (request_valid && request_ready) begin
                if (request_write) begin
                    state <= WRITE_FRAME;
                    result_data <= request_data;
                    tx_upper <= 1'b0;
                    tx_done <= 1'b0;
                end else begin
                    state <= READ_FRAME;
                    last_index <= 3'((request_bytes >> 4) - 8'd1);
                    rx_index <= 3'd0;
                    out_index <= 3'd0;
                    rx_done <= 1'b0;
                    cpl_seen <= 1'b0;
                    frame_bad <= 1'b0;
                end
            end
            READ_FRAME: begin
                if (rx_fire) begin
                    rx_done <= dma_rx_last;
                    rx_index <= rx_index + 3'd1;
                    frame_bad <= frame_bad || bad_beat;
                end
                if (dma_cpl_valid)
                    cpl_seen <= 1'b1;
                if (error)
                    state <= IDLE;
                else if (read_retired)
                    state <= READ_OUTPUT;
            end
            READ_OUTPUT: if (read_ready) begin
                if (out_index == last_index)
                    state <= IDLE;
                else
                    out_index <= out_index + 3'd1;
            end
            WRITE_FRAME: begin
                if (dma_tx_valid && dma_tx_ready) begin
                    tx_upper <= 1'b1;
                    tx_done <= dma_tx_last;
                end
                if (dma_cpl_valid)
                    state <= IDLE;
            end
            default: state <= IDLE;
        endcase
    end
endmodule
