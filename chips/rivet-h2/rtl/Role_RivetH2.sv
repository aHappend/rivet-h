module Role_RivetH2 (
    input wire clk, reset,
    input wire reg_read, reg_write,
    input wire [17:0] reg_addr,
    input wire [63:0] reg_wdata,
    output reg [63:0] reg_rdata,
    output reg reg_rvalid,
    output wire [31:0] role_id, role_version, role_status,

    input wire ddr_clk, ddr_reset, amm_ready,
    output wire amm_read, amm_write,
    output wire [ShellTypes::AVL_ADDR_WIDTH-1:0] amm_address,
    input wire [ShellTypes::AVL_DATA_WIDTH-1:0] amm_readdata,
    output wire [ShellTypes::AVL_DATA_WIDTH-1:0] amm_writedata,
    output wire [ShellTypes::AVL_SIZE-1:0] amm_burstcount,
    output wire [ShellTypes::AVL_BE_WIDTH-1:0] amm_byteenable,
    input wire amm_readdatavalid,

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
    import ShellTypes::*;

    localparam [63:0] MAGIC = 64'h5249_5645_545f_4832;
    localparam [31:0] ROLE_ID = 32'h0002_5249, ROLE_VERSION = 32'h0002_0000;
    localparam [63:0] MAX_JOB_BYTES = 64'h03ff_ffe0;
    localparam [2:0] IDLE = 3'd0, FEED = 3'd1, DIGEST_WAIT = 3'd2,
                     DDR_WRITE = 3'd3, DDR_WAIT = 3'd4, DMA_WRITE = 3'd5,
                     DMA_WAIT = 3'd6, CLEANUP = 3'd7;
    localparam [2:0] CANCEL = 3'd5;
    localparam [3:0] INVALID_WRITE = 4'd1, MAILBOX_FULL = 4'd2,
                     BUSY_WRITE = 4'd3, BAD_DESCRIPTOR = 4'd4,
                     EARLY_ACK = 4'd5, CORE_FAULT = 4'd6,
                     CANCELLED = 4'd7, BUS_RESET = 4'd8,
                     BUS_TIMEOUT = 4'd9, DMA_ERROR = 4'd10;

    wire core_hold;
    rivet_h2_reset u_core_release (.clk(clk), .async_reset(reset), .reset(core_hold));
    assign role_id = ROLE_ID;
    assign role_version = ROLE_VERSION;

    reg [2:0] state;
    reg [63:0] source_config, address_config, length_config, destination_config;
    reg [1:0] job_source;
    reg [30:0] fetch_address;
    reg [25:0] fetch_left, hash_left;
    reg [24:0] result_line;
    reg [511:0] source_word_data /* synthesis preserve */;
    reg [4:0] source_words;
    reg [255:0] result_bytes;

    reg [63:0] elapsed_cycles, accepted_bytes;
    reg [3:0] transport_error;
    reg transport_done, session_open, count_running, programmed_armed;
    reg command_pending, ingress_pending, cancel_pending;
    reg [2:0] command_op;
    reg [1535:0] context_staging, command_context;
    reg [37:0] ingress_payload;
    reg [23:0] bus_wait_cycles;

    wire ddr_ready, ddr_online, ddr_idle, ddr_read_valid, ddr_write_done;
    wire dma_ready, dma_idle, dma_read_valid, dma_write_done, dma_error;
    wire [511:0] ddr_read_data;
    wire [127:0] dma_read_data;
    wire adapters_idle = ddr_idle && dma_idle;
    wire bulk_active = (state != IDLE) && (state != CLEANUP);
    wire busy = session_open || programmed_armed || command_pending || ingress_pending ||
                cancel_pending || (state != IDLE);
    wire cancel_write = reg_write && (reg_addr == 18'h04) && (reg_wdata == 64'd5);
    wire [2:0] cmd_op = cancel_pending ? CANCEL : command_op;
    wire cmd_valid = cancel_pending || (command_pending && !cancel_write && (state == IDLE));
    wire s_ready, k_ready, m_valid, ctx_valid, core_error, cmd_ready;
    wire [255:0] m_digest;
    wire [1535:0] ctx_data;
    wire public_digest = m_valid && !bulk_active && !cancel_pending;
    wire configuration_locked = busy || m_valid || ctx_valid || core_error;

    // The aligned result line, including all 64 reserved bytes, must fit in Bank A
    // even when the numeric source address comes from host DMA space.
    wire [31:0] source_end = {1'b0, address_config[30:0]} + {6'd0, length_config[25:0]};
    wire [24:0] aligned_line = source_end[30:6] + {24'd0, |source_end[5:0]};
    wire descriptor_legal = (source_config == 0) ||
        ((source_config <= 64'd2) && (length_config <= MAX_JOB_BYTES) &&
         (address_config[63:31] == 0) && (source_end <= 32'h7fff_ffc0) &&
         (address_config[4:0] == 0) && ((source_config != 1) || !address_config[5]) &&
         (destination_config[4:0] == 0));
    wire start_eligible = (state == IDLE) && !programmed_armed && !command_pending &&
                          !ingress_pending && !cancel_pending && !m_valid && !ctx_valid &&
                          !core_error && (transport_error == 0) && s_ready && cmd_ready &&
                          ((source_config == 0) || (adapters_idle && ddr_online && !dma_abort));

    reg [3:0] write_error;
    wire write_is_context = (reg_addr >= 18'h40) && (reg_addr <= 18'h57);
    always @* begin
        write_error = 4'd0;
        if (reg_write && !cancel_write) begin
            case (reg_addr)
                18'h04: begin
                    if (reg_wdata[63:3] != 0)
                        write_error = INVALID_WRITE;
                    else if (command_pending || cancel_pending)
                        write_error = MAILBOX_FULL;
                    else if ((state != IDLE) || programmed_armed)
                        write_error = BUSY_WRITE;
                end
                18'h05: begin
                    if (reg_wdata[63:38] != 0)
                        write_error = INVALID_WRITE;
                    else if (ingress_pending || cancel_pending)
                        write_error = MAILBOX_FULL;
                    else if (state != IDLE)
                        write_error = BUSY_WRITE;
                end
                18'h06: begin
                    if (reg_wdata[63:2] != 0)
                        write_error = INVALID_WRITE;
                    else if ((reg_wdata[0] && !public_digest) || (reg_wdata[1] && !ctx_valid))
                        write_error = EARLY_ACK;
                end
                18'h07: begin
                    if (reg_wdata != 64'd1)
                        write_error = INVALID_WRITE;
                    else if (!descriptor_legal)
                        write_error = BAD_DESCRIPTOR;
                    else if (!start_eligible)
                        write_error = BUSY_WRITE;
                end
                18'h08, 18'h09, 18'h0a, 18'h0b: begin
                    if (configuration_locked)
                        write_error = BUSY_WRITE;
                    else if ((reg_addr == 18'h08) && (reg_wdata > 64'd2))
                        write_error = BAD_DESCRIPTOR;
                end
                default: begin
                    if (!write_is_context)
                        write_error = INVALID_WRITE;
                    else if ((state != IDLE) || programmed_armed || command_pending || cancel_pending)
                        write_error = BUSY_WRITE;
                end
            endcase
        end
    end

    wire bus_waiting = ((state == FEED) && (source_words == 0) && (hash_left != 0)) ||
                       (state == DDR_WRITE) || (state == DDR_WAIT) ||
                       (state == DMA_WRITE) || (state == DMA_WAIT);
    wire bus_timeout = bus_waiting && (&bus_wait_cycles);
    wire bulk_failure = bulk_active &&
        ((write_error != 0) || core_error || !ddr_online || dma_abort || dma_error || bus_timeout);
    wire stopping = core_hold || cancel_pending || cancel_write || bulk_failure;
    wire normal_write = reg_write && !stopping && (write_error == 0);
    wire ack_digest = normal_write && (reg_addr == 18'h06) && reg_wdata[0];
    wire ack_context = normal_write && (reg_addr == 18'h06) && reg_wdata[1];
    wire ingress_valid = ingress_pending && (state == IDLE) && !stopping;
    wire bulk_valid = (state == FEED) && !stopping && ((source_words != 0) || (hash_left == 0));
    wire [2:0] bulk_bytes = hash_left >= 26'd4 ? 3'd4 : {1'b0, hash_left[1:0]};
    wire [3:0] bulk_keep = 4'hf << (3'd4 - bulk_bytes);
    wire [31:0] bulk_data = (hash_left == 0) ? 32'd0 :
        {source_word_data[7:0], source_word_data[15:8],
         source_word_data[23:16], source_word_data[31:24]};
    wire bulk_fire = bulk_valid && s_ready;
    wire bulk_last = hash_left <= 26'd4;
    wire ingress_fire = ingress_valid && (ingress_payload[37] ? k_ready : s_ready);
    reg [2:0] programmed_bytes;
    always @* begin
        case (ingress_payload[35:32])
            4'b1000: programmed_bytes = ingress_payload[36] ? 3'd1 : 3'd0;
            4'b1100: programmed_bytes = ingress_payload[36] ? 3'd2 : 3'd0;
            4'b1110: programmed_bytes = ingress_payload[36] ? 3'd3 : 3'd0;
            4'b1111: programmed_bytes = 3'd4;
            default: programmed_bytes = 3'd0;
        endcase
    end

    rivet_h2_top #(.PARTIAL_BEATS(0)) u_rivet_h2_top (
        .clk(clk), .rst_n(!core_hold),
        .s_valid(bulk_valid || (ingress_valid && !ingress_payload[37])), .s_ready(s_ready),
        .s_data(bulk_valid ? bulk_data : ingress_payload[31:0]),
        .s_keep(bulk_valid ? bulk_keep : ingress_payload[35:32]),
        .s_last(bulk_valid ? bulk_last : ingress_payload[36]),
        .m_valid(m_valid), .m_ready(ack_digest), .m_digest(m_digest), .error(core_error),
        .k_valid(ingress_valid && ingress_payload[37]), .k_ready(k_ready),
        .k_data(ingress_payload[31:0]), .k_keep(ingress_payload[35:32]), .k_last(ingress_payload[36]),
        .cmd_valid(cmd_valid), .cmd_op(cmd_op), .cmd_context(command_context), .cmd_ready(cmd_ready),
        .ctx_valid(ctx_valid), .ctx_data(ctx_data), .ctx_ready(ack_context)
    );

    wire [7:0] status = core_hold ? 8'd0 :
        {transport_done && (transport_error == 0) && !core_error,
         (transport_error != 0),
         (state == IDLE) && !programmed_armed && !command_pending && !cancel_pending && cmd_ready,
         (state == IDLE) && !ingress_pending && !cancel_pending && (k_ready || s_ready),
         core_error, ctx_valid, public_digest, busy};
    assign role_status = {24'd0, status};

    wire [1535:0] context_read = ctx_valid ? ctx_data : context_staging;
    wire [255:0] digest_read = (bulk_active || cancel_pending) ? 256'd0 : m_digest;
    wire [10:0] context_offset = {reg_addr[4:0], 6'b0};
    always @(posedge clk or posedge core_hold) begin
        if (core_hold) begin
            reg_rvalid <= 1'b0;
            reg_rdata <= 64'd0;
        end else begin
            reg_rvalid <= reg_read;
            reg_rdata <= 64'd0;
            if (reg_read) begin
                case (reg_addr)
                    18'h00: reg_rdata <= MAGIC;
                    18'h01: reg_rdata <= {32'd0, ROLE_ID};
                    18'h02: reg_rdata <= {32'd0, ROLE_VERSION};
                    18'h03: reg_rdata <= {56'd0, status};
                    18'h04: reg_rdata <= {61'd0, command_op};
                    18'h08: reg_rdata <= source_config;
                    18'h09: reg_rdata <= address_config;
                    18'h0a: reg_rdata <= length_config;
                    18'h0b: reg_rdata <= destination_config;
                    18'h0c: reg_rdata <= elapsed_cycles;
                    18'h0d: reg_rdata <= accepted_bytes;
                    18'h0e: reg_rdata <= {60'd0, transport_error};
                    18'h10: reg_rdata <= digest_read[255:192];
                    18'h11: reg_rdata <= digest_read[191:128];
                    18'h12: reg_rdata <= digest_read[127:64];
                    18'h13: reg_rdata <= digest_read[63:0];
                    default: if (write_is_context)
                        reg_rdata <= context_read[11'd1535-context_offset -: 64];
                endcase
            end
        end
    end

    wire [8:0] ddr_window = (fetch_address[11:8] == 4'hf) ?
                            9'd256 - {1'b0, fetch_address[7:0]} : 9'd256;
    wire [8:0] ddr_span = fetch_left > {17'd0, ddr_window} ? ddr_window : fetch_left[8:0];
    wire [2:0] ddr_lines = ddr_span[8:6] + {2'd0, |ddr_span[5:0]};
    wire [7:0] dma_window = (fetch_address[11:7] == 5'h1f) ?
                            8'd128 - {1'b0, fetch_address[6:0]} : 8'd128;
    wire [7:0] dma_span = fetch_left > {18'd0, dma_window} ? dma_window : fetch_left[7:0];
    wire [7:0] dma_read_bytes = {dma_span[7:5] + {2'd0, |dma_span[4:0]}, 5'd0};
    wire [8:0] fetch_span = (job_source == 1) ? ddr_span : {1'b0, dma_span};
    wire need_fetch = (state == FEED) && (fetch_left != 0);
    wire ddr_request = !stopping && (((job_source == 1) && need_fetch) || (state == DDR_WRITE));
    wire dma_request = !stopping && (((job_source == 2) && need_fetch) || (state == DMA_WRITE));
    wire ddr_take_request = ddr_request && ddr_ready;
    wire dma_take_request = dma_request && dma_ready;
    wire refill = (state == FEED) && !stopping && (hash_left != 0) &&
                  ((source_words == 0) || ((source_words == 1) && bulk_fire && !bulk_last));
    wire refill_ddr = refill && (job_source == 1) && ddr_read_valid;
    wire refill_dma = refill && (job_source == 2) && dma_read_valid;
    wire ddr_read_ready = (state != FEED) || (refill && (job_source == 1));
    wire dma_read_ready = (state != FEED) || (refill && (job_source == 2));
    wire bus_progress = ddr_take_request || dma_take_request ||
                        (ddr_read_valid && ddr_read_ready) || (dma_read_valid && dma_read_ready) ||
                        ddr_write_done || dma_write_done ||
                        (dma_rx_valid && dma_rx_ready) || dma_cpl_valid;

    rivet_h2_ddr u_ddr (
        .clk(clk), .ddr_clk(ddr_clk), .ddr_reset(ddr_reset),
        .request_valid(ddr_request), .request_ready(ddr_ready), .online(ddr_online), .idle(ddr_idle),
        .request_write(state == DDR_WRITE),
        .request_address({{(AVL_ADDR_WIDTH-25){1'b0}},
                          (state == DDR_WRITE) ? result_line : fetch_address[30:6]}),
        .request_lines((state == DDR_WRITE) ? 3'd1 : ddr_lines), .request_data(result_bytes),
        .read_valid(ddr_read_valid), .read_data(ddr_read_data), .read_ready(ddr_read_ready),
        .write_done(ddr_write_done),
        .amm_ready(amm_ready), .amm_read(amm_read), .amm_write(amm_write),
        .amm_address(amm_address), .amm_readdata(amm_readdata), .amm_writedata(amm_writedata),
        .amm_burstcount(amm_burstcount), .amm_byteenable(amm_byteenable),
        .amm_readdatavalid(amm_readdatavalid)
    );
    rivet_h2_dma u_dma (
        .clk(clk), .reset(core_hold), .request_valid(dma_request), .request_ready(dma_ready),
        .idle(dma_idle), .error(dma_error), .request_write(state == DMA_WRITE),
        .request_address((state == DMA_WRITE) ? destination_config : {33'd0, fetch_address}),
        .request_bytes((state == DMA_WRITE) ? 8'd32 : dma_read_bytes), .request_data(result_bytes),
        .read_valid(dma_read_valid), .read_data(dma_read_data), .read_ready(dma_read_ready),
        .write_done(dma_write_done),
        .dma_cmd_valid(dma_cmd_valid), .dma_cmd_write(dma_cmd_write), .dma_cmd_ready(dma_cmd_ready),
        .dma_cmd_addr(dma_cmd_addr), .dma_cmd_bytes(dma_cmd_bytes),
        .dma_cpl_valid(dma_cpl_valid), .dma_cpl_error(dma_cpl_error),
        .dma_cpl_ready(dma_cpl_ready), .dma_abort(dma_abort),
        .dma_tx_valid(dma_tx_valid), .dma_tx_last(dma_tx_last), .dma_tx_ready(dma_tx_ready),
        .dma_tx_data(dma_tx_data), .dma_tx_keep(dma_tx_keep),
        .dma_rx_valid(dma_rx_valid), .dma_rx_last(dma_rx_last), .dma_rx_ready(dma_rx_ready),
        .dma_rx_data(dma_rx_data), .dma_rx_keep(dma_rx_keep)
    );

    always @(posedge clk) begin
        if (refill_ddr)
            source_word_data <= ddr_read_data;
        else if (refill_dma)
            source_word_data <= {384'd0, dma_read_data};
        else if (bulk_fire)
            source_word_data <= {32'd0, source_word_data[511:32]};
    end

    integer staging_word, digest_lane;
    always @(posedge clk or posedge core_hold) begin
        if (core_hold) begin
            state <= CLEANUP;
            source_config <= 64'd0;
            address_config <= 64'd0;
            length_config <= 64'd0;
            destination_config <= 64'd0;
            job_source <= 2'd0;
            fetch_address <= 31'd0;
            fetch_left <= 26'd0;
            hash_left <= 26'd0;
            result_line <= 25'd0;
            source_words <= 5'd0;
            result_bytes <= 256'd0;
            elapsed_cycles <= 64'd0;
            accepted_bytes <= 64'd0;
            transport_error <= 4'd0;
            transport_done <= 1'b0;
            session_open <= 1'b0;
            count_running <= 1'b0;
            programmed_armed <= 1'b0;
            command_pending <= 1'b0;
            ingress_pending <= 1'b0;
            cancel_pending <= 1'b0;
            command_op <= 3'd0;
            context_staging <= 1536'd0;
            command_context <= 1536'd0;
            ingress_payload <= 38'd0;
            bus_wait_cycles <= 24'd0;
        end else begin
            if (!bus_waiting || bus_progress || stopping)
                bus_wait_cycles <= 24'd0;
            else
                bus_wait_cycles <= bus_wait_cycles + 24'd1;
            if (count_running)
                elapsed_cycles <= elapsed_cycles + 64'd1;
            if (write_error != 0) begin
                transport_done <= 1'b0;
                if (transport_error == 0)
                    transport_error <= write_error;
            end

            if (command_pending && cmd_valid && cmd_ready && !cancel_pending) begin
                command_pending <= 1'b0;
                if ((command_op <= 3'd2) || (command_op == 3'd4)) begin
                    session_open <= 1'b1;
                    transport_done <= 1'b0;
                    accepted_bytes <= 64'd0;
                    elapsed_cycles <= 64'd0;
                    count_running <= 1'b0;
                end
            end
            if (ingress_fire) begin
                ingress_pending <= 1'b0;
                session_open <= 1'b1;
                if (!ingress_payload[37]) begin
                    accepted_bytes <= accepted_bytes + {61'd0, programmed_bytes};
                    count_running <= 1'b1;
                end
            end
            if (core_error && !bulk_active) begin
                count_running <= 1'b0;
                transport_done <= 1'b0;
            end
            if (public_digest && count_running) begin
                count_running <= 1'b0;
                programmed_armed <= 1'b0;
                transport_done <= (transport_error == 0) && (write_error == 0);
            end
            if (ack_digest) begin
                session_open <= 1'b0;
                transport_done <= 1'b0;
            end

            case (state)
                CLEANUP: if (adapters_idle && !cancel_pending)
                    state <= IDLE;
                FEED: begin
                    if (ddr_take_request || dma_take_request) begin
                        fetch_left <= fetch_left - {17'd0, fetch_span};
                        fetch_address <= fetch_address + {22'd0, fetch_span};
                    end
                    if (bulk_fire) begin
                        accepted_bytes <= accepted_bytes + {61'd0, bulk_bytes};
                        hash_left <= hash_left - {23'd0, bulk_bytes};
                        if (bulk_last) begin
                            source_words <= 5'd0;
                            state <= DIGEST_WAIT;
                        end else begin
                            source_words <= source_words - 5'd1;
                        end
                    end
                    if (refill_ddr)
                        source_words <= 5'd16;
                    else if (refill_dma)
                        source_words <= 5'd4;
                end
                DIGEST_WAIT: if (m_valid) begin
                    for (digest_lane = 0; digest_lane < 32; digest_lane = digest_lane + 1)
                        result_bytes[digest_lane*8 +: 8] <= m_digest[255-digest_lane*8 -: 8];
                    state <= DDR_WRITE;
                end
                DDR_WRITE: if (ddr_take_request)
                    state <= DDR_WAIT;
                DDR_WAIT: if (ddr_write_done)
                    state <= DMA_WRITE;
                DMA_WRITE: if (dma_take_request)
                    state <= DMA_WAIT;
                DMA_WAIT: if (dma_write_done) begin
                    state <= IDLE;
                    count_running <= 1'b0;
                    transport_done <= 1'b1;
                end
                default: begin end
            endcase

            if (normal_write) begin
                case (reg_addr)
                    18'h04: begin
                        command_op <= reg_wdata[2:0];
                        command_pending <= 1'b1;
                        if (reg_wdata[2:0] == 3'd4)
                            command_context <= context_staging;
                    end
                    18'h05: begin
                        ingress_payload <= reg_wdata[37:0];
                        ingress_pending <= 1'b1;
                    end
                    18'h07: begin
                        job_source <= source_config[1:0];
                        fetch_address <= address_config[30:0];
                        fetch_left <= length_config[25:0];
                        hash_left <= length_config[25:0];
                        result_line <= aligned_line;
                        source_words <= 5'd0;
                        accepted_bytes <= 64'd0;
                        elapsed_cycles <= 64'd0;
                        count_running <= 1'b1;
                        transport_done <= 1'b0;
                        session_open <= 1'b1;
                        if (source_config == 0)
                            programmed_armed <= 1'b1;
                        else
                            state <= FEED;
                    end
                    18'h08: source_config <= reg_wdata;
                    18'h09: address_config <= reg_wdata;
                    18'h0a: length_config <= reg_wdata;
                    18'h0b: destination_config <= reg_wdata;
                    default: begin
                        for (staging_word = 0; staging_word < 24; staging_word = staging_word + 1)
                            if (reg_addr == 18'h40 + 18'(staging_word))
                                context_staging[1535-staging_word*64 -: 64] <= reg_wdata;
                    end
                endcase
            end

            if (cancel_write || cancel_pending || bulk_failure) begin
                state <= CLEANUP;
                cancel_pending <= cancel_write || bulk_failure;
                command_pending <= 1'b0;
                ingress_pending <= 1'b0;
                command_op <= 3'd0;
                command_context <= 1536'd0;
                ingress_payload <= 38'd0;
                source_words <= 5'd0;
                result_bytes <= 256'd0;
                session_open <= 1'b0;
                programmed_armed <= 1'b0;
                transport_done <= 1'b0;
                count_running <= 1'b0;
                if (cancel_write) begin
                    if ((transport_error == 0) && (bulk_active || !adapters_idle))
                        transport_error <= CANCELLED;
                    else if (!bulk_active && adapters_idle)
                        transport_error <= 4'd0;
                    elapsed_cycles <= 64'd0;
                    accepted_bytes <= 64'd0;
                end else if (bulk_failure && (transport_error == 0) && (write_error == 0)) begin
                    if (dma_error)
                        transport_error <= DMA_ERROR;
                    else if (!ddr_online || dma_abort)
                        transport_error <= BUS_RESET;
                    else if (bus_timeout)
                        transport_error <= BUS_TIMEOUT;
                    else
                        transport_error <= CORE_FAULT;
                end
            end
        end
    end
endmodule
