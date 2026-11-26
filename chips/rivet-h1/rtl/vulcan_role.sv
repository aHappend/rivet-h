module vulcan_role (
    input wire clk, reset,
    input wire reg_read, reg_write,
    input wire [17:0] reg_addr,
    input wire [63:0] reg_wdata,
    output reg [63:0] reg_rdata,
    output reg reg_rvalid,
    output wire [31:0] role_id, role_version, role_status,

    input wire ddr_clk, ddr_reset, amm_ready,
    output wire amm_read, amm_write,
    output wire [25:0] amm_address,
    input wire [511:0] amm_readdata,
    output wire [511:0] amm_writedata,
    output wire [6:0] amm_burstcount,
    output wire [63:0] amm_byteenable,
    input wire amm_readdatavalid,

    output wire dma_cmd_valid, dma_cmd_write,
    input wire dma_cmd_ready,
    output wire [63:0] dma_cmd_addr,
    output wire [25:0] dma_cmd_bytes,
    input wire dma_cpl_valid, dma_cpl_error,
    output wire dma_cpl_ready,
    input wire dma_abort,
    output wire dma_tx_valid, dma_tx_last,
    input wire dma_tx_ready,
    output wire [127:0] dma_tx_data,
    output wire [15:0] dma_tx_keep,
    input wire dma_rx_valid, dma_rx_last,
    output wire dma_rx_ready,
    input wire [127:0] dma_rx_data,
    input wire [15:0] dma_rx_keep
);
    localparam [63:0] MAGIC = 64'h5249_5645_545F_4831;
    localparam [31:0] ROLE_ID = 32'h0002_5248, ROLE_VERSION = 32'h0002_0000;
    localparam [1:0] MODE_HOST = 0, MODE_STAGE = 1, MODE_DDR = 2, MODE_SOFT = 3;
    localparam [2:0] ERR_NONE = 0, ERR_DESC = 1, ERR_BUSY = 2, ERR_ABORT = 3,
                     ERR_CORE = 4, ERR_TRANSPORT = 5;

    typedef enum logic [3:0] {
        IDLE, HOST_CMD, HOST_XFER, DDR_WRITE, DDR_READ, DDR_WAIT,
        FEED, DIGEST_WAIT, RESULT_CMD, RESULT_XFER, CANCEL
    } state_t;
    state_t state;
    wire ctrl_rst_n;
    rivet_h1_reset_sync u_control_reset (.clk(clk), .arst(reset), .rst_n(ctrl_rst_n));

    reg [63:0] cfg_length, cfg_source, cfg_result, cfg_ddr, cfg_mode;
    wire [1:0] selected_mode = cfg_mode[1:0];
    wire cfg_uses_ddr = selected_mode == MODE_STAGE || selected_mode == MODE_DDR;
    wire [17:0] padded_host = {1'b0, cfg_length[16:0]} + 18'd31;
    wire [12:0] host_chunks = padded_host[17:5];
    wire [12:0] last_chunk_offset = host_chunks - 13'd1;
    wire [13:0] source_end_low = {1'b0, cfg_source[17:5]} + {1'b0, last_chunk_offset};
    wire source_overflow = host_chunks != 0 && (&cfg_source[63:18]) && source_end_low[13];
    wire [17:0] padded_ddr = {1'b0, cfg_length[16:0]} + 18'd63;
    wire [25:0] ddr_end = {1'b0, cfg_ddr[24:0]} + {14'd0, padded_ddr[17:6]};
    // A single aligned 32-byte result cannot wrap the host address space.
    wire descriptor_valid = cfg_length <= 64'd65536 && cfg_mode[63:2] == 0 &&
        (selected_mode == MODE_SOFT || cfg_result[4:0] == 0) &&
        (selected_mode == MODE_DDR || selected_mode == MODE_SOFT ||
         (cfg_source[4:0] == 0 && !source_overflow)) &&
        (!cfg_uses_ddr || (cfg_ddr[63:25] == 0 && ddr_end <= 26'h2000000));

    reg [1:0] active_mode;
    reg [16:0] active_length, accepted_bytes, host_offset, staged_offset;
    reg [63:0] active_source, active_result;
    reg [24:0] active_ddr, ddr_address;
    reg [63:0] elapsed_cycles, ddr_reads, ddr_writes, pcie_beats;
    reg [255:0] digest;
    reg [511:0] word_buf;
    reg [3:0] feed_index;
    reg done_sticky, error_sticky, core_run;
    reg [2:0] error_code;
    wire busy = ctrl_rst_n && state != IDLE;
    assign role_id = ROLE_ID;
    assign role_version = ROLE_VERSION;
    assign role_status = {29'd0, error_sticky, done_sticky, busy};

    wire control_write = reg_write && reg_addr == 18'h00003;
    wire abort_command = control_write && reg_wdata[1];
    wire clear_command = control_write && !reg_wdata[1] && reg_wdata[2];
    wire start_command = control_write && !reg_wdata[1] && !reg_wdata[2] && reg_wdata[0];
    wire soft_write = reg_write && reg_addr == 18'h00014;

    wire ddr_available, ddr_ready, ddr_response;
    wire [511:0] ddr_data;
    reg ddr_pending, ddr_pending_write;
    wire active_uses_ddr = active_mode == MODE_STAGE || active_mode == MODE_DDR;
    wire unavailable = (active_mode != MODE_SOFT && dma_abort) ||
                       (active_uses_ddr && !ddr_available);

    reg dma_active, active_dma_write, dma_half, dma_frame_done, dma_cpl_seen, dma_bad_frame;
    wire dma_error = dma_active && (dma_bad_frame || (dma_cpl_valid && dma_cpl_error));
    wire core_error;
    wire job_failure = busy && state != CANCEL && (unavailable || dma_error || core_error);
    wire stop_job = abort_command || job_failure;

    assign dma_cmd_valid = ctrl_rst_n && !stop_job && (state == HOST_CMD || state == RESULT_CMD);
    assign dma_cmd_write = state == RESULT_CMD;
    assign dma_cmd_addr = dma_cmd_write ? active_result : active_source + {47'd0, host_offset};
    assign dma_cmd_bytes = 26'd32;
    assign dma_cpl_ready = 1'b1;
    wire dma_cmd_take = dma_cmd_valid && dma_cmd_ready;
    wire dma_retire = dma_active && ((dma_cpl_seen && dma_frame_done) ||
                                     (dma_cpl_valid && dma_cpl_error));
    assign dma_rx_ready = ctrl_rst_n && dma_active && !active_dma_write &&
                          !dma_frame_done && !dma_abort;
    assign dma_tx_valid = ctrl_rst_n && dma_active && active_dma_write &&
                          !dma_frame_done && !dma_abort;
    assign dma_tx_last = dma_half;
    assign dma_tx_keep = 16'hffff;
    wire [255:0] dma_digest;
    genvar digest_byte;
    generate
        for (digest_byte = 0; digest_byte < 32; digest_byte = digest_byte + 1) begin : g_digest
            assign dma_digest[8*digest_byte +: 8] = digest[255-8*digest_byte -: 8];
        end
    endgenerate
    assign dma_tx_data = dma_half ? dma_digest[255:128] : dma_digest[127:0];
    wire rx_take = dma_rx_ready && dma_rx_valid;
    wire tx_take = dma_tx_ready && dma_tx_valid;

    // After a software abort, retire the accepted DMA command, not the job. A
    // shell DMA reset/fault quarantines the channel; late completions still drain.
    always @(posedge clk or negedge ctrl_rst_n) begin
        if (!ctrl_rst_n) begin
            dma_active <= 0;
            active_dma_write <= 0;
            dma_half <= 0;
            dma_frame_done <= 0;
            dma_cpl_seen <= 0;
            dma_bad_frame <= 0;
        end else if (dma_abort || dma_retire) begin
            dma_active <= 0;
        end else if (dma_cmd_take) begin
            dma_active <= 1;
            active_dma_write <= dma_cmd_write;
            dma_half <= 0;
            dma_frame_done <= 0;
            dma_cpl_seen <= 0;
            dma_bad_frame <= 0;
        end else if (dma_active) begin
            if (dma_cpl_valid)
                dma_cpl_seen <= 1;
            if (rx_take) begin
                dma_half <= 1;
                dma_frame_done <= dma_rx_last;
                if (dma_rx_keep != 16'hffff || dma_rx_last != dma_half)
                    dma_bad_frame <= 1;
            end
            if (tx_take) begin
                dma_half <= 1;
                dma_frame_done <= dma_tx_last;
            end
        end
    end

    wire ddr_write = state == DDR_WRITE;
    wire ddr_valid = ctrl_rst_n && !stop_job && (ddr_write || state == DDR_READ);
    wire ddr_take = ddr_valid && ddr_ready;
    wire ddr_retire = ddr_pending && ddr_response;
    wire [16:0] stage_remaining = active_length - staged_offset;
    wire [63:0] ddr_mask;
    wire [511:0] ddr_write_data;
    genvar write_lane;
    generate
        for (write_lane = 0; write_lane < 64; write_lane = write_lane + 1) begin : g_write_lane
            assign ddr_mask[write_lane] = !ddr_write || stage_remaining > 17'(write_lane);
            assign ddr_write_data[8*write_lane +: 8] =
                ddr_write && ddr_mask[write_lane] ? word_buf[8*write_lane +: 8] : 8'd0;
        end
    endgenerate

    rivet_h1_ddr u_ddr (
        .clk(clk), .ddr_clk(ddr_clk), .ddr_reset(ddr_reset), .available(ddr_available),
        .req_valid(ddr_valid), .req_ready(ddr_ready), .req_write(ddr_write),
        .req_address(ddr_address), .req_data(ddr_write_data), .req_mask(ddr_mask),
        .rsp_valid(ddr_response), .rsp_data(ddr_data),
        .amm_ready(amm_ready), .amm_read(amm_read), .amm_write(amm_write),
        .amm_address(amm_address), .amm_readdata(amm_readdata), .amm_writedata(amm_writedata),
        .amm_burstcount(amm_burstcount), .amm_byteenable(amm_byteenable),
        .amm_readdatavalid(amm_readdatavalid)
    );

    wire [1:0] rx_slot = {active_mode == MODE_STAGE && host_offset[5], dma_half};
    always @(posedge clk) begin
        if (rx_take)
            word_buf[128*rx_slot +: 128] <= dma_rx_data;
        else if (ddr_retire && !ddr_pending_write && state == DDR_WAIT)
            word_buf <= ddr_data;
    end

    wire [16:0] remaining = active_length - accepted_bytes;
    wire [2:0] core_bytes = remaining >= 17'd4 ? 3'd4 : remaining[2:0];
    wire [3:0] core_keep = 4'hf << (3'd4 - core_bytes);
    wire core_last = remaining <= 17'd4;
    wire [31:0] little_word = word_buf[32*feed_index +: 32];
    wire [31:0] core_data = active_mode == MODE_SOFT ? reg_wdata[31:0] :
                           {little_word[7:0], little_word[15:8], little_word[23:16], little_word[31:24]};
    wire core_ready, core_valid;
    wire [255:0] core_digest;
    wire soft_ready = core_run && state == FEED && active_mode == MODE_SOFT &&
                      active_length != 0 && core_ready;
    wire core_send = state == FEED && !stop_job &&
                     (active_mode != MODE_SOFT || active_length == 0 || (soft_ready && soft_write));
    wire core_receive = state == DIGEST_WAIT && !stop_job;
    rivet_h1_top u_rivet_h1 (
        .clk(clk), .rst_n(ctrl_rst_n && core_run),
        .s_valid(core_send), .s_ready(core_ready), .s_data(core_data),
        .s_keep(core_keep), .s_last(core_last), .m_valid(core_valid), .m_ready(core_receive),
        .m_digest(core_digest), .error(core_error)
    );

    always @(posedge clk or negedge ctrl_rst_n) begin
        if (!ctrl_rst_n) begin
            reg_rvalid <= 0;
            reg_rdata <= 0;
            cfg_length <= 0;
            cfg_source <= 0;
            cfg_result <= 0;
            cfg_ddr <= 0;
            cfg_mode <= 0;
        end else begin
            reg_rvalid <= reg_read;
            if (reg_read) begin
                case (reg_addr)
                    18'h00000: reg_rdata <= MAGIC;
                    18'h00001: reg_rdata <= {ROLE_VERSION, ROLE_ID};
                    18'h00002: reg_rdata <= {32'd0, role_status};
                    18'h00004: reg_rdata <= cfg_length;
                    18'h00005: reg_rdata <= cfg_source;
                    18'h00006: reg_rdata <= cfg_result;
                    18'h00007: reg_rdata <= cfg_ddr;
                    18'h00008: reg_rdata <= cfg_mode;
                    18'h00009: reg_rdata <= {47'd0, accepted_bytes};
                    18'h0000a: reg_rdata <= elapsed_cycles;
                    18'h0000b: reg_rdata <= {61'd0, error_code};
                    18'h0000c: reg_rdata <= ddr_reads;
                    18'h0000d: reg_rdata <= ddr_writes;
                    18'h0000e: reg_rdata <= pcie_beats;
                    18'h00010: reg_rdata <= digest[255:192];
                    18'h00011: reg_rdata <= digest[191:128];
                    18'h00012: reg_rdata <= digest[127:64];
                    18'h00013: reg_rdata <= digest[63:0];
                    18'h00014: reg_rdata <= {63'd0, soft_ready};
                    default:   reg_rdata <= 0;
                endcase
            end
            if (reg_write && state == IDLE) begin
                case (reg_addr)
                    18'h00004: cfg_length <= reg_wdata;
                    18'h00005: cfg_source <= reg_wdata;
                    18'h00006: cfg_result <= reg_wdata;
                    18'h00007: cfg_ddr <= reg_wdata;
                    18'h00008: cfg_mode <= reg_wdata;
                    default: begin end
                endcase
            end
        end
    end

    wire [16:0] next_host_offset = host_offset + 17'd32;
    always @(posedge clk or negedge ctrl_rst_n) begin
        if (!ctrl_rst_n) begin
            state <= IDLE;
            active_mode <= MODE_HOST;
            active_length <= 0;
            active_source <= 0;
            active_result <= 0;
            active_ddr <= 0;
            ddr_address <= 0;
            digest <= 0;
            core_run <= 0;
            done_sticky <= 0;
            error_sticky <= 0;
            error_code <= ERR_NONE;
            accepted_bytes <= 0;
            elapsed_cycles <= 0;
            ddr_reads <= 0;
            ddr_writes <= 0;
            pcie_beats <= 0;
            host_offset <= 0;
            staged_offset <= 0;
            feed_index <= 0;
            ddr_pending <= 0;
            ddr_pending_write <= 0;
        end else begin
            if (busy)
                elapsed_cycles <= elapsed_cycles + 64'd1;
            if (rx_take || tx_take)
                pcie_beats <= pcie_beats + 64'd1;
            if (ddr_retire || !ddr_available)
                ddr_pending <= 0;
            if (ddr_retire) begin
                if (ddr_pending_write)
                    ddr_writes <= ddr_writes + 64'd1;
                else
                    ddr_reads <= ddr_reads + 64'd1;
            end
            if (ddr_take) begin
                ddr_pending <= 1;
                ddr_pending_write <= ddr_write;
            end

            if (stop_job) begin
                state <= busy ? CANCEL : IDLE;
                core_run <= 0;
                done_sticky <= 0;
                error_sticky <= 1;
                error_code <= abort_command ? ERR_ABORT : core_error ? ERR_CORE : ERR_TRANSPORT;
            end else begin
                case (state)
                    IDLE: if (start_command) begin
                        done_sticky <= 0;
                        if (!descriptor_valid) begin
                            error_sticky <= 1;
                            error_code <= ERR_DESC;
                        end else if ((selected_mode != MODE_SOFT && dma_abort) ||
                                     (cfg_uses_ddr && !ddr_available)) begin
                            error_sticky <= 1;
                            error_code <= ERR_TRANSPORT;
                        end else begin
                            error_sticky <= 0;
                            error_code <= ERR_NONE;
                            active_mode <= selected_mode;
                            active_length <= cfg_length[16:0];
                            active_source <= cfg_source;
                            active_result <= cfg_result;
                            active_ddr <= cfg_ddr[24:0];
                            ddr_address <= cfg_ddr[24:0];
                            digest <= 0;
                            core_run <= 1;
                            accepted_bytes <= 0;
                            elapsed_cycles <= 0;
                            ddr_reads <= 0;
                            ddr_writes <= 0;
                            pcie_beats <= 0;
                            host_offset <= 0;
                            staged_offset <= 0;
                            feed_index <= 0;
                            if (cfg_length == 0 || selected_mode == MODE_SOFT)
                                state <= FEED;
                            else if (selected_mode == MODE_DDR)
                                state <= DDR_READ;
                            else
                                state <= HOST_CMD;
                        end
                    end
                    HOST_CMD: if (dma_cmd_take)
                        state <= HOST_XFER;
                    HOST_XFER: if (dma_retire) begin
                        host_offset <= next_host_offset;
                        if (active_mode == MODE_HOST) begin
                            feed_index <= 0;
                            state <= FEED;
                        end else if (!host_offset[5] && next_host_offset < active_length)
                            state <= HOST_CMD;
                        else
                            state <= DDR_WRITE;
                    end
                    DDR_WRITE, DDR_READ: if (ddr_take)
                        state <= DDR_WAIT;
                    DDR_WAIT: if (ddr_retire) begin
                        ddr_address <= ddr_address + 25'd1;
                        if (!ddr_pending_write) begin
                            feed_index <= 0;
                            state <= FEED;
                        end else if (host_offset >= active_length) begin
                            ddr_address <= active_ddr;
                            state <= DDR_READ;
                        end else begin
                            staged_offset <= staged_offset + 17'd64;
                            state <= HOST_CMD;
                        end
                    end
                    FEED: if (core_send && core_ready) begin
                        accepted_bytes <= accepted_bytes + {14'd0, core_bytes};
                        feed_index <= feed_index + 4'd1;
                        if (core_last)
                            state <= DIGEST_WAIT;
                        else if (active_mode == MODE_HOST && feed_index == 4'd7)
                            state <= HOST_CMD;
                        else if (active_uses_ddr && feed_index == 4'd15)
                            state <= DDR_READ;
                    end
                    DIGEST_WAIT: if (core_valid) begin
                        digest <= core_digest;
                        core_run <= 0;
                        if (active_mode == MODE_SOFT) begin
                            done_sticky <= 1;
                            state <= IDLE;
                        end else
                            state <= RESULT_CMD;
                    end
                    RESULT_CMD: if (dma_cmd_take)
                        state <= RESULT_XFER;
                    RESULT_XFER: if (dma_retire) begin
                        done_sticky <= 1;
                        state <= IDLE;
                    end
                    CANCEL: if (!dma_active && !ddr_pending)
                        state <= IDLE;
                    default: begin
                        state <= CANCEL;
                        core_run <= 0;
                        done_sticky <= 0;
                        error_sticky <= 1;
                        error_code <= ERR_TRANSPORT;
                    end
                endcase
                if (clear_command) begin
                    done_sticky <= 0;
                    error_sticky <= 0;
                    error_code <= ERR_NONE;
                end else if ((start_command && busy) ||
                             (soft_write && busy && state != CANCEL &&
                              active_mode == MODE_SOFT && !soft_ready)) begin
                    error_sticky <= 1;
                    error_code <= ERR_BUSY;
                end
            end
        end
    end
endmodule
