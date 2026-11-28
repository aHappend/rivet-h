`timescale 1ns/1ps
module shell_tb;
    import ShellTypes::*;
    reg clk = 0, ddr_clk = 0, pcie_clk = 0;
    always #5 clk = ~clk;
    always #7 ddr_clk = ~ddr_clk;
    always #11 pcie_clk = ~pcie_clk;
    reg reset = 1, ddr_reset = 1, pcie_reset = 1;
    reg read_en = 0, write_en = 0;
    reg [17:0] addr = 0;
    reg [63:0] wrdata = 0;
    wire [63:0] rddata;
    wire rvalid;
    wire [31:0] role_id, role_version, role_status;
    reg d_ready = 0, d_valid = 0;
    reg [AVL_DATA_WIDTH-1:0] d_rdata = 0;
    wire d_rd, d_wr;
    wire [AVL_ADDR_WIDTH-1:0] d_addr;
    wire [AVL_DATA_WIDTH-1:0] d_wdata;
    wire [AVL_SIZE-1:0] d_bc;
    wire [AVL_BE_WIDTH-1:0] d_be;
    reg p_rdack = 0, p_wren = 0, p_wrack = 0, p_rden = 0, p_done = 0;
    reg [255:0] p_rdata = 0;
    wire p_rdreq, p_wrreq, p_afull;
    wire [25:0] p_rdbytes, p_wrbytes;
    wire [63:0] p_rdaddr, p_wraddr;
    wire [255:0] p_wdata;

    SoftShell dut (
        .pcie_refclk(pcie_clk), .pcie_pinrst_n(!pcie_reset), .nic_refclk(clk), .tor_refclk(clk),
        .clk_100(clk), .rst_100(reset), .role_id_out(role_id), .role_version_out(role_version),
        .role_status_out(role_status),
        .aslregA_read_in(read_en), .aslregA_write_in(write_en), .aslregA_addr_in(addr),
        .aslregA_wrdata_in(wrdata), .aslregA_rddata_out(rddata), .aslregA_rdvalid_out(rvalid),
        .aslregB_read_in(1'b0), .aslregB_write_in(1'b0), .aslregB_addr_in(18'd0),
        .aslregB_wrdata_in(64'd0), .shellreg_rddata_in(64'd0), .shellreg_rdvalid_in(1'b0),
        .asl_network_active_in(1'b0),
        .nic_clk(clk), .nic_rst(reset), .tor_clk(clk), .tor_rst(reset), .nic_rx_in('0), .tor_rx_in('0),
        .nic_rx_valid_in(1'b0), .nic_rx_error_in(1'b0), .nic_rx_fcs_error_in(1'b0), .nic_rx_fcs_valid_in(1'b0),
        .tor_rx_valid_in(1'b0), .tor_rx_error_in(1'b0), .tor_rx_fcs_error_in(1'b0), .tor_rx_fcs_valid_in(1'b0),
        .nic_tx_ready_in(1'b0), .tor_tx_ready_in(1'b0),
        .ammA_clk(ddr_clk), .ammA_rst(ddr_reset), .ammA_ready_in(d_ready),
        .ammA_read_out(d_rd), .ammA_write_out(d_wr), .ammA_address_out(d_addr), .ammA_readdata_in(d_rdata),
        .ammA_writedata_out(d_wdata), .ammA_burstcount_out(d_bc), .ammA_byteenable_out(d_be),
        .ammA_readdatavalid_in(d_valid), .ammB_clk(ddr_clk), .ammB_rst(ddr_reset),
        .ammB_ready_in(1'b0), .ammB_readdata_in('0), .ammB_readdatavalid_in(1'b0),
        .pcieA_clk(pcie_clk), .pcieA_rst(pcie_reset), .pcieB_clk(pcie_clk), .pcieB_rst(pcie_reset),
        .pcieA_intack_in(1'b0), .pcieB_intack_in(1'b0), .pcieA_intmax_in(12'd0), .pcieB_intmax_in(12'd0),
        .pcieA_intaux_read_in(1'b0), .pcieB_intaux_read_in(1'b0),
        .pcieA_wrreq_out(p_wrreq), .pcieA_wrack_in(p_wrack), .pcieA_wrbytes_out(p_wrbytes),
        .pcieA_wraddr_out(p_wraddr), .pcieA_wrdata_out(p_wdata), .pcieA_wrdata_rden_in(p_rden),
        .pcieA_wrdone_in(p_done), .pcieA_rdreq_out(p_rdreq), .pcieA_rdack_in(p_rdack),
        .pcieA_rdbytes_out(p_rdbytes), .pcieA_rdaddr_out(p_rdaddr), .pcieA_rddata_in(p_rdata),
        .pcieA_rddata_wren_in(p_wren), .pcieA_rddata_afull_out(p_afull),
        .pcieB_wrack_in(1'b0), .pcieB_wrdata_rden_in(1'b0), .pcieB_wrdone_in(1'b0),
        .pcieB_rdack_in(1'b0), .pcieB_rddata_in(256'd0), .pcieB_rddata_wren_in(1'b0)
    );

    reg [799:0] case_id = "initial";
    integer cycles = 0, d_tick = 0, p_tick = 0, line_no = 0;
    integer digests = 0, saves = 0, restores = 0, faults = 0, batches = 0;
    integer style = 0, source = 0;
    bit active = 0, interrupt_case = 0, injecting = 0, injected = 0;
    reg [63:0] base, message_size, destination;
    reg [63:0] d_next = 0, p_next = 0;
    reg [63:0] d_feed = 0, p_feed = 0;
    integer d_pending = 0, p_bytes_left = 0, d_delay = 0, p_delay = 0;
    integer d_reads = 0, d_writes = 0, p_reads = 0, p_writes = 0, p_retired = 0;
    integer start_dr, start_dw, start_pr, start_pw, start_pt, batch_start;
    integer d_stalls = 0, p_stalls = 0, ingress_stalls = 0;
    integer start_ds, start_ps, start_is;
    reg [255:0] d_result, p_result;
    bit d_waiting = 0, p_read_waiting = 0, p_write_waiting = 0;
    bit p_writing = 0, p_finishing = 0;
    reg [2+AVL_ADDR_WIDTH+AVL_SIZE+AVL_BE_WIDTH+AVL_DATA_WIDTH-1:0] d_held;
    reg [89:0] p_read_held, p_write_held;
    reg [1535:0] slots [0:3];

    task automatic fail(input string name);
        $fatal(1, "ASSERT %s case=%0s line=%0d cycle=%0d status=%08h width=%0d",
               name, case_id, line_no, cycles, role_status, AVL_DATA_WIDTH);
    endtask

`ifdef DMA_TRACE
    always @(posedge pcie_clk)
        if (p_rdack || p_wren || p_wrack || p_rden || p_done || dut.pcie_a_dma.cpl_push)
            $display("DMA_NATIVE case=%0s reset=%b state=%d command=%b/%b bytes=%d read=%b wrdata=%b done=%b error=%b result=%b/%b",
                     case_id, pcie_reset, dut.pcie_a_dma.state, p_rdack, p_wrack,
                     dut.pcie_a_dma.length, p_wren, p_rden, p_done, dut.pcie_a_dma.native_error,
                     dut.pcie_a_dma.cpl_push, dut.pcie_a_dma.result_error);
    always @(posedge clk)
        if ((dut.cmd_valid && dut.cmd_ready) || (dut.rx_valid && dut.rx_ready) ||
            dut.cpl_valid || (dut.tx_valid && dut.tx_ready))
            $display("DMA_ROLE case=%0s reset=%b cycle=%d cmd=%b wr=%b addr=%h bytes=%d rx=%b keep=%h last=%b tx=%b cpl=%b/%b empty=%b abort=%b",
                     case_id, pcie_reset, cycles, dut.cmd_valid && dut.cmd_ready, dut.cmd_write,
                     dut.cmd_addr, dut.cmd_bytes, dut.rx_valid && dut.rx_ready, dut.rx_keep, dut.rx_last,
                     dut.tx_valid && dut.tx_ready, dut.cpl_valid, dut.cpl_error,
                     dut.pcie_a_dma.cpl_empty, dut.role_abort);
    always @(dut.pcie_a_dma.role_hold or dut.pcie_a_dma.pcie_hold or dut.pcie_a_dma.cpl_empty)
        $display("DMA_CPL_FIFO cycle=%0d reset=%b role_hold=%b pcie_hold=%b empty=%b q=%b",
                 cycles, dut.pcie_a_dma.reset, dut.pcie_a_dma.role_hold, dut.pcie_a_dma.pcie_hold,
                 dut.pcie_a_dma.cpl_empty, dut.cpl_error);
