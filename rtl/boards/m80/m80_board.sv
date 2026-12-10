//============================================================================
//  m80_board.sv - Irem M80-A-A board (Match It / Shisensho, Tamtex)
//  Copyright (C) 2026 Rodimus
//
//  Boards never instantiate a CPU, sound chip, ROM store or board RAM. Drive the pool ports.
//  Based on MAME irem/m80.cpp (Nicola Salmoria, BSD-3-Clause)
//
//  Main CPU, video (one 64 x 32 tile layer, palette), flip; sound CPU + YM2151 + sample counter / DAC (pool
//  m72audio, sample ROM in DDR3) + RST interrupt buffer (pool rstbuf).
//
//  Clock: CLK_SYS 48.0 MHz (pll_switch set 0). Pixel = /4 (12 MHz), CPU = fractional 3.579545 MHz.
//  Raster: 768 x 284, visible x 0-511 / y 0-255. Sync positions not documented: placed inside the blanking with
//  porches #unverified.
//
//  Rendering: every visible line is drawn one line ahead into the tile line buffer (pool block 7, double buffered,
//  index = x); tile rows come from DDR3 through rom_rows (client 0). The display reads the buffer one pixel ahead
//  and reads R / G / B from the palette RAM (block 2 port B), 4 clocks per pixel.
//  Flip = CRT flip XOR the board's flip DIP (DSW2 bit 0, active low).
//============================================================================

module m80_board
(
    input  logic        clk,
    input  logic        reset,
    input  logic        pause,
    input  logic  [7:0] variant,
    output logic        ce_pix,

    input  logic [47:0] in_ports,

    output chip_pool_pkg::z80w_i_t     z80_0_i,
    input  chip_pool_pkg::z80w_o_t     z80_0_o,
    output chip_pool_pkg::z80w_i_t     z80_1_i,
    input  chip_pool_pkg::z80w_o_t     z80_1_o,
    output chip_pool_pkg::ym2151_i_t   ym2151_0_i,
    input  chip_pool_pkg::ym2151_o_t   ym2151_0_o,
    output chip_pool_pkg::rstbuf_i_t   rstbuf_0_i,
    input  chip_pool_pkg::rstbuf_o_t   rstbuf_0_o,
    output chip_pool_pkg::m72audio_i_t m72audio_0_i,
    input  chip_pool_pkg::m72audio_o_t m72audio_0_o,

    output logic [17:0] rom0_a,
    input  logic  [7:0] rom0_d,
    output logic [17:0] rom1_a,
    input  logic  [7:0] rom1_d,

    output logic        ddr_row_req,
    output logic [24:0] ddr_row_addr,
    input  logic [63:0] ddr_row_q,
    input  logic        ddr_row_rdy,
    output logic        ddr_byte_en,
    output logic [24:0] ddr_byte_addr,
    input  logic  [7:0] ddr_byte_q,
    input  logic        ddr_byte_rdy,

    input  logic        crt_flip,
    input  logic  [3:0] h_adj,
    input  logic  [3:0] v_adj,

    output logic  [7:0] video_r,
    output logic  [7:0] video_g,
    output logic  [7:0] video_b,
    output logic        video_hs,
    output logic        video_vs,
    output logic        video_hblank,
    output logic        video_vblank,

    output logic signed [15:0] audio_l,
    output logic signed [15:0] audio_r,

    input  logic [15:0] hs_address,
    input  logic  [7:0] hs_data_in,
    output logic  [7:0] hs_data_out,
    input  logic        hs_write,

    output ram_pool_pkg::pram_i_t [8:0] pr_i,
    input  ram_pool_pkg::pram_o_t [8:0] pr_o
);

// index-0 base of the tile ROM (tools/gen_mra.py REGIONS "tiles"): two 512K plane halves
localparam logic [24:0] TILES_LO = 25'h080000, TILES_HI = 25'h100000;

/////////////////////////////  Clock enables  /////////////////////////////

logic [1:0] ph;
always_ff @(posedge clk) ph <= reset ? 2'd0 : ph + 2'd1;
assign ce_pix = ph == 2'd3;

