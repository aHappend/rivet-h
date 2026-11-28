`timescale 1ns/1ps
module core_tb;
`ifdef PARTIAL_MODE
    localparam integer PARTIAL_BEATS = 1;
`else
    localparam integer PARTIAL_BEATS = 0;
`endif
    reg clk = 0;
    always #5 clk = ~clk;
    reg rst_n = 1;
    reg s_valid = 0, k_valid = 0, s_last = 0, k_last = 0;
    reg [31:0] s_data = 0, k_data = 0;
    reg [3:0] s_keep = 0, k_keep = 0;
    reg cmd_valid = 0, m_ready = 0, ctx_ready = 0;
    reg [2:0] cmd_op = 0;
    reg [1535:0] cmd_context = 0;
    wire s_ready, k_ready, m_valid, error, cmd_ready, ctx_valid;
    wire [255:0] m_digest;
    wire [1535:0] ctx_data;
    rivet_h2_top #(.PARTIAL_BEATS(PARTIAL_BEATS)) dut (.*);

    integer cycles = 0, launch_cycle = -1, launches = 0, line_no = 0, case_start = 0;
    integer digests = 0, saves = 0, restores = 0, faults = 0;
    reg [1535:0] slots [0:3];
    reg [8*100-1:0] label_id = "initial";

    task automatic fail(input string assertion_name);
        $fatal(1, "ASSERT %s case=%0s line=%0d cycle=%0d partial=%0d",
               assertion_name, label_id, line_no, cycles, PARTIAL_BEATS);
    endtask

    always @(posedge clk) begin
        cycles = cycles + 1;
        if (!rst_n || dut.cancel)
            launch_cycle = -1;
        else begin
            if (dut.u_compress.start) begin
                if (launch_cycle >= 0) fail("COMPRESSOR_RELAUNCH");
                launches = launches + 1;
                launch_cycle = cycles;
            end else if (launch_cycle >= 0) begin
                if (cycles - launch_cycle <= 64 &&
                    (dut.u_compress.state !== 2'd1 ||
                     dut.u_compress.round_index !== 6'(cycles - launch_cycle - 1)))
                    fail("COMPRESSOR_II");
                if (dut.compressor_done !== (cycles - launch_cycle == 66))
                    fail("COMPRESSOR_DONE_PHASE");
                if (dut.compressor_done) launch_cycle = -1;
            end
        end
    end

    task automatic reset_core;
        #1 rst_n = 0;
        #1;
        if ({m_valid,ctx_valid,error,m_digest,ctx_data,s_ready,k_ready,cmd_ready} !== '0)
            fail("ASYNC_RESET");
        repeat (2) @(negedge clk);
        rst_n = 1;
        @(negedge clk);
    endtask

    task automatic command(input [2:0] op, input [1535:0] payload);
        integer n;
        cmd_context = payload;
        cmd_op = op;
        cmd_valid = 1;
        n = 0;
        do begin
            @(posedge clk);
            n = n + 1;
            if (!cmd_ready && (error || n > 2048)) fail("COMMAND_READY");
        end while (!cmd_ready);
        @(negedge clk);
        cmd_valid = 0;
        cmd_context = '0;
        cmd_op = 0;
    endtask

    task automatic beat(input bit key, input [31:0] data, input [3:0] keep,
                        input bit last, input integer gap);
        integer n;
        repeat (gap) @(negedge clk);
        if (key) begin
            k_valid = 1; k_data = data; k_keep = keep; k_last = last;
        end else begin
            s_valid = 1; s_data = data; s_keep = keep; s_last = last;
        end
        n = 0;
        do begin
            @(posedge clk);
            n = n + 1;
            if (!(key ? k_ready : s_ready) && (error || n > 2048)) fail("STREAM_READY");
        end while (!(key ? k_ready : s_ready));
        @(negedge clk);
        s_valid = 0; k_valid = 0;
    endtask

    task automatic digest_check(input [255:0] expected, input integer hold);
        for (integer n = 0; !m_valid; n = n + 1) begin
            if (error || n == 2047) fail("DIGEST_VALID");
            @(negedge clk);
        end
        for (integer n = 0; n <= hold; n = n + 1) begin
            if (m_digest !== expected || !m_valid || error) begin
                $display("DIGEST expected=%064h observed=%064h error=%b", expected, m_digest, error);
                fail("DIGEST_MATCH");
            end
            if (n != hold) @(negedge clk);
        end
        $display("DIGEST case=%0s observed=%064h error=%b cycles=%0d",
                 label_id, m_digest, error, cycles - case_start);
        m_ready = 1; @(negedge clk); m_ready = 0;
        if (m_valid) fail("DIGEST_RETIRE");
        digests = digests + 1;
    endtask

    task automatic context_check(input integer slot, input [1535:0] expected);
        command(3, '0);
        repeat (4) begin
            if (!ctx_valid || ctx_data !== expected || error || m_valid) begin
                $display("CONTEXT expected=%0384h observed=%0384h", expected, ctx_data);
                fail("CONTEXT_MATCH");
            end
            @(negedge clk);
        end
        slots[slot] = ctx_data;
        ctx_ready = 1; @(negedge clk); ctx_ready = 0;
        if (ctx_valid) fail("CONTEXT_RETIRE");
        saves = saves + 1;
    endtask

    task automatic fault_check;
        cmd_op = 0;
        repeat (5) begin
            if ({error,s_ready,k_ready,cmd_ready,m_valid,ctx_valid} !== 6'b100000)
                fail("STICKY_FAULT");
            @(negedge clk);
        end
        faults = faults + 1;
    endtask

`ifdef FOUR_STATE
    bit monitor_active = 0;
    always @(posedge clk) if (rst_n && monitor_active) begin
        if ((^{s_ready,k_ready,m_valid,ctx_valid,cmd_ready,error}) === 1'bx)
            fail("UNKNOWN_CONTROL");
        if ((s_valid && s_ready && (^{s_data,s_keep,s_last}) === 1'bx) ||
            (k_valid && k_ready && (^{k_data,k_keep,k_last}) === 1'bx))
            fail("UNKNOWN_ACTIVE_INGRESS");
        if ((m_valid && (^m_digest) === 1'bx) || (ctx_valid && (^ctx_data) === 1'bx))
            fail("UNKNOWN_ACTIVE_OUTPUT");
    end
    initial begin
        @(negedge clk); reset_core();
        monitor_active = 1;
        s_data = 'x; s_keep = 'z;
        repeat (3) @(negedge clk);
        if ($test$plusargs("inject_x")) begin
            s_valid = 1;
            repeat (3) @(negedge clk);
            fail("UNKNOWN_MONITOR_MISSED_INJECTION");
        end
        if ($test$plusargs("inject_z")) begin
            s_data = 32'd0; s_valid = 1;
            repeat (3) @(negedge clk);
            fail("UNKNOWN_MONITOR_MISSED_INJECTION");
        end
        beat(0, 32'h61626300, 4'he, 1, 0);
        digest_check(256'hba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad, 3);
        $display("PASS FOUR_STATE");
        $finish;
    end
`else
    string script, op;
    integer fd, rc, n, gap, last;
    reg [31:0] data;
    reg [3:0] keep;
    reg [255:0] expected;
    reg [1535:0] context_bits;
    initial begin
        if (!$value$plusargs("script=%s", script)) fail("SCRIPT_ARG");
        fd = $fopen(script, "r");
        if (fd == 0) fail("SCRIPT_OPEN");
        @(negedge clk); reset_core();
        while ($fscanf(fd, "%s", op) == 1) begin
            line_no = line_no + 1;
            case (op)
                "L": begin
                    if ($fscanf(fd, "%s", label_id) != 1) fail("SCRIPT_LABEL");
                    case_start = cycles;
                end
                "N": reset_core();
                "C": begin
                    if ($fscanf(fd, "%d", n) != 1 || n < 0 || n > 7) fail("SCRIPT_COMMAND");
                    command(3'(n), '0);
                end
                "K", "B": begin
                    rc = $fscanf(fd, "%h %h %d %d", data, keep, last, gap);
                    if (rc != 4) fail("SCRIPT_BEAT");
                    beat(op == "K", data, keep, last != 0, gap);
                end
                "T": begin
                    if ($fscanf(fd, "%d %h", n, data) != 2 || n < 1) fail("SCRIPT_REPEAT");
                    repeat (n) beat(0, data, 4'hf, 0, 0);
                end
                "D": begin
                    if ($fscanf(fd, "%h %d", expected, n) != 2) fail("SCRIPT_DIGEST");
                    digest_check(expected, n);
                end
                "S": begin
                    if ($fscanf(fd, "%d %h", n, context_bits) != 2 || n < 0 || n > 3)
                        fail("SCRIPT_SAVE");
                    context_check(n, context_bits);
                end
                "R": begin
                    if ($fscanf(fd, "%d", n) != 1 || n < 0 || n > 3) fail("SCRIPT_RESTORE");
                    command(4, slots[n]);
                    restores = restores + 1;
                end
                "X": begin
                    if ($fscanf(fd, "%h", context_bits) != 1) fail("SCRIPT_CONTEXT");
                    command(4, context_bits);
                end
                "F": fault_check();
                "A": begin
                    // Done is sampled by the wrapper on the next rising edge.
                    for (n = 0; !dut.compressor_done; n = n + 1) begin
                        if (n == 2047 || m_valid || error) fail("CANCEL_WITNESS");
                        @(negedge clk);
                    end
                    m_ready = 1;
                    command(5, '0);
                    m_ready = 0;
                    if (m_valid || ctx_valid || error || m_digest !== 0 || ctx_data !== 0)
                        fail("CANCEL_WINS");
                end
                "P": begin
                    s_valid = 1; s_last = 1; s_keep = 4'hf; s_data = 32'h62616421;
                    cmd_valid = 1; cmd_op = 0;
                    @(posedge clk);
                    if (!cmd_ready || s_ready || k_ready) fail("COMMAND_PRIORITY");
                    @(negedge clk);
                    cmd_valid = 0; s_valid = 0;
                end
                "Y": begin
                    // Key-load state has no public restore operation.
                    force dut.byte_count = 64'h1fff_ffff_ffff_fffe;
                    beat(1, 32'hffffffff, 4'hf, 1, 0);
                    release dut.byte_count;
                end
                default: fail("SCRIPT_OPCODE");
            endcase
        end
        if (!$feof(fd) || digests + faults + saves == 0) fail("SCRIPT_TRUNCATED");
        $fclose(fd);
        $display("PASS CORE partial=%0d digests=%0d saves=%0d restores=%0d faults=%0d launches=%0d cycles=%0d",
                 PARTIAL_BEATS, digests, saves, restores, faults, launches, cycles);
        $finish;
    end
`endif
endmodule