`endif

    function automatic [7:0] datum(input [63:0] a);
        datum = 8'((a >> 8) ^ (a >> 3) ^ (a * 77) ^ 64'h5a);
    endfunction

    function automatic [63:0] padded(input [63:0] size, input [63:0] alignment);
        padded = (size + alignment - 1) & ~(alignment - 1);
    endfunction

    always @(negedge ddr_clk) begin
        d_ready = !ddr_reset && (style == 0 || (d_tick % 5 == 2));
        d_valid = !ddr_reset && ((d_pending != 0 && d_tick >= d_delay && (d_tick % 3 != 0)) ||
                                (d_pending == 0 && d_rd && d_ready && style == 0));
        d_rdata = '1;
        if (d_valid)
            for (integer b = 0; b < 64; b = b + 1)
                d_rdata[8*b +: 8] = datum((d_pending == 0 ? (64'(d_addr) << 6) : d_feed) + 64'(b));
    end

    always @(posedge ddr_clk) begin
        d_tick = d_tick + 1;
        if (ddr_reset) begin
            d_pending = 0;
            d_waiting = 0;
        end else begin
            if (d_waiting && {d_rd,d_wr,d_addr,d_bc,d_be,d_wdata} !== d_held)
                fail("DDR_STALLED_REQUEST_CHANGED");
            d_waiting = (d_rd || d_wr) && !d_ready;
            d_held = {d_rd,d_wr,d_addr,d_bc,d_be,d_wdata};
            if (d_waiting) d_stalls = d_stalls + 1;
            if (d_rd && d_wr) fail("DDR_DUAL_COMMAND");
            if (d_rd && d_ready) begin
                if (!active || source != 1 || d_pending != 0 ||
                    d_bc == 0 || d_bc > 4 || (64'(d_addr) << 6) != d_next ||
                    d_next + 64'(d_bc)*64 > base + padded(message_size, 64) ||
                    (d_next & 4095) + 64'(d_bc)*64 > 4096 ||
                    d_be !== AVL_BE_WIDTH'(64'hffff_ffff_ffff_ffff))
                    fail("DDR_READ_GEOMETRY");
                d_reads = d_reads + 1;
                d_pending = int'(d_bc);
                d_feed = d_next;
                d_next = d_next + 64'(d_bc)*64;
                d_delay = d_tick + (interrupt_case ? 48 : 5);
            end
            if (d_valid) begin
                if (d_pending == 0) fail("DDR_UNSOLICITED_READ_MODEL");
                d_pending = d_pending - 1;
                d_feed = d_feed + 64;
            end
            if (d_wr && d_ready) begin
                if (!active || interrupt_case || d_writes != start_dw || d_pending != 0 || d_bc != 1 ||
                    (64'(d_addr) << 6) != padded(base + message_size, 64) ||
                    d_be !== AVL_BE_WIDTH'(32'hffff_ffff) || d_wdata[AVL_DATA_WIDTH-1:256] !== '0)
                    fail("DDR_WRITE_GEOMETRY");
                d_writes = d_writes + 1;
                d_result = d_wdata[255:0];
            end
        end
    end

    always @(negedge pcie_clk) begin
        p_rdack = !pcie_reset && !injecting && p_rdreq && (style == 0 || p_tick % 5 == 2);
        p_wren = !pcie_reset && !injecting && !p_afull &&
                 ((p_rdack && style == 0) || (p_bytes_left != 0 && p_tick >= p_delay && p_tick % 4 != 0));
        if (p_wren)
            for (integer b = 0; b < 32; b = b + 1)
                p_rdata[8*b +: 8] = datum((p_bytes_left == 0 ? p_rdaddr : p_feed) + 64'(b));
        p_wrack = !pcie_reset && p_wrreq && (style == 0 || p_tick % 7 == 3);
        p_rden = !pcie_reset && ((p_wrack && style == 0) || (p_writing && p_tick % 3 == 1));
        p_done = !pcie_reset && ((injecting && !injected) ||
                                (p_rden && style == 0) || (p_finishing && p_tick % 7 == 1));
    end

    always @(posedge pcie_clk) begin
        p_tick = p_tick + 1;
        if (pcie_reset) begin
            injected = 0;
            p_bytes_left = 0;
            p_writing = 0;
            p_finishing = 0;
            p_read_waiting = 0;
            p_write_waiting = 0;
        end else begin
            if (!injecting && p_read_waiting && (!p_rdreq || {p_rdaddr,p_rdbytes} !== p_read_held))
                fail("PCIE_STALLED_READ_CHANGED");
            if (p_write_waiting && (!p_wrreq || {p_wraddr,p_wrbytes} !== p_write_held))
                fail("PCIE_STALLED_WRITE_CHANGED");
            p_read_waiting = p_rdreq && !p_rdack && !injecting;
            p_write_waiting = p_wrreq && !p_wrack;
            p_read_held = {p_rdaddr,p_rdbytes};
            p_write_held = {p_wraddr,p_wrbytes};
            if (p_read_waiting || p_write_waiting || p_writing || p_finishing) p_stalls = p_stalls + 1;
            if (p_rdack) begin
                if (!active || source != 2 || p_bytes_left != 0 || p_rdaddr != p_next ||
                    p_rdbytes < 32 || p_rdbytes > 128 || p_rdbytes[4:0] != 0 ||
                    p_next + 64'(p_rdbytes) > base + padded(message_size, 32) ||
                    (p_next & 4095) + 64'(p_rdbytes) > 4096)
                    fail("PCIE_READ_GEOMETRY");
                p_reads = p_reads + 1;
                p_bytes_left = int'(p_rdbytes);
                p_feed = p_next;
                p_next = p_next + 64'(p_rdbytes);
                p_delay = p_tick + (interrupt_case ? 24 : 4);
            end
            if (p_wren) begin
                if (p_bytes_left < 32) fail("PCIE_RX_OVERRUN");
                p_bytes_left = p_bytes_left - 32;
                p_feed = p_feed + 32;
            end
            if (p_wrack) begin
                if (!active || interrupt_case || p_writes != start_pw ||
                    p_wraddr != destination || p_wrbytes != 32 || d_writes != start_dw + 1)
                    fail("PCIE_WRITE_GEOMETRY");
                p_writing = 1;
            end
            if (p_rden) begin
                if (!p_writing) fail("PCIE_TX_UNSOLICITED");
                p_result = p_wdata;
                p_writes = p_writes + 1;
                p_writing = 0;
                p_finishing = 1;
            end
            if (p_done && !injecting) begin
                if (!p_finishing) fail("PCIE_UNSOLICITED_DONE_MODEL");
                p_retired = p_retired + 1;
                p_finishing = 0;
            end
            if (p_done && injecting) injected = 1;
        end
    end

    always @(posedge clk) begin
        cycles = cycles + 1;
        if (!reset && active && !interrupt_case && role_status[7] &&
            (d_writes != start_dw + 1 || p_retired != start_pt + 1))
            fail("SUCCESS_BEFORE_BOTH_WRITES_RETIRED");
        if (!reset && active && !interrupt_case && role_status[1] && p_retired != start_pt + 1)
            fail("DIGEST_BEFORE_TRANSPORT_RETIRE");
    end

    // Both tasks enter/leave at falling edges. The response is sampled after the registered edge.
    task automatic rd(input [17:0] idx, output reg [63:0] value);
        addr = idx; read_en = 1;
        #1;
        @(negedge clk);
        if (rvalid !== 1) fail("SOFTREG_RESPONSE_VALID");
        value = rddata;
        read_en = 0;
    endtask

    task automatic wr(input [17:0] idx, input [63:0] value);
        addr = idx; wrdata = value; write_en = 1;
        @(negedge clk);
        write_en = 0;
    endtask

    task automatic wait_status(input [7:0] mask);
        reg [63:0] value, fault_value;
        for (integer n = 0; ; n = n + 1) begin
            rd(3, value);
            if ((value[7:0] & 8'h48) != 0) begin
                rd(14, fault_value);
                $display("SOFTREG fault=%0d while waiting for mask=%02h", fault_value, mask);
                fail("SOFTREG_UNEXPECTED_ERROR");
            end
            if ((value[7:0] & mask) == mask) break;
            if (mask == 8'h10) ingress_stalls = ingress_stalls + 1;
            if (n >= 10000) fail("SOFTREG_WAIT_TIMEOUT");
        end
    endtask

    task automatic cancel;
        reg [63:0] value;
        wr(4, 5);
        for (integer n = 0; ; n = n + 1) begin
            rd(3, value);
            if ((value[7:0] & 8'h6f) == 8'h20) break;
            if (n >= 10000) fail("SOFTREG_CANCEL_TIMEOUT");
        end
    endtask

    task automatic ingress(input bit key, input [31:0] word, input [3:0] keep, input bit last);
        wait_status(8'h10);
        wr(5, {26'd0,key,last,keep,word});
    endtask

    task automatic save_context(input integer slot, input [1535:0] expected);
        reg [63:0] word;
        wait_status(8'h30);
        wr(4, 3);
        wait_status(8'h04);
        for (integer i = 0; i < 24; i = i + 1) begin
            rd(18'h40 + 18'(i), word);
            slots[slot][1535-64*i -: 64] = word;
        end
        if (slots[slot] !== expected) begin
            $display("SHELL_CONTEXT expected=%0384h observed=%0384h", expected, slots[slot]);
            fail("SHELL_CONTEXT_MATCH");
        end
        repeat (8) @(negedge clk);
        if (!role_status[2]) fail("SHELL_CONTEXT_HOLD");
        wr(6, 2);
        saves = saves + 1;
    endtask

    task automatic restore_context(input integer slot);
        wait_status(8'h20);
        for (integer i = 0; i < 24; i = i + 1)
            wr(18'h40 + 18'(i), slots[slot][1535-64*i -: 64]);
        wr(4, 4);
        wait_status(8'h30);
        restores = restores + 1;
    endtask

    task automatic start_bulk(input integer mode, input [63:0] address, input [63:0] size,
                              input [63:0] dest, input integer timing, input bit interrupting);
        source = mode; base = address; message_size = size; destination = dest; style = timing;
        start_dr = d_reads; start_dw = d_writes; start_pr = p_reads; start_pw = p_writes; start_pt = p_retired;
        d_next = base; p_next = base;
        interrupt_case = interrupting;
        active = 1;
        wait_status(8'h30);
        wr(8, 64'(mode)); wr(9, address); wr(10, size); wr(11, dest); wr(7, 1);
    endtask

    task automatic compare_digest(input [255:0] expected, input [63:0] bytes_expected);
        reg [63:0] word, taken, latency;
        reg [255:0] observed, expected_le;
        wait_status(8'h82);
        for (integer i = 0; i < 4; i = i + 1) begin
            rd(18'h10 + 18'(i), word);
            observed[255 - 64*i -: 64] = word;
        end
        if (observed !== expected) begin
            $display("SHELL_DIGEST expected=%064h observed=%064h", expected, observed);
            fail("SHELL_DIGEST_MATCH");
        end
        repeat (8) @(negedge clk);
        rd(18'h10, word);
        if (!role_status[1] || word !== expected[255:192]) fail("SHELL_DIGEST_HOLD");
        rd(12, latency); rd(13, taken); rd(14, word);
        if (latency == 0 || taken != bytes_expected || word != 0) begin
            $display("COUNTERS cycles=%0d accepted=%0d expected=%0d error=%0d", latency, taken, bytes_expected, word);
            fail("SHELL_BYTES_CYCLES");
        end
        if (active) begin
            for (integer i = 0; i < 32; i = i + 1)
                expected_le[8*i +: 8] = expected[255-8*i -: 8];
            if ((source == 1 && (d_next != base + padded(bytes_expected, 64) || p_reads != start_pr)) ||
                (source == 2 && (p_next != base + padded(bytes_expected, 32) || d_reads != start_dr)) ||
                (bytes_expected == 0 && (p_reads != start_pr || d_reads != start_dr)))
                fail("SHELL_READ_COVERAGE");
            if (d_writes != start_dw + 1 || p_writes != start_pw + 1 || p_retired != start_pt + 1 ||
                d_result !== expected_le || p_result !== expected_le) begin
                $display("NATIVE_BYTES expected=%064h ddr=%064h pcie=%064h", expected_le, d_result, p_result);
                fail("SHELL_NATIVE_WRITE_MATCH");
            end
        end
        $display("SHELL case=%0s digest=%064h error=0 bytes=%0d role_cycles=%0d source=%0d",
                 case_id, observed, taken, latency, active ? source : 0);
        // A SoftReg read and write may coincide; the ACK address has no read payload.
        read_en = 1;
        wr(6, 1);
        if (!rvalid || rddata !== 0 || role_status[1]) fail("SOFTREG_ACK_RETIRE");
        read_en = 0;
        active = 0;
        digests = digests + 1;
    endtask

    task automatic fault_check(input integer expected_code, input bit suppress_digest);
        reg [63:0] value;
        for (integer n = 0; ; n = n + 1) begin
            rd(14, value);
            if (value != 0) break;
            if (n == 10000) fail("TRANSPORT_FAULT_TIMEOUT");
        end
        if (value != 64'(expected_code) || role_status[7] || (suppress_digest && role_status[1])) begin
            $display("TRANSPORT actual=%0d expected=%0d suppress=%b", value, expected_code, suppress_digest);
            fail("TRANSPORT_FAULT_MATCH");
        end
        faults = faults + 1;
    endtask

    task automatic interrupt_job(input integer which);
        for (integer n = 0; d_reads == start_dr && p_reads == start_pr; n = n + 1) begin
            if (n > 10000) fail("INTERRUPT_NO_OUTSTANDING");
            @(negedge clk);
        end
        case (which)
            0: wr(4, 5);
            1: begin ddr_reset = 1; repeat (20) @(negedge clk); ddr_reset = 0; end
            2: begin pcie_reset = 1; repeat (20) @(negedge clk); pcie_reset = 0; end
            3: begin reset = 1; repeat (20) @(negedge clk); reset = 0; end
            4: injecting = 1;
            default: fail("SCRIPT_INTERRUPT");
        endcase
        if (which == 0) fault_check(7, 1);
        else if (which == 1 || which == 2) fault_check(8, 1);
        else if (which == 4) begin
            reg [63:0] error_code;
            for (integer n = 0; ; n = n + 1) begin
                rd(14, error_code);
                if (error_code != 0) break;
                if (n == 10000) fail("PCIE_ERROR_COMPLETION_TIMEOUT");
            end
            // Either a completion error or the asynchronously synchronized native abort can arrive first.
            if ((error_code != 8 && error_code != 10) || role_status[7] || role_status[1])
                fail("PCIE_BAD_COMPLETION_VISIBLE_SUCCESS");
            faults = faults + 1;
            injecting = 0;
            @(negedge pcie_clk);
            pcie_reset = 1;
            repeat (20) @(negedge pcie_clk);
            pcie_reset = 0;
            @(negedge clk);
        end
        repeat (240) @(negedge clk);
        if (role_status[1] || role_status[7] || d_writes != start_dw || p_retired != start_pt)
            fail("STALE_RESULT_AFTER_INTERRUPT");
        active = 0;
        cancel();
    endtask

    string script, op;
    integer fd, n, k, timing, flag, last, keep_int;
    reg [31:0] data;
    reg [63:0] value, size, job_base, dest;
    reg [255:0] expected;
    reg [1535:0] expected_context;
    reg [799:0] group_id;
    initial begin
        if (!$value$plusargs("script=%s", script)) fail("SCRIPT_ARG");
        fd = $fopen(script, "r");
        if (!fd) fail("SCRIPT_OPEN");
        repeat (32) @(negedge clk);
        reset = 0; ddr_reset = 0; pcie_reset = 0;
        repeat (40) @(negedge clk);
        rd(0, value); if (value !== 64'h5249_5645_545f_4832) fail("SOFTREG_MAGIC");
        rd(1, value); if (value !== 64'h25249 || role_id !== 32'h25249) fail("SOFTREG_ROLE_ID");
        rd(2, value); if (value !== 64'h20000 || role_version !== 32'h20000) fail("SOFTREG_ROLE_VERSION");
        rd(18'h3ff, value); if (value !== 0) fail("SOFTREG_INVALID_READ");
        @(negedge clk);
        if (rvalid) fail("SOFTREG_SPURIOUS_RESPONSE");
        while ($fscanf(fd, "%s", op) == 1) begin
            line_no = line_no + 1;
            case (op)
                "L": if ($fscanf(fd, "%s", case_id) != 1) fail("SCRIPT_LABEL");
                "C": begin
                    if ($fscanf(fd, "%d", n) != 1) fail("SCRIPT_COMMAND");
                    wait_status(8'h20); wr(4, 64'(n));
                end
                "Z": cancel();
                "B", "K": begin
                    if ($fscanf(fd, "%h %h %d", data, keep_int, last) != 3) fail("SCRIPT_BEAT");
                    ingress(op == "K", data, 4'(keep_int), last != 0);
                end
                "D": begin
                    if ($fscanf(fd, "%h %d", expected, size) != 2) fail("SCRIPT_DIGEST");
                    compare_digest(expected, size);
                end
                "S": begin
                    if ($fscanf(fd, "%d %h", n, expected_context) != 2 || n < 0 || n > 3) fail("SCRIPT_CONTEXT");
                    save_context(n, expected_context);
                end
                "R": begin
                    if ($fscanf(fd, "%d", n) != 1 || n < 0 || n > 3) fail("SCRIPT_RESTORE");
                    restore_context(n);
                end
                "T": begin
                    if ($fscanf(fd, "%d %h %d %h %d %d", n, job_base, size, dest, timing, flag) != 6)
                        fail("SCRIPT_TRANSPORT");
                    start_bulk(n, job_base, size, dest, timing, flag != 0);
                end
                "I": begin
                    if ($fscanf(fd, "%d", n) != 1 || !active) fail("SCRIPT_INTERRUPT");
                    interrupt_job(n);
                end
                "H": begin
                    if ($fscanf(fd, "%d %d", n, k) != 2) fail("SCRIPT_BUS_RESET");
                    ddr_reset = n != 0; pcie_reset = k != 0;
                    repeat (40) @(negedge clk);
                end
                "W": begin
                    if ($fscanf(fd, "%h %h", n, value) != 2) fail("SCRIPT_WRITE");
                    wr(18'(n), value);
                end
                "U": begin
                    if ($fscanf(fd, "%h", n) != 1) fail("SCRIPT_WAIT");
                    wait_status(8'(n));
                end
                "F": begin
                    if ($fscanf(fd, "%d %d", n, flag) != 2) fail("SCRIPT_FAULT");
                    fault_check(n, flag != 0);
                end
                "G": begin
                    if ($fscanf(fd, "%s", group_id) != 1) fail("SCRIPT_GROUP");
                    batch_start = cycles;
                    start_ds = d_stalls; start_ps = p_stalls; start_is = ingress_stalls;
                end
                "Q": begin
                    $display("BATCH id=%0s cycles=%0d ddr_stalls=%0d pcie_stalls=%0d ingress_stalls=%0d",
                             group_id, cycles - batch_start, d_stalls - start_ds, p_stalls - start_ps,
                             ingress_stalls - start_is);
                    batches = batches + 1;
                end
                default: fail("SCRIPT_OPCODE");
            endcase
        end
        if (!$feof(fd) || active || digests == 0) fail("SCRIPT_TRUNCATED");
        $fclose(fd);
        $display("PASS SHELL width=%0d digests=%0d saves=%0d restores=%0d faults=%0d batches=%0d",
                 AVL_DATA_WIDTH, digests, saves, restores, faults, batches);
        $finish;
    end
endmodule
