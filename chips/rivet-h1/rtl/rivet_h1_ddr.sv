module rivet_h1_ddr (
    input wire clk,
    input wire ddr_clk,
    input wire ddr_reset,
    output wire available,
    input wire req_valid,
    output wire req_ready,
    input wire req_write,
    input wire [24:0] req_address,
    input wire [511:0] req_data,
    input wire [63:0] req_mask,
    output reg rsp_valid,
    output reg [511:0] rsp_data /* synthesis preserve */,

    input wire amm_ready,
    output wire amm_read,
    output wire amm_write,
    output wire [25:0] amm_address,
    input wire [511:0] amm_readdata,
    output wire [511:0] amm_writedata,
    output wire [6:0] amm_burstcount,
    output wire [63:0] amm_byteenable,
    input wire amm_readdatavalid
);
    wire native_rst_n;
    rivet_h1_reset_sync u_source_reset (.clk(clk), .arst(ddr_reset), .rst_n(available));
    rivet_h1_reset_sync u_native_reset (.clk(ddr_clk), .arst(ddr_reset), .rst_n(native_rst_n));

    reg request /* synthesis preserve dont_replicate */;
    reg acknowledge /* synthesis preserve dont_replicate */;
    wire request_sync, ack_sync;
    rivet_h1_bit_sync u_request_sync (
        .clk(ddr_clk), .rst_n(native_rst_n), .in_bit(request), .out_bit(request_sync)
    );
    rivet_h1_bit_sync u_ack_sync (
        .clk(clk), .rst_n(available), .in_bit(acknowledge), .out_bit(ack_sync)
    );

    // Both bundles are held through the synchronized request/acknowledge exchange.
    // A control-only reset drops the consumer but leaves posted DDR work to retire.
    reg [601:0] request_payload /* synthesis preserve */;
    reg [601:0] native_payload /* synthesis preserve */;
    reg [511:0] response_payload /* synthesis preserve */;
    wire req_take = req_valid && req_ready;
    wire rsp_take = available && request && ack_sync;
    assign req_ready = available && !request && !ack_sync;

    always @(posedge clk or negedge available) begin
        if (!available) begin
            request <= 0;
            rsp_valid <= 0;
        end else begin
            if (req_take)
                request <= 1;
            else if (rsp_take)
                request <= 0;
            rsp_valid <= rsp_take;
        end
    end
    always @(posedge clk) begin
        if (req_take)
            request_payload <= {req_write, req_address, req_mask, req_data};
        if (rsp_take)
            rsp_data <= response_payload;
    end

    typedef enum logic [1:0] {IDLE, COMMAND, READ_WAIT, RESPONSE} state_t;
    state_t state;
    wire native_write;
    wire [24:0] native_address;
    assign {native_write, native_address, amm_byteenable, amm_writedata} = native_payload;
    assign amm_address = {1'b0, native_address};
    assign amm_burstcount = 7'd1;
    assign amm_read = native_rst_n && state == COMMAND && !native_write;
    assign amm_write = native_rst_n && state == COMMAND && native_write;
    wire read_return = amm_readdatavalid &&
                        ((amm_read && amm_ready) || (native_rst_n && state == READ_WAIT));

    always @(posedge ddr_clk) begin
        if (native_rst_n && state == IDLE && request_sync)
            native_payload <= request_payload;
        if (read_return)
            response_payload <= amm_readdata;
    end
    always @(posedge ddr_clk or negedge native_rst_n) begin
        if (!native_rst_n) begin
            state <= IDLE;
            acknowledge <= 0;
        end else begin
            case (state)
                IDLE: if (request_sync)
                    state <= COMMAND;
                COMMAND: if (amm_ready) begin
                    if (native_write || read_return) begin
                        acknowledge <= 1;
                        state <= RESPONSE;
                    end else
                        state <= READ_WAIT;
                end
                READ_WAIT: if (read_return) begin
                    acknowledge <= 1;
                    state <= RESPONSE;
                end
                RESPONSE: if (!request_sync) begin
                    acknowledge <= 0;
                    state <= IDLE;
                end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
