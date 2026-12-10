//============================================================================
//  m75_board.sv - Irem M75 board (Vigilante; Duintronic Buccaneers / Bowmen variants later)
//  Copyright (C) 2026 Rodimus
//
//  Boards never instantiate a CPU, sound chip, ROM store or board RAM. Drive the pool ports.
//  Based on MAME irem/vigilant.cpp (Mike Balfour, BSD-3-Clause)
//
//  Variants: 1 Vigilante, 2 Kickle Cubicle (M77: no rear layer, 512 x 284 raster at 8 MHz, 384 visible),
//  3 / 4 Duintronic (Buccaneers / Captain X), 5 Bowmen (Ten-Level).
//  Main CPU, video (rear layer, text layer, sprites, palette), CRT flip; sound CPU + YM2151 (Duintronic / Bowmen:
//  2 x YM2203) + sample counter / DAC (pool m72audio, sample ROM in DDR3) + RST interrupt buffer (pool rstbuf).
//
//  Clock: CLK_SYS 36.864 MHz (pll_switch set 1; Bowmen 36.0 MHz, set 2). Pixel = /6 (6.144 / 6.0 MHz), main CPU =
//  fractional enable: 3.579545 MHz (Vigilante), 5.0688 MHz (Duintronic), 6.0 MHz (Bowmen).
//  Raster (measured on a PCB): 384 x 284, visible x 128-383 / y 0-255 (M77: 512 x 284, x 64-447). Sync positions not documented:
//  placed inside the blanking with porches #unverified.
//
//  Rendering: every visible line is drawn one line ahead into pool line buffers (double buffered, index = x - first visible x):
//    sprites -> block 5, text -> block 7, rear -> block 8; graphics rows come from DDR3 through rom_rows
//    (client 0 sprites, 1 text, 2 rear). The display reads the three buffers, picks the pen (layer priority) and
//    reads R / G / B from the palette RAM (block 2 port B), 6 clocks per pixel.
//============================================================================

module m75_board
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
    output chip_pool_pkg::ym2203sv_i_t ym2203_0_i,
    input  chip_pool_pkg::ym2203sv_o_t ym2203_0_o,
    output chip_pool_pkg::ym2203sv_i_t ym2203_1_i,
    input  chip_pool_pkg::ym2203sv_o_t ym2203_1_o,
    output chip_pool_pkg::rstbuf_i_t   rstbuf_0_i,
    input  chip_pool_pkg::rstbuf_o_t   rstbuf_0_o,
    output chip_pool_pkg::m72audio_i_t m72audio_0_i,
    input  chip_pool_pkg::m72audio_o_t m72audio_0_o,
    output chip_pool_pkg::mc68705p3_i_t mc68705p3_0_i,   // R3 build (dispatcher); captainx only
    input  chip_pool_pkg::mc68705p3_o_t mc68705p3_0_o,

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

// index-0 bases of the DDR3 regions (tools/gen_mra.py REGIONS)
localparam logic [24:0] CHARS_LO = 25'h080000, CHARS_HI = 25'h090000;   // chars 0x20000: two 64K plane halves
localparam logic [24:0] SPR_LO   = 25'h0A0000;                          // sprites: two plane halves (256K; Bowmen 64K)
localparam logic [24:0] BG_BASE  = 25'h120000;                          // bgtiles: 64K per 512 x 256 page

wire is_bowmen = variant == 8'd5;
wire is_duin   = variant == 8'd3 || variant == 8'd4;
wire is_m77    = variant == 8'd2;
wire is_capx   = variant == 8'd4;                    // Captain X: decryption RAM written by an M68705R3
wire [8:0] XS  = is_m77 ? 9'd64  : 9'd128;          // first visible x
wire [8:0] XW  = is_m77 ? 9'd384 : 9'd256;          // visible width
wire alt_gfx   = is_bowmen | is_duin;               // Duintronic gfx: sprite pixels 3-0 per group, rear planes reversed
wire [24:0] spr_hi = SPR_LO + (is_bowmen ? 25'h010000 : 25'h040000);

/////////////////////////////  Clock enables  /////////////////////////////

