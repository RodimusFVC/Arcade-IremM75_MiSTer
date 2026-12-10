//============================================================================
//  iremm75_dispatcher - IremM75 shared pools and board select
//  Copyright (C) 2026 Rodimus
//============================================================================

module iremm75_dispatcher
(
    input  logic        clk,
    input  logic        reset,
    input  logic        pause,
    input  logic  [7:0] variant,
    input  logic  [7:0] core_byte,
    input  logic  [7:0] game_flags2,
    output logic        ce_pix,

    input  logic [47:0] in_ports,

    input  logic [24:0] ioctl_addr,
    input  logic  [7:0] ioctl_dout,
    input  logic        ioctl_wr0,

    // DDR3 index-0 image (top level ddr_rom): row port (graphics) and byte port (samples)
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
    input  logic        hs_write
);

//   variant 0  none (ROM download, before the game-ID block sets the variant): every board held in reset
//   variant 1  m75 board: vigilant (M75-A / M75-B, YM2151)
//   variant 2  m75 board: kikcubic (M77-A-A, YM2151; same video hardware without the rear layer)
//   variant 3  m75 board: buccanrs (Duintronic, 2 x YM2203)
//   variant 4  m75 board: captainx (Duintronic + M68705R3 decryption; no chip model, sets skipped)
//   variant 5  m75 board: bowmen (Ten-Level, 2 x YM2203, 16-page background, bit-swapped main ROM)
//   variant 6  m80 board: shisen / matchit (M80-A-A, YM2151)
wire is_m75 = variant == 8'd1 || variant == 8'd2 || variant == 8'd3 || variant == 8'd4 || variant == 8'd5;
wire is_m80 = variant == 8'd6;

/////////////////////////////  Shared CPU / sound chip pool  /////////////////////////////

// idle bus values, fields in typedef order
//   z80w_i_t     {ce, wait_n, int_n, nmi_n, di}
//   ym2151_i_t   {rst, ce, cs_n, we_n, rd_n, a0, din, ic_n}
//   ym2203sv_i_t {rst, ce, ic_n, cs_n, we_n, rd_n, a0, din, ioa_in, iob_in}
localparam chip_pool_pkg::z80w_i_t     Z80_IDLE    = {1'b0, 1'b1, 1'b1, 1'b1, 8'h00};
localparam chip_pool_pkg::ym2151_i_t   YM2151_IDLE = {1'b1, 1'b0, 1'b1, 1'b1, 1'b1, 1'b0, 8'h00, 1'b0};
localparam chip_pool_pkg::ym2203sv_i_t YM2203_IDLE = {1'b1, 1'b0, 1'b0, 1'b1, 1'b1, 1'b1, 1'b0, 8'h00, 8'hFF, 8'hFF};
//   rstbuf_i_t   {rst, pos, in}
//   m72audio_i_t {rst, mode, addr_wr, offs, start_wr, start, data_wr, din, rom_d, rom_ok}
localparam chip_pool_pkg::rstbuf_i_t   RSTBUF_IDLE = {1'b1, 1'b0, 3'b000};
localparam chip_pool_pkg::m72audio_i_t M72A_IDLE   = {1'b1, 2'd0, 1'b0, 2'd0, 1'b0, 24'd0, 1'b0, 8'h00, 8'h00, 1'b0};
localparam chip_pool_pkg::mc68705p3_i_t MCU_IDLE   = {1'b1, {($bits(chip_pool_pkg::mc68705p3_i_t) - 1){1'b0}}};

chip_pool_pkg::z80w_i_t     z80_0_i, z80_1_i;
chip_pool_pkg::z80w_o_t     z80_0_o, z80_1_o;
chip_pool_pkg::ym2151_i_t   ym2151_0_i;
chip_pool_pkg::ym2151_o_t   ym2151_0_o;
chip_pool_pkg::ym2203sv_i_t ym2203_0_i, ym2203_1_i;
chip_pool_pkg::ym2203sv_o_t ym2203_0_o, ym2203_1_o;
chip_pool_pkg::rstbuf_i_t   rstbuf_0_i;
chip_pool_pkg::rstbuf_o_t   rstbuf_0_o;
chip_pool_pkg::m72audio_i_t m72audio_0_i;
chip_pool_pkg::m72audio_o_t m72audio_0_o;
chip_pool_pkg::mc68705p3_i_t mc68705p3_0_i;
chip_pool_pkg::mc68705p3_o_t mc68705p3_0_o;