localparam logic [26:0] CPU_NUM = 27'd3579545, CPU_DEN = 27'd48000000;
logic [26:0] cacc;
logic        cpu_ce;
wire  [26:0] cacc_n = cacc + CPU_NUM;
always_ff @(posedge clk) begin
    if (reset) begin
        cacc   <= 27'd0;
        cpu_ce <= 1'b0;
    end else if (cacc_n >= CPU_DEN) begin
        cacc   <= cacc_n - CPU_DEN;
        cpu_ce <= 1'b1;
    end else begin
        cacc   <= cacc_n;
        cpu_ce <= 1'b0;
    end
end

/////////////////////////////  Video timing  /////////////////////////////

logic [9:0] hcnt;
logic [8:0] vcnt;
always_ff @(posedge clk) begin
    if (reset) begin
        hcnt <= 10'd0;
        vcnt <= 9'd0;
    end else if (ce_pix) begin
        if (hcnt == 10'd767) begin
            hcnt <= 10'd0;
            vcnt <= (vcnt == 9'd283) ? 9'd0 : vcnt + 9'd1;
        end else begin
            hcnt <= hcnt + 10'd1;
        end
    end
end

wire       hblank = hcnt >= 10'd512;
wire       vblank = vcnt >= 9'd256;
wire [9:0] hs0    = 10'd600 + {{4{h_adj[3]}}, h_adj, 2'b00};   // 568-628 (blanking 512-767)
wire [8:0] vs0    = 9'd264 + {{5{v_adj[3]}}, v_adj};           // 256-271
wire       hsync  = hcnt >= hs0 && hcnt < hs0 + 10'd56;
wire       vsync  = vcnt >= vs0 && vcnt < vs0 + 9'd4;

wire       flip   = crt_flip ^ ~in_ports[32];                  // DSW2 bit 0: Flip Screen (active low)

/////////////////////////////  Main CPU  /////////////////////////////

wire [15:0] ma    = z80_0_o.a;
wire  [7:0] mdo   = z80_0_o.dout;
wire        mmreq = ~z80_0_o.mreq_n & z80_0_o.rfsh_n;
wire        mwr   = ~z80_0_o.wr_n;
wire        mio   = ~z80_0_o.iorq_n & z80_0_o.m1_n;
wire        minta = ~z80_0_o.iorq_n & ~z80_0_o.m1_n;

logic [2:0] bank, gfxbank;
logic [7:0] snd_latch;
logic       snd_pend;
logic       mio_wr_d, irq;

wire m_wr_io = mio & mwr & ~mio_wr_d;
wire m_latch = m_wr_io && ma[7:0] == 8'h01;     // sound latch write (sets the pending flag)

// IO writes: 00 coin counters, 01 sound latch, 02 bank (bits 0-2 ROM bank, 3-5 tile bank)
always_ff @(posedge clk) begin
    mio_wr_d <= mio & mwr;
    if (reset) begin
        bank      <= 3'd0;
        gfxbank   <= 3'd0;
        snd_latch <= 8'd0;
    end else if (m_wr_io) begin
        case (ma[7:0])
            8'h01: snd_latch <= mdo;
            8'h02: begin bank <= mdo[2:0]; gfxbank <= mdo[5:3]; end
            default: ;
        endcase
    end
end

// VBLANK IRQ: raised at line 256, held until the interrupt acknowledge
always_ff @(posedge clk) begin
    if (reset)
        irq <= 1'b0;
    else if (ce_pix && hcnt == 10'd767 && vcnt == 9'd255)
        irq <= 1'b1;
    else if (minta)
        irq <= 1'b0;
end

// main ROM 128K at index 0: 0000-7FFF = banks 0-1, 8000-BFFF = bank 0-7
assign rom0_a = ma[15] ? {1'b0, bank, ma[13:0]} : {3'd0, ma[14:0]};

logic [7:0] mport;
always_comb begin
    case (ma[7:0])                                             // 00 DSW1, 01 DSW2, 02 P1, 03 P2, 04 COIN
        8'h00:   mport = in_ports[31:24];
        8'h01:   mport = in_ports[39:32];
        8'h02:   mport = in_ports[7:0];
        8'h03:   mport = in_ports[15:8];
        8'h04:   mport = in_ports[23:16];
        default: mport = 8'hFF;
    endcase
end

wire m_rom   = ~ma[15] | ~ma[14];                 // 0000-BFFF
wire m_pal   = ma[15:11] == 5'b11001;             // C800-CFFF (C800-CAFF used)
wire m_vram  = ma[15:12] == 4'hD;                 // D000-DFFF
wire m_wram  = ma[15:13] == 3'b111;               // E000-FFFF

logic [7:0] mdi;
always_comb begin
    if (minta)       mdi = 8'hFF;
    else if (mio)    mdi = mport;
    else if (m_rom)  mdi = rom0_d;
    else if (m_pal)  mdi = pr_o[2].a_q;
    else if (m_vram) mdi = pr_o[1].a_q;
    else if (m_wram) mdi = pr_o[0].a_q;
    else             mdi = 8'hFF;
end

assign z80_0_i = {cpu_ce & ~pause, 1'b1, ~irq, 1'b1, mdi};

/////////////////////////////  Sound CPU, FM, samples  /////////////////////////////
// Sound Z80: 0000-3FFF ROM (index 0x20000), FD00-FFFF RAM. IO: 00-01 YM2151, 80 read latch / 80-81 sample address
// (shisen wiring: << 2), 82 sample to DAC (+1), 83 latch acknowledge, 84 sample ROM byte. IM 0 vector from the RST
// buffer: RST 18 = latch pending, RST 28 = YM2151 /IRQ. NMI at the start of every odd line.

logic [26:0] sacc;
logic        snd_ce;
wire  [26:0] sacc_n = sacc + CPU_NUM;           // sound CPU and YM2151 run from the same 3.579545 MHz crystal
always_ff @(posedge clk) begin
    if (reset)                  begin sacc <= 27'd0; snd_ce <= 1'b0; end
    else if (sacc_n >= CPU_DEN) begin sacc <= sacc_n - CPU_DEN; snd_ce <= 1'b1; end
    else                        begin sacc <= sacc_n; snd_ce <= 1'b0; end
end

wire [15:0] sa    = z80_1_o.a;
wire  [7:0] sdo   = z80_1_o.dout;
wire        smreq = ~z80_1_o.mreq_n & z80_1_o.rfsh_n;
wire        srd   = ~z80_1_o.rd_n;
wire        swr   = ~z80_1_o.wr_n;
wire        sio   = ~z80_1_o.iorq_n & z80_1_o.m1_n;
wire        sinta = ~z80_1_o.iorq_n & ~z80_1_o.m1_n;

logic       sio_wr_d;
always_ff @(posedge clk) sio_wr_d <= sio & swr;
wire s_wr_io = sio & swr & ~sio_wr_d;

always_ff @(posedge clk) begin
    if (reset)                              snd_pend <= 1'b0;
    else if (m_latch)                       snd_pend <= 1'b1;
    else if (s_wr_io && sa[7:0] == 8'h83)   snd_pend <= 1'b0;
end

logic [4:0] nmi_cnt;
always_ff @(posedge clk) begin
    if (reset)                                       nmi_cnt <= 5'd0;
    else if (ph == 2'd0 && hcnt == 10'd0 && vcnt[0]) nmi_cnt <= 5'd31;
    else if (nmi_cnt != 5'd0)                        nmi_cnt <= nmi_cnt - 5'd1;
end

wire s_ym   = sio && sa[7:1] == 7'd0;
wire s_rd84 = sio && srd && sa[7:0] == 8'h84;
wire s_ram  = sa[15:8] == 8'hFD || sa[15:8] == 8'hFE || sa[15:8] == 8'hFF;

logic [7:0] sport;
always_comb begin
    if (s_ym)                     sport = ym2151_0_o.dout;
    else if (sa[7:0] == 8'h80)    sport = snd_latch;
    else if (sa[7:0] == 8'h84)    sport = m72audio_0_o.dout;
    else                          sport = 8'hFF;
end

logic [7:0] sdi;
always_comb begin
    if (sinta)            sdi = rstbuf_0_o.vec;
    else if (sio)         sdi = sport;
    else if (!sa[15])     sdi = rom1_d;             // 0000-3FFF mirrored over 0000-7FFF
    else if (s_ram)       sdi = pr_o[3].a_q;
    else                  sdi = 8'hFF;
end

assign rom1_a  = 18'h20000 + {4'd0, sa[13:0]};
assign z80_1_i = {snd_ce & ~pause, ~(s_rd84 & ~m72audio_0_o.ready), ~rstbuf_0_o.int_o, nmi_cnt == 5'd0, sdi};

assign rstbuf_0_i   = {reset, 1'b0, snd_pend, ~ym2151_0_o.irq_n, 1'b0};
assign ym2151_0_i   = {reset, snd_ce, ~s_ym, ~swr, ~srd, sa[0], sdo, 1'b1};

// m72audio: shisen wiring (mode 1), sample ROM = 256K region m72 at index-0 0x40000 (mirrored), DDR3 byte port
assign m72audio_0_i = {reset, 2'd1, s_wr_io && sa[7:1] == 7'h40, {1'b0, sa[0]}, 1'b0, 24'd0,
                       s_wr_io && sa[7:0] == 8'h82, sdo, ddr_byte_q, ddr_byte_rdy};
assign ddr_byte_en   = 1'b1;
assign ddr_byte_addr = 25'h040000 + {7'd0, m72audio_0_o.rom_a[17:0]};

// mixer: YM2151 L / R x 0.5 + DAC x 0.25 on both
function automatic logic signed [15:0] sat16(input logic signed [17:0] x);
    sat16 = (x > 18'sd32767) ? 16'sh7FFF : (x < -18'sd32768) ? 16'sh8000 : x[15:0];
endfunction
wire signed [17:0] dac18 = {{2{m72audio_0_o.sample[15]}}, m72audio_0_o.sample};    // signed wires: >>> is arithmetic
wire signed [17:0] yml18 = {{2{ym2151_0_o.left[15]}},  ym2151_0_o.left};
wire signed [17:0] ymr18 = {{2{ym2151_0_o.right[15]}}, ym2151_0_o.right};
always_ff @(posedge clk) begin
    audio_l <= sat16((yml18 >>> 1) + (dac18 >>> 2));
    audio_r <= sat16((ymr18 >>> 1) + (dac18 >>> 2));
end

/////////////////////////////  Line-ahead render control  /////////////////////////////

wire [8:0] vnext   = (vcnt == 9'd283) ? 9'd0 : vcnt + 9'd1;
wire       line_go = ph == 2'd0 && hcnt == 10'd0 && vnext < 9'd256 && !reset;
wire [7:0] go_ly   = flip ? ~vnext[7:0] : vnext[7:0];
wire       go_buf  = vnext[0];

/////////////////////////////  DDR3 row client  /////////////////////////////

logic [1:0]       rr_req, rr_gnt, rr_rdy;
logic [1:0][24:0] rr_addr;
logic [63:0]      rr_q;
logic             tx_rq;
logic [24:0]      tx_ra;

rom_rows #(.N(2), .INFL(4)) rows
(
    .clk(clk), .reset(reset),
    .req(rr_req), .addr(rr_addr), .gnt(rr_gnt), .rdy(rr_rdy), .q(rr_q),
    .row_req(ddr_row_req), .row_addr(ddr_row_addr), .row_q(ddr_row_q), .row_rdy(ddr_row_rdy)
);

assign rr_req  = {1'b0, tx_rq};
assign rr_addr = {25'd0, tx_ra};

/////////////////////////////  Tile engine (client 0 -> block 7)  /////////////////////////////
// 64 x 32 tiles of 8 x 8 (video RAM D000: [0] tile low, [1] colour 4 / tile high 4; tile bank = bank bits 3-5).
// A tile row = bytes t*16 + (left 0 / right 8) + y in each plane half: 4 DDR3 words, one byte used from each.

typedef enum logic [2:0] {TX_IDLE, TX_VR0, TX_VR1, TX_VR2, TX_REQ, TX_WAIT} tx_st_t;
tx_st_t     tx_st;
logic [5:0] tx_k;                  // tile 0-63
logic [7:0] tx_ly;
logic       tx_buf;
logic [2:0] tx_gb;
logic [7:0] tx_low;
logic [7:0] tx_attr;
logic [1:0] tx_wi;
logic [1:0] tx_pend;
logic       tx_rqb, tx_cpb, tx_wrb;
logic [1:0] tx_cpn;
logic [1:0] tx_full;
logic [7:0] tx_wb  [0:1][0:3];
logic [3:0] tx_col [0:1];
logic [5:0] tx_kk  [0:1];
logic       tx_wr;
logic [2:0] tx_j;
logic       tx_px_we;
logic [9:0] tx_px_a;
logic [7:0] tx_px_d;

wire [14:0] tx_tile = {tx_gb, tx_attr[3:0], tx_low};
wire [24:0] tx_word = TILES_LO + {6'd0, tx_tile, 4'd0} + {21'd0, tx_wi[0], 3'd0}
                    + (tx_wi[1] ? (TILES_HI - TILES_LO) : 25'd0);

// writer pixel: pixels 0-3 from byte y, 4-7 from byte 8 + y; bit 7-n / 3-n, MSB plane pair in the low half
logic [7:0] tx_lo, tx_hi;
logic [3:0] tx_pix;
always_comb begin
    tx_lo  = tx_wb[tx_wrb][{1'b0, tx_j[2]}];
    tx_hi  = tx_wb[tx_wrb][{1'b1, tx_j[2]}];
    tx_pix = {tx_lo[3'd7 - {1'b0, tx_j[1:0]}], tx_lo[3'd3 - {1'b0, tx_j[1:0]}],
              tx_hi[3'd7 - {1'b0, tx_j[1:0]}], tx_hi[3'd3 - {1'b0, tx_j[1:0]}]};
end

always_ff @(posedge clk) begin
    tx_rq    <= 1'b0;
    tx_px_we <= 1'b0;
    if (reset) begin
        tx_st   <= TX_IDLE;
        tx_pend <= 2'd0;
        tx_rqb  <= 1'b0;
        tx_cpb  <= 1'b0;
        tx_wrb  <= 1'b0;
        tx_cpn  <= 2'd0;
        tx_full <= 2'b00;
        tx_wr   <= 1'b0;
    end else begin
        case (tx_st)
            TX_IDLE:
                if (line_go) begin
                    tx_ly  <= go_ly;
                    tx_buf <= go_buf;
                    tx_gb  <= gfxbank;
                    tx_k   <= 6'd0;
                    tx_st  <= TX_VR0;
                end
            TX_VR0: if (tx_pend != 2'd2) tx_st <= TX_VR1;     // address = tile byte 0
            TX_VR1: begin tx_low  <= pr_o[1].b_q; tx_st <= TX_VR2; end   // address = byte 1
            TX_VR2: begin tx_attr <= pr_o[1].b_q; tx_wi <= 2'd0; tx_st <= TX_REQ; end
            TX_REQ: begin
                tx_rq <= 1'b1;
                tx_ra <= tx_word;
                tx_st <= TX_WAIT;
            end
            TX_WAIT:
                if (rr_gnt[0]) begin
                    if (tx_wi != 2'd3) begin
                        tx_wi <= tx_wi + 2'd1;
                        tx_st <= TX_REQ;
                    end else begin
                        tx_col[tx_rqb] <= tx_attr[7:4];
                        tx_kk[tx_rqb]  <= tx_k;
                        tx_rqb <= ~tx_rqb;
                        tx_k   <= tx_k + 6'd1;
                        tx_st  <= (tx_k == 6'd63) ? TX_IDLE : TX_VR0;
                    end
                end
            default: tx_st <= TX_IDLE;
        endcase

        if (rr_rdy[0]) begin
            tx_wb[tx_cpb][tx_cpn] <= rr_q[{tx_ly[2:0], 3'b000} +: 8];
            tx_cpn <= tx_cpn + 2'd1;
            if (tx_cpn == 2'd3) begin
                tx_full[tx_cpb] <= 1'b1;
                tx_cpb <= ~tx_cpb;
            end
        end

        if (!tx_wr) begin
            if (tx_full[tx_wrb]) begin
                tx_wr <= 1'b1;
                tx_j  <= 3'd0;
            end
        end else begin
            tx_px_we <= 1'b1;
            tx_px_a  <= {tx_buf, tx_kk[tx_wrb], tx_j};
            tx_px_d  <= {tx_col[tx_wrb], tx_pix};
            tx_j <= tx_j + 3'd1;
            if (tx_j == 3'd7) begin
                tx_wr <= 1'b0;
                tx_full[tx_wrb] <= 1'b0;
                tx_wrb <= ~tx_wrb;
            end
        end

        tx_pend <= tx_pend + {1'b0, tx_st == TX_WAIT && rr_gnt[0] && tx_wi == 2'd3}
                           - {1'b0, tx_wr && tx_j == 3'd7};
    end
end

/////////////////////////////  Display: palette  /////////////////////////////
// The buffer is addressed for the NEXT pixel, so its entry is there at phase 0; R / G / B are read at phases 0 / 1 / 2
// (palette RAM C800: R 0x000, G 0x100, B 0x200, 5 bits each) and B is taken straight from the RAM at the pixel enable.

wire       active = !hblank && !vblank;
wire       h_last = hcnt == 10'd767;
wire [9:0] n_h    = h_last ? 10'd0 : hcnt + 10'd1;
wire       n_buf  = h_last ? vnext[0] : vcnt[0];
wire [8:0] n_idx  = flip ? ~n_h[8:0] : n_h[8:0];

wire [7:0] t_q = pr_o[7].b_q;

logic [7:0] pen;
logic [4:0] cr, cg;
always_ff @(posedge clk) begin
    if (ph == 2'd0) pen <= t_q;
    if (ph == 2'd1) cr  <= pr_o[2].b_q[4:0];
    if (ph == 2'd2) cg  <= pr_o[2].b_q[4:0];
end

logic [10:0] pal_a;
always_comb begin
    case (ph)
        2'd0:    pal_a = {3'd0, t_q};
        2'd1:    pal_a = {3'd1, pen};
        default: pal_a = {3'd2, pen};
    endcase
end

wire [4:0] cb = pr_o[2].b_q[4:0];

always_ff @(posedge clk) begin
    if (ce_pix) begin
        video_r      <= active ? {cr, cr[4:2]} : 8'd0;
        video_g      <= active ? {cg, cg[4:2]} : 8'd0;
        video_b      <= active ? {cb, cb[4:2]} : 8'd0;
        video_hs     <= hsync;
        video_vs     <= vsync;
        video_hblank <= hblank;
        video_vblank <= vblank;
    end
end

/////////////////////////////  RAM pool ports  /////////////////////////////
// pram_i_t = {a_addr[15:0], a_d, a_we, b_addr[15:0], b_d, b_we}

assign pr_i[0] = {3'd0, ma[12:0], mdo, mmreq & mwr & m_wram,                       // work RAM E000-FFFF
                  3'd0, hs_address[12:0], hs_data_in, hs_write};                   // hiscore
assign pr_i[1] = {4'd0, ma[11:0], mdo, mmreq & mwr & m_vram,                       // video RAM D000-DFFF
                  4'd0, tx_ly[7:3], tx_k, tx_st == TX_VR1, 8'd0, 1'b0};            // tile engine
assign pr_i[2] = {5'd0, ma[10:0], mdo, mmreq & mwr & m_pal,                        // palette C800-CAFF
                  5'd0, pal_a, 8'd0, 1'b0};                                        // display
assign pr_i[3] = {4'd0, sa[11:0], sdo, smreq & swr & s_ram,                         // sound RAM FD00-FFFF
                  16'd0, 8'd0, 1'b0};
assign pr_i[4] = '0;
assign pr_i[5] = '0;
assign pr_i[6] = '0;
assign pr_i[7] = {6'd0, tx_px_a, tx_px_d, tx_px_we,                                // tile line buffer
                  6'd0, n_buf, n_idx, 8'd0, 1'b0};                                 // display (next pixel)
assign pr_i[8] = '0;

assign hs_data_out = pr_o[0].b_q;

endmodule