logic [2:0] ph;
always_ff @(posedge clk) ph <= (reset || ph == 3'd5) ? 3'd0 : ph + 3'd1;
assign ce_pix = ph == 3'd5;

// main CPU enable: CPU_NUM / CPU_DEN of CLK_SYS
wire  [26:0] CPU_NUM = is_bowmen ? 27'd6000000  : is_capx ? 27'd5000000 : is_duin ? 27'd5068800 : 27'd3579545;
wire  [26:0] CPU_DEN = is_bowmen ? 27'd36000000 : is_m77 ? 27'd48000000 : 27'd36864000;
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

logic [8:0] hcnt, vcnt;
always_ff @(posedge clk) begin
    if (reset) begin
        hcnt <= 9'd0;
        vcnt <= 9'd0;
    end else if (ce_pix) begin
        if (hcnt == (is_m77 ? 9'd511 : 9'd383)) begin
            hcnt <= 9'd0;
            vcnt <= (vcnt == 9'd283) ? 9'd0 : vcnt + 9'd1;
        end else begin
            hcnt <= hcnt + 9'd1;
        end
    end
end

wire       hblank = hcnt < XS || hcnt >= XS + XW;
wire       vblank = vcnt >= 9'd256;
wire [8:0] hs0    = (is_m77 ? 9'd472 : 9'd32) + {{4{h_adj[3]}}, h_adj, 1'b0};   // inside the 128-pixel blanking
wire [8:0] hs_d   = hcnt - hs0;                                                // M77: sync wraps past 511
wire [8:0] vs0    = 9'd264 + {{5{v_adj[3]}}, v_adj};           // 256-271
wire       hsync  = hs_d < 9'd32;
wire       vsync  = vcnt >= vs0 && vcnt < vs0 + 9'd4;

/////////////////////////////  Main CPU  /////////////////////////////

wire [15:0] ma    = z80_0_o.a;
wire  [7:0] mdo   = z80_0_o.dout;
wire        mmreq = ~z80_0_o.mreq_n & z80_0_o.rfsh_n;
wire        mrd   = ~z80_0_o.rd_n;
wire        mwr   = ~z80_0_o.wr_n;
wire        mio   = ~z80_0_o.iorq_n & z80_0_o.m1_n;
wire        minta = ~z80_0_o.iorq_n & ~z80_0_o.m1_n;

logic [2:0] bank;
logic [7:0] hscr_l, rscr_l, rear_col_r;
logic       hscr_h, rear_dis;
logic [4:0] rscr_h;
logic [7:0] snd_latch;
logic       snd_pend;
logic       mio_wr_d, irq;

wire m_wr_io = mio & mwr & ~mio_wr_d;          // one pulse per OUT
wire m_latch = m_wr_io && ma[7:0] == (is_m77 ? 8'h06 : 8'h00);   // sound latch write (sets the pending flag)

// IO writes: 00 sound latch, 04 PBANK, 80-81 HSPL / HSPH, 82-83 RHSPL / RHSPH, 84 RCOD (Bowmen: rear scroll 12-13,
// RCOD 14, no text scroll)
always_ff @(posedge clk) begin
    mio_wr_d <= mio & mwr;
    if (reset) begin
        bank       <= 3'd0;
        hscr_l     <= 8'd0;
        hscr_h     <= 1'b0;
        rscr_l     <= 8'd0;
        rscr_h     <= 5'd0;
        rear_col_r <= 8'd0;
        rear_dis   <= 1'b1;
        snd_latch  <= 8'd0;
    end else if (m_wr_io) begin
        if (is_m77) begin                      // M77: 00 coin counters / flip, 04 PBANK, 06 sound latch
            case (ma[7:0])
                8'h04: bank <= mdo[2:0];
                8'h06: snd_latch <= mdo;
                default: ;
            endcase
        end else if (!is_bowmen) begin
            case (ma[7:0])
                8'h00: snd_latch <= mdo;
                8'h04: bank <= mdo[2:0];
                8'h80: hscr_l <= mdo;
                8'h81: hscr_h <= mdo[0];
                8'h82: rscr_l <= mdo;
                8'h83: rscr_h <= {2'b00, mdo[2:0]};
                8'h84: begin rear_dis <= mdo[6]; rear_col_r <= {4'd0, mdo[3:0] & 4'hD}; end
                default: ;
            endcase
        end else begin
            case (ma[7:0])
                8'h00: snd_latch <= mdo;
                8'h04: bank <= mdo[2:0];
                8'h12: rscr_l <= mdo;
                8'h13: rscr_h <= mdo[4:0];
                8'h14: begin rear_dis <= mdo[6]; rear_col_r <= {4'd0, mdo[3:0]}; end
                default: ;
            endcase
        end
    end
end

// VBLANK IRQ: raised at line 256, held until the interrupt acknowledge
always_ff @(posedge clk) begin
    if (reset)
        irq <= 1'b0;
    else if (ce_pix && hcnt == (is_m77 ? 9'd511 : 9'd383) && vcnt == 9'd255)
        irq <= 1'b1;
    else if (minta)
        irq <= 1'b0;
end

assign rom0_a = ma[15] ? (18'h18000 + {1'b0, bank, ma[13:0]}) : {3'd0, ma[14:0]};

// Bowmen main ROM is bit-swapped (data bits 7..0 = stored bits 2,5,0,7,6,1,4,3): decoded on read
wire [7:0] mrom = is_bowmen ? {rom0_d[2], rom0_d[5], rom0_d[0], rom0_d[7], rom0_d[6], rom0_d[1], rom0_d[4], rom0_d[3]}
                            : rom0_d;

logic [7:0] mport;
always_comb begin
    if (is_m77) case (ma[7:0])                                            // M77: 00 DSW1, 01 DSW2, 02-04 IN0-2
        8'h00:   mport = in_ports[31:24];
        8'h01:   mport = in_ports[39:32];
        8'h02:   mport = in_ports[7:0];
        8'h03:   mport = in_ports[15:8];
        8'h04:   mport = in_ports[23:16];
        default: mport = 8'hFF;
    endcase
    else case (ma[7:0])
        8'h00:   mport = in_ports[7:0];                                   // IN0
        8'h01:   mport = in_ports[15:8];                                  // IN1
        8'h02:   mport = in_ports[23:16];                                 // IN2
        8'h03:   mport = is_bowmen ? in_ports[39:32] : in_ports[31:24];   // DSW1 (Bowmen: DSW2)
        8'h04:   mport = is_bowmen ? in_ports[31:24] : in_ports[39:32];   // DSW2 (Bowmen: DSW1)
        default: mport = 8'hFF;
    endcase
end

wire m_rom   = ~ma[15] | ~ma[14];                 // 0000-BFFF
wire m_spr   = ma[15:8]  == 8'hC0;                // C000-C0FF (sprites at C020-C0DF)
wire m_pal   = ma[15:11] == 5'b11001;             // C800-CFFF
wire m_vram  = ma[15:12] == 4'hD;                 // D000-DFFF
wire m_wram  = is_m77 ? ma[15:13] == 3'b111 : ma[15:12] == 4'hE;   // E000-EFFF (M77: E000-FFFF)

// Captain X: 0000-7FFF reads RAM[{A0, ROM byte}] ^ $FF from the decryption RAM (pool block 6, port A)
wire [7:0] capx_d = pr_o[6].a_q ^ 8'hFF;

logic [7:0] mdi;
always_comb begin
    if (minta)       mdi = 8'hFF;
    else if (mio)    mdi = mport;
    else if (m_rom)  mdi = (is_capx && !ma[15]) ? capx_d : mrom;
    else if (m_spr)  mdi = pr_o[4].a_q;
    else if (m_pal)  mdi = pr_o[2].a_q;
    else if (m_vram) mdi = pr_o[1].a_q;
    else if (m_wram) mdi = pr_o[0].a_q;
    else             mdi = 8'hFF;
end

/////////////////////////////  Captain X MCU (M68705R3)  /////////////////////////////
// Port callbacks as the MCU's latch / DDR change (port A open drain: latch | ~DDR; B / C: latch): A = low
// decryption-RAM address, C = data, B: bit 1 falling = write RAM[{B6-4, A}] = C, bit 0 = main CPU runs (halted from
// reset until the MCU sets it). The MCU's oscillator is 2.5 MHz (5 MHz XTAL / 2, unverified clock).

logic [26:0] macc;
logic        mcu_ce;
wire  [26:0] macc_n = macc + 27'd2500000;
always_ff @(posedge clk) begin
    if (reset)                  begin macc <= 27'd0; mcu_ce <= 1'b0; end
    else if (macc_n >= CPU_DEN) begin macc <= macc_n - CPU_DEN; mcu_ce <= 1'b1; end
    else                        begin macc <= macc_n; mcu_ce <= 1'b0; end
end

// mc68705p3_i_t {reset, ce_4m, irq_n, pa_in, pb_in, pc_in, rom_wr, rom_addr, rom_data, pd_in, an_in}: pins read $FF
assign mc68705p3_0_i = {reset | ~is_capx, mcu_ce & ~pause, 1'b1, 8'hFF, 8'hFF, 8'hFF, 1'b0, 12'd0, 8'h00, 8'hFF, 32'hFFFFFFFF};

logic [7:0] pa_prev = 8'hFF, pb_lat_p, pb_ddr_p, pc_lat_p, pc_ddr_p;
logic [7:0] mcu_pa, mcu_pb, mcu_pc;           // last value passed to each port's callback
logic       dec_we;
logic [10:0] dec_a;
logic [7:0] dec_d;
wire  [7:0] pb_lat = mc68705p3_0_o.pb_out, pb_ddr = mc68705p3_0_o.pb_ddr;
wire  [7:0] pc_lat = mc68705p3_0_o.pc_out, pc_ddr = mc68705p3_0_o.pc_ddr;
wire        pb_cb  = ((pb_lat ^ pb_lat_p) & pb_ddr) != 8'd0 || pb_ddr != pb_ddr_p;
wire        pc_cb  = ((pc_lat ^ pc_lat_p) & pc_ddr) != 8'd0 || pc_ddr != pc_ddr_p;

always_ff @(posedge clk) begin
    dec_we <= 1'b0;
    if (reset || !is_capx) begin
        pa_prev  <= 8'hFF; pb_lat_p <= 8'hFF; pb_ddr_p <= 8'h00; pc_lat_p <= 8'hFF; pc_ddr_p <= 8'h00;
        mcu_pa   <= 8'h00; mcu_pb   <= 8'h00; mcu_pc   <= 8'h00;
    end else begin
        pa_prev  <= mc68705p3_0_o.pa_out;
        pb_lat_p <= pb_lat; pb_ddr_p <= pb_ddr; pc_lat_p <= pc_lat; pc_ddr_p <= pc_ddr;
        if (mc68705p3_0_o.pa_out != pa_prev) mcu_pa <= mc68705p3_0_o.pa_out;
        if (pc_cb) mcu_pc <= pc_lat;
        if (pb_cb) begin
            mcu_pb <= pb_lat;
            if (mcu_pb[1] && !pb_lat[1]) begin
                dec_we <= 1'b1;
                dec_a  <= {pb_lat[6:4], mcu_pa};
                dec_d  <= mcu_pc;
            end
        end
    end
end

wire main_run = !is_capx || mcu_pb[0];

assign z80_0_i = {cpu_ce & ~pause & main_run, 1'b1, ~irq, 1'b1, mdi};

/////////////////////////////  Sound CPU, FM, samples  /////////////////////////////
// Sound Z80: 0000-EFFF ROM (index 0x08000), F000-FFFF RAM. IO: 00-01 YM2151 (Duintronic / Bowmen: 00-01 / 02-03
// YM2203 x 2), 80 read latch / 80-81 sample address, 82 sample to DAC (+1), 83 latch acknowledge, 84 sample ROM byte.
// IM 0 vector from the RST buffer: RST 18 = latch pending, RST 28 = FM /IRQ. NMI at the start of every odd line.

wire fm2203 = is_duin | is_bowmen;

// sound CPU / FM chip enables: NUM / DEN of CLK_SYS
wire  [26:0] SND_NUM = is_bowmen ? 27'd6000000 : is_duin ? 27'd3072000 : 27'd3579545;
wire  [26:0] FM_NUM  = is_bowmen ? 27'd3000000 : is_duin ? 27'd3072000 : 27'd3579545;
logic [26:0] sacc, facc;
logic        snd_ce, fm_ce;
wire  [26:0] sacc_n = sacc + SND_NUM;
wire  [26:0] facc_n = facc + FM_NUM;
always_ff @(posedge clk) begin
    if (reset) begin
        sacc <= 27'd0; snd_ce <= 1'b0;
        facc <= 27'd0; fm_ce  <= 1'b0;
    end else begin
        if (sacc_n >= CPU_DEN) begin sacc <= sacc_n - CPU_DEN; snd_ce <= 1'b1; end
        else                   begin sacc <= sacc_n;           snd_ce <= 1'b0; end
        if (facc_n >= CPU_DEN) begin facc <= facc_n - CPU_DEN; fm_ce  <= 1'b1; end
        else                   begin facc <= facc_n;           fm_ce  <= 1'b0; end
    end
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
wire s_wr_io = sio & swr & ~sio_wr_d;           // one pulse per OUT

// sound latch pending (RST 18): set by the main CPU's latch write, cleared by the sound CPU's OUT 83
always_ff @(posedge clk) begin
    if (reset)                              snd_pend <= 1'b0;
    else if (m_latch)                       snd_pend <= 1'b1;
    else if (s_wr_io && sa[7:0] == 8'h83)   snd_pend <= 1'b0;
end

// NMI: a pulse at the start of every odd line (scanlines 1, 3, ... 283)
logic [4:0] nmi_cnt;
always_ff @(posedge clk) begin
    if (reset)                                    nmi_cnt <= 5'd0;
    else if (ph == 3'd0 && hcnt == 9'd0 && vcnt[0]) nmi_cnt <= 5'd31;
    else if (nmi_cnt != 5'd0)                     nmi_cnt <= nmi_cnt - 5'd1;
end

wire s_ym1   = sio && sa[7:1] == 7'd0;          // 00-01
wire s_ym2   = sio && sa[7:1] == 7'd1 && fm2203; // 02-03
wire s_rd84  = sio && srd && sa[7:0] == 8'h84;
wire fm_irq  = fm2203 ? ~ym2203_0_o.irq_n : ~ym2151_0_o.irq_n;

logic [7:0] sport;
always_comb begin
    if (s_ym1)                    sport = fm2203 ? ym2203_0_o.dout : ym2151_0_o.dout;
    else if (s_ym2)               sport = ym2203_1_o.dout;
    else if (sa[7:0] == 8'h80)    sport = snd_latch;
    else if (sa[7:0] == 8'h84)    sport = m72audio_0_o.dout;
    else                          sport = 8'hFF;
end

logic [7:0] sdi;
always_comb begin
    if (sinta)                 sdi = rstbuf_0_o.vec;
    else if (sio)              sdi = sport;
    else if (sa[15:12] != 4'hF) sdi = rom1_d;
    else                       sdi = pr_o[3].a_q;
end

assign rom1_a  = 18'h08000 + {2'd0, sa};
assign z80_1_i = {snd_ce & ~pause, ~(s_rd84 & ~m72audio_0_o.ready), ~rstbuf_0_o.int_o, nmi_cnt == 5'd0, sdi};

// rstbuf_i_t {rst, pos, in}: negative modification, in[2] RST 18, in[1] RST 28
assign rstbuf_0_i = {reset, 1'b0, snd_pend, fm_irq, 1'b0};

// YM2151 {rst, ce, cs_n, we_n, rd_n, a0, din, ic_n}
assign ym2151_0_i = {reset | fm2203, fm_ce, ~(s_ym1 & ~fm2203), ~swr, ~srd, sa[0], sdo, 1'b1};
// YM2203 {rst, ce, ic_n, cs_n, we_n, rd_n, a0, din, ioa_in, iob_in}
assign ym2203_0_i = {reset | ~fm2203, fm_ce, 1'b1, ~(s_ym1 & fm2203), ~swr, ~srd, sa[0], sdo, 8'hFF, 8'hFF};
assign ym2203_1_i = {reset | ~fm2203, fm_ce, 1'b1, ~s_ym2, ~swr, ~srd, sa[0], sdo, 8'hFF, 8'hFF};

// m72audio_i_t {rst, mode, addr_wr, offs, start_wr, start, data_wr, din, rom_d, rom_ok}: vigilant wiring (mode 0),
// sample ROM = 64K region m72 at index-0 0x40000 (mirrored), read through the DDR3 byte port
assign m72audio_0_i = {reset, 2'd0, s_wr_io && sa[7:1] == 7'h40, {1'b0, sa[0]}, 1'b0, 24'd0,
                       s_wr_io && sa[7:0] == 8'h82, sdo, ddr_byte_q, ddr_byte_rdy};
assign ddr_byte_en   = 1'b1;
assign ddr_byte_addr = 25'h040000 + {9'd0, m72audio_0_o.rom_a[15:0]};

// mixer (shift-add gains): YM2151 L / R x 0.28 + DAC x 0.5 on both;
// Duintronic / Bowmen (mono): SSG x 0.35 each + FM x 0.5 each, both chips, + DAC x 0.35 (saturated)
function automatic logic signed [19:0] g028(input logic signed [19:0] x); g028 = (x >>> 2) + (x >>> 5); endfunction
function automatic logic signed [19:0] g035(input logic signed [19:0] x); g035 = (x >>> 2) + (x >>> 4) + (x >>> 5) + (x >>> 8); endfunction
function automatic logic signed [15:0] sat16(input logic signed [19:0] x);
    sat16 = (x > 20'sd32767) ? 16'sh7FFF : (x < -20'sd32768) ? 16'sh8000 : x[15:0];
endfunction

wire signed [19:0] dac20  = {{4{m72audio_0_o.sample[15]}}, m72audio_0_o.sample};
wire signed [19:0] ymL20  = {{4{ym2151_0_o.left[15]}},  ym2151_0_o.left};
wire signed [19:0] ymR20  = {{4{ym2151_0_o.right[15]}}, ym2151_0_o.right};
wire signed [19:0] ssg20  = {6'd0, ym2203_0_o.ssg_a} + {6'd0, ym2203_0_o.ssg_b} + {6'd0, ym2203_0_o.ssg_c}
                          + {6'd0, ym2203_1_o.ssg_a} + {6'd0, ym2203_1_o.ssg_b} + {6'd0, ym2203_1_o.ssg_c};
wire signed [19:0] fm20   = {{4{ym2203_0_o.fm[15]}}, ym2203_0_o.fm} + {{4{ym2203_1_o.fm[15]}}, ym2203_1_o.fm};
wire signed [19:0] mono20 = g035(ssg20) + (fm20 >>> 1) + g035(dac20);

always_ff @(posedge clk) begin
    if (fm2203) begin
        audio_l <= sat16(mono20);
        audio_r <= sat16(mono20);
    end else begin
        audio_l <= sat16(g028(ymL20) + (dac20 >>> 1));
        audio_r <= sat16(g028(ymR20) + (dac20 >>> 1));
    end
end

/////////////////////////////  Line-ahead render control  /////////////////////////////

wire [8:0] vnext   = (vcnt == 9'd283) ? 9'd0 : vcnt + 9'd1;
wire       line_go = ph == 3'd0 && hcnt == 9'd0 && vnext < 9'd256 && !reset;
wire [7:0] go_ly   = crt_flip ? ~vnext[7:0] : vnext[7:0];   // logical line being drawn (before CRT flip)
wire       go_buf  = vnext[0];

/////////////////////////////  DDR3 row clients  /////////////////////////////

logic [3:0]       rr_req, rr_gnt, rr_rdy;
logic [3:0][24:0] rr_addr;
logic [63:0]      rr_q;

rom_rows #(.N(4), .INFL(4)) rows
(
    .clk(clk), .reset(reset),
    .req(rr_req), .addr(rr_addr), .gnt(rr_gnt), .rdy(rr_rdy), .q(rr_q),
    .row_req(ddr_row_req), .row_addr(ddr_row_addr), .row_q(ddr_row_q), .row_rdy(ddr_row_rdy)
);

logic        sp_rq, tx_rq, re_rq;
logic [24:0] sp_ra, tx_ra, re_ra;
assign rr_req  = {1'b0, re_rq, tx_rq, sp_rq};
assign rr_addr = {25'd0, re_ra, tx_ra, sp_ra};

/////////////////////////////  Sprite engine (client 0 -> block 5)  /////////////////////////////
// 24 sprites x 8 bytes at C020: [0] colour, [2] y low, [3] y bit 8, [4] code low, [5] flip y / flip x / height /
// code high, [6] x low, [7] x bit 8. Later sprites overwrite earlier ones. A 16 x 16 tile row =
// bytes +0x00 / 0x10 / 0x20 / 0x30 in each plane half: 8 DDR3 words, one byte used from each.

typedef enum logic [2:0] {SP_IDLE, SP_RD, SP_EVAL, SP_REQ, SP_WAIT} sp_st_t;
sp_st_t     sp_st;
logic [4:0] sp_n;                  // sprite 0-23 (M77: 0-31)
wire  [4:0] sp_last = is_m77 ? 5'd31 : 5'd23;
logic [3:0] sp_ri;                 // sprite RAM read index (0-8: read 0-7, capture 1 behind)
logic [7:0] sp_b [0:7];
logic [7:0] sp_ly;
logic       sp_buf;
logic [2:0] sp_wi;                 // word being requested
logic [24:0] sp_base;
logic [1:0] sp_pend;
logic       sp_rqb, sp_cpb, sp_wrb;
logic [2:0] sp_cpn;
logic [1:0] sp_full;
logic [7:0] sp_wb  [0:1][0:7];
logic [2:0] sp_bsel [0:1];
logic [3:0] sp_col  [0:1];
logic [8:0] sp_sx   [0:1];
logic [1:0] sp_fx;
logic       sp_wr;
logic [3:0] sp_j;
logic       sp_px_we;
logic [9:0] sp_px_a;
logic [7:0] sp_px_d;

// sprite attribute decode (combinational on the captured bytes)
wire  [3:0] sp_hl    = 4'd1 << sp_b[5][5:4];                                    // height in tiles: 1 / 2 / 4 / 8
wire signed [10:0] sp_sy  = 11'sd384 - $signed({2'b00, sp_b[3][0], sp_b[2]}) - $signed({3'b000, sp_hl, 4'b0000});
wire signed [10:0] sp_row = $signed({3'b000, sp_ly}) - sp_sy;
wire        sp_hit   = sp_row >= 11'sd0 && sp_row < $signed({3'b000, sp_hl, 4'b0000});
wire  [2:0] sp_ti    = sp_row[6:4];
wire  [3:0] sp_rr    = sp_b[5][7] ? ~sp_row[3:0] : sp_row[3:0];
wire [11:0] sp_code  = {sp_b[5][3:0], sp_b[4]} & ~{8'd0, sp_hl - 4'd1};
wire [11:0] sp_c     = sp_code + {9'd0, sp_b[5][7] ? (sp_hl[2:0] - 3'd1 - sp_ti) : sp_ti};

// writer pixel: pixel n of a 4-pixel group = bit 7-n / 3-n of the two plane halves (Duintronic: n -> 3-n)
logic [3:0] sp_px, sp_pix;
logic [1:0] sp_n2;
logic [7:0] sp_lo, sp_hi;
logic [9:0] sp_x;
always_comb begin
    sp_px  = sp_fx[sp_wrb] ? ~sp_j : sp_j;
    sp_n2  = alt_gfx ? ~sp_px[1:0] : sp_px[1:0];
    sp_lo  = sp_wb[sp_wrb][{1'b0, sp_px[3:2]}];
    sp_hi  = sp_wb[sp_wrb][{1'b1, sp_px[3:2]}];
    sp_pix = {sp_hi[3'd7 - {1'b0, sp_n2}], sp_hi[3'd3 - {1'b0, sp_n2}],
              sp_lo[3'd7 - {1'b0, sp_n2}], sp_lo[3'd3 - {1'b0, sp_n2}]};
    sp_x   = {1'b0, sp_sx[sp_wrb]} + {6'd0, sp_j};
end

always_ff @(posedge clk) begin
    sp_rq <= 1'b0;
    sp_px_we  <= 1'b0;
    if (reset) begin
        sp_st   <= SP_IDLE;
        sp_pend <= 2'd0;
        sp_rqb  <= 1'b0;
        sp_cpb  <= 1'b0;
        sp_wrb  <= 1'b0;
        sp_cpn  <= 3'd0;
        sp_full <= 2'b00;
        sp_wr   <= 1'b0;
    end else begin
        // request side
        case (sp_st)
            SP_IDLE:
                if (line_go) begin
                    sp_ly <= go_ly;
                    sp_buf <= go_buf;
                    sp_n  <= 5'd0;
                    sp_ri <= 4'd0;
                    sp_st <= SP_RD;
                end
            SP_RD: begin
                if (sp_ri != 4'd0) sp_b[sp_ri[2:0] - 3'd1] <= pr_o[4].b_q;
                if (sp_ri == 4'd8) sp_st <= SP_EVAL;
                else               sp_ri <= sp_ri + 4'd1;
            end
            SP_EVAL:
                if (sp_hit) begin
                    if (sp_pend != 2'd2) begin
                        sp_base          <= SPR_LO + {7'd0, sp_c, 6'd0} + {21'd0, sp_rr[3], 3'd0};
                        sp_bsel[sp_rqb]  <= sp_rr[2:0];
                        sp_col[sp_rqb]   <= sp_b[0][3:0];
                        sp_sx[sp_rqb]    <= {sp_b[7][0], sp_b[6]};
                        sp_fx[sp_rqb]    <= sp_b[5][6];
                        sp_wi            <= 3'd0;
                        sp_st            <= SP_REQ;
                    end
                end else if (sp_n == sp_last) begin
                    sp_st <= SP_IDLE;
                end else begin
                    sp_n  <= sp_n + 5'd1;
                    sp_ri <= 4'd0;
                    sp_st <= SP_RD;
                end
            SP_REQ: begin
                sp_rq      <= 1'b1;
                sp_ra      <= (sp_wi[2] ? sp_base - SPR_LO + spr_hi : sp_base) + {19'd0, sp_wi[1:0], 4'd0};
                sp_st      <= SP_WAIT;
            end
            SP_WAIT:
                if (rr_gnt[0]) begin
                    if (sp_wi != 3'd7) begin
                        sp_wi <= sp_wi + 3'd1;
                        sp_st <= SP_REQ;
                    end else begin
                        sp_rqb <= ~sp_rqb;
                        if (sp_n == sp_last) begin
                            sp_st <= SP_IDLE;
                        end else begin
                            sp_n  <= sp_n + 5'd1;
                            sp_ri <= 4'd0;
                            sp_st <= SP_RD;
                        end
                    end
                end
            default: sp_st <= SP_IDLE;
        endcase

        // capture side: one byte of each returning word
        if (rr_rdy[0]) begin
            sp_wb[sp_cpb][sp_cpn] <= rr_q[{sp_bsel[sp_cpb], 3'b000} +: 8];
            sp_cpn <= sp_cpn + 3'd1;
            if (sp_cpn == 3'd7) begin
                sp_full[sp_cpb] <= 1'b1;
                sp_cpb <= ~sp_cpb;
            end
        end

        // writer: 16 pixels per tile row, transparent pen 0 skipped
        if (!sp_wr) begin
            if (sp_full[sp_wrb]) begin
                sp_wr <= 1'b1;
                sp_j  <= 4'd0;
            end
        end else begin
            sp_px_we <= sp_pix != 4'd0 && sp_x >= {1'b0, XS} && sp_x < {1'b0, XS} + {1'b0, XW};
            sp_px_a  <= {sp_buf, sp_x[8:0] - XS};
            sp_px_d  <= {sp_col[sp_wrb], sp_pix};
            sp_j <= sp_j + 4'd1;
            if (sp_j == 4'd15) begin
                sp_wr <= 1'b0;
                sp_full[sp_wrb] <= 1'b0;
                sp_wrb <= ~sp_wrb;
            end
        end

        // items requested and not yet written
        sp_pend <= sp_pend + {1'b0, sp_st == SP_WAIT && rr_gnt[0] && sp_wi == 3'd7}
                           - {1'b0, sp_wr && sp_j == 4'd15};
    end
end

/////////////////////////////  Text engine (client 1 -> block 7)  /////////////////////////////
// 64 x 32 tiles of 8 x 8 (video RAM D000: [0] tile low, [1] tile high 4 / colour 4). Rows from 48 down scroll by
// HSPL / HSPH. A tile row = bytes t*16 + (left 0 / right 8) + y in each plane half: 4 DDR3 words.

typedef enum logic [2:0] {TX_IDLE, TX_VR0, TX_VR1, TX_VR2, TX_REQ, TX_WAIT, TX_DONE} tx_st_t;
tx_st_t     tx_st;
logic [5:0] tx_k;                  // tile 0-32 (M77: 0-47)
wire  [5:0] tx_last = is_m77 ? 6'd47 : 6'd32;
logic [5:0] tx_c0;
logic [2:0] tx_f;
logic [7:0] tx_ly;
logic       tx_buf;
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

wire [8:0]  tx_x0   = XS + ((go_ly >= 8'd48 && !is_bowmen && !is_m77) ? {hscr_h, hscr_l} : 9'd0);
wire [5:0]  tx_col_n = tx_c0 + tx_k;
wire [11:0] tx_tile = {is_m77 ? tx_attr[3:0] : tx_attr[7:4], tx_low};   // M77: tile high = attr 3-0, colour = 7-4
wire [24:0] tx_word = CHARS_LO + {9'd0, tx_tile, 4'd0} + {21'd0, tx_wi[0], 3'd0}
                    + (tx_wi[1] ? (CHARS_HI - CHARS_LO) : 25'd0);

// writer pixel: pixels 0-3 from byte y, 4-7 from byte 8 + y; bit 7-n / 3-n of each plane half
logic [7:0] tx_lo, tx_hi;
logic [3:0] tx_pix;
logic [9:0] tx_i;
always_comb begin
    tx_lo  = tx_wb[tx_wrb][{1'b0, tx_j[2]}];
    tx_hi  = tx_wb[tx_wrb][{1'b1, tx_j[2]}];
    tx_pix = {tx_hi[3'd7 - {1'b0, tx_j[1:0]}], tx_hi[3'd3 - {1'b0, tx_j[1:0]}],
              tx_lo[3'd7 - {1'b0, tx_j[1:0]}], tx_lo[3'd3 - {1'b0, tx_j[1:0]}]};
    tx_i   = {1'b0, tx_kk[tx_wrb], 3'd0} + {7'd0, tx_j} - {7'd0, tx_f};
end

always_ff @(posedge clk) begin
    tx_rq <= 1'b0;
    tx_px_we  <= 1'b0;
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
                    tx_c0  <= tx_x0[8:3];
                    tx_f   <= tx_x0[2:0];
                    tx_k   <= 6'd0;
                    tx_st  <= TX_VR0;
                end
            TX_VR0: if (tx_pend != 2'd2) tx_st <= TX_VR1;     // address = tile byte 0
            TX_VR1: begin tx_low  <= pr_o[1].b_q; tx_st <= TX_VR2; end   // address = byte 1
            TX_VR2: begin tx_attr <= pr_o[1].b_q; tx_wi <= 2'd0; tx_st <= TX_REQ; end
            TX_REQ: begin
                tx_rq      <= 1'b1;
                tx_ra      <= tx_word;
                tx_st      <= TX_WAIT;
            end
            TX_WAIT:
                if (rr_gnt[1]) begin
                    if (tx_wi != 2'd3) begin
                        tx_wi <= tx_wi + 2'd1;
                        tx_st <= TX_REQ;
                    end else begin
                        tx_col[tx_rqb] <= is_m77 ? tx_attr[7:4] : tx_attr[3:0];
                        tx_kk[tx_rqb]  <= tx_k;
                        tx_rqb <= ~tx_rqb;
                        tx_k   <= tx_k + 6'd1;
                        tx_st  <= (tx_k == tx_last) ? TX_IDLE : TX_VR0;
                    end
                end
            default: tx_st <= TX_IDLE;
        endcase

        if (rr_rdy[1]) begin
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
            tx_px_we <= tx_i < {1'b0, XW};
            tx_px_a  <= {tx_buf, tx_i[8:0]};
            tx_px_d  <= {tx_col[tx_wrb], tx_pix};
            tx_j <= tx_j + 3'd1;
            if (tx_j == 3'd7) begin
                tx_wr <= 1'b0;
                tx_full[tx_wrb] <= 1'b0;
                tx_wrb <= ~tx_wrb;
            end
        end

        tx_pend <= tx_pend + {1'b0, tx_st == TX_WAIT && rr_gnt[1] && tx_wi == 2'd3}
                           - {1'b0, tx_wr && tx_j == 3'd7};
    end
end

/////////////////////////////  Rear engine (client 2 -> block 8)  /////////////////////////////
// Rear picture: 512 x 256 pages (4 on M75 / Duintronic, 16 on Bowmen), byte = page * 64K + y * 256 + x / 2,
// two pixels per byte. Drawn only from line 48 down (Bowmen: every line). scroll x = 0x17A (Bowmen 0x179) + 128 - RHSP.

typedef enum logic [1:0] {RR_IDLE, RR_REQ, RR_WAIT} rr_st_t;
rr_st_t      re_st;
logic [4:0]  re_w;                 // word 0-16
logic [12:0] re_src;               // first source x, 16-aligned
logic [3:0]  re_f;
logic [7:0]  re_ly;
logic        re_buf;
logic [1:0]  re_pend;
logic        re_rqb, re_cpb, re_wrb;
logic [1:0]  re_full;
logic [63:0] re_wd  [0:1];
logic [4:0]  re_ww  [0:1];
logic        re_wr;
logic [3:0]  re_j;
logic        re_px_we;
logic [8:0]  re_px_a;
logic [7:0]  re_px_d;

wire [12:0] re_rh   = {rscr_h, rscr_l};
wire [12:0] re_s0   = is_bowmen ? (re_rh - 13'h179) : {2'b00, re_rh[10:0] - 11'h17A};
wire [12:0] re_sw   = re_src + {4'd0, re_w, 4'd0};
wire [12:0] re_s    = is_bowmen ? re_sw : {2'b00, re_sw[10:0]};
wire [24:0] re_word = BG_BASE + {5'd0, re_s[12:9], 16'd0} + {9'd0, re_ly, 8'd0} + {16'd0, re_s[8:1]};

// writer pixel: pixel 2k at byte k bits 6/4/2/0, pixel 2k+1 at bits 7/5/3/1, MSB plane first (Duintronic: LSB first)
logic [7:0] re_b;
logic [3:0] re_pix;
logic [9:0] re_i;
always_comb begin
    re_b   = re_wd[re_wrb][{re_j[3:1], 3'b000} +: 8];
    if (alt_gfx) re_pix = re_j[0] ? {re_b[1], re_b[3], re_b[5], re_b[7]} : {re_b[0], re_b[2], re_b[4], re_b[6]};
    else         re_pix = re_j[0] ? {re_b[7], re_b[5], re_b[3], re_b[1]} : {re_b[6], re_b[4], re_b[2], re_b[0]};
    re_i   = {1'b0, re_ww[re_wrb], 4'd0} + {6'd0, re_j} - {6'd0, re_f};
end

always_ff @(posedge clk) begin
    re_rq <= 1'b0;
    re_px_we  <= 1'b0;
    if (reset) begin
        re_st   <= RR_IDLE;
        re_pend <= 2'd0;
        re_rqb  <= 1'b0;
        re_cpb  <= 1'b0;
        re_wrb  <= 1'b0;
        re_full <= 2'b00;
        re_wr   <= 1'b0;
    end else begin
        case (re_st)
            RR_IDLE:
                if (line_go && !is_m77 && (go_ly >= 8'd48 || is_bowmen)) begin
                    re_ly  <= go_ly;
                    re_buf <= go_buf;
                    re_src <= {re_s0[12:4], 4'd0};
                    re_f   <= re_s0[3:0];
                    re_w   <= 5'd0;
                    re_st  <= RR_REQ;
                end
            RR_REQ:
                if (re_pend != 2'd2) begin
                    re_rq      <= 1'b1;
                    re_ra      <= re_word;
                    re_st      <= RR_WAIT;
                end
            RR_WAIT:
                if (rr_gnt[2]) begin
                    re_ww[re_rqb] <= re_w;
                    re_rqb <= ~re_rqb;
                    re_w   <= re_w + 5'd1;
                    re_st  <= (re_w == 5'd16) ? RR_IDLE : RR_REQ;
                end
            default: re_st <= RR_IDLE;
        endcase

        if (rr_rdy[2]) begin
            re_wd[re_cpb]   <= rr_q;
            re_full[re_cpb] <= 1'b1;
            re_cpb <= ~re_cpb;
        end

        if (!re_wr) begin
            if (re_full[re_wrb]) begin
                re_wr <= 1'b1;
                re_j  <= 4'd0;
            end
        end else begin
            re_px_we <= re_i < 10'd256;
            re_px_a  <= {re_buf, re_i[7:0]};
            re_px_d  <= {4'd0, re_pix};
            re_j <= re_j + 4'd1;
            if (re_j == 4'd15) begin
                re_wr <= 1'b0;
                re_full[re_wrb] <= 1'b0;
                re_wrb <= ~re_wrb;
            end
        end

        re_pend <= re_pend + {1'b0, re_st == RR_WAIT && rr_gnt[2]} - {1'b0, re_wr && re_j == 4'd15};
    end
end

/////////////////////////////  Display: pen select + palette  /////////////////////////////
// Layer priority: rear (opaque) < text (pen 0 of colours 0-3 transparent) < sprites < text colours
// 12-15 pens 8-15. Top 48 lines: text only. Rear disabled (RCOD bit 6): text opaque. Bowmen: rear < text (pen 0
// transparent) < sprites on every line, one rear colour. Palette RAM C800: pens 0-255
// (sprites) at 0x000 / 0x100 / 0x200 (R / G / B), pens 256-511 (text, rear) at 0x400 / 0x500 / 0x600; 5 bits each.

wire       active   = !hblank && !vblank;
wire [8:0] d_idx0   = hcnt - XS;
wire [8:0] d_idx    = crt_flip ? XW - 9'd1 - d_idx0 : d_idx0;
wire       d_buf    = vcnt[0];
wire [7:0] d_ly     = crt_flip ? ~vcnt[7:0] : vcnt[7:0];

wire [7:0] t_q = pr_o[7].b_q;
wire [7:0] r_q = pr_o[8].b_q;
wire [7:0] s_q = pr_o[5].b_q;

logic [9:0] pen_c;                 // {bank, 9-bit index}: palette address = bank * 0x400 + channel * 0x100 + index
always_comb begin
    logic use_text, use_spr;
    use_text = 1'b1;
    use_spr  = 1'b0;
    if (is_m77) begin                          // M77: text opaque, sprites on top
        use_spr  = s_q[3:0] != 4'd0;
        use_text = !use_spr;
    end else if (is_bowmen) begin              // Bowmen: text pen 0 transparent in every colour, sprites on top
        use_text = rear_dis || t_q[3:0] != 4'd0;
        if (s_q[3:0] != 4'd0) begin use_spr = 1'b1; use_text = 1'b0; end
    end else if (d_ly >= 8'd48) begin
        use_text = rear_dis || t_q[3:0] != 4'd0 || t_q[7:4] >= 4'd4;
        if (s_q[3:0] != 4'd0) begin use_spr = 1'b1; use_text = 1'b0; end
        if (t_q[7:6] == 2'b11 && t_q[3]) begin use_spr = 1'b0; use_text = 1'b1; end
    end
    if (use_spr)       pen_c = {2'b00, s_q};
    else if (use_text) pen_c = {~is_m77, 1'b0, t_q};             // M77: text colours in the sprite bank
    else               pen_c = {1'b1, {1'b0, rear_col_r[3:0], 4'd0} + {3'd0, d_ly[7] & ~is_bowmen, 5'd0} + {5'd0, r_q[3:0]}};
end

logic [9:0] pen;
logic [4:0] cr, cg, cb;

always_ff @(posedge clk) begin
    if (ph == 3'd1) pen <= pen_c;
    if (ph == 3'd2) cr  <= pr_o[2].b_q[4:0];
    if (ph == 3'd3) cg  <= pr_o[2].b_q[4:0];
    if (ph == 3'd4) cb  <= pr_o[2].b_q[4:0];
end

logic [10:0] pal_a;
always_comb begin
    case (ph)
        3'd1:    pal_a = {pen_c[9], 10'd0} + 11'h000 + {2'd0, pen_c[8:0]};
        3'd2:    pal_a = {pen[9],   10'd0} + 11'h100 + {2'd0, pen[8:0]};
        default: pal_a = {pen[9],   10'd0} + 11'h200 + {2'd0, pen[8:0]};
    endcase
end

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

assign pr_i[0] = {3'd0, ma[12] & is_m77, ma[11:0], mdo, mmreq & mwr & m_wram,     // work RAM E000-EFFF (M77 -FFFF)
                  3'd0, hs_address[12] & is_m77, hs_address[11:0], hs_data_in, hs_write};   // hiscore
assign pr_i[1] = {4'd0, ma[11:0], mdo, mmreq & mwr & m_vram,                       // video RAM D000-DFFF
                  4'd0, tx_ly[7:3], tx_col_n, tx_st == TX_VR1, 8'd0, 1'b0};        // text engine
assign pr_i[2] = {5'd0, ma[10:0], mdo, mmreq & mwr & m_pal,                        // palette C800-CFFF
                  5'd0, pal_a, 8'd0, 1'b0};                                        // display
assign pr_i[3] = {4'd0, sa[11:0], sdo, smreq & swr & (sa[15:12] == 4'hF),         // sound RAM F000-FFFF
                  16'd0, 8'd0, 1'b0};
assign pr_i[4] = {8'd0, ma[7:0], mdo, mmreq & mwr & m_spr,                         // sprite RAM C000-C0FF
                  8'd0, (is_m77 ? 8'h00 : 8'h20) + {sp_n, 3'd0} + {5'd0, sp_ri[2:0]}, 8'd0, 1'b0};   // sprite engine
assign pr_i[5] = {6'd0, sp_px_a, sp_px_d, sp_px_we,                                // sprite line buffer
                  6'd0, d_buf, d_idx, 8'd0, ph == 3'd2 && active};                 // display read, clear behind
assign pr_i[6] = {5'd0, 2'b00, ma[0], rom0_d, 8'd0, 1'b0,                           // captainx decryption RAM: CPU
                  5'd0, dec_a, dec_d, dec_we};                                     // MCU writes
assign pr_i[7] = {6'd0, tx_px_a, tx_px_d, tx_px_we,                                // text line buffer
                  6'd0, d_buf, d_idx, 8'd0, 1'b0};
assign pr_i[8] = {7'd0, re_px_a, re_px_d, re_px_we,                                // rear line buffer
                  7'd0, d_buf, d_idx[7:0], 8'd0, 1'b0};

assign hs_data_out = pr_o[0].b_q;

endmodule