// z80_0: main CPU. users: m75 (vigilant, kikcubic, buccanrs, captainx, bowmen), m80 (shisen)
t80sv_z80w z80_0 (.clk(clk), .reset_n(~reset), .i(z80_0_i), .o(z80_0_o));

// z80_1: sound CPU (IM 0, RST 18 / RST 28 from the board's interrupt buffer, NMI = sample clock).
// users: m75, m80
t80sv_z80w z80_1 (.clk(clk), .reset_n(~reset), .i(z80_1_i), .o(z80_1_o));

// ym2151_0: users: m75 variants 1 / 2 (vigilant, kikcubic), m80 (shisen)
ym2151sv_fleet ym2151_0 (.clk(clk), .i(ym2151_0_i), .o(ym2151_0_o));

// ym2203_0 / ym2203_1: users: m75 variants 3 / 4 / 5 (buccanrs, captainx, bowmen)
ym2203sv_fleet ym2203_0 (.clk(clk), .i(ym2203_0_i), .o(ym2203_0_o));
ym2203sv_fleet ym2203_1 (.clk(clk), .i(ym2203_1_i), .o(ym2203_1_o));

// rstbuf_0: sound CPU IM 0 vector (RST 18 = sound latch, RST 28 = FM /IRQ). users: m75, m80
rstbuf_fleet rstbuf_0 (.clk(clk), .i(rstbuf_0_i), .o(rstbuf_0_o));

// m72audio_0: sample counter + DAC, sample ROM in DDR3 (byte port). users: m75 (mode 0), m80 (mode 1)
m72audio_fleet m72audio_0 (.clk(clk), .i(m72audio_0_i), .o(m72audio_0_o));

// mc68705p3_0 (R3 build): captainx decryption MCU. users: m75 variant 4. Its 4K EPROM loads from index-0
// 0x28000-0x28FFF (address-only decode, while the boards are held in reset during the download)
wire mcu_dl = ioctl_wr0 && ioctl_addr[24:12] == 13'h028;
mc68705p3 #(.R3(1'b1)) mc68705p3_0
(
    .clk(clk), .ce_4m(mc68705p3_0_i.ce_4m), .reset(mc68705p3_0_i.reset), .irq_n(mc68705p3_0_i.irq_n),
    .pa_in(mc68705p3_0_i.pa_in), .pa_out(mc68705p3_0_o.pa_out), .pa_latch_out(mc68705p3_0_o.pa_latch_out),
    .pa_wr_stb(mc68705p3_0_o.pa_wr_stb), .pb_in(mc68705p3_0_i.pb_in), .pb_out(mc68705p3_0_o.pb_out),
    .pb_ddr(mc68705p3_0_o.pb_ddr), .pc_in(mc68705p3_0_i.pc_in), .pc_out(mc68705p3_0_o.pc_out),
    .pc_ddr(mc68705p3_0_o.pc_ddr), .rom_wr(mcu_dl), .rom_addr(ioctl_addr[11:0]), .rom_data(ioctl_dout),
    .pd_in(mc68705p3_0_i.pd_in), .an_in(mc68705p3_0_i.an_in)
);

/////////////////////////////  Shared ROM blocks  /////////////////////////////

// One packed store, index-0 0x00000-0x37FFF (224 KB = largest on-chip set), address-only load decode:
//   slice 0  0x00000-0x1FFFF  128 KB
//   slice 1  0x20000-0x2FFFF   64 KB
//   slice 2  0x30000-0x37FFF   32 KB
// port A: download, then the main CPU (rom0); port B: the sound CPU (rom1).
// Per-set map (tools/gen_mra.py):
//   m75 / m77  maincpu fixed 0x00000, soundcpu 0x08000, maincpu banks 0x18000, mcu 0x28000
//   m80        maincpu 0x00000 (banks 0-7), soundcpu 0x20000
// Index-0 0x40000-0x21FFFF (m72 samples, chars, sprites, bgtiles, tiles) = DDR3 only: the top level's ddr_rom
// mirrors the whole index-0 download; boards read it through the ddr_row_* / ddr_byte_* ports (muxed by variant).
localparam int ROM_AW = 18;

logic [ROM_AW-1:0] rom0_a, rom1_a, rom_pa;
logic  [7:0] rom0_d, rom1_d;
logic  [7:0] s0_qa, s0_qb, s1_qa, s1_qb, s2_qa, s2_qb;
logic  [1:0] rom_sa, rom_sb;
logic [ROM_AW-1:0] m75_rom0_a, m75_rom1_a, m80_rom0_a, m80_rom1_a;

