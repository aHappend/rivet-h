module rivet_h2_ddr (
    input wire clk, ddr_clk, ddr_reset,
    input wire request_valid, request_write,
    input wire [ShellTypes::AVL_ADDR_WIDTH-1:0] request_address,
    input wire [2:0] request_lines,
    input wire [255:0] request_data,
    output wire request_ready, online, idle,
    output wire read_valid,
    output reg [511:0] read_data,
    input wire read_ready,
    output wire write_done,

    input wire amm_ready,
    output wire amm_read, amm_write,
    output wire [ShellTypes::AVL_ADDR_WIDTH-1:0] amm_address,
    input wire [ShellTypes::AVL_DATA_WIDTH-1:0] amm_readdata,
    output wire [ShellTypes::AVL_DATA_WIDTH-1:0] amm_writedata,
    output wire [ShellTypes::AVL_SIZE-1:0] amm_burstcount,
    output wire [ShellTypes::AVL_BE_WIDTH-1:0] amm_byteenable,
    input wire amm_readdatavalid
);
    import ShellTypes::*;

    wire role_hold, ddr_hold;
    rivet_h2_reset u_role_release (.clk(clk), .async_reset(ddr_reset), .reset(role_hold));
    rivet_h2_reset u_ddr_release (.clk(ddr_clk), .async_reset(ddr_reset), .reset(ddr_hold));

    reg req /* synthesis preserve dont_replicate */;
    reg reply /* synthesis preserve dont_replicate */;
    reg ddr_live /* synthesis preserve dont_replicate */;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"" *)
    reg [1:0] req_sync /* synthesis preserve dont_replicate */;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"" *)
    reg [1:0] reply_sync, ddr_up /* synthesis preserve dont_replicate */;

    // Only the handshake crosses through fabric. Each side reads a RAM
    // slot only after its peer has finished writing it.
    localparam CMD_WIDTH = 1 + AVL_ADDR_WIDTH + 3 + 256;
    (* ramstyle = "M20K, no_rw_check" *) reg [CMD_WIDTH-1:0] command_ram [0:1];
    (* ramstyle = "M20K, no_rw_check" *) reg [511:0] reply_ram [0:3];
    reg request_slot, ddr_slot; // Advance once per request on each side.
    reg req_write, read_present;
    reg [1:0] read_index;
    reg [2:0] read_left;

    assign online = !role_hold && ddr_up[1];
    assign idle = role_hold || (!req && !reply_sync[1]);
    assign request_ready = online && idle;
    wire complete = online && req && reply_sync[1];
    assign read_valid = complete && !req_write && read_present;
    assign write_done = complete && req_write;

    wire take_request = request_valid && request_ready;
    wire take_read = read_valid && read_ready;
    wire prime_read = complete && !req_write && !read_present;
    wire next_read = take_read && (read_left > 3'd1);
    wire fetch_reply = prime_read || next_read;

    // The shell's DDR reset owns these credits. A core reset drains them
    // instead of allowing an old completion to acknowledge a new request.
    always @(posedge clk or posedge role_hold) begin
        if (role_hold) begin
            req <= 1'b0;
            reply_sync <= 2'b00;
            ddr_up <= 2'b00;
            request_slot <= 1'b0;
            read_index <= 2'd0;
            read_left <= 3'd0;
            read_present <= 1'b0;
        end else begin
            reply_sync <= {reply_sync[0], reply};
            ddr_up <= {ddr_up[0], ddr_live};
            if (fetch_reply) begin
                read_present <= 1'b1;
                read_index <= read_index + 2'd1;
            end
            if (take_request) begin
                req <= 1'b1;
                request_slot <= !request_slot;
                read_index <= 2'd0;
                read_left <= request_lines;
            end else if (write_done || (take_read && read_left == 3'd1)) begin
                req <= 1'b0;
                read_present <= 1'b0;
            end else if (next_read) begin
                read_left <= read_left - 3'd1;
            end
        end
    end

    always @(posedge clk) begin
        if (take_request) begin
            command_ram[request_slot] <= {request_write, request_address, request_lines, request_data};
            req_write <= request_write;
        end
        if (fetch_reply)
            read_data <= reply_ram[read_index];
    end

    localparam [2:0] WAIT_REQ = 3'd0, LOAD_CMD = 3'd1, ISSUE = 3'd2,
                     RECEIVE = 3'd3, FINISH_READ = 3'd4, WAIT_DROP = 3'd5;
    reg [2:0] state;
    reg cmd_write;
    reg [AVL_ADDR_WIDTH-1:0] cmd_address;
    reg [2:0] cmd_lines;
    reg [255:0] cmd_data;
    reg d_write;
    reg [AVL_ADDR_WIDTH-1:0] d_address;
    reg [2:0] d_lines;
    reg [255:0] d_data;
    reg [1:0] last_index, receive_index, store_index;
    reg store_valid;
    reg [511:0] store_data;
    wire load_command = !ddr_hold && (state == WAIT_REQ) && req_sync[1];
    wire issue = !ddr_hold && (state == ISSUE);
    wire cmd_fire = issue && amm_ready;
    wire read_fire = !ddr_hold && amm_readdatavalid &&
                     ((state == RECEIVE) || (cmd_fire && !d_write));

    assign amm_read = issue && !d_write;
    assign amm_write = issue && d_write;
    assign amm_address = d_address;
    assign amm_burstcount = {{(AVL_SIZE-3){1'b0}}, d_lines};
    assign amm_writedata = {{(AVL_DATA_WIDTH-256){1'b0}}, d_data};
    assign amm_byteenable = {{(AVL_BE_WIDTH-64){1'b0}},
                            d_write ? 64'h0000_0000_ffff_ffff : 64'hffff_ffff_ffff_ffff};

    always @(posedge ddr_clk or posedge ddr_hold) begin
        if (ddr_hold) begin
            state <= WAIT_REQ;
            ddr_slot <= 1'b0;
            receive_index <= 2'd0;
            store_index <= 2'd0;
            store_valid <= 1'b0;
            req_sync <= 2'b00;
            reply <= 1'b0;
            ddr_live <= 1'b0;
        end else begin
            req_sync <= {req_sync[0], req};
            ddr_live <= 1'b1;
            store_valid <= read_fire;
            case (state)
                WAIT_REQ: if (load_command) begin
                    ddr_slot <= !ddr_slot;
                    receive_index <= 2'd0;
                    state <= LOAD_CMD;
                end
                LOAD_CMD:
                    state <= ISSUE;
                ISSUE: if (cmd_fire) begin
                    if (d_write) begin
                        reply <= 1'b1;
                        state <= WAIT_DROP;
                    end else begin
                        state <= RECEIVE;
                    end
                end
                FINISH_READ: begin
                    reply <= 1'b1;
                    state <= WAIT_DROP;
                end
                WAIT_DROP: if (!req_sync[1]) begin
                    reply <= 1'b0;
                    state <= WAIT_REQ;
                end
                default: begin end
            endcase
            if (read_fire) begin
                store_index <= receive_index;
                receive_index <= receive_index + 2'd1;
                if (receive_index == last_index)
                    state <= FINISH_READ;
            end
        end
    end

    always @(posedge ddr_clk) begin
        if (load_command)
            {cmd_write, cmd_address, cmd_lines, cmd_data} <= command_ram[ddr_slot];
        if (state == LOAD_CMD) begin
            {d_write, d_address, d_lines, d_data} <= {cmd_write, cmd_address, cmd_lines, cmd_data};
            last_index <= cmd_lines[1:0] - 2'd1;
        end
        // Stage returned beats at the EMIF clock; publish only after the last store.
        store_data <= amm_readdata[511:0];
        if (store_valid && !ddr_hold)
            reply_ram[store_index] <= store_data;
    end
endmodule
