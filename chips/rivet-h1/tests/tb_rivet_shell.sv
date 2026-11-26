`timescale 1ns/1ps
module tb_rivet_shell;
    logic clk = 0, pclk = 0, dclk = 0;
    always #5 clk = ~clk;
    initial begin #0.125; forever #7 pclk = ~pclk; end
    initial begin #0.375; forever #11 dclk = ~dclk; end

    logic reset = 1, p_reset = 1, d_reset = 1;
    logic reg_read = 0, reg_write = 0;
    logic [17:0] addr = 0;
    logic [63:0] wdata = 0;
    wire [63:0] rdata;
    wire rvalid;
    wire [31:0] role_id, role_version, role_status;
    logic dready = 0, drvalid = 0;
    wire dread, dwrite;
    wire [25:0] daddr;
    wire [6:0] dburst;
    wire [63:0] dmask;
    logic [511:0] drdata = 0;
    wire [511:0] dwdata;
    logic rdack = 0, rdpush = 0, wrack = 0, wrpop = 0, wrdone = 0;
    wire rdreq, wrreq, rdfull;
    wire [25:0] rdbytes, wrbytes;
    wire [63:0] rdaddr, wraddr;
    logic [255:0] rddata = 0;
    wire [255:0] wrdata;

    SoftShell dut (
        .pcie_refclk(pclk), .pcie_pinrst_n(!p_reset), .nic_refclk(1'b0), .tor_refclk(1'b0),
        .clk_100(clk), .rst_100(reset), .role_id_out(role_id), .role_version_out(role_version),
        .role_status_out(role_status),
        .asl_id_out(), .asl_version_out(), .asl_status_out(),
        .aslregA_read_in(reg_read), .aslregA_write_in(reg_write), .aslregA_addr_in(addr),
        .aslregA_wrdata_in(wdata), .aslregA_rddata_out(rdata), .aslregA_rdvalid_out(rvalid),
        .aslregB_read_in(1'b0), .aslregB_write_in(1'b0), .aslregB_addr_in('0), .aslregB_wrdata_in('0),
        .aslregB_rddata_out(), .aslregB_rdvalid_out(), .shellreg_read_out(), .shellreg_write_out(),
        .shellreg_addr_out(), .shellreg_wrdata_out(), .use_asl_network_out(),
        .shellreg_rddata_in('0), .shellreg_rdvalid_in(1'b0), .asl_network_active_in(1'b0),
        .nic_clk(1'b0), .nic_rst(1'b1), .tor_clk(1'b0), .tor_rst(1'b1), .nic_rx_in('0), .tor_rx_in('0),
        .nic_rx_valid_in(1'b0), .nic_rx_error_in(1'b0), .nic_rx_fcs_error_in(1'b0), .nic_rx_fcs_valid_in(1'b0),
        .tor_rx_valid_in(1'b0), .tor_rx_error_in(1'b0), .tor_rx_fcs_error_in(1'b0), .tor_rx_fcs_valid_in(1'b0),
        .nic_tx_out(), .tor_tx_out(), .nic_tx_valid_out(), .tor_tx_valid_out(),
        .nic_tx_ready_in(1'b0), .tor_tx_ready_in(1'b0),
        .ammA_clk(dclk), .ammA_rst(d_reset), .ammA_ready_in(dready),
        .ammA_read_out(dread), .ammA_write_out(dwrite), .ammA_address_out(daddr),
        .ammA_readdata_in(drdata), .ammA_writedata_out(dwdata), .ammA_burstcount_out(dburst),
        .ammA_byteenable_out(dmask), .ammA_readdatavalid_in(drvalid),
        .ammB_clk(dclk), .ammB_rst(1'b1), .ammB_ready_in(1'b0), .ammB_readdata_in('0),
        .ammB_readdatavalid_in(1'b0),
        .ammB_read_out(), .ammB_write_out(), .ammB_address_out(), .ammB_writedata_out(),
        .ammB_burstcount_out(), .ammB_byteenable_out(),
        .pcieA_clk(pclk), .pcieA_rst(p_reset), .pcieB_clk(pclk), .pcieB_rst(1'b1),
        .pcieA_intack_in(1'b0), .pcieB_intack_in(1'b0), .pcieA_intmax_in('0), .pcieB_intmax_in('0),
        .pcieA_intaux_read_in(1'b0), .pcieB_intaux_read_in(1'b0),
        .pcieA_intreq_out(), .pcieB_intreq_out(), .pcieA_intmsi_out(), .pcieB_intmsi_out(),
        .pcieA_intaux_out(), .pcieB_intaux_out(),
        .pcieA_wrack_in(wrack), .pcieB_wrack_in(1'b0), .pcieA_wrbytes_out(wrbytes),
        .pcieA_wraddr_out(wraddr), .pcieA_wrreq_out(wrreq), .pcieA_wrdata_out(wrdata),
        .pcieA_wrdata_rden_in(wrpop), .pcieA_wrdone_in(wrdone), .pcieB_wrdata_rden_in(1'b0), .pcieB_wrdone_in(1'b0),
        .pcieA_rdack_in(rdack), .pcieB_rdack_in(1'b0), .pcieA_rdbytes_out(rdbytes),
        .pcieA_rdaddr_out(rdaddr), .pcieA_rdreq_out(rdreq), .pcieA_rddata_in(rddata), .pcieB_rddata_in('0),
        .pcieA_rddata_wren_in(rdpush), .pcieB_rddata_wren_in(1'b0), .pcieA_rddata_afull_out(rdfull),
        .pcieB_wrreq_out(), .pcieB_wrbytes_out(), .pcieB_wraddr_out(), .pcieB_wrdata_out(),
        .pcieB_rdreq_out(), .pcieB_rdbytes_out(), .pcieB_rdaddr_out(), .pcieB_rddata_afull_out()
    );

    byte unsigned message[65536], memory[65536];
    logic [31:0] raw_beats[16384];
    int job = -1, size = 0, mode = 3, n_host, n_ddr;
    logic [255:0] digest_expected = 0, native_digest = 0;
    logic [63:0] source_base = 64'hfe0, result_base = 64'h200020;
    logic [25:0] ddr_base = 26'h13;
    bit allow_native = 0, allow_result = 0;
    bit hold_rx = 0, hold_done = 0, hold_ddr = 0, inject_fault = 0;
    int host_reads, host_data, host_writes, host_pops, host_done, ddr_reads, ddr_writes, ddr_data;
    int rx_same, rx_delayed, done_same, done_delayed, ddr_same, ddr_delayed, p_stalls, d_stalls;
    int role_reads, role_writes, role_rx, role_tx, role_cpl;

    function automatic logic [255:0] host_word(input int offset);
        for (int i = 0; i < 32; i++)
            host_word[8*i+:8] = offset + i < size ? message[offset+i] : 8'hd9;
    endfunction

    function automatic logic [511:0] ddr_word(input int offset);
        for (int i = 0; i < 64; i++) ddr_word[8*i+:8] = memory[offset+i];
    endfunction

    initial begin : host
        int ticks = 0, rx_offset = -1, rx_at = -1, pop_at = -1, done_at = -1;
        bit rd_stalled = 0, wr_stalled = 0, fault_cycle;
        logic [63:0] saved_read, saved_write;
        forever begin
            @(negedge pclk);
            ticks++;
            rdack = 0; rdpush = 0; wrack = 0; wrpop = 0; wrdone = 0;
            fault_cycle = inject_fault;
            if (reset || p_reset) begin
                rx_offset = -1; pop_at = -1; done_at = -1;
                rd_stalled = 0; wr_stalled = 0;
            end else begin
                if (rdreq && ticks % 5 == 0) begin
                    rdack = 1;
                    if (rx_offset != -1) $fatal(1, "Overlapping native reads");
                    rx_offset = 32 * host_reads;
                    rx_at = ticks + (host_reads % 2 == 0 ? 0 : 6);
                end
                if (rx_offset != -1 && ticks >= rx_at && !rdfull && !hold_rx) begin
                    rddata = host_word(rx_offset);
                    rdpush = 1;
                end
                if (wrreq && ticks % 7 == 0) begin
                    wrack = 1;
                    if (pop_at != -1 || done_at != -1) $fatal(1, "Overlapping native writes");
                    pop_at = ticks + (job % 2 == 0 ? 0 : 7);
                end
                if (pop_at != -1 && ticks >= pop_at) begin
                    wrpop = 1;
                    done_at = ticks + (job % 2 == 0 ? 0 : 13);
                end
                wrdone = fault_cycle || (done_at != -1 && ticks >= done_at && !hold_done);
            end
            @(posedge pclk);
            if (!reset && !p_reset) begin
                if (rd_stalled && (!rdreq || rdaddr != saved_read || rdbytes != 32))
                    $fatal(1, "PCIe read changed under backpressure");
                if (wr_stalled && (!wrreq || wraddr != saved_write || wrbytes != 32))
                    $fatal(1, "PCIe write changed under backpressure");
                rd_stalled = rdreq && !rdack;
                wr_stalled = wrreq && !wrack;
                saved_read = rdaddr;
                saved_write = wraddr;
                if (rd_stalled || wr_stalled) p_stalls++;
                if (rdreq && (!allow_native || host_reads >= n_host || rdbytes != 32 ||
                    rdaddr != source_base + 64'(32 * host_reads)))
                    $fatal(1, "Unexpected native read job=%0d mode=%0d idx=%0d address=%h bytes=%d",
                           job, mode, host_reads, rdaddr, rdbytes);
                if (wrreq && (!allow_native || !allow_result || host_writes != 0 ||
                    wrbytes != 32 || wraddr != result_base || host_data != n_host || ddr_data != n_ddr))
                    $fatal(1, "Unexpected/early native result job=%0d mode=%0d addr=%h bytes=%d",
                           job, mode, wraddr, wrbytes);
                if (rdack) host_reads++;
                if (rdpush) begin
                    if (rdack) rx_same++; else rx_delayed++;
                    host_data++;
                    rx_offset = -1;
                end
                if (wrack) host_writes++;
                if (wrpop) begin
                    for (int i = 0; i < 32; i++) native_digest[255-8*i-:8] = wrdata[8*i+:8];
                    if (native_digest !== digest_expected)
                        $fatal(1, "Native result job=%0d expected %h observed %h", job, digest_expected, native_digest);
                    host_pops++;
                    pop_at = -1;
                end
                if (wrdone && !fault_cycle) begin
                    if (host_pops != 1) $fatal(1, "Result completed without the actual data beat");
                    if (wrpop) done_same++; else done_delayed++;
                    host_done++;
                    done_at = -1;
                end
            end
        end
    end

    initial begin : ddr
        int ticks = 0, at_tick = -1, returned_offset = -1;
        bit stalled = 0;
        logic [609:0] saved;
        forever begin
            @(negedge dclk);
            ticks++;
            drvalid = 0;
            dready = !d_reset && ticks % 4 == 0;
            if (d_reset) begin
                at_tick = -1; returned_offset = -1;
                stalled = 0;
            end else begin
                if (dread && dready && !hold_ddr) begin
                    if (returned_offset != -1) $fatal(1, "DDR read without response reservation");
                    returned_offset = 64 * ddr_reads;
                    at_tick = ticks + (ddr_reads % 2 == 0 ? 0 : 5);
                end else if (dread && dready) begin
                    if (returned_offset != -1) $fatal(1, "Overlapping DDR read");
                    returned_offset = 64 * ddr_reads;
                    at_tick = ticks + 5;
                end
                if (returned_offset != -1 && ticks >= at_tick && !hold_ddr) begin
                    drdata = ddr_word(returned_offset);
                    drvalid = 1;
                end
            end
            @(posedge dclk);
            if (!d_reset) begin
                if (stalled && (!(dread || dwrite) || {dwrite,daddr,dburst,dmask,dwdata} !== saved))
                    $fatal(1, "DDR request changed under waitrequest");
                stalled = (dread || dwrite) && !dready;
                saved = {dwrite,daddr,dburst,dmask,dwdata};
                if (stalled) d_stalls++;
                if (dread || dwrite) begin
                    if (!allow_native || dburst != 1 || (dread && dwrite))
                        $fatal(1, "Unexpected DDR request job=%0d mode=%0d", job, mode);
                    if (dwrite) begin
                        if (mode != 1 || ddr_writes >= n_ddr || daddr != ddr_base + 26'(ddr_writes) ||
                            host_data < ((ddr_writes+1)*2 > n_host ? n_host : (ddr_writes+1)*2))
                            $fatal(1, "Unexpected DDR write job=%0d word=%0d addr=%h", job, ddr_writes, daddr);
                        for (int i = 0; i < 64; i++) begin
                            if (dmask[i] !== (64*ddr_writes+i < size))
                                $fatal(1, "DDR write mask job=%0d word=%0d lane=%0d", job, ddr_writes, i);
                            if (dmask[i] && dwdata[8*i+:8] !== message[64*ddr_writes+i])
                                $fatal(1, "DDR write data job=%0d word=%0d lane=%0d", job, ddr_writes, i);
                        end
                        if (dready) begin
                            for (int i = 0; i < 64; i++)
                                if (dmask[i]) memory[64*ddr_writes+i] = dwdata[8*i+:8];
                            ddr_writes++;
                        end
                    end else begin
                        if (ddr_reads >= n_ddr || daddr != ddr_base + 26'(ddr_reads) || dmask != '1 ||
                            ddr_writes != (mode == 1 ? n_ddr : 0))
                            $fatal(1, "DDR read address/mask/order job=%0d word=%0d addr=%h", job, ddr_reads, daddr);
                        if (dready) ddr_reads++;
                    end
                end
                if (drvalid) begin
                    if (dread && dready) ddr_same++; else ddr_delayed++;
                    ddr_data++;
                    returned_offset = -1;
                end
            end
        end
    end

    always @(posedge clk) begin : role_monitor
        if (!reset) begin
            if (dut.role_abort && !dut.cpl_ready) $fatal(1, "Abort gated completion readiness");
            if (role_status[1] && allow_native && mode != 3 && host_done != 1)
                $fatal(1, "Role asserted done before native completion");
            if (dut.cmd_valid && dut.cmd_ready) begin
                if (!allow_native || mode == 3 || dut.cmd_bytes != 32)
                    $fatal(1, "Unexpected role command");
                if (dut.cmd_write) begin
                    if (!allow_result || role_writes != 0 || role_reads != n_host || dut.cmd_addr != result_base)
                        $fatal(1, "Unexpected role result command");
                    role_writes++;
                end else begin
                    if (role_reads >= n_host || dut.cmd_addr != source_base + 64'(32*role_reads))
                        $fatal(1, "Unexpected role read command");
                    role_reads++;
                end
            end
            if (dut.rx_valid && dut.rx_ready) begin
                if (!allow_native || role_rx >= 2*n_host || dut.rx_keep != '1 || dut.rx_last != (role_rx % 2 == 1) ||
                    dut.rx_data !== 128'(host_word(32*(role_rx/2)) >> (128*(role_rx%2))))
                    $fatal(1, "Malformed 128-bit role RX beat %0d", role_rx);
                role_rx++;
            end
            if (dut.tx_valid && dut.tx_ready) begin
                if (!allow_native || role_writes != 1 || role_tx >= 2 || dut.tx_keep != '1 ||
                    dut.tx_last != (role_tx == 1)) $fatal(1, "Malformed 128-bit role TX beat %0d", role_tx);
                for (int i = 0; i < 16; i++)
                    if (dut.tx_data[8*i+:8] !== digest_expected[255-8*(16*role_tx+i)-:8])
                        $fatal(1, "Role TX payload mismatch beat=%0d lane=%0d", role_tx, i);
                role_tx++;
            end
            if (dut.cpl_valid && dut.cpl_ready) role_cpl++;
        end
    end

    task automatic mmio(input logic [17:0] a, input bit read, input bit write,
                        input logic [63:0] value, output logic [63:0] observed);
        @(negedge clk);
        addr = a; reg_read = read; reg_write = write; wdata = value;
        #1;
        if (rvalid) $fatal(1, "Read-valid before registered edge");
        @(posedge clk); #1;
        if (rvalid !== read) $fatal(1, "Read-valid at word %h expected %b", a, read);
        observed = rdata;
        @(negedge clk);
        reg_read = 0; reg_write = 0;
    endtask

    task automatic wr(input logic [17:0] a, input logic [63:0] value);
        logic [63:0] ignored;
        mmio(a, 0, 1, value, ignored);
    endtask

    task automatic rd(input logic [17:0] a, output logic [63:0] value);
        mmio(a, 1, 0, '0, value);
    endtask

    task automatic expect_reg(input logic [17:0] a, input logic [63:0] expected);
        logic [63:0] observed;
        rd(a, observed);
        if (observed !== expected)
            $fatal(1, "SoftReg job=%0d mode=%0d word=%h expected=%h got=%h", job, mode, a, expected, observed);
    endtask

    task automatic settle();
        int waits = 0;
        while (role_status[0]) begin
            @(negedge clk);
            waits++;
            if (waits > 400000) $fatal(1, "Role failed to retire job %0d mode=%0d", job, mode);
        end
    endtask

    task automatic start_job(input int selected, input bit result_allowed = 1);
        allow_native = 0;
        wr(3, 4);
        mode = selected;
        n_host = mode < 2 ? (size+31)/32 : 0;
        n_ddr = (mode == 1 || mode == 2) ? (size+63)/64 : 0;
        host_reads = 0; host_data = 0; host_writes = 0; host_pops = 0; host_done = 0;
        ddr_reads = 0; ddr_writes = 0; ddr_data = 0; native_digest = 0;
        role_reads = 0; role_writes = 0; role_rx = 0; role_tx = 0; role_cpl = 0;
        for (int i = 0; i < 64*n_ddr; i++) memory[i] = mode == 2 && i < size ? message[i] : 8'hc7;
        wr(4, 64'(size)); wr(5, source_base); wr(6, result_base); wr(7, 64'(ddr_base)); wr(8, 64'(mode));
        allow_result = result_allowed;
        allow_native = 1;
        wr(3, 1);
        if (role_status !== 1) $fatal(1, "Valid descriptor failed to start job=%0d mode=%0d status=%h",
                                     job, mode, role_status);
    endtask

    task automatic soft_payload(input int from = 0);
        logic [63:0] ready;
        int attempts;
        for (int i = from; i < (size+3)/4; i++) begin
            attempts = 0;
            do begin
                rd('h14, ready);
                attempts++;
                if (attempts > 80 || ready > 1 || (role_status & 1) == 0)
                    $fatal(1, "SoftReg stream did not get ready at beat %0d", i);
            end while (!ready[0]);
            wr('h14, 64'(raw_beats[i]));
        end
    endtask

    task automatic check_success(input bit log_row = 1, input bit busy_error = 0);
        logic [255:0] observed;
        logic [63:0] cycles;
        int n_w, n_p;
        settle();
        expect_reg(2, busy_error ? 6 : 2);
        expect_reg('hb, busy_error ? 2 : 0);
        expect_reg(9, 64'(size));
        rd('ha, cycles);
        n_w = mode == 1 ? n_ddr : 0;
        n_p = mode < 3 ? 1 : 0;
        expect_reg('hc, 64'(n_ddr));
        expect_reg('hd, 64'(n_w));
        expect_reg('he, 64'(2) * (64'(n_p) + 64'(n_host)));
        for (int k = 0; k < 4; k++) rd(18'('h10+k), observed[255-64*k-:64]);
        if (cycles == 0 || observed !== digest_expected ||
            {host_reads,host_data,host_writes,host_pops,host_done,ddr_reads,ddr_writes,ddr_data} !==
            {n_host,n_host,n_p,n_p,n_p,n_ddr,n_w,n_ddr} ||
            role_reads != n_host || role_rx != 2*n_host || role_writes != n_p || role_tx != 2*n_p ||
            role_cpl != n_host+n_p || (mode != 3 && observed !== native_digest))
            $fatal(1, "SoftShell result job=%0d mode=%0d cycles=%0d expected %h observed %h",
                   job, mode, cycles, digest_expected, observed);
        if (mode == 1)
            for (int i = size; i < 64*n_ddr; i++)
                if (memory[i] != 8'hc7) $fatal(1, "DDR write corrupted unselected tail byte %0d", i);
        if (log_row) $display("SHELL_ROW %0d %0d %064h %0d %0d %0d %0d %0d",
                              job, mode, observed, role_status[2], cycles, n_ddr, n_w, 2*(n_p+n_host));
        allow_native = 0;
    endtask

    task automatic invalid(input logic [63:0] length, src, dest, base, sel);
        wr(4,length); wr(5,src); wr(6,dest); wr(7,base); wr(8,sel); wr(3,1);
        expect_reg(2,4); expect_reg('hb,1);
        repeat (40) @(negedge clk);
        expect_reg(2,4);
        wr(3,5);
        expect_reg(2,0);
    endtask

    task automatic wait_native(input int target);
        int ticks = 0;
        while ((target == 0 && host_reads == 0) || (target == 1 && ddr_reads == 0) ||
               (target == 2 && host_pops == 0)) begin
            @(negedge clk);
            ticks++;
            if (ticks > 8000) $fatal(1, "Expected outstanding transport %0d", target);
        end
    endtask

    task automatic check_canceled(input int code);
        settle();
        expect_reg(2,4); expect_reg('hb,64'(code));
        repeat (30) @(negedge clk);
        expect_reg(2,4);
        allow_native = 0;
    endtask

    task automatic pulse_pcie();
        @(negedge pclk); p_reset = 1;
        repeat (5) @(negedge pclk);
        p_reset = 0;
        repeat (16) @(negedge clk);
    endtask

    task automatic pulse_ddr();
        @(negedge dclk); d_reset = 1;
        repeat (5) @(negedge dclk);
        d_reset = 0;
        repeat (16) @(negedge clk);
    endtask

    task automatic protocol_checks();
        logic [63:0] observed;
        expect_reg(0, 64'h52495645545f4831);
        expect_reg(1, 64'h0002000000025248);
        if (role_id != 'h25248 || role_version != 'h20000) $fatal(1, "Role pin identity");
        expect_reg('h3f, 0);
        expect_reg('h10000, 0);
        expect_reg('h20001, 0);
        wr(4, 32);
        mmio(4, 1, 1, 7, observed);
        if (observed != 32) $fatal(1, "Coincident read is not pre-write");
        expect_reg(4, 7);
        invalid(65537, 'h1000, 'h2000, 0, 0);
        invalid(3, 'h1001, 'h2000, 0, 0);
        invalid(3, 'h1000, 'h2008, 0, 2);
        invalid(65, 'h1000, 'h2000, 'h1ffffff, 1);
        invalid(1, 'h1000, 'h2000, 'h2000000, 2);
        invalid(33, 64'hffffffffffffffe0, 'h2000, 0, 0);
        invalid(3, 'h1000, 'h2000, 0, 64'h100000003);
    endtask

    task automatic race_checks();
        int waits;
        if (size != 65) $fatal(1, "Protocol schedule must use the 65-byte board case");
        start_job(3);
        wr(4, 1); wr(8, 0);
        expect_reg(4, 65); expect_reg(8, 3);
        wr(3, 1);
        expect_reg(2, 5); expect_reg('hb, 2);
        wr(3, 5);
        expect_reg(2, 1);
        for (int i = 0; i < 16; i++) begin
            expect_reg('h14, 1);
            wr('h14, 64'(raw_beats[i]));
        end
        expect_reg('h14, 0);
        wr('h14, 'hbadfeed0);
        expect_reg(9, 64);
        expect_reg('hb, 2);
        pulse_pcie();
        soft_payload(16);
        check_success(0, 1);

        start_job(3, 0);
        wr('h14, 64'(raw_beats[0]));
        wr(3, 7);
        check_canceled(3);

        hold_rx = 1;
        start_job(0, 0);
        wait_native(0);
        wr(3, 2);
        expect_reg(2, 5);
        hold_rx = 0;
        check_canceled(3);
        if (host_reads != 1 || host_data != 1 || host_writes != 0 || role_cpl != 1)
            $fatal(1, "Host abort did not drain exactly the issued read");

        hold_rx = 1;
        start_job(0, 0);
        wait_native(0);
        pulse_pcie();
        hold_rx = 0;
        check_canceled(5);
        if (host_reads != 1 || host_data != 0 || host_writes != 0)
            $fatal(1, "Stale native work across PCIe reset");

        hold_ddr = 1;
        start_job(2, 0);
        wait_native(1);
        pulse_ddr();
        hold_ddr = 0;
        check_canceled(5);
        if (ddr_reads != 1 || ddr_data != 0 || host_writes != 0)
            $fatal(1, "Stale native work across DDR reset");

        hold_ddr = 1;
        start_job(2, 0);
        wait_native(1);
        wr(3, 2);
        expect_reg(2, 5);
        hold_ddr = 0;
        check_canceled(3);
        if (ddr_reads != 1 || ddr_data != 1 || host_writes != 0)
            $fatal(1, "DDR abort did not drain exactly the issued read");

        hold_rx = 1;
        start_job(0, 0);
        wait_native(0);
        @(negedge pclk); #1; inject_fault = 1;
        repeat (2) @(negedge pclk);
        #1; inject_fault = 0;
        check_canceled(5);
        pulse_pcie();
        hold_rx = 0;

        hold_done = 1;
        start_job(0);
        wait_native(2);
        expect_reg(2, 1);
        hold_done = 0;
        waits = 0;
        while (!dut.cpl_valid) begin
            @(negedge clk);
            waits++;
            if (waits > 100) $fatal(1, "Missing write completion for race");
        end
        addr = 3; reg_write = 1; wdata = 2;
        @(posedge clk);
        if (!dut.cpl_valid || !dut.cpl_ready || dut.cpl_error)
            $fatal(1, "Abort/completion race was not observed on the same role edge");
        @(negedge clk);
        reg_write = 0;
        check_canceled(3);
        if (host_done != 1 || role_cpl != n_host+1) $fatal(1, "Result completion was not drained");

        hold_rx = 1;
        start_job(0);
        wait_native(0);
        pulse_ddr();
        hold_rx = 0;
        check_success(0);

        start_job(3, 0);
        wr('h14, 64'(raw_beats[0]));
        @(negedge clk); reset = 1;
        repeat (8) @(negedge clk);
        reset = 0;
        repeat (24) @(negedge clk);
        expect_reg(2, 0);
        expect_reg(9, 0);
        allow_native = 0;
        start_job(3);
        soft_payload();
        check_success(0);
    endtask

    initial begin : run
        int fd, total, id, expected_error, rows = 0;
        logic [3:0] keep;
        logic [31:0] word;
        repeat (8) @(negedge clk);
        reset = 0; p_reset = 0; d_reset = 0;
        repeat (24) @(negedge clk);
        protocol_checks();
        fd = $fopen("vectors.hex", "r");
        if (!fd || $fscanf(fd, "%d", total) != 1 || total < 8) $fatal(1, "Missing shell stimuli");
        for (int row = 0; row < total; row++) begin
            if ($fscanf(fd, "%d %d %h %d", id, size, digest_expected, expected_error) != 4 ||
                id != row || size < 0 || size > 65536 || expected_error != 0)
                $fatal(1, "Invalid stimulus row %0d", row);
            job = id;
            for (int i = 0; i < (size == 0 ? 1 : (size+3)/4); i++) begin
                if ($fscanf(fd, "%h %h", word, keep) != 2) $fatal(1, "Short shell stimulus row %0d", row);
                raw_beats[i] = word;
                for (int k = 0; k < 4 && 4*i+k < size; k++) begin
                    if (!keep[3-k]) $fatal(1, "Stimulus excluded a payload lane");
                    message[4*i+k] = word[31-8*k-:8];
                end
            end
            for (int m = (row < 7 ? 3 : 0); m < 4; m++) begin
                start_job(m);
                if (m == 3) soft_payload();
                check_success();
                rows++;
            end
            if (size == 32 && row >= 7) begin
                source_base = 64'hffffffffffffffe0;
                result_base = 64'hffffffffffffffe0;
                ddr_base = 26'h1ffffff;
                start_job(1);
                check_success(0);
                source_base = 64'hfe0;
                result_base = 64'h200020;
                ddr_base = 26'h13;
            end
            if (size == 65 && row >= 7) race_checks();
        end
        if ($fscanf(fd, "%h", word) == 1) $fatal(1, "Extra shell stimulus");
        $fclose(fd);
        if (!rx_same || !rx_delayed || !done_same || !done_delayed || !ddr_same || !ddr_delayed ||
            !p_stalls || !d_stalls) $fatal(1, "Missing asynchronous transport coverage");
        $display("SHELL_COVER rx_same=%0d rx_delayed=%0d done_same=%0d done_delayed=%0d ddr_same=%0d ddr_delayed=%0d pcie_stalls=%0d ddr_stalls=%0d",
                 rx_same,rx_delayed,done_same,done_delayed,ddr_same,ddr_delayed,p_stalls,d_stalls);
        $display("SHELL_PROTOCOL PASS");
        $display("SHELL_DONE %0d", rows);
        $finish;
    end
endmodule
