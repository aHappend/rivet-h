module rivet_h1_compress (
    input  wire         clk,
    input  wire         rst_n,
    input  wire         start,
    input  wire [511:0] block_data,
    input  wire [255:0] state_in,
    output wire         busy,
    output reg          done,
    output reg  [255:0] state_out
);
    typedef enum logic [1:0] {IDLE, ROUND, FEED} state_t;
    state_t state;
    reg [5:0] round_index;
    reg [255:0] initial_state;
    reg [31:0] a, b, c, d, e, f, g;
    reg [31:0] h_plus_kw;
    wire [31:0] next_word;
    wire launch = start && state == IDLE;
    assign busy = state != IDLE;

    rivet_h1_schedule u_schedule (
        .clk(clk), .rst_n(rst_n), .load(launch), .step(state == ROUND),
        .block_data(block_data), .next_word(next_word)
    );

    function automatic [31:0] round_constant(input [5:0] index);
        case (index)
             0: round_constant = 32'h428a2f98;
             1: round_constant = 32'h71374491;
             2: round_constant = 32'hb5c0fbcf;
             3: round_constant = 32'he9b5dba5;
             4: round_constant = 32'h3956c25b;
             5: round_constant = 32'h59f111f1;
             6: round_constant = 32'h923f82a4;
             7: round_constant = 32'hab1c5ed5;
             8: round_constant = 32'hd807aa98;
             9: round_constant = 32'h12835b01;
            10: round_constant = 32'h243185be;
            11: round_constant = 32'h550c7dc3;
            12: round_constant = 32'h72be5d74;
            13: round_constant = 32'h80deb1fe;
            14: round_constant = 32'h9bdc06a7;
            15: round_constant = 32'hc19bf174;
            16: round_constant = 32'he49b69c1;
            17: round_constant = 32'hefbe4786;
            18: round_constant = 32'h0fc19dc6;
            19: round_constant = 32'h240ca1cc;
            20: round_constant = 32'h2de92c6f;
            21: round_constant = 32'h4a7484aa;
            22: round_constant = 32'h5cb0a9dc;
            23: round_constant = 32'h76f988da;
            24: round_constant = 32'h983e5152;
            25: round_constant = 32'ha831c66d;
            26: round_constant = 32'hb00327c8;
            27: round_constant = 32'hbf597fc7;
            28: round_constant = 32'hc6e00bf3;
            29: round_constant = 32'hd5a79147;
            30: round_constant = 32'h06ca6351;
            31: round_constant = 32'h14292967;
            32: round_constant = 32'h27b70a85;
            33: round_constant = 32'h2e1b2138;
            34: round_constant = 32'h4d2c6dfc;
            35: round_constant = 32'h53380d13;
            36: round_constant = 32'h650a7354;
            37: round_constant = 32'h766a0abb;
            38: round_constant = 32'h81c2c92e;
            39: round_constant = 32'h92722c85;
            40: round_constant = 32'ha2bfe8a1;
            41: round_constant = 32'ha81a664b;
            42: round_constant = 32'hc24b8b70;
            43: round_constant = 32'hc76c51a3;
            44: round_constant = 32'hd192e819;
            45: round_constant = 32'hd6990624;
            46: round_constant = 32'hf40e3585;
            47: round_constant = 32'h106aa070;
            48: round_constant = 32'h19a4c116;
            49: round_constant = 32'h1e376c08;
            50: round_constant = 32'h2748774c;
            51: round_constant = 32'h34b0bcb5;
            52: round_constant = 32'h391c0cb3;
            53: round_constant = 32'h4ed8aa4a;
            54: round_constant = 32'h5b9cca4f;
            55: round_constant = 32'h682e6ff3;
            56: round_constant = 32'h748f82ee;
            57: round_constant = 32'h78a5636f;
            58: round_constant = 32'h84c87814;
            59: round_constant = 32'h8cc70208;
            60: round_constant = 32'h90befffa;
            61: round_constant = 32'ha4506ceb;
            62: round_constant = 32'hbef9a3f7;
            63: round_constant = 32'hc67178f2;
            default: round_constant = 0;
        endcase
    endfunction

    function automatic [31:0] carry(input [31:0] x, y, z);
        carry = ((x & y) | ((x | y) & z)) << 1;
    endfunction

    wire [31:0] big_sigma0 = {a[1:0], a[31:2]} ^
                             {a[12:0], a[31:13]} ^
                             {a[21:0], a[31:22]};
    wire [31:0] big_sigma1 = {e[5:0], e[31:6]} ^
                             {e[10:0], e[31:11]} ^
                             {e[24:0], e[31:25]};
    wire [31:0] choose = (e & f) ^ (~e & g);
    wire [31:0] majority = (a & b) ^ (a & c) ^ (b & c);
    wire [31:0] t1_sum = h_plus_kw ^ big_sigma1 ^ choose;
    wire [31:0] t1_carry = carry(h_plus_kw, big_sigma1, choose);
    wire [31:0] a_sum = t1_sum ^ t1_carry ^ big_sigma0;
    wire [31:0] a_carry = carry(t1_sum, t1_carry, big_sigma0);
    wire [31:0] next_k = round_constant(round_index + 6'd1);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= IDLE;
            round_index <= 0;
            initial_state <= 0;
            {a, b, c, d, e, f, g, h_plus_kw} <= 0;
            done <= 0;
            state_out <= 0;
        end else begin
            done <= 0;
            case (state)
                IDLE: if (launch) begin
                    initial_state <= state_in;
                    {a, b, c, d, e, f, g} <= state_in[255:32];
                    h_plus_kw <= state_in[31:0] + round_constant(6'd0) + block_data[511:480];
                    round_index <= 0;
                    state <= ROUND;
                end
                ROUND: begin
                    a <= (a_sum ^ a_carry ^ majority) + carry(a_sum, a_carry, majority);
                    {b, c, d} <= {a, b, c};
                    e <= (t1_sum ^ t1_carry ^ d) + carry(t1_sum, t1_carry, d);
                    {f, g} <= {e, f};
                    // The next round's h is the current g. Sum it with K and W ahead of use.
                    h_plus_kw <= (g ^ next_k ^ next_word) + carry(g, next_k, next_word);
                    if (round_index == 6'd63) begin
                        h_plus_kw <= g;
                        state <= FEED;
                    end else
                        round_index <= round_index + 6'd1;
                end
                FEED: begin
                    state_out <= {
                        initial_state[255:224] + a,
                        initial_state[223:192] + b,
                        initial_state[191:160] + c,
                        initial_state[159:128] + d,
                        initial_state[127:96] + e,
                        initial_state[95:64] + f,
                        initial_state[63:32] + g,
                        initial_state[31:0] + h_plus_kw
                    };
                    done <= 1;
                    state <= IDLE;
                end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