wire rom_dl = ioctl_wr0 && ioctl_addr[24:ROM_AW] == '0;

assign rom0_a = is_m75 ? m75_rom0_a : is_m80 ? m80_rom0_a : '0;
assign rom1_a = is_m75 ? m75_rom1_a : is_m80 ? m80_rom1_a : '0;
assign rom_pa = reset ? ioctl_addr[ROM_AW-1:0] : rom0_a;

dpram_dc #(.widthad_a(17)) rom_s0
(
    .clock_a(clk), .address_a(rom_pa[16:0]), .data_a(ioctl_dout), .wren_a(rom_dl && ioctl_addr[17] == 1'b0),
    .q_a(s0_qa),
    .clock_b(clk), .address_b(rom1_a[16:0]), .data_b(8'd0), .wren_b(1'b0),
    .q_b(s0_qb)
);

dpram_dc #(.widthad_a(16)) rom_s1
(
    .clock_a(clk), .address_a(rom_pa[15:0]), .data_a(ioctl_dout), .wren_a(rom_dl && ioctl_addr[17:16] == 2'b10),
    .q_a(s1_qa),
    .clock_b(clk), .address_b(rom1_a[15:0]), .data_b(8'd0), .wren_b(1'b0),
    .q_b(s1_qb)
);

dpram_dc #(.widthad_a(15)) rom_s2
(
    .clock_a(clk), .address_a(rom_pa[14:0]), .data_a(ioctl_dout), .wren_a(rom_dl && ioctl_addr[17:15] == 3'b110),
    .q_a(s2_qa),
    .clock_b(clk), .address_b(rom1_a[14:0]), .data_b(8'd0), .wren_b(1'b0),
    .q_b(s2_qb)
);

always_ff @(posedge clk) begin
    rom_sa <= rom_pa[17:16];
    rom_sb <= rom1_a[17:16];
end

assign rom0_d = !rom_sa[1] ? s0_qa : !rom_sa[0] ? s1_qa : s2_qa;
assign rom1_d = !rom_sb[1] ? s0_qb : !rom_sb[0] ? s1_qb : s2_qb;

/////////////////////////////  Shared RAM pool  /////////////////////////////

//   block | size | m75 (vigilant, buccanrs, captainx, bowmen) | m77 (kikcubic)       | m80 (shisen)
//   0     | 8K   | main work RAM E000-EFFF (4K)                | main work E000-FFFF  | main work E000-FFFF
//         |      | port B = hiscore on every board
//   1     | 4K   | video RAM D000-DFFF                         | video RAM D000-DFFF  | video RAM D000-DFFF
//   2     | 2K   | palette RAM C800-CFFF                       | palette C800-CAFF    | palette C800-CAFF
//   3     | 4K   | sound CPU RAM F000-FFFF                     | sound RAM F000-FFFF  | sound RAM FD00-FFFF
//   4     | 256  | sprite RAM C020-C0DF                        | sprite RAM C000-C0FF | -
//   5     | 1K   | sprite line buffer (2 x 512 x 8)            | sprite line buffer   | -
//   6     | 2K   | captainx decryption RAM (MCU writes, main CPU reads 0000-7FFF) | - | -
//   7     | 1K   | text line buffer (2 x 256 / M77 2 x 384 x {colour, pen})       | tile line buffer
//   8     | 512  | rear line buffer (2 x 256 x pen)            | -                    | -
localparam int RAM_BLOCKS = 9;

ram_pool_pkg::pram_i_t [RAM_BLOCKS-1:0] m75_pr_i, m80_pr_i, pool_i;
ram_pool_pkg::pram_o_t [RAM_BLOCKS-1:0] pool_o;

assign pool_i = is_m75 ? m75_pr_i : is_m80 ? m80_pr_i : '0;

function automatic int ram_aw(input int n);
    case (n)
        0:       ram_aw = 13;
        1:       ram_aw = 12;
        2:       ram_aw = 11;
        3:       ram_aw = 12;
        4:       ram_aw = 8;
        5:       ram_aw = 10;
        6:       ram_aw = 11;
        7:       ram_aw = 10;
        default: ram_aw = 9;
    endcase
endfunction

genvar pn;
generate
    for (pn = 0; pn < RAM_BLOCKS; pn = pn + 1) begin : rpool
        localparam int AW = ram_aw(pn);
        dpram_dc #(.widthad_a(AW)) ram
        (
            .clock_a(clk), .address_a(pool_i[pn].a_addr[AW-1:0]), .data_a(pool_i[pn].a_d), .wren_a(pool_i[pn].a_we),
            .q_a(pool_o[pn].a_q),
            .clock_b(clk), .address_b(pool_i[pn].b_addr[AW-1:0]), .data_b(pool_i[pn].b_d), .wren_b(pool_i[pn].b_we),
            .q_b(pool_o[pn].b_q)
        );
    end
endgenerate

/////////////////////////////  Boards  /////////////////////////////

chip_pool_pkg::z80w_i_t     m75_z80_0_i, m75_z80_1_i, m80_z80_0_i, m80_z80_1_i;
chip_pool_pkg::ym2151_i_t   m75_ym2151_0_i, m80_ym2151_0_i;
chip_pool_pkg::ym2203sv_i_t m75_ym2203_0_i, m75_ym2203_1_i;
chip_pool_pkg::rstbuf_i_t   m75_rstbuf_0_i, m80_rstbuf_0_i;
chip_pool_pkg::m72audio_i_t m75_m72audio_0_i, m80_m72audio_0_i;
chip_pool_pkg::mc68705p3_i_t m75_mc68705p3_0_i;

assign z80_0_i    = is_m75 ? m75_z80_0_i : is_m80 ? m80_z80_0_i : Z80_IDLE;
assign z80_1_i    = is_m75 ? m75_z80_1_i : is_m80 ? m80_z80_1_i : Z80_IDLE;
assign ym2151_0_i = is_m75 ? m75_ym2151_0_i : is_m80 ? m80_ym2151_0_i : YM2151_IDLE;
assign ym2203_0_i = is_m75 ? m75_ym2203_0_i : YM2203_IDLE;
assign ym2203_1_i = is_m75 ? m75_ym2203_1_i : YM2203_IDLE;
assign rstbuf_0_i   = is_m75 ? m75_rstbuf_0_i : is_m80 ? m80_rstbuf_0_i : RSTBUF_IDLE;
assign m72audio_0_i = is_m75 ? m75_m72audio_0_i : is_m80 ? m80_m72audio_0_i : M72A_IDLE;
assign mc68705p3_0_i = is_m75 ? m75_mc68705p3_0_i : MCU_IDLE;

logic        m75_ce, m75_hs, m75_vs, m75_hb, m75_vb;
logic  [7:0] m75_r, m75_g, m75_b, m75_hs_d;
logic signed [15:0] m75_al, m75_ar;
logic        m80_ce, m80_hs, m80_vs, m80_hb, m80_vb;
logic  [7:0] m80_r, m80_g, m80_b, m80_hs_d;
logic signed [15:0] m80_al, m80_ar;

logic        m75_row_req, m75_byte_en;
logic [24:0] m75_row_addr, m75_byte_addr;
logic        m80_row_req, m80_byte_en;
logic [24:0] m80_row_addr, m80_byte_addr;

// m75 board (variants 1, 3, 4, 5)
m75_board m75
(
    .clk(clk),
    .reset(reset | ~is_m75),
    .pause(pause),
    .variant(variant),
    .ce_pix(m75_ce),
    .in_ports(in_ports),
    .z80_0_i(m75_z80_0_i), .z80_0_o(z80_0_o),
    .z80_1_i(m75_z80_1_i), .z80_1_o(z80_1_o),
    .ym2151_0_i(m75_ym2151_0_i), .ym2151_0_o(ym2151_0_o),
    .ym2203_0_i(m75_ym2203_0_i), .ym2203_0_o(ym2203_0_o),
    .ym2203_1_i(m75_ym2203_1_i), .ym2203_1_o(ym2203_1_o),
    .rstbuf_0_i(m75_rstbuf_0_i), .rstbuf_0_o(rstbuf_0_o),
    .m72audio_0_i(m75_m72audio_0_i), .m72audio_0_o(m72audio_0_o),
    .mc68705p3_0_i(m75_mc68705p3_0_i), .mc68705p3_0_o(mc68705p3_0_o),
    .rom0_a(m75_rom0_a), .rom0_d(rom0_d),
    .rom1_a(m75_rom1_a), .rom1_d(rom1_d),
    .ddr_row_req(m75_row_req), .ddr_row_addr(m75_row_addr), .ddr_row_q(ddr_row_q), .ddr_row_rdy(ddr_row_rdy),
    .ddr_byte_en(m75_byte_en), .ddr_byte_addr(m75_byte_addr), .ddr_byte_q(ddr_byte_q), .ddr_byte_rdy(ddr_byte_rdy),
    .crt_flip(crt_flip), .h_adj(h_adj), .v_adj(v_adj),
    .video_r(m75_r), .video_g(m75_g), .video_b(m75_b),
    .video_hs(m75_hs), .video_vs(m75_vs), .video_hblank(m75_hb), .video_vblank(m75_vb),
    .audio_l(m75_al), .audio_r(m75_ar),
    .hs_address(hs_address), .hs_data_in(hs_data_in), .hs_data_out(m75_hs_d), .hs_write(hs_write),
    .pr_i(m75_pr_i), .pr_o(pool_o)
);

// DDR3 ports: only the running board
assign ddr_row_req   = (is_m75 & m75_row_req) | (is_m80 & m80_row_req);
assign ddr_row_addr  = is_m80 ? m80_row_addr : m75_row_addr;
assign ddr_byte_en   = (is_m75 & m75_byte_en) | (is_m80 & m80_byte_en);
assign ddr_byte_addr = is_m80 ? m80_byte_addr : m75_byte_addr;


// m80 board (variant 6)
m80_board m80
(
    .clk(clk),
    .reset(reset | ~is_m80),
    .pause(pause),
    .variant(variant),
    .ce_pix(m80_ce),
    .in_ports(in_ports),
    .z80_0_i(m80_z80_0_i), .z80_0_o(z80_0_o),
    .z80_1_i(m80_z80_1_i), .z80_1_o(z80_1_o),
    .ym2151_0_i(m80_ym2151_0_i), .ym2151_0_o(ym2151_0_o),
    .rstbuf_0_i(m80_rstbuf_0_i), .rstbuf_0_o(rstbuf_0_o),
    .m72audio_0_i(m80_m72audio_0_i), .m72audio_0_o(m72audio_0_o),
    .rom0_a(m80_rom0_a), .rom0_d(rom0_d),
    .rom1_a(m80_rom1_a), .rom1_d(rom1_d),
    .ddr_row_req(m80_row_req), .ddr_row_addr(m80_row_addr), .ddr_row_q(ddr_row_q), .ddr_row_rdy(ddr_row_rdy),
    .ddr_byte_en(m80_byte_en), .ddr_byte_addr(m80_byte_addr), .ddr_byte_q(ddr_byte_q), .ddr_byte_rdy(ddr_byte_rdy),
    .crt_flip(crt_flip), .h_adj(h_adj), .v_adj(v_adj),
    .video_r(m80_r), .video_g(m80_g), .video_b(m80_b),
    .video_hs(m80_hs), .video_vs(m80_vs), .video_hblank(m80_hb), .video_vblank(m80_vb),
    .audio_l(m80_al), .audio_r(m80_ar),
    .hs_address(hs_address), .hs_data_in(hs_data_in), .hs_data_out(m80_hs_d), .hs_write(hs_write),
    .pr_i(m80_pr_i), .pr_o(pool_o)
);


assign ce_pix       = is_m75 ? m75_ce : is_m80 ? m80_ce : 1'b0;
assign video_r      = is_m75 ? m75_r   : is_m80 ? m80_r  : 8'd0;
assign video_g      = is_m75 ? m75_g   : is_m80 ? m80_g  : 8'd0;
assign video_b      = is_m75 ? m75_b   : is_m80 ? m80_b  : 8'd0;
assign video_hs     = is_m75 ? m75_hs : is_m80 ? m80_hs : 1'b0;
assign video_vs     = is_m75 ? m75_vs : is_m80 ? m80_vs : 1'b0;
assign video_hblank = is_m75 ? m75_hb : is_m80 ? m80_hb : 1'b1;
assign video_vblank = is_m75 ? m75_vb : is_m80 ? m80_vb : 1'b1;
assign audio_l      = is_m75 ? m75_al : is_m80 ? m80_al : 16'sd0;
assign audio_r      = is_m75 ? m75_ar : is_m80 ? m80_ar : 16'sd0;
assign hs_data_out  = is_m75 ? m75_hs_d : is_m80 ? m80_hs_d : 8'd0;

endmodule
