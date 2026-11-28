`timescale 1ns/1ps
module compat_tb;
    reg clk = 0, rst_n = 1;
    always #5 clk = ~clk;
    reg [1:0] valid = 0;
    wire [1:0] ready, complete, error;
    reg [31:0] data = 0;
    reg [3:0] keep = 0;
    reg last = 0, retire = 0;
    wire [255:0] h1, h2;
    rivet_h1_top lhs (.clk(clk), .rst_n(rst_n), .s_valid(valid[0]), .s_ready(ready[0]),
        .s_data(data), .s_keep(keep), .s_last(last), .m_valid(complete[0]), .m_ready(retire),
        .m_digest(h1), .error(error[0]));
    rivet_h2_top rhs (.clk(clk), .rst_n(rst_n), .s_valid(valid[1]), .s_ready(ready[1]),
        .s_data(data), .s_keep(keep), .s_last(last), .m_valid(complete[1]), .m_ready(retire),
        .m_digest(h2), .error(error[1]), .k_valid(1'b0), .k_ready(), .k_data(32'd0),
        .k_keep(4'd0), .k_last(1'b0), .cmd_valid(1'b0), .cmd_op(3'd0), .cmd_context(1536'd0),
        .cmd_ready(), .ctx_valid(), .ctx_data(), .ctx_ready(1'b0));

    reg [799:0] case_id;
    integer digests = 0, faults = 0;
    task automatic fail(input string name);
        $fatal(1, "ASSERT %s case=%0s H1=%064h H2=%064h error=%b", name, case_id, h1, h2, error);
    endtask

    task automatic reset_both;
        #1 rst_n = 0;
        #1;
        if ({h1,h2,ready,complete,error} !== '0) fail("COMPAT_ASYNC_RESET");
        repeat (2) @(negedge clk);
        rst_n = 1;
        @(negedge clk);
    endtask

    task automatic accept_both(input [31:0] word, input [3:0] mask, input bit eom, input integer gap);
        reg [1:0] accepted;
        repeat (gap) @(negedge clk);
        data = word; keep = mask; last = eom;
        valid = '1;
        for (integer n = 0; valid != 0; n = n + 1) begin
            @(posedge clk);
            accepted = ready & valid;
            if (n > 512 || (|(error & valid))) fail("COMPAT_INGRESS");
            @(negedge clk);
            valid = valid & ~accepted;
        end
    endtask

    task automatic compare_both(input [255:0] expected, input integer hold);
        for (integer n = 0; complete != '1; n = n + 1) begin
            if (n > 512 || error) fail("COMPAT_OUTPUT_READY");
            @(negedge clk);
        end
        repeat (hold + 1) begin
            if (complete !== '1 || error !== '0 || h1 !== expected || h2 !== expected) begin
                $display("COMPAT expected=%064h", expected);
                fail("COMPAT_MATCH");
            end
            @(negedge clk);
        end
        $display("COMPAT case=%0s h1=%064h h2=%064h error=%b", case_id, h1, h2, error);
        retire = 1; @(negedge clk); retire = 0;
        if (complete != '0) fail("COMPAT_RETIRE");
        digests = digests + 1;
    endtask

    string script, op;
    reg [255:0] expected;
    reg [31:0] script_data;
    reg [3:0] script_keep;
    integer fd, n, gap;
    initial begin
        if (!$value$plusargs("script=%s", script)) fail("SCRIPT_ARG");
        fd = $fopen(script, "r");
        if (!fd) fail("SCRIPT_OPEN");
        @(negedge clk); reset_both();
        while ($fscanf(fd, "%s", op) == 1) begin
            case (op)
                "L": if ($fscanf(fd, "%s", case_id) != 1) fail("SCRIPT_LABEL");
                "B": begin
                    if ($fscanf(fd, "%h %h %d %d", script_data, script_keep, n, gap) != 4) fail("SCRIPT_BEAT");
                    accept_both(script_data, script_keep, n != 0, gap);
                end
                "D": begin
                    if ($fscanf(fd, "%h %d", expected, n) != 2) fail("SCRIPT_DIGEST");
                    compare_both(expected, n);
                end
                "F": begin
                    repeat (5) begin
                        if ({error,ready,complete} !== 6'b110000) fail("COMPAT_STICKY");
                        @(negedge clk);
                    end
                    faults = faults + 1;
                end
                "N": reset_both();
                "W": begin
                    if ($fscanf(fd, "%d", n) != 1) fail("SCRIPT_WAIT");
                    repeat (n) @(negedge clk);
                end
                default: fail("SCRIPT_OPCODE");
            endcase
        end
        if (!$feof(fd) || digests == 0) fail("SCRIPT_TRUNCATED");
        $fclose(fd);
        $display("PASS COMPAT digests=%0d faults=%0d", digests, faults);
        $finish;
    end
endmodule
