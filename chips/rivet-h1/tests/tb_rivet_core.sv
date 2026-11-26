`timescale 1ns/1ps
module tb_rivet_core;
    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk;
    logic s_valid = 0, s_last = 0, m_ready = 0;
    logic [31:0] s_data = 0;
    logic [3:0] s_keep = 0;
    wire s_ready, m_valid, error;
    wire [255:0] m_digest;
    rivet_h1_top dut (.*);

    logic seed_clear = 0, seed_accept = 0;
    logic [2:0] seed_bytes = 0;
    wire [63:0] seed_count, seed_next;
    wire seed_overflow;
    rivet_h1_length limit_counter (
        .clk, .rst_n, .clear(seed_clear), .accept(seed_accept), .beat_bytes(seed_bytes),
        .byte_count(seed_count), .next_byte_count(seed_next), .overflow(seed_overflow)
    );

    int cycle = 0, launch_cycle = -1, completions = 0, case_stalls;
    logic negative;
    always @(posedge clk) begin
        cycle++;
        if (!rst_n)
            launch_cycle = -1;
        else begin
            if (dut.u_compress.start) begin
                if (launch_cycle != -1) $fatal(1, "Overlapping compression start");
                launch_cycle = cycle;
            end
            #1;
            if (dut.u_compress.done) begin
                if (launch_cycle < 0 || cycle - launch_cycle != 65)
                    $fatal(1, "Compression launch=%0d done=%0d", launch_cycle, cycle);
                launch_cycle = -1;
                completions++;
            end
        end
    end

    task automatic reset_core();
        @(negedge clk);
        rst_n = 0;
        s_valid = 0;
        m_ready = 0;
        repeat (3) @(negedge clk);
        if (m_valid || error || s_ready) $fatal(1, "Activity during reset");
        rst_n = 1;
        #1;
        if (m_valid || error || !s_ready) $fatal(1, "Reset did not return to idle");
    endtask

    task automatic beat(input logic [31:0] data, input logic [3:0] keep,
                        input bit last, output int accepted);
        int waits = 0;
        @(negedge clk);
        s_data = data;
        s_keep = keep;
        s_last = last;
        s_valid = 1;
        while (!s_ready) begin
            waits++;
            if (m_valid || error || waits > 145) $fatal(1, "Input could not advance");
            case_stalls++;
            @(negedge clk);
        end
        @(posedge clk); #2;
        accepted = cycle;
        @(negedge clk);
        s_valid = 0;
    endtask

    task automatic illegal(input logic [3:0] mask, input bit last, input bit prior);
        int accepted;
        reset_core();
        if (prior) beat(32'h01020304, 4'hf, 0, accepted);
        beat(32'hdeadbeef, mask, last, accepted);
        repeat (145) begin
            @(negedge clk);
            if (!error || m_valid || s_ready) $fatal(1, "Illegal mask %h last=%b prior=%b", mask, last, prior);
        end
    endtask

    task automatic exercise_faults_and_reset();
        int accepted;
        for (int mask = 0; mask < 15; mask++) illegal(4'(mask), 0, 0);
        for (int mask = 1; mask < 15; mask++)
            if (mask != 8 && mask != 12 && mask != 14) illegal(4'(mask), 1, 0);
        illegal(0, 1, 1);
        reset_core();
        limit_counter.byte_count = 64'h1fff_ffff_ffff_fffd;
        seed_accept = 1;
        seed_bytes = 3;
        #1;
        if (!seed_overflow) $fatal(1, "Limit+1 was accepted");
        @(negedge clk);
        if (seed_count != 64'h1fff_ffff_ffff_fffd) $fatal(1, "Overflow advanced the counter");
        seed_bytes = 2;
        #1;
        if (seed_overflow || seed_next != 64'h1fff_ffff_ffff_ffff)
            $fatal(1, "Maximum legal length rejected");
        @(negedge clk);
        if (seed_count != 64'h1fff_ffff_ffff_ffff) $fatal(1, "Maximum length not retained");
        seed_clear = 1;
        seed_bytes = 0;
        #1;
        if (seed_overflow) $fatal(1, "Zero-byte update at maximum length");
        @(negedge clk);
        if (seed_count != 0) $fatal(1, "Counter clear failed");
        seed_clear = 0;
        seed_accept = 0;
        dut.u_length.byte_count = 64'h1fff_ffff_ffff_fffe;
        beat(32'h01020304, 4'hc, 1, accepted);
        if (!error || s_ready || m_valid) $fatal(1, "Core failed to latch length overflow");

        for (int phase = 0; phase < 3; phase++) begin
            reset_core();
            beat(32'h6e6f7065, 4'hf, phase != 0, accepted);
            if (phase == 1) repeat (25) @(negedge clk);
            if (phase == 2) begin
                repeat (68) @(negedge clk);
                if (!m_valid) $fatal(1, "Missing unretired digest for reset test");
            end
            reset_core();
            repeat (140) begin
                @(negedge clk);
                if (!s_ready || m_valid || error) $fatal(1, "Stale work after reset (phase %0d)", phase);
            end
        end
        $display("CORE_PROTOCOL masks=27 overflow=1 reset_phases=3");
    endtask

    initial begin : run
        int fd, total, id, n, expected_error, words, accepted, start_cycle, latency, first_compression;
        int mismatches = 0, total_stalls = 0;
        logic [255:0] expected, observed;
        logic [31:0] data;
        logic [3:0] keep;
        negative = $test$plusargs("negative");
        fd = $fopen("vectors.hex", "r");
        if (!fd || $fscanf(fd, "%d", total) != 1 || total < 7) $fatal(1, "Missing stimulus");
        reset_core();
        if (!negative) exercise_faults_and_reset();
        for (int row = 0; row < total; row++) begin
            if ($fscanf(fd, "%d %d %h %d", id, n, expected, expected_error) != 4 ||
                id != row || n < 0) $fatal(1, "Invalid stimulus row %0d", row);
            if (row < 7) reset_core();
            case_stalls = 0;
            first_compression = completions;
            words = n == 0 ? 1 : (n + 3) / 4;
            for (int i = 0; i < words; i++) begin
                if ($fscanf(fd, "%h %h", data, keep) != 2) $fatal(1, "Short stimulus row %0d", id);
                if (i % 23 == 7) repeat (2) @(negedge clk);
                beat(data, keep, i == words - 1, accepted);
                if (i == 0) start_cycle = accepted;
                if (error || m_valid) $fatal(1, "Unexpected early output row %0d cycle %0d", id, cycle);
            end
            latency = 0;
            while (!m_valid) begin
                if (error || cycle - accepted > 135) $fatal(1, "No digest row %0d cycle %0d", id, cycle);
                @(negedge clk);
            end
            latency = cycle - accepted;
            if (latency != (n % 64 >= 56 || (n > 0 && n % 64 == 0) ? 135 : 68) ||
                completions - first_compression != (n + 72) / 64)
                $fatal(1, "Timing row %0d length=%0d final_latency=%0d blocks=%0d",
                       id, n, latency, completions - first_compression);
            observed = m_digest;
            $display("CORE_ROW %0d %064h %0d %0d %0d %0d", id, observed, error,
                     latency, cycle - start_cycle, case_stalls);
            total_stalls += case_stalls;
            if (error != 1'(expected_error)) $fatal(1, "Error mismatch row %0d", id);
            if (observed !== expected) begin
                mismatches++;
                if (!negative) $fatal(1, "Digest row %0d expected %h observed %h", id, expected, observed);
            end
            s_valid = 1;
            s_last = 1;
            s_keep = 0;
            repeat (3 + id % 4) begin
                @(negedge clk);
                if (!m_valid || m_digest !== observed || s_ready || error)
                    $fatal(1, "Backpressured digest changed row %0d", id);
            end
            m_ready = 1;
            #1;
            if (s_ready) $fatal(1, "Accepted input on the output retirement edge");
            @(negedge clk);
            if (m_valid || !s_ready || error) $fatal(1, "Output retirement failed row %0d", id);
            m_ready = 0;
            s_valid = 0;
        end
        if ($fscanf(fd, "%h", data) == 1) $fatal(1, "Extra stimulus");
        $fclose(fd);
        if (total_stalls == 0) $fatal(1, "No witnessed input backpressure");
        $display("CORE_DONE %0d %0d", total, mismatches);
        $finish;
    end
endmodule
